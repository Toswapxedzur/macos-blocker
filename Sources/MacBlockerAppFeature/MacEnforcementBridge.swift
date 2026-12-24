import Foundation
import MacBlockerCore
import MacBlockerWebUI
#if os(macOS)
import AppKit
import MacBlockerMacControl
#endif

/// Connects the web editor's saved groups to live macOS enforcement and the
/// floating timer HUD.
///
/// Scope line (owner 2026-09-27): Mac Vault controls apps only and never a
/// website — it reads no browser tab and acts on nothing inside a browser;
/// sites, pages and tabs belong to the browser extension.
///
/// Custom rules (rule-core.js, run by `RuleRuntime`) get Mac Vault's events —
/// "tick" every second ({ frontmost, running }) and "app" as apps launch,
/// quit, come to the front or leave it, hide or unhide — plus "snooze",
/// "panel" and "file"; they act with v.block / v.quit / v.open (apps), panels,
/// the folder and their state.
@MainActor
public final class MacEnforcementBridge: ObservableObject {
    /// The one engine of the process (owner 2026-09-26: Mac Vault blocks the
    /// whole time it runs, window open or not; it stops when the user quits).
    /// It reads linked groups through the hub's live shared state.
    public static let shared: MacEnforcementBridge = {
        let bridge = MacEnforcementBridge()
        // The tick and native editor use this exact store instance; standalone
        // adoption must enter the same transaction as the hub's contribution.
        ConnectionHub.shared.localWebStore = bridge.webStore
        GroupStore.sharedOverlay = { ConnectionHub.shared.overlayShared(onto: $0) }
        GroupStore.sharedMutationRefusal = { ConnectionHub.shared.mutationRefusal(before: $0, after: $1) }
        // A tool's snooze of a custom group is the rule's snooze press, as the editor's.
        VaultMCPTools.snoozePress = { id in Task { @MainActor in MacEnforcementBridge.shared.fireSnoozePress(groupID: id) } }
        VaultMCPTools.ruleAIModels = {
            let read = { MainActor.assumeIsolated { RuleAIService.shared.modelOptions()["models"] as? [[String: Any]] ?? [] } }
            return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
        }
        // A tool's Run is the editor's Run.
        VaultMCPTools.runRule = { id, source in
            let run = { MainActor.assumeIsolated { MacEnforcementBridge.shared.runRule(groupID: id, source: source) } }
            return Thread.isMainThread ? run() : DispatchQueue.main.sync(execute: run)
        }
        return bridge
    }()

    /// Shared store the editor persists into and we read groups back out of.
    public let webStore: BlockerWebStore

    /// Pending v.log output (capped independently per group). Published so the web UI
    /// can display it.
    @Published public var ruleLog: [RuleLogEntry] = []

    #if os(macOS)
    private let adapter: AppBlockPolicy
    private let overlay = TimerOverlayPanelController()
    private let panelOverlay = PanelOverlayPanelController()
    private var timer: Timer?
    private let tickInterval: TimeInterval
    private var lastSampleAt: Date?

    // Custom rules: the loaded source and the event types each handles.
    private var ruleRuntime: RuleRuntime?
    private var loadedRuleSources: [String: String] = [:]
    private var ruleTypes: [String: Set<String>] = [:]
    /// Disabled groups: the rule stays loaded but hears nothing, and its panels
    /// and app blocks are lifted until the group is enabled (owner 2026-09-27).
    private var suppressedRules: Set<String> = []
    /// Each rule's current panels (shown only while its group is enabled).
    private var rulePanels: [String: [PanelSnapshot]] = [:]
    private var quarantinedRuleSources: [String: String] = [:]
    private var lastFrontmost: String?
    private var ruleApps = RuleAppInventory<NSRunningApplication>()

    // Notification-driven lifecycle event queue. NSWorkspace notifications
    // push events here; the tick loop drains them.
    private struct AppLifecycleEvent {
        enum Kind: String { case launch, quit, focus, blur, hide, unhide }
        let kind: Kind
        let bundleID: String
        let name: String
    }
    private var pendingLifecycleEvents: [AppLifecycleEvent] = []
    private var workspaceObservers: [Any] = []

    // The apps each group's rule blocked (v.block), until it unblocks them or
    // its rule is Run again, disabled or deleted.
    private var blockedAppBundleIDsByGroup: [String: Set<String>] = [:]
    /// The apps the enabled groups' rules blocked (a rule runs whenever its
    /// group is enabled, as in the browser).
    private func ruleBlockedApps(groups: [BlockGroup]) -> Set<String> {
        groups.reduce(into: Set<String>()) { union, group in
            guard group.enabled, let apps = blockedAppBundleIDsByGroup[group.id] else { return }
            union.formUnion(apps)
        }
    }

    // Panel event throttle (leading-edge, trailing flush at tick)
    private static let panelThrottleInterval: TimeInterval = 0.10
    private var lastPanelFireAt: [String: Date] = [:]
    private var pendingPanelEvents: [String: (groupID: String, data: [String: Any])] = [:]

