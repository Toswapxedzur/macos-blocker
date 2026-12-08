import AppKit
import Combine
import WebKit
import VaultClassifierBridge
import VaultClassifierCore

/// The one public surface of the classifier component. Its host (Mac Vault)
/// starts the tagging service once per process and runs the page as a scene of
/// its own web view; everything else in this module stays internal.
@MainActor
public final class VaultClassifierPage: ObservableObject {
    public static let shared = VaultClassifierPage()

    /// The containing app supplies its saved interface language without a module dependency cycle.
    public var nativeText: (String, String) -> String = { _, fallback in fallback }

    public func localizedStorageIssue(_ issue: String?) -> String? {
        VaultClassifierPresentation.localizedStorageIssue(issue, translate: nativeText)
    }

    private var isShuttingDown = false
    private var model: VaultClassifierViewModel?
    private var webShell: VaultClassifierWebShell?
    private var pageVisible = true
    @Published public private(set) var storagePublicationStatus: LocalStatePublicationStatus?
    @Published public private(set) var storageActionIssue: String?
    private init() {}

    public func start() {
        guard !isShuttingDown, model == nil else { return }
        // A packaged production app registers its browser helper itself (there is
        // no installer); a no-op in development and for un-bundled builds.
        NativeMessagingHostRegistration.registerBundledHost()
        model = VaultClassifierViewModel()
        model?.onStorageStateChange = { [weak self] in
            self?.storagePublicationStatus = self?.model?.storagePublicationStatus
            self?.storageActionIssue = self?.model?.storageActionIssue
        }
        storagePublicationStatus = model?.storagePublicationStatus
    }


    public func ruleAIModels() -> [[String: Any]] { start(); return model?.ruleAIModels() ?? [] }
    public func validateRuleAI(_ configuration: RuleAIConfiguration) -> Bool { start(); return model?.validateRuleAI(configuration) == true }
    public func generateForRule(configuration: RuleAIConfiguration, input: RuleAIInput) async throws -> RuleAIReply {
        start()
        guard !isShuttingDown, let model else { throw RuleAIError.unavailable }
        return try await model.generateForRule(configuration: configuration, input: input)
    }

    // MARK: The page, as a scene of the host's web view

    /// The page's web files (app.js, app.css, strings.js); the host serves
    /// them to its document.
    public static var webAssetsDirectory: URL? { VaultClassifierWebShell.webAssetsDirectory }

    /// Before the host creates its web view: the page's message handler and
    /// URL scheme.
    public func install(in configuration: WKWebViewConfiguration) {
        start()
        guard let model else { return }
        let shell = webShell ?? VaultClassifierWebShell(model: model)
        webShell = shell
        shell.install(in: configuration)
        shell.setPresentationVisible(pageVisible)
    }


    /// The host's web view, where the page runs.
    public func attach(_ webView: WKWebView) {
        webShell?.attach(webView)
    }

    /// The host reloaded its page after the web content process died.
    public func pageReloaded() {
        webShell?.pageReloaded()
    }

    /// The host reports whether the page is in front. While hidden, the page
    /// skips building and pushing its web snapshot (≈150 ms of main-thread work
    /// per classification burst) and catches up once when shown again.
    /// `VAULT_SNAPSHOT_ALWAYS=1` keeps the old always-render behaviour for
    /// latency comparisons.
    public func setPageVisible(_ visible: Bool) {
        pageVisible = visible || ProcessInfo.processInfo.environment["VAULT_SNAPSHOT_ALWAYS"] == "1"
        webShell?.setPresentationVisible(pageVisible)
    }

    // MARK: MCP surface (parity with the page: same snapshot, same actions)

    /// The web actions a process may run, with the data keys each reads.
    public nonisolated static var mcpActionCatalog: [ClassifierWebActionDescriptor] { ClassifierWebActionCatalog.actions }

    /// The page's state: nil section = compact overview, "all" = the whole
    /// snapshot, a section name = that part. nil result = unknown section.
    public func mcpSnapshot(section: String?) -> [String: Any]? {
        start()
        return model?.mcpSnapshot(section: section)
    }

    /// A platform's tag names (the editor's tag suggestions), each once.
    public func tagNames(platformID: String) -> [String] {
        start()
        var seen = Set<String>()
        return (model?.taxonomy(platformID: platformID) ?? []).flatMap(\.tags).map(\.name)
            .filter { seen.insert($0.lowercased()).inserted }
    }

    /// Watched videos' tags (Mac Vault's Activity): watched key
    /// ("youtube:<id>" / "bilibili:<BV id>") → [{ id, name, color }].
    public func watchedTags(keys: [String]) -> [String: [[String: String]]] {
        start()
        return model?.watchedTags(keys: keys) ?? [:]
    }

