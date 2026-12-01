// Compile unchanged with NativeRuleLogDocumentHost.swift on a leased Mini.
// Usage: probe /exact/chrome-shim.js SHA256. Hidden ephemeral WKWebViews only.
import Foundation
import AppKit
import WebKit
import CryptoKit

private final class Assets: NSObject, WKURLSchemeHandler {
    let shim: Data
    let page: String
    init(_ shim: Data, _ page: String) { self.shim = shim; self.page = page }
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let html = """
        <!doctype html><meta charset="utf-8"><script>
        window.__cbNativeStoreSeed=JSON.stringify({blockedGroups:[{id:"a"},{id:"b"}]});
        </script><script src="chrome-shim.js"></script><script>
        const page="\(page)", report=p=>webkit.messageHandlers.probe.postMessage(Object.assign({page},p));
        const check=(ok,message)=>{if(!ok)throw Error(message);};
        window.probeEvents=[];window.probeClears=[];
        chrome.runtime.onMessage.addListener(m=>{if(m.type==="log-feed-entry")probeEvents.push(m.entry);else if(m.type==="log-feed-cleared")probeClears.push(m.groupId);});
        window.probeRun=async function(action){try{
          if(action==="parallel"){
            const id=page==="one"?"a":"b";
            await Promise.all(Array.from({length:12},(_,i)=>__cbApplyNativeRuleLog([{source:"v.log",groupId:id,message:page+":"+i}])));
            const r=await chrome.runtime.sendMessage({type:"get-log-feed",groupId:id});
            check(r.ok&&r.entries.length===12,"parallel count "+JSON.stringify(r));
            report({phase:"parallel",count:r.entries.length});
          }else if(action==="late"){
            await __cbApplyNativeRuleLog([{source:"v.log",groupId:"b",message:"late deleted group"}]);
            const r=await chrome.runtime.sendMessage({type:"get-log-feed",groupId:"b"});
            check(r.ok&&r.entries.length===0,"deleted feed resurrected");report({phase:"late"});
          }else if(action==="future"){
            const key="__cb_rule_logs_by_group__",future=JSON.stringify({version:99,groups:{a:[{message:"preserve exact bytes"}]}});
            await navigator.locks.request(key,()=>localStorage.setItem(key,future));
            window.probeFuture=future;report({phase:"future-staged"});
          }else if(action==="refuse-future"){
            for(const m of [{type:"get-log-feed",groupId:"a"},{type:"clear-log-feed",groupId:"a"}])check(!(await chrome.runtime.sendMessage(m)).ok,"future route accepted");
            check(!(await __cbApplyNativeRuleLog([{source:"v.log",groupId:"a",message:"refuse"}])).ok,"future append accepted");
            report({phase:"future-refused"});
          }
        }catch(error){report({phase:"error",action,error:String(error)});}};
        report({phase:"ready",secure:isSecureContext,locks:!!navigator.locks});
        </script>
        """
        let path = task.request.url?.lastPathComponent
        let data = path == "chrome-shim.js" ? shim : path == "app-inventory.json" ? Data("[]".utf8) : Data(html.utf8)
        task.didReceive(URLResponse(url:task.request.url!,mimeType:path == "chrome-shim.js" ? "application/javascript" : "text/html",expectedContentLength:data.count,textEncodingName:"utf-8"))
        task.didReceive(data); task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

@MainActor
private final class Probe: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let host = NativeRuleLogDocumentHost()
    var views: [WKWebView?] = []
    weak var retainedOwner: WKWebView?
    var ownerIndex: Int?
    var ownerNonce: String?
    var firstNonce: String?
    var groups = ["a", "b"]
    var buffer: [[String: Any]] = []
    var drains = 0
    var events: [[String: Any]] = []
    var ready = Set<String>(), parallel = Set<String>()
    var done = false, passed = false, started = false, recovering = false
    var recoveringSecondary = false, secondaryReady = false, secondaryRegistered = false
    var ownerReady = false, ownerRegistered = false
    var holdNativeClear = false, recoveringClear = false, queuedClearFailed = false
    var expectedCommittedCount = 2, queueFull = 0, unknownReplies = 0
    func view(_ index: Int) -> WKWebView { views[index] ?? retainedOwner! }
    func fail(_ message: String) { events.append(["phase":"failure","message":message]); done = true }
    func require(_ ok: Bool, _ message: String) -> Bool { if !ok { fail(message) }; return ok }
    func eval(_ index: Int, _ script: String, _ complete: @escaping (Any?) -> Void = { _ in }) {
        view(index).evaluateJavaScript(script) { [weak self] value,error in
            guard let self else { return }; if let error { self.fail(error.localizedDescription) } else { complete(value) }
        }
    }
    func invoke(_ index: Int, _ action: String) { eval(index,"void window.probeRun('\(action)');") }
    func perform(_ operation: [String: Any], _ complete: @escaping ([String: Any]) -> Void) {
        host.perform(operation,groups:{ [self] in groups },complete:complete)
    }
    func push() {
        host.appendIfReady(drain:{ [self] in
            drains += 1; let entries = buffer; buffer.removeAll()
            return String(data:try! JSONSerialization.data(withJSONObject:entries),encoding:.utf8)
        },groups:{ [self] in groups })
    }
    func reply(_ message: WKScriptMessage, _ result: [String: Any]) {
        guard let body = message.body as? [String: Any], let id = body["requestId"] as? String, let view = message.webView else { return }
        view.callAsyncJavaScript("window.__cbNativeReply(id, reply);",arguments:["id":id,"reply":result],in:nil,in:.page) { _ in }
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { host.documentWillChange(webView) }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { host.documentDidCommit(webView) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { host.documentWillChange(webView) }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.scheme == "cbasset",
              message.frameInfo.request.url?.host == "app", let body = message.body as? [String: Any] else { return }
        if message.name == "cbBridge" {
            let payload = body["message"] as? [String: Any] ?? [:]
            switch body["kind"] as? String {
            case "rule-log-register":
                guard let doc = payload["documentID"] as? String, let page = message.webView else { fail("register missing document"); return }
                host.register(page,documentID:doc) { [self] result in
                    if result["ok"] as? Bool == true {
                        if ownerIndex == nil { ownerIndex = views.firstIndex(where:{$0 === page}); retainedOwner = page; firstNonce = doc }
                        if page === retainedOwner { ownerNonce = doc }
                        if recovering && page === retainedOwner { ownerRegistered = true }
                        if recoveringSecondary && page !== retainedOwner { secondaryRegistered = true }
                    }
                    reply(message,result)
                    if recoveringSecondary && secondaryRegistered && secondaryReady { secondaryRecovered() }
                    if recovering && ownerReady && ownerRegistered { recovering = false; recovered() }
                }
            case "rule-log-operation":
                guard let operation = payload["operation"] as? [String: Any] else { fail("missing operation"); return }
                perform(operation) { [weak self] result in self?.reply(message,result) }
            case "clear-rule-log":
                if holdNativeClear { return }
                if let group = payload["groupId"] as? String { buffer.removeAll{$0["groupId"] as? String == group} }
                reply(message,["ok":true])
            default: break
            }
            return
        }
        guard let phase = body["phase"] as? String, let page = body["page"] as? String else { return }
        events.append(body)
        if phase == "error" { fail(String(describing:body)); return }
        if phase == "ready" {
            guard require(body["secure"] as? Bool == true && body["locks"] as? Bool == true,"secure Web Locks unavailable") else { return }
            if recovering && message.webView === retainedOwner {
                ownerReady = true
                if ownerRegistered { recovering = false; recovered() }; return
            }
            if recoveringSecondary && message.webView !== retainedOwner {
                secondaryReady = true
                if secondaryRegistered { secondaryRecovered() }; return
            }
            ready.insert(page)
            if ready.count == 2 && !started { started = true; invoke(0,"parallel"); invoke(1,"parallel") }
        } else if phase == "parallel" {
            parallel.insert(page); if parallel.count == 2 { bufferBarrier() }
        } else if phase == "late" { ownerLifetime() }
        else if phase == "delivery-held" {
            let before = drains; buffer = [["source":"v.log","groupId":"a","message":"held-secondary-tick"]]; push()
            guard require(drains == before,"in-flight notification drained native buffer") else { return }
            eval(1-ownerIndex!,"window.releaseDelivery(false);void 0;")
        } else if phase == "owner-held" { checkStalledOwner() }
        else if phase == "future-staged" { invoke(1-ownerIndex!,"refuse-future") }
        else if phase == "future-refused" {
            eval(ownerIndex!,"localStorage.getItem('__cb_rule_logs_by_group__') === window.probeFuture") { [self] value in
                guard require(value as? Bool == true,"future bytes changed") else { return }
                passed = true; done = true
            }
        }
    }

    func bufferBarrier() {
        buffer = [["source":"v.log","groupId":"a","message":"pre-clear-drained"]]
        push() // Drained and enqueued synchronously, before Clear.
        perform(["type":"clear","groupId":"a"]) { [self] reply in
            guard require(reply["ok"] as? Bool == true,"Clear failed"),require(buffer.isEmpty,"pending native buffer not cleared") else { return }
            eval(0,"probeClears.includes('a')") { [self] value in _ = self.require(value as? Bool == true,"first editor missed Clear reset") }
            eval(1,"probeClears.includes('a')") { [self] value in _ = self.require(value as? Bool == true,"second editor missed Clear reset") }
            perform(["type":"get","groupId":"a"]) { [self] reply in
                guard require((reply["entries"] as? [Any])?.isEmpty == true,"old in-flight/native-buffer batch resurrected") else { return }
                buffer = [["source":"page-error","groupId":"a","message":"fresh-post-clear","eventType":"tick"]]
                push()
                perform(["type":"get","groupId":"a"]) { [self] reply in
                    let entries = reply["entries"] as? [[String:Any]] ?? []
                    guard require(entries.count == 1 && entries[0]["message"] as? String == "fresh-post-clear","fresh post-Clear output lost") else { return }
                    events.append(["phase":"native-buffer-clear-barrier-passed"]); freshMembership()
                }
            }
        }
        buffer.append(["source":"v.log","groupId":"a","message":"pre-clear-not-yet-drained"])
        let before = drains; push()
        _ = require(drains == before && buffer.count == 1,"Clear-pending drain must be deferred")
    }
    func freshMembership() {
        perform(["type":"prune"]) { _ in }
        perform(["type":"prune"]) { _ in }
        groups = ["a"] // Second queued prune must use execution-time groups.
        perform(["type":"get","groupId":"b"]) { [self] reply in
            guard require((reply["entries"] as? [Any])?.isEmpty == true,"queued operation used stale group roster") else { return }
            invoke(1-ownerIndex!,"late")
        }
    }
    func ownerLifetime() {
        let index = ownerIndex!
        views[index] = nil // Host is the sole explicit strong owner now.
        guard require(retainedOwner != nil,"owner released with editor reference") else { return }
        buffer = [["source":"v.log","groupId":"a","message":"after-owner-detached"]]; push()
        perform(["type":"get","groupId":"a"]) { [self] reply in
            guard require((reply["entries"] as? [Any])?.count == 2,"retained owner stopped serving secondary view") else { return }
            let other = 1-index
            eval(other,"probeEvents.some(e=>e.message==='fresh-post-clear'&&e.source==='page-error') && probeEvents.some(e=>e.message==='after-owner-detached')") { [self] value in
                guard require(value as? Bool == true,"secondary explicit-error/live-entry consumer missed broadcast") else { return }
                secondaryLifecycle()
            }
        }
    }
    func secondaryLifecycle() {
        let other = 1-ownerIndex!
        eval(other,"window.__cbDeliverRuleLogEntries=()=>{webkit.messageHandlers.probe.postMessage({page:'secondary',phase:'delivery-held'});return new Promise(resolve=>window.releaseDelivery=resolve);};void 0;") { [self] _ in
            perform(["type":"append","entries":[["source":"v.log","groupId":"a","message":"before-secondary-reload"]]]) { [self] reply in
                guard require(reply["ok"] as? Bool == false,"false nonce discard counted as delivered") else { return }
                let before = drains; push()
                guard require(drains == before,"alive unknown consumer did not keep barrier") else { return }
                recoveringSecondary = true; secondaryReady = false; secondaryRegistered = false
                view(other).reload()
            }
        }
    }
    func secondaryRecovered() {
        guard recoveringSecondary else { return }; recoveringSecondary = false
        buffer.append(["source":"v.log","groupId":"a","message":"after-secondary-reload"]); push()
        perform(["type":"get","groupId":"a"]) { [self] reply in
            guard require((reply["entries"] as? [Any])?.count == 5,"known secondary reload left host permanently blocked") else { return }
            expectedCommittedCount = 5
            events.append(["phase":"secondary-unknown-discard-reload-passed"]); unknownOutcome()
        }
    }
    func unknownOutcome() {
        eval(ownerIndex!,"window.probeCalls=0; window.__cbPerformRuleLogOperation=()=>{probeCalls++;webkit.messageHandlers.probe.postMessage({page:'owner',phase:'owner-held'});return new Promise(()=>{});};void 0;") { [self] _ in
            let completion: ([String:Any]) -> Void = { [self] reply in
                guard require(reply["ok"] as? Bool == false,"stalled/queued operation accepted") else { return }
                if reply["error"] as? String == "rule-log-queue-full" { queueFull += 1 } else { unknownReplies += 1 }
            }
            perform(["type":"get","groupId":"a"],completion)
            for _ in 0..<(NativeRuleLogDocumentHost.maximumPendingRequests+3) { perform(["type":"get","groupId":"a"],completion) }
        }
    }
    func checkStalledOwner() {
        guard require(queueFull == 3,"pending queue not bounded before mutation") else { return }
        let before = drains; buffer = [["source":"v.log","groupId":"a","message":"not-drained-while-stalled"]]
        for _ in 0..<20 { push() }
        guard require(drains == before && buffer.count == 1,"never-completing evaluation kept draining native buffer") else { return }
        host.register(view(ownerIndex!),documentID:"spurious-nonce-without-navigation") { [self] reply in
            guard require(reply["ok"] as? Bool == false,"nonce alone reset the owner") else { return }
            eval(ownerIndex!,"probeCalls") { [self] value in
                guard require((value as? NSNumber)?.intValue == 1,"stalled queue executed more than one request") else { return }
                recovering = true; ownerReady = false; ownerRegistered = false; view(ownerIndex!).reload()
            }
        }
    }
    func recovered() {
        if recoveringClear { recoveredClear(); return }
        guard require(ownerNonce != firstNonce,"owner reload did not change document nonce") else { return }
        let owner = view(ownerIndex!)
        owner.callAsyncJavaScript("return await window.__cbPerformRuleLogOperation({type:'clear',groupId:'a'},['a'],oldNonce);",
            arguments:["oldNonce":firstNonce!],in:nil,in:.page) { [weak self] result in
            guard let self else { return }
            guard case .success(let value) = result,let reply = value as? [String:Any],self.require(reply["ok"] as? Bool == false,"obsolete nonce mutated new document") else { self.fail("obsolete nonce result invalid");return }
            self.perform(["type":"get","groupId":"a"]) { [self] reply in
                guard self.require((reply["entries"] as? [Any])?.count == self.expectedCommittedCount,"reload/recovery changed committed feed"),
                      self.require(self.unknownReplies == NativeRuleLogDocumentHost.maximumPendingRequests+1,"abandoned requests not failed exactly once") else { return }
                self.events.append(["phase":"owner-lifetime-unknown-generation-passed"])
                self.stalledNativeClear()
            }
        }
    }
    func stalledNativeClear() {
        holdNativeClear = true
        let before = drains
        perform(["type":"clear","groupId":"a"]) { [self] reply in
            guard require(reply["ok"] as? Bool == false && reply["error"] as? String == "rule-log-native-clear-result-unknown","missing native Clear acknowledgement reported success") else { return }
            for _ in 0..<10 { push() }
            guard require(drains == before,"unknown native Clear released destructive drain") else { return }
            holdNativeClear = false; recovering = true; recoveringClear = true; ownerReady = false; ownerRegistered = false
            view(ownerIndex!).reload()
        }
        perform(["type":"get","groupId":"a"]) { [self] reply in
            _ = require(reply["ok"] as? Bool == false,"unknown native Clear advanced queued operation")
            queuedClearFailed = true
        }
    }
    func recoveredClear() {
        guard require(queuedClearFailed,"queued operation not failed after missing Clear acknowledgement") else { return }
        perform(["type":"get","groupId":"a"]) { [self] reply in
            guard require((reply["entries"] as? [Any])?.isEmpty == true,"unknown Clear result was rolled back/replayed") else { return }
            events.append(["phase":"native-clear-ack-unknown-blocked-passed","savedRowsMayHaveChanged":true])
            invoke(ownerIndex!,"future")
        }
    }
}

@main
struct Main {
    @MainActor static func main() throws {
        guard CommandLine.arguments.count == 3 else { fatalError("Exact staged shim path and SHA required") }
        let shim = try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
        let sha = SHA256.hash(data:shim).map{String(format:"%02x",$0)}.joined()
        guard sha == CommandLine.arguments[2] else { fatalError("Shim SHA differs") }
        let app = NSApplication.shared; app.setActivationPolicy(.prohibited)
        let probe = Probe(), dataStore = WKWebsiteDataStore.nonPersistent()
        for page in ["one","two"] {
            let controller = WKUserContentController(); controller.add(probe,name:"probe");controller.add(probe,name:"cbBridge")
            let config = WKWebViewConfiguration();config.userContentController=controller;config.websiteDataStore=dataStore
            config.preferences.javaScriptCanOpenWindowsAutomatically=false
            config.setURLSchemeHandler(Assets(shim,page),forURLScheme:"cbasset")
            let view = WKWebView(frame:.zero,configuration:config);view.navigationDelegate=probe;probe.views.append(view)
            view.load(URLRequest(url:URL(string:"cbasset://app/popup.html")!))
        }
        let deadline = Date().addingTimeInterval(35)
        while !probe.done && Date()<deadline { RunLoop.main.run(until:Date().addingTimeInterval(0.02)) }
        let windows = app.windows.map{["class":NSStringFromClass(type(of:$0)),"visible":$0.isVisible,"key":$0.isKeyWindow] as [String:Any]}
        let result: [String:Any] = ["status":probe.done ? "native-owner-probe-complete" : "native-owner-probe-timeout",
            "actualSourceHostScenariosPassed":probe.passed,"os":ProcessInfo.processInfo.operatingSystemVersionString,
            "shimSHA256":sha,"nonPersistentStore":!dataStore.isPersistent,"activationPolicyProhibited":app.activationPolicy() == .prohibited,
            "ownWindows":windows,"events":probe.events,"installedVaultAcceptance":false,"releaseAcceptance":false,
            "separateWebContentProcessesProven":false,"actualWindowCloseTested":false]
        print(String(decoding:try JSONSerialization.data(withJSONObject:result,options:[.sortedKeys]),as:UTF8.self))
        for index in probe.views.indices {
            let view=probe.view(index);view.stopLoading();view.configuration.userContentController.removeScriptMessageHandler(forName:"probe")
            view.configuration.userContentController.removeScriptMessageHandler(forName:"cbBridge")
        }
        exit(probe.done && probe.passed && !app.windows.contains(where:{$0.isVisible}) ? 0 : 1)
    }
}