    /// The Activity log's app-usage recorder, fed by this tick.
    public var activityRecorder: ActivityRecorderService?
    #endif

    public init(webStore: BlockerWebStore = BlockerWebStore(), sweepInterval: TimeInterval = 1.0) {
        self.webStore = webStore
        #if os(macOS)
        self.adapter = AppBlockPolicy()
        self.tickInterval = sweepInterval
        #endif
    }

    /// Re-evaluates immediately (e.g. right after an editor save).
    public func refresh() {
        #if os(macOS)
        tick(everySecond: false)
        #endif
    }

    /// Returns new log entries as a JSON array string and clears the buffer.
    /// Called by the web view's push timer to forward logs to the popup's Log
    /// panel.
    public func drainLogJSON() -> String? {
        guard !ruleLog.isEmpty else { return nil }
        let entries = ruleLog
        ruleLog.removeAll()
        let dicts: [[String: String]] = entries.map {
            ["timestamp": ISO8601DateFormatter().string(from: $0.timestamp),
             "source": $0.level == "error" ? "page-error" : "v.log", "groupId": $0.groupId,
             "level": $0.level, "group": $0.group, "message": $0.message]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dicts),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return json
    }

    // MARK: - Public event triggers

    /// The group's Snooze: its rule's "snooze" event (the rule decides).
    public func fireSnoozePress(groupID: String) {
        #if os(macOS)
        dispatchRule(type: "snooze", data: [String: Any](), groupID: groupID)
        #endif
    }

    /// A rule's panel interaction: its "panel" event.
    public func firePanelEvent(groupID: String, data: [String: Any]) {
        #if os(macOS)
        dispatchRule(type: "panel", data: data, groupID: groupID)
        #endif
    }

    #if os(macOS)
    /// An event from outside the tick (the editor, a panel, the folder): the
    /// group is read once.
    private func dispatchRule(type: String, data: Any, groupID: String) {
        guard ruleTypes[groupID]?.contains(type) == true,
              let group = webStore.importedGroups().first(where: { $0.id == groupID }) else { return }
        dispatchRule(type: type, data: data, group: group)
    }
    #endif

    /// Begins enforcement: an initial evaluation plus a repeating tick that
    /// accrues usage, re-evaluates, enforces, and refreshes the timer HUD.
    public func start() {
        #if os(macOS)
        guard timer == nil else { return }
        webStore.seedIfNeeded()
        lastSampleAt = Date()
        lastFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        registerWorkspaceObservers()
        panelOverlay.setEventHandler { [weak self] groupID, panelId, controlId, eventName, value, extra in
            guard let self else { return }
            let values = (try? JSONSerialization.jsonObject(with: Data(extra.utf8))) as? [String: Any] ?? [:]
            let data: [String: Any] = [
                "panelId": panelId,
                "controlId": controlId,
                "eventName": eventName,
                "value": value,
                "values": values
            ]
            if eventName == "click" {
                self.firePanelEvent(groupID: groupID, data: data)
                return
            }
            let key = "\(groupID)|\(panelId)|\(controlId)"
            let now = Date()
            if let last = self.lastPanelFireAt[key],
               now.timeIntervalSince(last) < Self.panelThrottleInterval {
                self.pendingPanelEvents[key] = (groupID: groupID, data: data)
                return
            }
            self.lastPanelFireAt[key] = now
            self.pendingPanelEvents.removeValue(forKey: key)
            self.firePanelEvent(groupID: groupID, data: data)
        }
        tick()
        let timer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        self.timer = timer
        #endif
    }

    public func stop() {
        #if os(macOS)
        timer?.invalidate()
        timer = nil
        ruleApps = .init()
        lastSampleAt = nil
        overlay.hide()
        panelOverlay.teardown()
        unregisterWorkspaceObservers()
        #endif
    }

    #if os(macOS)
    // MARK: - Workspace Notification Observers

