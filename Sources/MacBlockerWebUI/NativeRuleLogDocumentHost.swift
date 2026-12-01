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
        var replied = false
        init(_ operation: [String: Any], _ groups: @escaping () -> [String]?, _ complete: @escaping ([String: Any]) -> Void) {
            self.operation = operation; self.groups = groups; self.complete = complete
        }
        func reply(_ value: [String: Any]) { guard !replied else { return }; replied = true; complete(value) }
    }
    private final class Editor {
        weak var view: WKWebView?
        var documentID: String?
        var generation: UInt64 = 0
        var mayRegister = true
        var active = true
        var registrations: [(String, ([String: Any]) -> Void)] = []
        init(_ view: WKWebView) { self.view = view }
    }
    private struct Delivery {
        let editor: Editor
        let generation: UInt64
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
        let editor = editor(view); editor.active = false
        // A closed editor is no longer an active consumer. The retained owner
        // document may still serve persistence while its window is closed.
        skipDeliveries(editor)
    }

    func editorAttached(_ view: WKWebView) { editor(view).active = true }

    func register(_ view: WKWebView, documentID incoming: String, complete: @escaping ([String: Any]) -> Void) {
        guard !incoming.isEmpty, incoming.count <= 128 else { complete(failure("invalid-rule-log-document")); return }
        let editor = editor(view)
        if let known = editor.documentID {
            complete(known == incoming ? ["ok": true] : failure("rule-log-document-without-navigation")); return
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
                complete(["ok": true]); self.drain()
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

    func perform(_ operation: [String: Any], groups: @escaping () -> [String]?, complete: @escaping ([String: Any]) -> Void) {
        guard !blocked else { complete(failure("rule-log-operation-result-unknown")); return }
        guard owner != nil, documentID != nil else { complete(failure("rule-log-document-unavailable")); return }
        guard pending.count < Self.maximumPendingRequests else { complete(failure("rule-log-queue-full")); return }
        pending.append(Request(operation, groups, complete)); drain()
    }

    private func drain() {
        guard !blocked, active == nil, !pending.isEmpty, let owner, let documentID else { return }
        let request = pending.removeFirst()
        guard let groups = request.groups(), groups.allSatisfy({ !$0.isEmpty }) else {
            request.reply(failure("rule-log-group-snapshot-unavailable")); drain(); return
        }
        active = request
        let started = generation
        owner.callAsyncJavaScript("return await window.__cbPerformRuleLogOperation(operation, groupIDs, documentID);",
            arguments: ["operation": request.operation, "groupIDs": groups, "documentID": documentID], in: nil, in: .page
        ) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.generation == started, self.active?.id == request.id else { return }
                if case .success(let value) = result, let reply = value as? [String: Any], reply["ok"] is Bool {
                    if reply["error"] as? String == "rule-log-native-clear-result-unknown" {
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
        active = nil; deliveries.removeAll(); activeReply = nil; notificationUnknown = false
        request?.reply(reply); drain()
    }

    private func failAll(_ message: String) {
        let abandoned = (active.map { [$0] } ?? []) + pending
        active = nil; pending.removeAll(); deliveries.removeAll(); activeReply = nil; notificationUnknown = false
        for request in abandoned { request.reply(failure(message)) }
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

    private func broadcast(_ entries: [Any], clearedGroupID: String? = nil,
                           reply: [String: Any], request: Request, generation started: UInt64) {
        activeReply = reply
        let targets = editors.filter { $0.active && $0.documentID != nil && $0.view != nil }
        for target in targets { deliveries[UUID()] = Delivery(editor: target, generation: target.generation) }
        let work = deliveries
        guard !work.isEmpty else { settleDeliveries(); return }
        for (id, delivery) in work {
            guard let view = delivery.editor.view, let documentID = delivery.editor.documentID else { deliveries.removeValue(forKey: id); continue }
            let script = clearedGroupID == nil ? "return window.__cbDeliverRuleLogEntries(entries, documentID);"
                : "return window.__cbDeliverRuleLogClear(groupID, documentID);"
            var arguments: [String: Any] = ["entries": entries, "documentID": documentID]
            if let clearedGroupID { arguments["groupID"] = clearedGroupID }
            view.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page
            ) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == started, self.active?.id == request.id, self.deliveries[id] != nil else { return }
                    if delivery.editor.generation != delivery.generation || !delivery.editor.active || delivery.editor.view == nil {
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
                        for queued in refused { queued.reply(self.failure("rule-log-notification-result-unknown")) }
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
