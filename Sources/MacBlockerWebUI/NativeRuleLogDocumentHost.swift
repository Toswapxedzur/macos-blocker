#if canImport(WebKit)
import Foundation
import WebKit

/// One retained native log document avoids cross-WebContent storage-cache races.
/// Neither an uncertain evaluation nor a JS nonce can elect a new live writer.
@MainActor
final class NativeRuleLogDocumentHost {
    static let shared = NativeRuleLogDocumentHost()
    static let maximumPendingRequests = 128
    private final class Request {
        let id = UUID()
        let operation: [String: Any]
        let groups: () -> [String]?
        let complete: ([String: Any]) -> Void
        let target: Editor?
        let targetGeneration: UInt64?
        let targetViewEpoch: UInt64?
        var replied = false
        init(_ operation: [String: Any], _ groups: @escaping () -> [String]?, _ complete: @escaping ([String: Any]) -> Void, target: Editor? = nil) {
            self.operation = operation; self.groups = groups; self.complete = complete
            self.target = target; targetGeneration = target?.generation; targetViewEpoch = target?.viewEpoch
        }
        func reply(_ value: [String: Any]) { guard !replied else { return }; replied = true; complete(value) }
    }
    private final class Editor {
        weak var view: WKWebView?
        var documentID: String?
        var generation: UInt64 = 0
        var mayRegister = true
        var active = true
        var attached = true
        var viewEpoch: UInt64 = 0
        var refreshing = false
        var usesViewSnapshots = false
        var registrations: [(String, ([String: Any]) -> Void)] = []
        init(_ view: WKWebView) { self.view = view }
    }
    private struct Delivery {
        let editor: Editor
        let generation: UInt64
        let viewEpoch: UInt64
    }
    private var owner: WKWebView?
    private var documentID: String?
    private var generation: UInt64 = 0
    private var active: Request?
    private var pending: [Request] = []
    private var blocked = false
    private var editors: [Editor] = []
    private var deliveries: [UUID: Delivery] = [:]
    private var activeReply: [String: Any]?
    private var notificationUnknown = false

    private func editor(_ view: WKWebView) -> Editor {
        editors.removeAll { $0.view == nil }
        if let editor = editors.first(where: { $0.view === view }) { return editor }
        let editor = Editor(view); editors.append(editor); return editor
    }

    func documentWillChange(_ view: WKWebView) {
        let editor = editor(view)
        editor.viewEpoch &+= 1; editor.refreshing = false
        if editor.usesViewSnapshots { editor.active = false }
        editor.generation &+= 1; editor.mayRegister = false; editor.documentID = nil
        let waiting = editor.registrations; editor.registrations.removeAll()
        for (_, complete) in waiting { complete(failure("rule-log-document-changing")) }
        if owner === view {
            generation &+= 1; documentID = nil; blocked = true
            failAll("rule-log-operation-result-unknown")
        } else { skipDeliveries(editor) }
    }

    func documentDidCommit(_ view: WKWebView) {
        // Commit itself is native proof even if no provisional-start callback
        // was observed (for example during process recovery).
        if owner === view, documentID != nil { documentWillChange(view) }
        let editor = editor(view)
        editor.generation &+= 1; editor.mayRegister = true; editor.documentID = nil
        skipDeliveries(editor)
        let waiting = editor.registrations; editor.registrations.removeAll()
        for (documentID, complete) in waiting { register(view, documentID: documentID, complete: complete) }
    }

    func editorDetached(_ view: WKWebView) {
        let editor = editor(view); editor.active = false; editor.attached = false
        editor.viewEpoch &+= 1; editor.refreshing = false
        // A closed editor is no longer an active consumer. The retained owner
        // document may still serve persistence while its window is closed.
        skipDeliveries(editor)
    }