    private func registerWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let mapping: [(NSNotification.Name, AppLifecycleEvent.Kind)] = [
            (.init("NSWorkspaceDidLaunchApplicationNotification"), .launch),
            (.init("NSWorkspaceDidTerminateApplicationNotification"), .quit),
            (.init("NSWorkspaceDidActivateApplicationNotification"), .focus),
            (.init("NSWorkspaceDidDeactivateApplicationNotification"), .blur),
            (.init("NSWorkspaceDidHideApplicationNotification"), .hide),
            (.init("NSWorkspaceDidUnhideApplicationNotification"), .unhide),
        ]
        for (name, kind) in mapping {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                // Every app counts, menu-bar and background ones included.
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bundleID = app.bundleIdentifier else { return }
                let event = AppLifecycleEvent(kind: kind, bundleID: bundleID, name: app.localizedName ?? bundleID)
                Task { @MainActor [weak self] in
                    if kind == .launch || kind == .quit { self?.ruleApps.invalidate(app) }
                    self?.pendingLifecycleEvents.append(event)
                }
            }
            workspaceObservers.append(observer)
        }
    }

    private func unregisterWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        pendingLifecycleEvents.removeAll()
    }

    // MARK: - Tick

    /// `everySecond`: the timer's tick (the rules' "tick" event goes out only
    /// then, not on an editor save's re-evaluation).
    private func tick(everySecond: Bool = true) {
        // Flush any throttled panel events (trailing edge).
        for (_, pending) in pendingPanelEvents {
            firePanelEvent(groupID: pending.groupID, data: pending.data)
        }
        pendingPanelEvents.removeAll()
        lastPanelFireAt.removeAll()

        let now = Date()
        let nowMs = (now.timeIntervalSince1970 * 1000).rounded() // whole ms, as every stored time
        // The tick's one read of the store.
        // A Mac group that left a link keeps only its own lines.
        webStore.keepOwnLines(groupIds: ConnectionHub.shared.takeUnlinkedLocalGroups())
        let document = webStore.loadForTick(nowMs: nowMs, linkedGroupIds: ConnectionHub.shared.linkedLocalGroupIds())
        // Mac Vault takes part in its links itself, editor window or not.
        ConnectionHub.shared.contributeLocalDefinitions(document: document, nowMs: nowMs)
        // …and adopts what the link shares into its own file.
        webStore.adoptShared()
        var view = BlockerWebStore.enforcementView(of: document)
        restartChangedBudgets(document: document, usage: &view.usage, nowMs: nowMs)
        let groups = ConnectionHub.shared.runtimeGroups(view.groups)
        let snoozes = view.snoozes
        let frontApp = NSWorkspace.shared.frontmostApplication
        activityRecorder?.sample(frontmost: frontApp, now: now)
        let frontmost = frontApp?.bundleIdentifier

        // 1. Reconcile reset windows + accrue time spent in the frontmost app.
        let elapsed = elapsedSinceLastSample(now: now)
        lastSampleAt = now
        // A blocked app still in front (shielded or suspended) is not time in
        // that app: no group counts it, as a covered browser page counts none.
        let ruleBlocked = ruleBlockedApps(groups: groups)
        let frontBlocked = frontmost.map { app in
            ruleBlocked.contains(app) || AppBlockPolicy.blocksApplication(
                app,
                groups: groups,
                usage: UsageSnapshot(
                    usageByGroupSeconds: view.usage.timersMs.mapValues { $0 / 1000 },
                    snoozesByGroup: snoozes
                ),
                now: now
            )
        } ?? false
        let timersMs = reconcileUsage(current: view.usage, groups: groups, frontmost: frontBlocked ? nil : frontmost, elapsed: elapsed, now: now, snoozes: snoozes)
        let usage = UsageSnapshot(
            usageByGroupSeconds: timersMs.mapValues { $0 / 1000 },
            snoozesByGroup: snoozes
        )

        // 2. The rules: what happened to apps since the last tick, then "tick".
        dispatchRuleEvents(groups: groups, frontApp: frontApp, everySecond: everySecond,
                           usageAppID: frontBlocked ? nil : frontmost, elapsedMs: elapsed * 1000)

        // 3. Enforce: block apps whose group says "blocked now" plus the apps
        //    a rule blocked (one quit sweep).
        let quitRetry = view.quitRetryMinutes * 60
        Task { [adapter, ruleBlocked = ruleBlockedApps(groups: groups)] in
            try? await adapter.applyGroups(
                groups, usage: usage, now: now,
                customBlockedBundleIDs: ruleBlocked,
                quitRetry: quitRetry
            )
        }

        // 4. Render the HUD for any timer whose app is currently frontmost.
        //    A timed group shows while its time counts for the front app (a
        //    custom-rule group always, while it runs).
        let frontExempt = !GuardPolicy.canBlock(frontmost)
        let rows: [TimerOverlayRow] = groups.reversed().compactMap { group in
            guard group.isEnforcing(snoozes: usage.snoozesByGroup, at: now),
                  let remaining = group.remainingSeconds(usedSeconds: usage.usageByGroupSeconds[group.id] ?? 0,
                                                         extraSeconds: usage.snoozesByGroup[group.id]?.extraSeconds(at: now) ?? 0),
                  group.groupType == .custom || frontmost.map({ group.countsApplication($0, exempt: frontExempt) }) == true
            else { return nil }
            return TimerOverlayRow(id: group.id, name: group.name, remainingSeconds: remaining)
        }
        overlay.update(rows: rows)

    }

    // MARK: - Custom rules

    /// This tick's rule events: each app change since the last tick ("app"),
    /// then "tick". Rules load, reload and unload here as the groups change.
    private func dispatchRuleEvents(groups: [BlockGroup], frontApp: NSRunningApplication?, everySecond: Bool,
                                    usageAppID: String?, elapsedMs: Double) {
        let lifecycleEvents = pendingLifecycleEvents
        pendingLifecycleEvents.removeAll()
        let frontmost = frontApp?.bundleIdentifier
        defer { lastFrontmost = frontmost }
        reconcileRules(groups: groups)
        if everySecond {
            // Empty/disabled custom members still confirm their original seed;
            // they need not execute user handlers to let a join finish.
            for group in groups where group.groupType == .custom { refreshRuleTime(groupID: group.id) }
        }
        guard !loadedRuleSources.isEmpty else { ruleApps = .init(); return }

        let listening = groups.filter { loadedRuleSources[$0.id] != nil }
        for event in lifecycleEvents {
            var data: [String: Any] = ["kind": event.kind.rawValue, "appId": event.bundleID, "name": event.name]
            if event.kind == .focus { data["previousAppId"] = lastFrontmost ?? NSNull() }
            for group in listening { dispatchRule(type: "app", data: data, group: group) }
        }
        let wantsTick = listening.filter { $0.enabled && ruleTypes[$0.id]?.contains("tick") == true }
        guard !wantsTick.isEmpty else { ruleApps = .init(); return }
        guard everySecond else { return }
        let tick: [String: Any] = [
            "frontmost": frontApp.map { ["appId": $0.bundleIdentifier ?? "", "name": $0.localizedName ?? ""] as [String: Any] } ?? NSNull(),
            "usageAppId": usageAppID.flatMap { GuardPolicy.canBlock($0) ? $0 : nil } ?? "",
            "elapsedMs": max(0, min(5000, elapsedMs)),
            "running": runningApps()
        ]
        for group in wantsTick { dispatchRule(type: "tick", data: tick, group: group) }
    }

    /// Every running app (menu-bar and background ones included): an `.app`
    /// with a bundle id.
    private func runningApps() -> [[String: String]] {
        ruleApps.snapshot(NSWorkspace.shared.runningApplications) { app in
            guard let id = app.bundleIdentifier, app.bundleURL?.pathExtension == "app" else { return nil }
            return ["appId": id, "name": app.localizedName ?? id]
        }
    }

    /// One event to one group's rule (only if it handles that type), then what
    /// it asked for.
    private func dispatchRule(type: String, data: Any, group: BlockGroup) {
        guard group.enabled, ruleTypes[group.id]?.contains(type) == true, let runtime = ruleRuntime else { return }
        do {
            try configureRuleTime(runtime, groupID: group.id, type: type, data: data)
            let origin = (type == "panel" || type == "snooze") ? "user" : "host"
            apply(try runtime.dispatch(type: type, data: data, groupID: group.id, contextRevision: webStore.ruleContextRevision(groupID: group.id), aiContext: webStore.ruleAIContextValues(groupID: group.id), origin: origin), group: group)
            refreshRuleTime(groupID: group.id)
        } catch RuleRuntime.RuleRuntimeError.terminated {
            appendLog(groupId: group.id, group: group.name, message: "Execution deadline exceeded; rule stopped.", level: "error")
            quarantineRule(group: group)
        } catch {
            NSLog("[Vault rule %@] %@: %@", group.id, type, String(describing: error))
            appendLog(groupId: group.id, group: group.name, message: type + ": " + String(describing: error), level: "error")
        }
    }

    private func apply(_ result: RuleRuntime.DispatchResult, group: BlockGroup) {
        if let types = result.types { for (id, list) in types { ruleTypes[id] = Set(list) } }
        for diagnostic in result.diagnostics {
            NSLog("[Vault rule %@] %@", diagnostic.groupId, diagnostic.message)
            appendLog(groupId: diagnostic.groupId, group: group.name, message: diagnostic.message, level: "error")
        }
        do {
            guard result.stateFailures?.isEmpty != false else { throw GroupStoreError.invalidInput("Invalid event state") }
            try webStore.commitRuleDispatch(result.states)
        }
        catch {
            appendLog(groupId: group.id, group: group.name, message: "Event state could not be saved; no actions were performed: " + String(describing: error), level: "error")
            // This event performed no actions. Reload only the last saved state
            // on the next normal reconciliation, allowing a completion to retry.
            unloadRule(groupID: group.id)
            return
        }
        for log in result.logs { appendLog(groupId: log.groupId, group: group.name, message: log.message) }
        for (groupID, panels) in result.panels { setPanels(panels, groupID: groupID) }
        for action in result.actions { perform(action) }
        if result.quarantine != nil { quarantineRule(group: group) }
    }

    /// A rule's action — apps only (the scope line).
    private func perform(_ action: RuleRuntime.Action) {
        switch action.kind {
        case "block":
            guard let app = action.appId, GuardPolicy.canBlock(app) else { return }
            if action.on == false {
                blockedAppBundleIDsByGroup[action.groupId]?.remove(app)
            } else {
                blockedAppBundleIDsByGroup[action.groupId, default: []].insert(app)
            }
        case "quit":
            // Asked to quit normally, like a block (QuitRequests: an app no
            // block can act on is left alone).
            if let app = action.appId { Task { [adapter] in await adapter.close(bundleIdentifier: app, now: Date()) } }
        case "open":
            if let app = action.appId, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
        case "ai":
            let groupID = action.groupId, requestID = action.requestId ?? "", generation = action.generation ?? ""
            guard !generation.isEmpty, let payload = action.payload else { return }
            Task { [weak self] in
                var result = await RuleAIService.shared.request(program: ConnectionHub.localProgram, groupID: groupID, payload: payload)
                result["requestId"] = requestID; result["generation"] = generation
                self?.dispatchRule(type: "ai", data: result, groupID: groupID)
            }
        case "store":
            let groupID = action.groupId, generation = action.generation ?? ""
            guard let payload = action.payload, ruleRuntime?.acceptsRequest(groupID: groupID, generation: generation) == true else { return }
            let admission = GroupActionsRuntime.shared.call("admit", [groupID, floor(Date().timeIntervalSince1970 * 1000)], module: "VaultRuleRecords") as? String
            if admission == "drop" { return }
            var reply: [String: Any]
            do { reply = admission == "busy" ? ["ok": false, "error": "store-busy"] : try webStore.ruleRecordRequest(groupID: groupID, payload: payload) }
            catch GroupStoreError.invalidInput(let reason) { reply = ["ok": false, "error": reason] }
            catch { reply = ["ok": false, "error": "store-unavailable"] }
            reply["requestId"] = action.requestId ?? ""; reply["generation"] = generation
            let answer = reply
            Task { @MainActor [weak self] in
                guard self?.ruleRuntime?.acceptsRequest(groupID: groupID, generation: generation) == true else { return }
                self?.dispatchRule(type: "record", data: answer, groupID: groupID)
            }
        case "file":
            runRuleFile(action)
        default:
            break
        }
    }

    /// A rule's file request, in the folder the user chose (`LocalFolderGrant`,
    /// as the browser's "Choose folder"); its answer is the rule's "file" event.
    private func runRuleFile(_ action: RuleRuntime.Action) {
        let op = action.op ?? "", path = action.path ?? "", requestId = action.requestId ?? ""
        var answer: [String: String] = ["ok": "false", "error": "local-folder-not-available"]
        if let folder = LocalFolderGrant.resolvedFolderURL() {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            answer = LocalFileBroker(baseURL: folder).handle(action: op, path: path, text: action.payload, requestID: requestId)
        }
        let entries = answer["entriesJSON"].flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
        let data: [String: Any] = [
            "requestId": requestId, "op": op, "path": path, "ok": answer["ok"] == "true",
            "text": answer["text"] ?? NSNull(), "entries": entries ?? NSNull(),
            "exists": answer["exists"].map { $0 == "true" } ?? NSNull(), "error": answer["error"] ?? ""
        ]
        dispatchRule(type: "file", data: data, groupID: action.groupId)
    }

    private func ensureRuntime() -> RuleRuntime? {
        if let runtime = ruleRuntime { return runtime }
        do {
            ruleRuntime = try RuleRuntime()
        } catch {
            NSLog("[Vault rule engine] %@", String(describing: error))
        }
        return ruleRuntime
    }

    /// Loads what each enabled custom group last Ran (its active source) and
    /// unloads the rules of groups that are gone, disabled or emptied.
    /// Loads what each custom group last Ran (its active source), unloads the
    /// rules of groups that are gone or emptied, and suppresses the rules of
    /// disabled groups (loaded, silent) — enabling one resumes it as it was.
    private func reconcileRules(groups: [BlockGroup]) {
        let wanted = Dictionary(uniqueKeysWithValues: groups
            .filter { $0.groupType == .custom && !$0.customRuleSource.isEmpty }
            .map { ($0.id, $0) })
        for groupID in Set(loadedRuleSources.keys).union(quarantinedRuleSources.keys) where wanted[groupID] == nil {
            unloadRule(groupID: groupID)
        }
        for (groupID, group) in wanted {
            if loadedRuleSources[groupID] != group.customRuleSource, quarantinedRuleSources[groupID] != group.customRuleSource {
                _ = loadRule(group: group, source: group.customRuleSource)
            }
            if loadedRuleSources[groupID] != nil { setSuppressed(!group.enabled, groupID: groupID) }
        }
    }

    private func setSuppressed(_ on: Bool, groupID: String, force: Bool = false) {
        guard force || on != suppressedRules.contains(groupID) else { return }
        ruleRuntime?.suppress(groupID: groupID, on)
        if on { suppressedRules.insert(groupID) } else { suppressedRules.remove(groupID) }
        panelOverlay.update(panels: on ? [] : rulePanels[groupID] ?? [], forGroup: groupID)
    }

    private func setPanels(_ panels: [PanelSnapshot], groupID: String) {
        rulePanels[groupID] = panels
        if !suppressedRules.contains(groupID) { panelOverlay.update(panels: panels, forGroup: groupID) }
    }

    /// Registers a group's rule; one that doesn't load leaves the old one.
    private func loadRule(group: BlockGroup, source: String, recordRun: Bool = false) -> RuleRuntime.LoadResult? {
        guard let runtime = ensureRuntime() else { return nil }
        do {
            try configureRuleTime(runtime, groupID: group.id)
            // Handover may have saved final shared time; initialize from those bytes.
            let stateJSON = webStore.ruleState(groupID: group.id)
            var persisted = false
            let result = try runtime.load(groupID: group.id, source: source, stateJSON: stateJSON) { states in
                persisted = try self.webStore.commitRuleLoad(groupID: group.id, source: recordRun ? source : nil, states: states)
            }
            for log in result.logs { appendLog(groupId: log.groupId, group: group.name, message: log.message) }
            guard result.ok else {
                NSLog("[Vault rule %@] %@", group.id, result.error ?? "The rule didn't load.")
                // A rejected candidate's instrumented registration deadline
                // leaves the old rule intact. A true VM termination below
                // still quarantines the group for runtime safety.
                let rejectedCandidate = result.quarantine?.reason == "registration-deadline-overrun" && loadedRuleSources[group.id] != nil
                if result.quarantine != nil && !rejectedCandidate { quarantineRule(group: group) }
                return result
            }
            loadedRuleSources[group.id] = source
            quarantinedRuleSources.removeValue(forKey: group.id)
            ruleTypes[group.id] = Set(result.types)
            blockedAppBundleIDsByGroup.removeValue(forKey: group.id)
            setPanels(result.panels ?? [], groupID: group.id)
            // A fresh load isn't suppressed in the engine: say where it stands.
            setSuppressed(!group.enabled, groupID: group.id, force: true)
            if persisted { GroupStore.postDidChange() }
            refreshRuleTime(groupID: group.id)
            return result
        } catch RuleRuntime.RuleRuntimeError.terminated {
            quarantineRule(group: group)
        } catch {
            NSLog("[Vault rule %@] load failed: %@", group.id, String(describing: error))
        }
        return nil
    }

    private func ruleTimeContext(groupID: String, type: String? = nil, data: Any? = nil) -> [String: Any] {
        var nextLink = "unavailable"
        for _ in 0..<3 {
            let saved = webStore.ruleState(groupID: groupID).data(using: .utf8)
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let seed = saved?["$vaultTime"] as? [String: Any]
            let sample = data as? [String: Any] ?? [:]
            let usage: [String: Any]? = (type == "tick" || type == "visible") ?
                ["type": type!, "now": (Date().timeIntervalSince1970 * 1000).rounded(.down),
                 "data": ["usageAppId": sample["usageAppId"] ?? "", "elapsedMs": sample["elapsedMs"] ?? 0]] : nil
            let context = ConnectionHub.shared.syncRuleTime(groupID: groupID, seed: seed,
                commands: seed?["pending"] as? [[String: Any]] ?? [], usage: usage)
            if context["detached"] as? Bool == true, let namespace = context["state"] as? [String: Any] {
                nextLink = context["relinkClusterId"] as? String ?? ""
                do { try webStore.commitRuleTimeHandover(groupID: groupID, expected: seed, namespace: namespace) }
                catch { return ["linked": true, "ready": false, "clusterId": context["clusterId"] ?? nextLink, "error": "detached-time-save-failed"] }
                if !nextLink.isEmpty || context["handoverPending"] as? Bool == true { continue }
            }
            return context
        }
        return ["linked": true, "ready": false, "clusterId": nextLink]
    }

    private func configureRuleTime(_ runtime: RuleRuntime, groupID: String, type: String? = nil, data: Any? = nil) throws {
        try RuleTimeContextDelivery.refresh(groupID: groupID, runtime: runtime, deliveryFailed: {
            self.unloadRule(groupID: groupID)
        }) {
            ruleTimeContext(groupID: groupID, type: type, data: data)
        }
    }

    private func refreshRuleTime(groupID: String) {
        do {
            // Reading the hub can save/acknowledge the final unlink snapshot.
            // Deliver that same snapshot to a loaded engine before a later read
            // can return plain linked:false and lose the handover context.
            try RuleTimeContextDelivery.refresh(groupID: groupID, runtime: ruleRuntime, deliveryFailed: {
                self.unloadRule(groupID: groupID)
            }) {
                ruleTimeContext(groupID: groupID)
            }
        } catch {
            NSLog("[Vault rule %@] time refresh: %@", groupID, String(describing: error))
        }
    }

    private func unloadRule(groupID: String) {
        ruleRuntime?.unload(groupID: groupID)
        loadedRuleSources.removeValue(forKey: groupID)
        quarantinedRuleSources.removeValue(forKey: groupID)
        ruleTypes.removeValue(forKey: groupID)
        suppressedRules.remove(groupID)
        rulePanels.removeValue(forKey: groupID)
        blockedAppBundleIDsByGroup.removeValue(forKey: groupID)
        panelOverlay.removePanels(forGroup: groupID)
    }

    /// Run (the editor's button and the AI tool): the text becomes the group's
    /// rule, keeping its memory (v.state, owner 2026-09-27). A rule that doesn't load
    /// changes nothing — the one before keeps running. A frozen group is refused.
    public func runRule(groupID: String, source: String) -> [String: Any] {
        let document = webStore.ruleDocument
        guard document.group(id: groupID)?["groupType"] as? String == "custom",
              let group = webStore.importedGroups().first(where: { $0.id == groupID }) else {
            return ["ok": false, "error": "group-not-found"]
        }
        if document.isLocked(id: groupID) { return ["ok": false, "error": "group-locked"] }
        // Run enables the group (as the editor does).
        var running = group
        running.enabled = true
        guard let result = loadRule(group: running, source: source, recordRun: true) else {
            return ["ok": false, "error": quarantinedRuleSources[groupID] != nil ? "sandbox-timeout" : "rules-not-running"]
        }
        return ["ok": result.ok, "handlers": result.handlers, "error": result.error ?? NSNull()]
    }

    /// A rule that ran past its time is stopped until it is Run again.
    private func quarantineRule(group: BlockGroup) {
        let source = loadedRuleSources[group.id] ?? group.customRuleSource
        unloadRule(groupID: group.id)
        quarantinedRuleSources[group.id] = source
        NSLog("[Vault rule %@] stopped: execution deadline exceeded", group.id)
    }

    public func clearRuleLog(groupID: String) {
        ruleLog.removeAll { $0.groupId == groupID }
    }

    private func appendLog(groupId: String, group: String, message: String, level: String = "log") {
        guard !groupId.isEmpty else { return }
        let entry = RuleLogEntry(timestamp: Date(), level: level, groupId: groupId, group: group, message: message)
        ruleLog.append(entry)
        if ruleLog.filter({ $0.groupId == groupId }).count > 200,
           let oldest = ruleLog.firstIndex(where: { $0.groupId == groupId }) {
            ruleLog.remove(at: oldest)
        }
    }

    // MARK: - Helpers

    /// Each group's budget fields as last seen, to spot an edit that changes
    /// how its budget runs.
    private var budgetFieldsSeen: [String: [String: Any]] = [:]

    /// An edit that changes how a group's budget runs restarts it, whoever
    /// made it — the editor's own rule (group-actions.js budgetRestarts), as
    /// the browser's worker applies it.
    private func restartChangedBudgets(document: [String: Any], usage: inout BlockerWebStore.UsageTimers, nowMs: Double) {
        let fields = ["groupType", "mode", "resetIntervalHours", "resetAtMidnight", "rollingLimit"]
        var restarted: [String] = []
        var seen: [String: [String: Any]] = [:]
        for group in document["blockedGroups"] as? [[String: Any]] ?? [] {
            guard let id = group["id"] as? String else { continue }
            let shape = fields.reduce(into: [String: Any]()) { $0[$1] = group[$1] ?? NSNull() }
            seen[id] = shape
            if let previous = budgetFieldsSeen[id],
               WebStoreDocument.canonicalJSON(previous) != WebStoreDocument.canonicalJSON(shape),
               GroupActionsRuntime.shared.call("budgetRestarts", [previous, shape]) as? Bool == true {
                restarted.append(id)
            }
        }
        budgetFieldsSeen = seen
        guard !restarted.isEmpty else { return }
        var timers: [String: Double] = [:], resets: [String: Double] = [:], buckets: [String: [Double: Double]] = [:]
        for id in restarted {
            timers[id] = 0; resets[id] = nowMs; buckets[id] = [:]
            usage.timersMs[id] = 0; usage.resetAtMs[id] = nowMs; usage.bucketsMs[id] = [:]
        }
        webStore.writeUsage(timersMs: timers, resetAtMs: resets, bucketsMs: buckets)
    }

    private func elapsedSinceLastSample(now: Date) -> TimeInterval {
        guard let lastSampleAt else { return 0 }
        return min(max(0, now.timeIntervalSince(lastSampleAt)), tickInterval * 4)
    }

    func reconcileUsage(
        current: BlockerWebStore.UsageTimers,
        groups: [BlockGroup],
        frontmost: String?,
        elapsed: TimeInterval,
        now: Date,
        snoozes: [String: SnoozeState] = [:],
        hub: ConnectionHub = .shared
    ) -> [String: Double] {
        var timers = current.timersMs
        var resetAt = current.resetAtMs
        let nowMs = now.timeIntervalSince1970 * 1000

        var timerWrites: [String: Double] = [:]
        var resetWrites: [String: Double] = [:]
        var bucketWrites: [String: [Double: Double]] = [:]
        // What running budget snoozes gave this tick, counted as it is used
        // (group-actions.js snoozeGivenMs): the part above the plain allowance.
        var snoozeGiven: [String: Double] = [:]

        for group in groups where group.enabled {
            guard group.mode.isTimed else { continue }
            let gid = group.id

            var addedMs: Double = 0
            // A snoozed group spends nothing, as in the extension.
            if let frontmost, elapsed > 0, group.isEnforcing(snoozes: snoozes, at: now),
               group.countsApplication(frontmost, exempt: !GuardPolicy.canBlock(frontmost)) {
                // Time counts up to the allowance (a running budget snooze's
                // extra included), as in the extension.
                let allowedMs = max(0, group.allowedMinutes) * 60_000
                    + (snoozes[gid]?.extraSeconds(at: now) ?? 0) * 1000
                addedMs = min(elapsed * 1000, max(0, allowedMs - (timers[gid] ?? 0)))
                if (snoozes[gid]?.extraSeconds(at: now) ?? 0) > 0 {
                    let before = timers[gid] ?? 0
                    let given = before + addedMs - max(before, max(0, group.allowedMinutes) * 60_000)
                    if given > 0 { snoozeGiven[gid] = given }
                }
            }

            if group.rollingLimit {
                // Rolling limit: time is kept per minute and counts until it is
                // resetIntervalHours old (or cleared at midnight); the timer holds
                // the in-window total so the block decision + display stay as-is.
                let stored = current.bucketsMs[gid] ?? [:]
                var buckets = stored
                if addedMs > 0 {
                    buckets[UsageBudget.bucketStartMs(nowMs), default: 0] += addedMs
                }
                if let shared = hub.sharedUsage(groupID: gid) {
                    // The original definition already captured absolute
                    // history. Every tick, including the first, reports only
                    // its fresh increment; adoption never echoes a seed.
                    if addedMs > 0 {
                        hub.reportLocalUsage(
                            groupID: gid, deltaMs: 0, resetAtMs: 0,
                            bucketDeltas: [UsageBudget.bucketStartMs(nowMs): addedMs]
                        )
                    }
                    buckets = hub.sharedUsage(groupID: gid)?.buckets ?? shared.buckets
                }
                buckets = UsageBudget.pruneBuckets(buckets, group: group, nowMs: nowMs)
                if buckets != stored { bucketWrites[gid] = buckets }
                let used = UsageBudget.usedMs(buckets)
                if timers[gid] != used {
                    timers[gid] = used
                    timerWrites[gid] = used
                }
                continue
            }

            // Fixed budget: resets every resetIntervalHours from the anchor, or
            // on the midnight-aligned grid when resetAtMidnight is on. A linked
            // group's period belongs to the hub: it resets there, and we adopt
            // its total and anchor below instead of resetting on our own clock.
            let linked = hub.sharedUsage(groupID: gid) != nil
            var anchor = resetAt[gid] ?? nowMs
            if resetAt[gid] == nil {
                resetAt[gid] = nowMs
                resetWrites[gid] = nowMs
            }
            let periodStart = UsageBudget.periodStartMs(anchorMs: anchor, group: group, nowMs: nowMs)
            if !linked, periodStart != anchor {
                timers[gid] = 0
                resetAt[gid] = periodStart
                timerWrites[gid] = 0
                resetWrites[gid] = periodStart
                anchor = periodStart
            }
            if addedMs > 0 {
                timers[gid, default: 0] += addedMs
                timerWrites[gid] = timers[gid]
            }

            // Linked group: ONE live budget, kept by the hub. Report this tick's
            // increment (our anchor only seeds the hub's period when it has
            // none) and fold the hub's total + anchor back into the local timer,
            // so enforcement reflects time spent on every member.
            if linked {
                if addedMs > 0 {
                    hub.reportLocalUsage(
                        groupID: gid,
                        deltaMs: addedMs,
                        resetAtMs: anchor
                    )
                }
                if let shared = hub.sharedUsage(groupID: gid) {
                    let total = max(0, shared.ms)
                    if timers[gid] != total {
                        timers[gid] = total
                        timerWrites[gid] = total
                    }
                    if shared.resetAtMs > 0, resetAt[gid] != shared.resetAtMs {
                        resetAt[gid] = shared.resetAtMs
                        resetWrites[gid] = shared.resetAtMs
                    }
                }
            }
        }

        webStore.writeUsage(timersMs: timerWrites, resetAtMs: resetWrites, bucketsMs: bucketWrites, snoozeGivenMs: snoozeGiven)
        return timers
    }

    #endif
}

/// A hub read may acknowledge a durable handover, so callers must also deliver
/// its result to the live engine. Disabled/unloaded groups still refresh the hub.
enum RuleTimeContextDelivery {
    static func refresh(groupID: String, runtime: RuleRuntime?, deliveryFailed: () -> Void = {}, context: () throws -> [String: Any]) throws {
        let snapshot = try context()
        guard let runtime else { return }
        do {
            let bytes = try JSONSerialization.data(withJSONObject: snapshot)
            try runtime.setTimeContext(groupID: groupID, contextJSON: String(decoding: bytes, as: UTF8.self))
        } catch {
            // The provider may already have saved and acknowledged unlink.
            // Drop the stale engine; ordinary reconciliation loads that saved
            // final state without replaying this event's handlers or actions.
            deliveryFailed()
            throw error
        }
    }
}

/// A single entry in the custom-rule log.
public struct RuleLogEntry: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let level: String
    public let groupId: String
    public let group: String
    public let message: String
}