    /// Watched videos' authors: watched key → { id, name, icon? } (icon = a
    /// small PNG data URI, once the classifier has downloaded it).
    public func watchedAuthors(keys: [String]) -> [String: [String: String]] {
        start()
        return model?.watchedAuthors(keys: keys) ?? [:]
    }

    /// The tags of every classifying type's tree, for Activity's Content focus
    /// (a parent tag covers the tags under it): [{ id, name, color, parentID }].
    public func tagTree() -> [[String: String]] {
        start()
        guard let catalog = model?.localState?.workspaceCatalog else { return [] }
        var seen = Set<String>()
        var nodes: [[String: String]] = []
        for type in catalog.classifierTypes where !type.applicablePlatformIDs.isEmpty {
            guard let tree = catalog.trees.first(where: { $0.id == type.treeID }) else { continue }
            for node in tree.nodes where !node.isRetired && seen.insert(node.id).inserted {
                nodes.append([
                    "id": node.id,
                    "name": node.name,
                    "color": TagColorAssignment.normalizedHex(node.lightColorHex ?? "") ?? "",
                    "parentID": node.parentID ?? "",
                ])
            }
        }
        return nodes
    }

    // MARK: What each platform records for the classifier (shown in Activity → Recording)

    /// The platforms' recording: `{ keepDays, platforms: [{ id, name, classifies,
    /// record, keepDays (-1 = same as all), entries }] }`.
    public func collectionState() -> [String: Any] {
        start()
        guard let catalog = model?.localState?.workspaceCatalog else { return [:] }
        var counts: [String: Int] = [:]
        for dataset in catalog.datasets {
            for entry in dataset.collectedEntries { counts[entry.platformID, default: 0] += 1 }
        }
        let platforms = catalog.bindings
            .sorted { lhs, rhs in
                let l = CollectionPlatformRegistry.definition(for: lhs.id)?.supportsLocalModel == true
                let r = CollectionPlatformRegistry.definition(for: rhs.id)?.supportsLocalModel == true
                return l != r ? l : lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            .map { binding -> [String: Any] in
                [
                    "id": binding.id,
                    "name": binding.name,
                    "classifies": CollectionPlatformRegistry.definition(for: binding.id)?.supportsLocalModel == true,
                    "record": binding.collectionEnabled,
                    "keepDays": binding.collectionKeepDays,
                    "entries": counts[binding.id] ?? 0,
                ]
            }
        return ["keepDays": catalog.collectionKeepDays, "platforms": platforms]
    }

    public func setCollectionRecord(platformID: String, record: Bool) {
        start()
        model?.setCollectionEnabled(platformID: platformID, enabled: record)
        model?.onWebStateChange?()
    }

    /// A platform's Keep (-1 = same as all), or with nil the Keep for all.
    public func setCollectionKeep(platformID: String?, days: Int) {
        start()
        model?.setCollectionKeep(platformID: platformID, days: days)
        model?.onWebStateChange?()
    }

    /// Permanently clears a platform's collected entries.
    public func clearCollectedData(platformID: String) {
        start()
        model?.clearCollectedData(platformID: platformID)
        model?.onWebStateChange?()
    }

    /// Runs one page action with the page's own validation; returns the issue
    /// the page would show (nil = success) and whether it would re-render.
    public func mcpPerform(action: String, data: [String: Any]) -> ClassifierMCPActionOutcome {
        start()
        guard let model else { return .init(rerender: false, issue: "classifier not started") }
        let outcome = model.mcpPerform(action: action, data: data)
        // The page's own buttons trigger a re-render through the web shell; an
        // MCP-driven change must reach the open page the same way.
        if outcome.rerender { model.onWebStateChange?() }
        return outcome
    }

    /// The host resolves unsaved changes and seals publication with
    /// `beginShutdownIfPublished` before this irreversible resource shutdown.
    /// The final barrier waits for admitted writes; it does not imply success.
    /// Does not start a never-opened component merely to shut it down.
    public func shutdown() async {
        isShuttingDown = true
        await model?.shutdown()
        LocalStateFile.flushAllPendingWrites()
    }

    public func flushPendingWrites() {
        LocalStateFile.flushAllPendingWrites()
    }

    /// Does not start a component merely to quit it. The status is authoritative
    /// after the write barrier; waiting alone never retries a failed write.
    public func flushPendingPublication() -> LocalStatePublicationStatus? {
        let status = model?.coordinator?.flushPendingPublication()
        model?.refreshStoragePublicationStatus()
        return status
    }

    public func beginShutdownIfPublished() -> LocalStatePublicationStatus? {
        model?.coordinator?.beginShutdownIfPublished()
    }

    @discardableResult
    public func retryStoragePublication(generation: UInt64) -> Bool {
        model?.retryStoragePublication(generation: generation) == true
    }

    @discardableResult
    public func discardStoragePublication(generation: UInt64) async -> Bool {
        await model?.discardStoragePublication(generation: generation) == true
    }
}
