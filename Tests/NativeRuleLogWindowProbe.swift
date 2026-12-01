// Real AppKit close/re-key of the same hidden NSWindow/WKWebView; not a claim
// about SwiftUI WindowGroup reuse. Compile with the actual native host on Mini.
import Foundation
import AppKit
import WebKit
import CryptoKit

@MainActor private final class MovingView: WKWebView {
    var moved: ((WKWebView) -> Void)?
    var moves = 0
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); moves += 1; moved?(self) }
}
private final class WindowAssets: NSObject, WKURLSchemeHandler {
    let files: [String: Data]
    let index: Int
    init(_ files: [String: Data], _ index: Int) { self.files=files;self.index=index }
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let html = """
        <!doctype html><meta charset="utf-8"><div id="logFeedList"></div><span id="logFeedCount"></span><button id="logFeedClear">Clear</button><div id="status"></div>
        <script>window.__cbNativeStoreSeed=JSON.stringify({blockedGroups:[{id:"a"}]});window.state={selectedGroupId:"a"};window.t=k=>k;window.setStatus=m=>document.getElementById("status").textContent=m;</script>
        <script src="chrome-shim.js"></script><script src="popup-log-consumers.js"></script><script src="native-log-adapter.js"></script>
        <script>
        window.receiverLogWrites=0;const set=Storage.prototype.setItem;Storage.prototype.setItem=function(k,v){if(k==="__cb_rule_logs_by_group__")receiverLogWrites++;return set.call(this,k,v);};
        window.rows=()=>Array.from(document.getElementById("logFeedList").children).map(r=>r.querySelector(".log-feed-message").textContent);
        if(typeof window.__cbRenderRuleLogSnapshot==="function"){const render=window.__cbRenderRuleLogSnapshot;window.__cbRenderRuleLogSnapshot=function(...args){const result=render(...args);if(window.waitingForReopen&&result.applied){window.waitingForReopen=false;webkit.messageHandlers.probe.postMessage({rendered:\(index)});}return result;};}
        (async()=>{filterLogFeedByGroup();await loadLogFeedSnapshot();webkit.messageHandlers.probe.postMessage({ready:\(index)});})();
        </script>
        """
        let name=task.request.url!.lastPathComponent
        let data=files[name] ?? (name == "app-inventory.json" ? Data("[]".utf8) : Data(html.utf8))
        task.didReceive(URLResponse(url:task.request.url!,mimeType:name.hasSuffix(".js") ? "application/javascript" : "text/html",expectedContentLength:data.count,textEncodingName:"utf-8"))
        task.didReceive(data);task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
@MainActor private final class WindowProbe: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let host=NativeRuleLogDocumentHost()
    var views:[MovingView]=[], ready=Set<Int>(), ownerIndex:Int?
    var window:NSWindow?, observers:[NSObjectProtocol]=[]
    var visibility:NSKeyValueObservation?, visibilityChanges:[Bool]=[]
    var closes=0, keys=0, mains=0, beforeMoves=0, afterCloseMoves=0
    var sameAttachmentAfterClose=false, rowsBefore:[String]=[], rowsAfter:[String]=[]
    var receiverWrites = -1
    var rowsAfterLaterClear:[String]=[]
    var done=false, error:String?
    func fail(_ message:String){error=message;done=true}
    func call(_ operation:[String:Any], _ complete:@escaping([String:Any])->Void){host.perform(operation,groups:{["a"]},complete:complete)}
    func reply(_ message:WKScriptMessage,_ result:[String:Any]){
        guard let b=message.body as? [String:Any],let id=b["requestId"] as? String,let v=message.webView else{return}
        v.callAsyncJavaScript("window.__cbNativeReply(id,reply);",arguments:["id":id,"reply":result],in:nil,in:.page){_ in}
    }
    func webView(_ view:WKWebView,didStartProvisionalNavigation navigation:WKNavigation!){host.documentWillChange(view)}
    func webView(_ view:WKWebView,didCommit navigation:WKNavigation!){host.documentDidCommit(view)}
    func userContentController(_ controller:WKUserContentController,didReceive message:WKScriptMessage){
        guard let b=message.body as? [String:Any] else{return}
        if message.name == "probe",let index=b["rendered"] as? Int {
            captureAfter(views[index]);return
        }
        if message.name == "probe",let index=b["ready"] as? Int {ready.insert(index);if ready.count==2 {start()};return}
        let p=b["message"] as? [String:Any] ?? [:]
        switch b["kind"] as? String {
        case "rule-log-register":
            host.register(message.webView!,documentID:p["documentID"] as! String){[self] result in
                if ownerIndex==nil,result["ok"] as? Bool==true {ownerIndex=views.firstIndex{$0 === message.webView}}
                reply(message,result)
            }
        case "rule-log-operation":
            #if LEGACY_WINDOW_REUSE
            call(p["operation"] as! [String:Any]){[self] result in reply(message,result)}
            #else
            host.perform(p["operation"] as! [String:Any],groups:{["a"]},recipient:message.webView){[self] result in reply(message,result)}
            #endif
        case "clear-rule-log":reply(message,["ok":true])
        default:break
        }
    }
    func start(){
        guard let ownerIndex else{fail("no owner");return}
        let view=views[1-ownerIndex]
        let w=NSWindow(contentRect:NSRect(x:0,y:0,width:240,height:160),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        w.isReleasedWhenClosed=false;window=w
        w.alphaValue=0;w.hasShadow=false;w.ignoresMouseEvents=true
        view.moved={ [weak self] view in if view.window != nil {self?.host.editorAttached(view)} }
        w.contentView=view
        observers.append(NotificationCenter.default.addObserver(forName:NSWindow.willCloseNotification,object:w,queue:.main){[weak self,weak view]_ in
            guard let self,let view else{return};MainActor.assumeIsolated {self.closes+=1;self.host.editorDetached(view)}
        })
        for name in [NSWindow.didBecomeKeyNotification,NSWindow.didBecomeMainNotification]{
            observers.append(NotificationCenter.default.addObserver(forName:name,object:w,queue:.main){[weak self,weak view]event in
                guard let self,let view else{return};MainActor.assumeIsolated {
                if event.name == NSWindow.didBecomeKeyNotification {self.keys+=1}else{self.mains+=1}
                #if !LEGACY_WINDOW_REUSE
                self.host.editorAttached(view)
                #endif
                }
            })
        }
        visibility=w.observe(\.isVisible,options:[.new]){[weak self,weak view]window,_ in
            guard let self,let view else{return};MainActor.assumeIsolated {
                self.visibilityChanges.append(window.isVisible)
                #if !LEGACY_WINDOW_REUSE
                if window.isVisible {self.host.editorAttached(view)}else{self.host.editorDetached(view)}
                #endif
            }
        }
        call(["type":"append","entries":[["source":"v.log","groupId":"a","message":"before-close"]]]){[self] r in
            guard r["ok"] as? Bool==true else{fail("initial append failed");return}
            beforeMoves=view.moves;w.close();afterCloseMoves=view.moves;sameAttachmentAfterClose=view.window === w
            call(["type":"clear","groupId":"a"]){[self] _ in
                call(["type":"append","entries":[["source":"v.log","groupId":"a","message":"while-closed"]]]){[self] _ in
                    view.evaluateJavaScript("window.waitingForReopen=true;rows()"){[self] value,error in
                        guard error==nil else{fail("pre-reopen evaluation failed");return};rowsBefore=value as? [String] ?? []
                        // Zero-alpha/noninteractive window: real order-on/off
                        // transitions without visible pixels or app activation.
                        w.orderFront(nil)
                        if w.canBecomeKey { w.makeKey() }
                        if w.canBecomeMain { w.makeMain() }
                        // Legacy source has no render acknowledgement; the old
                        // queued read only makes the stale UI observation stable.
                        #if LEGACY_WINDOW_REUSE
                        call(["type":"get","groupId":"a"]){[self] _ in captureAfter(view)}
                        #endif
                    }
                }
            }
        }
    }
    func captureAfter(_ view: WKWebView) {
        view.evaluateJavaScript("({rows:rows(),writes:receiverLogWrites})"){[self] value,error in
            guard error==nil,let result=value as? [String:Any] else{fail("post-reopen evaluation failed");return}
            rowsAfter=result["rows"] as? [String] ?? [];receiverWrites=(result["writes"] as? NSNumber)?.intValue ?? -1
            // This queues while the reopen rendering acknowledgement may still
            // be in flight. A later Clear must reset that snapshot, and a fresh
            // later append must remain visible after the Clear promise.
            call(["type":"clear","groupId":"a"]){[self] reply in
                guard reply["ok"] as? Bool==true else{fail("later Clear failed");return}
                call(["type":"append","entries":[["source":"v.log","groupId":"a","message":"fresh-after-later-clear"]]]){[self] reply in
                    guard reply["ok"] as? Bool==true else{fail("later append failed");return}
                    view.evaluateJavaScript("rows()"){[self] value,error in
                        guard error==nil else{fail("later rows failed");return}
                        rowsAfterLaterClear=value as? [String] ?? [];done=true
                    }
                }
            }
        }
    }
}
@main struct Main {
    @MainActor static func main()throws{
        guard CommandLine.arguments.count==4 else{fatalError("shimPath, SHA and fixture pins JSON required")}
        let shim=URL(fileURLWithPath:CommandLine.arguments[1]), pins=try JSONSerialization.jsonObject(with:Data(CommandLine.arguments[3].utf8)) as! [String:String]
        var files:[String:Data]=[:]
        for (name,pin) in pins {let data=try Data(contentsOf:shim.deletingLastPathComponent().appendingPathComponent(name));guard SHA256.hash(data:data).map({String(format:"%02x",$0)}).joined()==pin else{fatalError("fixture pin differs")};files[name]=data}
        let app=NSApplication.shared;app.setActivationPolicy(.prohibited)
        let front=NSWorkspace.shared.frontmostApplication?.processIdentifier
        let p=WindowProbe(),store=WKWebsiteDataStore.nonPersistent()
        for i in 0..<2 {let c=WKUserContentController();c.add(p,name:"probe");c.add(p,name:"cbBridge");let cfg=WKWebViewConfiguration();cfg.userContentController=c;cfg.websiteDataStore=store;cfg.setURLSchemeHandler(WindowAssets(files,i),forURLScheme:"cbasset");let v=MovingView(frame:.zero,configuration:cfg);v.navigationDelegate=p;p.views.append(v);v.load(URLRequest(url:URL(string:"cbasset://app/popup.html")!))}
        let until=Date().addingTimeInterval(20);while !p.done&&Date()<until {RunLoop.main.run(until:Date().addingTimeInterval(0.02))}
        p.window?.orderOut(nil)
        let pass=p.error==nil&&p.closes==1&&p.rowsAfter==["while-closed"]&&p.receiverWrites==0&&p.rowsAfterLaterClear==["fresh-after-later-clear"]
        let result:[String:Any]=["status":p.done ? "same-window-reuse-probe-complete":"timeout","error":p.error ?? "","passed":pass,"rowsBeforeReopen":p.rowsBefore,"rowsAfterReopen":p.rowsAfter,"rowsAfterLaterClear":p.rowsAfterLaterClear,"recipientRuleLogWrites":p.receiverWrites,"closeNotifications":p.closes,"keyNotifications":p.keys,"mainNotifications":p.mains,"visibilityTransitions":p.visibilityChanges,"testWindowAlpha":p.window?.alphaValue ?? -1,"sameWindowAttachmentAfterClose":p.sameAttachmentAfterClose,"movesBeforeClose":p.beforeMoves,"movesAfterClose":p.afterCloseMoves,"movesAfterReopen":p.ownerIndex.map{p.views[1-$0].moves} ?? -1,"ownWindowsVisible":app.windows.contains{$0.isVisible},"frontmostUnchanged":front==NSWorkspace.shared.frontmostApplication?.processIdentifier,"activationPolicyProhibited":app.activationPolicy() == .prohibited,"nonPersistent":!store.isPersistent,"SwiftUIWindowGroupReuseProven":false,"installedVaultAcceptance":false]
        print(String(decoding:try JSONSerialization.data(withJSONObject:result,options:[.sortedKeys]),as:UTF8.self))
        for observer in p.observers {NotificationCenter.default.removeObserver(observer)}
        p.window?.orderOut(nil);for v in p.views {v.stopLoading();v.configuration.userContentController.removeScriptMessageHandler(forName:"probe");v.configuration.userContentController.removeScriptMessageHandler(forName:"cbBridge")}
        let quiet = front == NSWorkspace.shared.frontmostApplication?.processIdentifier && !app.windows.contains(where: {$0.isVisible})
        exit(pass && quiet ? 0:1)
    }
}
