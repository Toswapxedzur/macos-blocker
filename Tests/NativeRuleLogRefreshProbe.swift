// Focused actual-host refresh refusal/abandonment regression. Mini-only hidden
// nonpersistent WebViews; real WK reload supplies lifecycle recovery proof.
import Foundation
import AppKit
import WebKit
import CryptoKit

private final class RefreshAssets: NSObject, WKURLSchemeHandler {
    let shim: Data
    init(_ shim: Data) { self.shim = shim }
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let html = """
        <!doctype html><script>window.__cbNativeStoreSeed=JSON.stringify({blockedGroups:[{id:'a'}]});</script><script src='chrome-shim.js'></script><script>
        window.starts=0;window.renders=0;window.clears=0;window.rows=[];window.replies=[];
        chrome.runtime.onMessage.addListener(m=>{if(m.type==='log-feed-cleared'){clears++;rows=[];}if(m.type==='log-feed-entry')rows.push(m.entry);});
        window.__cbRenderRuleLogSnapshot=(r,s)=>{if(r.ok)rows=r.entries;renders++;return {applied:true};};
        window.__cbRefreshRuleLogView=()=>{starts++;return __cbRequestRuleLogViewSnapshot({groupId:'a',requestId:starts}).then(r=>replies.push(r));};
        </script>
        """
        let name=task.request.url!.lastPathComponent
        let data=name=="chrome-shim.js" ? shim : name=="app-inventory.json" ? Data("[]".utf8) : Data(html.utf8)
        task.didReceive(URLResponse(url:task.request.url!,mimeType:name.hasSuffix(".js") ? "application/javascript":"text/html",expectedContentLength:data.count,textEncodingName:"utf-8"));task.didReceive(data);task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
@MainActor private final class RefreshProbe: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let host=NativeRuleLogDocumentHost()
    var views:[WKWebView]=[], owner:WKWebView?, registrations=0
    var holdRegistration=false, heldRegistration:(()->Void)?
    var replies:[[String:Any]]=[], abandonNextSnapshot=false, admittedBeforeReload=false
    var stages:[String]=[], error:String?, done=false
    func webView(_ view:WKWebView,didStartProvisionalNavigation navigation:WKNavigation!){host.documentWillChange(view)}
    func webView(_ view:WKWebView,didCommit navigation:WKNavigation!){host.documentDidCommit(view)}
    func reply(_ message:WKScriptMessage,_ result:[String:Any]) {
        let body=message.body as! [String:Any], view=message.webView!
        view.callAsyncJavaScript("window.__cbNativeReply(id,reply);",arguments:["id":body["requestId"]!,"reply":result],in:nil,in:.page){_ in}
    }
    func userContentController(_ controller:WKUserContentController,didReceive message:WKScriptMessage) {
        let body=message.body as! [String:Any], payload=body["message"] as? [String:Any] ?? [:]
        switch body["kind"] as? String {
        case "rule-log-register":
            let register={ [self] in host.register(message.webView!,documentID:payload["documentID"] as! String){[self] result in
                if result["ok"] as? Bool==true {if owner==nil{owner=message.webView};registrations+=1};reply(message,result)
            }}
            if holdRegistration && message.webView === owner {heldRegistration=register}else{register()}
        case "rule-log-operation":
            let operation=payload["operation"] as! [String:Any]
            var completed=false
            host.perform(operation,groups:{["a"]},recipient:message.webView){[self] result in
                completed=true
                if operation["type"] as? String=="view-snapshot" {replies.append(result)}
                reply(message,result)
            }
            if abandonNextSnapshot && operation["type"] as? String=="view-snapshot" {
                abandonNextSnapshot=false;admittedBeforeReload = !completed;owner!.reload()
            }
        case "clear-rule-log":reply(message,["ok":true])
        default:break
        }
    }
    func js(_ view:WKWebView,_ script:String) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            view.evaluateJavaScript(script){value,error in if let error {continuation.resume(throwing:error)}else{continuation.resume(returning:value ?? NSNull())}}
        }
    }
    func wait(_ label:String,_ condition:()->Bool) async throws {
        let end=Date().addingTimeInterval(4)
        while !condition() {if Date()>end {throw NSError(domain:label,code:1)};try await Task.sleep(nanoseconds:10_000_000)}
    }
    func check(_ condition:Bool,_ label:String)throws{if !condition{throw NSError(domain:label,code:2)}}
    func op(_ operation:[String:Any]) async -> [String:Any] {
        await withCheckedContinuation { c in host.perform(operation,groups:{["a"]}){c.resume(returning:$0)} }
    }
    func attach(_ view:WKWebView){host.editorDetached(view);host.editorAttached(view)}
    func recover() async throws {
        let count=registrations;owner!.reload();try await wait("owner recovery registration"){registrations>count}
    }
    func snapshotAndClear(_ view:WKWebView,_ label:String) async throws {
        let count=replies.count
        host.editorAttached(view)
        try await wait(label+" retry snapshot"){replies.count>count}
        try check(replies.last?["ok"] as? Bool==true,label+" retry rejected")
        let append=await op(["type":"append","entries":[["groupId":"a","source":"v.log","message":label]]])
        try check(append["ok"] as? Bool==true,label+" append failed")
        let before=try await js(view,"clears") as! Int, ownerBefore=try await js(owner!,"clears") as! Int
        let clear=await op(["type":"clear","groupId":"a"])
        try check(clear["ok"] as? Bool==true,label+" Clear failed")
        let cleared=try await js(view,"clears") as! Int, ownerCleared=try await js(owner!,"clears") as! Int
        try check(cleared==before+1 && ownerCleared==ownerBefore+1,label+" Clear missed active editor")
        let rows=try await js(view,"rows.length") as! Int
        try check(rows==0,label+" Clear left stale rows")
        stages.append(label+"-retry-snapshot-and-all-editor-Clear-passed")
    }
    func stallOwner() async throws {
        _=try await js(owner!,"window.__cbPerformRuleLogOperation=()=>new Promise(()=>{});void 0;")
        host.perform(["type":"get","groupId":"a"],groups:{["a"]}){_ in}
    }
    func run() async {
        do {
            try await wait("initial registration"){registrations==2}
            let other=views.first{$0 !== owner}!
            _=try await js(other,"typeof __cbRefreshRuleLogView") // full document load before first activation
            // Keep the owner unregistered after an ACTUAL WK reload, so the
            // secondary's activation RPC is definitively refused before admission.
            holdRegistration=true;owner!.reload()
            try await wait("held owner registration"){heldRegistration != nil}
            var count=replies.count;attach(other)
            try await wait("blocked snapshot refusal"){replies.count>count}
            try check(replies.last?["error"] as? String=="rule-log-operation-result-unknown","blocked snapshot error")
            holdRegistration=false;let registration=registrations;heldRegistration!();heldRegistration=nil
            try await wait("released owner registration"){registrations>registration}
            try await snapshotAndClear(other,"blocked-refusal")

            // All 128 pending slots are occupied behind a never-completing eval.
            try await stallOwner()
            for _ in 0..<NativeRuleLogDocumentHost.maximumPendingRequests {host.perform(["type":"get","groupId":"a"],groups:{["a"]}){_ in}}
            count=replies.count;attach(other)
            try await wait("queue-full snapshot refusal"){replies.count>count}
            try check(replies.last?["error"] as? String=="rule-log-queue-full","queue-full snapshot error")
            try await recover();try await snapshotAndClear(other,"queue-full-refusal")

            // Admit a secondary snapshot behind the stalled owner, then abandon
            // it using real owner navigation; secondary itself never navigates.
            try await stallOwner();count=replies.count;let registrationBefore=registrations
            abandonNextSnapshot=true;attach(other)
            try await wait("admitted snapshot abandonment"){replies.count>count}
            try check(admittedBeforeReload,"snapshot was not admitted before reload")
            try check(replies.last?["ok"] as? Bool==false,"abandoned snapshot falsely succeeded")
            try await wait("abandoned owner recovered"){registrations>registrationBefore}
            try await snapshotAndClear(other,"admitted-abandonment")

            // The same cleanup must work when the snapshot itself is active,
            // rather than waiting behind another operation.
            _=try await js(owner!,"window.__cbPerformRuleLogOperation=()=>new Promise(()=>{});void 0;")
            count=replies.count;let beforeInFlight=registrations
            abandonNextSnapshot=true;attach(other)
            try await wait("active snapshot abandonment"){replies.count>count}
            try check(admittedBeforeReload && replies.last?["ok"] as? Bool==false,"active snapshot was not abandoned")
            try await wait("active owner recovered"){registrations>beforeInFlight}
            try await snapshotAndClear(other,"active-snapshot-abandonment")
        }catch {self.error=String(describing:error)}
        done=true
    }
}
@main struct Main {
    @MainActor static func main()throws {
        let data=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
        guard SHA256.hash(data:data).map({String(format:"%02x",$0)}).joined()==CommandLine.arguments[2] else{fatalError("shim pin differs")}
        let app=NSApplication.shared;app.setActivationPolicy(.prohibited)
        let front=NSWorkspace.shared.frontmostApplication?.processIdentifier, p=RefreshProbe(), store=WKWebsiteDataStore.nonPersistent()
        for _ in 0..<2 {let c=WKUserContentController();c.add(p,name:"cbBridge");let cfg=WKWebViewConfiguration();cfg.userContentController=c;cfg.websiteDataStore=store;cfg.setURLSchemeHandler(RefreshAssets(data),forURLScheme:"cbasset");let v=WKWebView(frame:.zero,configuration:cfg);v.navigationDelegate=p;p.views.append(v);v.load(URLRequest(url:URL(string:"cbasset://app/popup.html")!))}
        Task{@MainActor in await p.run()}
        let end=Date().addingTimeInterval(22);while !p.done && Date()<end{RunLoop.main.run(until:Date().addingTimeInterval(0.02))}
        let quiet=front==NSWorkspace.shared.frontmostApplication?.processIdentifier && !app.windows.contains{$0.isVisible}
        let pass=p.done && p.error==nil && quiet
        let result:[String:Any]=["passed":pass,"error":p.error ?? "","done":p.done,"stages":p.stages,"snapshotReplies":p.replies,"actualWKReloadRecovery":true,"activationPolicyProhibited":app.activationPolicy() == .prohibited,"ownWindowsVisible":app.windows.contains{$0.isVisible},"frontmostUnchanged":front==NSWorkspace.shared.frontmostApplication?.processIdentifier,"nonPersistent":!store.isPersistent,"installedVaultAcceptance":false]
        print(String(decoding:try JSONSerialization.data(withJSONObject:result,options:[.sortedKeys]),as:UTF8.self))
        for v in p.views{v.stopLoading();v.configuration.userContentController.removeScriptMessageHandler(forName:"cbBridge")}
        exit(pass ? 0:1)
    }
}