    func editorAttached(_ view: WKWebView) {
        let editor = editor(view)
        guard !editor.attached || (!editor.active && !editor.refreshing) else { return }
        editor.attached = true; editor.active = false; editor.refreshing = true
        editor.viewEpoch &+= 1
        skipDeliveries(editor)
        guard let documentID = editor.documentID else { editor.refreshing = false; return }
        let epoch = editor.viewEpoch
        // This only requests the consumer's selection. Its snapshot RPC goes
        // through the same owner FIFO and applies before later mutations.
        view.callAsyncJavaScript("return window.__cbActivateRuleLogView(documentID, viewEpoch);",
            arguments: ["documentID": documentID, "viewEpoch": epoch], in: nil, in: .page
        ) { [weak self] result in
            Task { @MainActor [weak self] in
                guard self != nil, editor.viewEpoch == epoch else { return }
                if case .success(let value) = result, value as? Bool == true { return }
                editor.refreshing = false // unready document may request again after load/key
            }
        }
    }

    func register(_ view: WKWebView, documentID incoming: String, complete: @escaping ([String: Any]) -> Void) {
        guard !incoming.isEmpty, incoming.count <= 128 else { complete(failure("invalid-rule-log-document")); return }
        let editor = editor(view)
        if let known = editor.documentID {
            complete(known == incoming ? ["ok": true, "viewEpoch": editor.viewEpoch] : failure("rule-log-document-without-navigation")); return
        }
        guard editor.mayRegister else {
            guard editor.registrations.count < 8 else { complete(failure("rule-log-registration-full")); return }
            editor.registrations.append((incoming, complete)); return
        }
        let epoch = editor.generation
        // Registration is read-only. Compare with the actual current document,
        // after a WK commit, instead of trusting the incoming JavaScript value.
        view.callAsyncJavaScript("return window.__cbRuleLogDocumentID();", arguments: [:], in: nil, in: .page) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, editor.generation == epoch, editor.mayRegister else {
                    complete(["ok": false, "error": "rule-log-registration-stale"]); return
                }
                guard case .success(let value) = result, let actual = value as? String, actual == incoming else {
                    complete(self.failure("rule-log-registration-unverified")); return
                }
                editor.documentID = incoming; editor.mayRegister = false
                if self.owner == nil { self.owner = view }
                if self.owner === view {
                    guard self.documentID == nil else { complete(self.failure("rule-log-owner-without-navigation")); return }
                    self.documentID = incoming; self.blocked = false; self.generation &+= 1
                }
                complete(["ok": true, "viewEpoch": editor.viewEpoch]); self.drain()
            }
        }
    }

    /// Only an idle, ready host can destructively drain the engine. In-flight
    /// evaluations, Clear barriers and stalled consumers leave the buffer alone.
    func appendIfReady(drain: () -> String?, groups: @escaping () -> [String]?) {
        guard !blocked, active == nil, pending.isEmpty, owner != nil, documentID != nil,
              let json = drain(), let data = json.data(using: .utf8),
              let entries = (try? JSONSerialization.jsonObject(with: data)) as? [Any], !entries.isEmpty else { return }
        perform(["type": "append", "entries": entries], groups: groups, complete: { _ in })
    }

    func perform(_ operation: [String: Any], groups: @escaping () -> [String]?, recipient: WKWebView? = nil,
                 complete: @escaping ([String: Any]) -> Void) {
        var target: Editor?
        if operation["type"] as? String == "view-snapshot" {
            guard let recipient, operation["selection"] is [String: Any],
                  let epoch = operation["viewEpoch"] as? UInt64 else { complete(failure("invalid-rule-log-view")); return }
            let candidate = editor(recipient)
            guard epoch == candidate.viewEpoch else { complete(failure("rule-log-view-stale")); return }
            target = candidate
        }
        // Activation only starts an asynchronous RPC. Even a refusal before
        // admission must end that matching refresh, without activating old rows.
        let refused = { [self] (message: String) in
            if let target { settleRefresh(target, generation: target.generation, epoch: target.viewEpoch) }
            complete(failure(message))
        }
        guard !blocked else { refused("rule-log-operation-result-unknown"); return }
        guard owner != nil, documentID != nil else { refused("rule-log-document-unavailable"); return }
        guard pending.count < Self.maximumPendingRequests else { refused("rule-log-queue-full"); return }
        if let target { target.usesViewSnapshots = true; target.active = false; target.refreshing = true }
        pending.append(Request(operation, groups, complete, target: target)); drain()
    }

    private func drain() {
        guard !blocked, active == nil, !pending.isEmpty, let owner, let documentID else { return }
        let request = pending.removeFirst()
        if let target = request.target,
           target.generation != request.targetGeneration || target.viewEpoch != request.targetViewEpoch {
            request.reply(failure("rule-log-view-stale")); drain(); return
        }
        guard let groups = request.groups(), groups.allSatisfy({ !$0.isEmpty }) else {
            if let target = request.target { target.refreshing = false }
            request.reply(failure("rule-log-group-snapshot-unavailable")); drain(); return
        }
        active = request
        let started = generation
        var operation = request.operation
        if request.target != nil {
            if let selection = operation["selection"] as? [String: Any], let groupID = selection["groupId"] as? String {
                operation = ["type": "get", "groupId": groupID]
            } else { deliverSnapshot(["ok": true, "entries": []], request: request, generation: started); return }
        }
        owner.callAsyncJavaScript("return await window.__cbPerformRuleLogOperation(operation, groupIDs, documentID);",
            arguments: ["operation": operation, "groupIDs": groups, "documentID": documentID], in: nil, in: .page
        ) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.generation == started, self.active?.id == request.id else { return }
                if case .success(let value) = result, let reply = value as? [String: Any], reply["ok"] is Bool {
                    if request.target != nil { self.deliverSnapshot(reply, request: request, generation: started) }
                    else if reply["error"] as? String == "rule-log-native-clear-result-unknown" {
                        self.blocked = true; self.failAll("rule-log-native-clear-result-unknown")
                    } else if reply["ok"] as? Bool == true, request.operation["type"] as? String == "clear",
                              let groupID = request.operation["groupId"] as? String {
                        self.broadcast([], clearedGroupID: groupID, reply: reply, request: request, generation: started)
                    } else if reply["ok"] as? Bool == true, request.operation["type"] as? String == "append",
                       let entries = reply["entries"] as? [Any], !entries.isEmpty {
                        self.broadcast(entries, reply: reply, request: request, generation: started)
                    } else { self.finish(reply) }
                } else {
                    self.blocked = true; self.failAll("rule-log-operation-result-unknown")
                }
            }
        }
    }

    private func finish(_ reply: [String: Any]) {
        let request = active
        if let request, let target = request.target, target.generation == request.targetGeneration,
           target.viewEpoch == request.targetViewEpoch {
            target.refreshing = false
            if reply["viewSnapshotHandled"] as? Bool == true { target.active = target.attached }
        }
        active = nil; deliveries.removeAll(); activeReply = nil; notificationUnknown = false
        request?.reply(reply); drain()
    }

    private func failAll(_ message: String) {
        let abandoned = (active.map { [$0] } ?? []) + pending
        active = nil; pending.removeAll(); deliveries.removeAll(); activeReply = nil; notificationUnknown = false
        for request in abandoned { abandon(request, message) }
    }

    private func settleRefresh(_ editor: Editor, generation: UInt64, epoch: UInt64) {
        guard editor.generation == generation, editor.viewEpoch == epoch else { return }
        editor.refreshing = false; editor.active = false
    }

    private func abandon(_ request: Request, _ message: String) {
        if let target = request.target, let generation = request.targetGeneration, let epoch = request.targetViewEpoch {
            settleRefresh(target, generation: generation, epoch: epoch)
        }
        request.reply(failure(message))
    }

    private func skipDeliveries(_ editor: Editor) {
        deliveries = deliveries.filter { $0.value.editor !== editor }
        settleDeliveries()
    }

    private func settleDeliveries() {
        guard deliveries.isEmpty, let reply = activeReply else { return }
        if notificationUnknown { blocked = documentID == nil }
        finish(reply) // reply-once: an earlier unknown result is never relabeled.
    }

    private func deliverSnapshot(_ reply: [String: Any], request: Request, generation started: UInt64) {
        guard let target = request.target, let view = target.view, let documentID = target.documentID,
              target.generation == request.targetGeneration, target.viewEpoch == request.targetViewEpoch,
              let selection = request.operation["selection"] as? [String: Any] else {
            finish(failure("rule-log-view-stale")); return
        }
        let id = UUID()
        let delivery = Delivery(editor: target, generation: target.generation, viewEpoch: target.viewEpoch)
        deliveries[id] = delivery
        activeReply = ["ok": true, "viewSnapshotHandled": true]
        // Recipient rendering is inside the FIFO barrier. A later Clear/append
        // cannot be followed by an older reopen snapshot replacing its rows.
        view.callAsyncJavaScript("return window.__cbApplyRuleLogViewSnapshot(reply, selection, documentID, viewEpoch);",
            arguments: ["reply": reply, "selection": selection, "documentID": documentID, "viewEpoch": target.viewEpoch],
            in: nil, in: .page
        ) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.generation == started, self.active?.id == request.id, self.deliveries[id] != nil else { return }
                if target.generation != delivery.generation || target.viewEpoch != delivery.viewEpoch || !target.attached {
                    self.deliveries.removeValue(forKey: id)
                } else if case .success(let value) = result, let rendered = value as? [String: Any],
                          rendered["applied"] as? Bool == true || rendered["reason"] as? String == "selection-changed" {
                    self.deliveries.removeValue(forKey: id)
                } else if case .success(let value) = result, let rendered = value as? [String: Any],
                          rendered["reason"] as? String == "consumer-unready" {
                    self.deliveries.removeValue(forKey: id); self.activeReply = self.failure("rule-log-view-unready")
                } else {
                    self.blocked = true; self.notificationUnknown = true
                    request.reply(self.failure("rule-log-notification-result-unknown"))
                    let refused = self.pending; self.pending.removeAll()
                    for queued in refused { self.abandon(queued, "rule-log-notification-result-unknown") }
                }
                self.settleDeliveries()
            }
        }
    }

    private func broadcast(_ entries: [Any], clearedGroupID: String? = nil,
                           reply: [String: Any], request: Request, generation started: UInt64) {
        activeReply = reply
        let targets = editors.filter { $0.active && $0.documentID != nil && $0.view != nil }
        for target in targets { deliveries[UUID()] = Delivery(editor: target, generation: target.generation, viewEpoch: target.viewEpoch) }
        let work = deliveries
        guard !work.isEmpty else { settleDeliveries(); return }
        for (id, delivery) in work {
            guard let view = delivery.editor.view, let documentID = delivery.editor.documentID else { deliveries.removeValue(forKey: id); continue }
            let script = clearedGroupID == nil ? "return window.__cbDeliverRuleLogEntries(entries, documentID, viewEpoch);"
                : "return window.__cbDeliverRuleLogClear(groupID, documentID, viewEpoch);"
            var arguments: [String: Any] = ["entries": entries, "documentID": documentID, "viewEpoch": delivery.viewEpoch]
            if let clearedGroupID { arguments["groupID"] = clearedGroupID }
            view.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page
            ) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == started, self.active?.id == request.id, self.deliveries[id] != nil else { return }
                    if delivery.editor.generation != delivery.generation || delivery.editor.viewEpoch != delivery.viewEpoch
                        || !delivery.editor.attached || !delivery.editor.active || delivery.editor.view == nil {
                        self.deliveries.removeValue(forKey: id)
                    } else if case .success(let value) = result, let delivered = value as? Bool, delivered {
                        self.deliveries.removeValue(forKey: id)
                    } else {
                        // A false nonce discard is NOT successful delivery. A
                        // genuinely unknown living consumer keeps the barrier;
                        // a later native close/navigation proof may skip it.
                        self.blocked = true; self.notificationUnknown = true
                        request.reply(self.failure("rule-log-notification-result-unknown"))
                        let refused = self.pending; self.pending.removeAll()
                        for queued in refused { self.abandon(queued, "rule-log-notification-result-unknown") }
                    }
                    self.settleDeliveries()
                }
            }
        }
        settleDeliveries()
    }

    private func failure(_ message: String) -> [String: Any] { ["ok": false, "error": message] }
}
#endif
