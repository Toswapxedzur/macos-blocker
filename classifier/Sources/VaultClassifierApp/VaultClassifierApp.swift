import Foundation
#if canImport(AppKit)
import AppKit
#endif
#if canImport(Combine)
import Combine
#endif
import VaultClassifierCore
import VaultClassifierResearch
import VaultClassifierBridge

struct FailedCloudClassification: Codable {
    struct ModelRepair: Codable, Equatable {
        var classifierTypeID: String
        var modelVersion: String
    }
    var platform: String
    var item: NativeVideoTagsBatchItem
    var code: NativeVideoTagsFailureCode
    /// Preserve an actionable waiting label until the next admission.
    var showsRecoveryReason: Bool { code == .limitReached || code == .accessDenied }
    /// Explicit Retry or a completed malformed answer permits one attempt on
    /// a later appearance. Missing flags from older files remain conservative.
    var retryWhenSeen: Bool? = nil
    /// Proof that the last attempt did not reach the model.
    var retryWithoutDispatch: Bool? = nil
    /// Independent of dispatch accounting. Nil identifies pre-40 records.
    var retryMissingAnswer: Bool? = nil
    /// A pre-inference rejection or a local hold for that rejection needs
    /// explicit repair. It is never eligible for timer-driven replay.
    var deniedBeforeInference: Bool? = nil
    /// A model-selection repair permits reappearance only under that group's
    /// repaired configuration. Discard/restart must not arm its old model.
    var retryModelRepair: ModelRepair? = nil
    // Only the count survives a restart. A weaker cached answer cannot
    // settle a failed request that included more photos.
    var savedImageCount: Int? = nil
    var requiredImageCount: Int { item.imageJPEGs?.count ?? savedImageCount ?? 0 }
}

/// Keeps failed decisions distinct from a valid empty model answer after an
/// ordinary restart. The file contains bounded public-entry evidence, never
/// credentials or provider response bodies.
@MainActor
final class ClassificationFailureStore {
    private struct Snapshot: Codable {
        var version: Int
        var failures: [FailedCloudClassification]
    }
    private let fileURL: URL
    private let schema = StorageSchemaPolicy(format: "classifier.tagging-failures")
    private let maximumBytes = 256 * 1024 * 1024

    init(fileURL: URL) { self.fileURL = fileURL }

    func load(coordinator: LocalClassifierCoordinator) -> [String: FailedCloudClassification] {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size]) as? NSNumber,
              size.intValue <= maximumBytes,
              let data = try? Data(contentsOf: fileURL),
              let payload = try? schema.payload(from: data),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: payload),
              snapshot.version == 1 else { return [:] }
        var result: [String: FailedCloudClassification] = [:]
        guard !snapshot.failures.isEmpty else { return result }
        let candidates = CacheCandidates(coordinator)
        for failure in snapshot.failures {
            let request = NativeVideoTagsBatchRequest(platformID: failure.platform, items: [failure.item])
            guard (try? request.validate()) != nil else { continue }
            guard coordinator.hasClassifierTypes(platformID: failure.platform) else { continue }
            let item = failure.item
            let key = VaultClassifierViewModel.inFlightKey(failure.platform, item.entryID)
            if candidates.mayMatch(key, failure) {
                let input = item.classificationInput
                guard coordinator.cachedVideoTags(platformID: failure.platform, entryID: item.entryID,
                    input: input, minimumImageCount: failure.requiredImageCount) == nil else { continue }
            }
            result[key] = failure
        }
        if result.count != snapshot.failures.count { try? save(result) }
        return result
    }

    // A save can notify the UI several times. Don't scan all retained rows
    // for each failed video. This short-lived index only rules out misses.
    // All possible matches still go through the coordinator's current checks.
    @MainActor
    struct CacheCandidates {
        private var rows: [String: [VideoClassification]] = [:]
        private var creatorNames: [String: String] = [:]

        init(_ coordinator: LocalClassifierCoordinator) {
            let catalog = coordinator.snapshot().workspaceCatalog
            for row in catalog.videoClassifications {
                let key = VaultClassifierViewModel.inFlightKey(row.platformID, row.entryID)
                rows[key, default: []].append(row)
            }
            // Match collectedEntry's first dataset/entry ordering.
            for dataset in catalog.datasets {
                for entry in dataset.collectedEntries {
                    let key = VaultClassifierViewModel.inFlightKey(entry.platformID, entry.entryID)
                    if rows[key] != nil, creatorNames[key] == nil { creatorNames[key] = entry.creatorName }
                }
            }
        }

        func mayMatch(_ key: String, _ failure: FailedCloudClassification) -> Bool {
            let item = failure.item
            guard let matches = rows[key] else { return false }
            if matches.contains(where: { $0.source == .humanCorrected }) { return true }
            let fingerprint = CloudClassificationCurrency.input(title: item.title, summary: item.summary,
                text: item.text, creatorID: item.creatorID, creatorName: creatorNames[key])
            return matches.contains {
                CloudClassificationCurrency.matches($0.inputFingerprint, textFingerprint: fingerprint,
                    imageCount: failure.requiredImageCount)
            }
        }
    }

    func save(_ failures: [String: FailedCloudClassification]) throws {
        // A retry must take any images from a fresh browser observation.
        // Do not save photos, even on interrupted or rejected classifications.
        let metadata = failures.values.map { failure -> FailedCloudClassification in
            var copy = failure
            if let count = copy.item.imageJPEGs?.count { copy.savedImageCount = count }
            copy.item.imageJPEGs = nil
            return copy
        }
        let snapshot = Snapshot(version: 1, failures: metadata.sorted {
            VaultClassifierViewModel.inFlightKey($0.platform, $0.item.entryID)
                < VaultClassifierViewModel.inFlightKey($1.platform, $1.item.entryID)
        })
        let data = try schema.wrap(JSONEncoder().encode(snapshot))
        guard data.count <= maximumBytes else { throw StorageSchemaError.unsupported("tagging failure file is too large") }
        try VaultPrivateFile.createDirectory(at: fileURL.deletingLastPathComponent())
        try schema.checkDestination(fileURL)
        try data.write(to: fileURL, options: .atomic)
        try VaultPrivateFile.restrict(fileURL)
    }
}

@MainActor
final class VaultClassifierViewModel: ObservableObject {
    /// A group's concrete dial positions and house rules from the web form.
    struct ClassifierTypeTaggingWebInput: Equatable {
        var typeID: String
        var settings: TaggingSettings
    }
    enum Workspace: String, CaseIterable, Identifiable, Hashable {
        case browserBridge

        var id: String { rawValue }
    }

    @Published var workspace: Workspace = .browserBridge
    @Published var issue: String?
    @Published var storagePublicationStatus: LocalStatePublicationStatus?
    @Published var storageActionIssue: String?
    var storageActionIssueGeneration: UInt64?
    var storagePublicationObserver: NSObjectProtocol?
    var onStorageStateChange: (() -> Void)?
    var clientSettingsTask: Task<Void, Never>?
    var clientSettingsRevision: UInt64 = 0
    var clientSettingsWakePending = false
    @Published var localState: LocalClassifierState?
    @Published var backupOwnerCode = ""
    @Published var backupDirectory = ""
    @Published var backupEnabled = false
    @Published var hasBackupOwnerCode: Bool?
    @Published var backupOwnerCodeIssue: String?
    var backupOwnerCodeAccess = BackupOwnerCodeAccess.live
    @Published var backupUnlocked = false
    @Published var backupNotice: String?
    /// Web actions normally receive a synchronous state refresh. Native sheets
    /// complete later, so they explicitly use this bounded local callback.
    var onWebStateChange: (() -> Void)?

    private(set) var isShuttingDown = false
    var chatGPTClient: ChatGPTAccountClient?
    var apiKeyClassificationClient: APIKeyClassificationClient?
    var apiKeyClassificationStatus: APIKeyClassificationStatus?
    @Published var chatGPTStatus = ChatGPTAccountStatus()
    var failedCloudClassifications: [String: FailedCloudClassification] = [:]
    var classificationFailureStore: ClassificationFailureStore?
    var pendingCloudClassifications: [String: PendingCloudClassification] = [:]
    var queuedClassificationContexts: [String: ClassificationRecoveryContext] = [:]
    var latestCloudClassificationContexts: [String: ClassificationRecoveryContext] = [:]
    var activeClassificationTasks: [String: Task<VideoTagsProjection?, Never>] = [:]
    var classificationRecoveryTask: Task<Void, Never>?
    var classificationRecoveryDeadline: Date?
    var classificationRecoveryTimerID = UUID()
    var classificationIssueOwner: (key: String, message: String)?
    private var shutdownTask: Task<Void, Never>?

    func shutdown() async {
        if let shutdownTask { await shutdownTask.value; return }
        isShuttingDown = true
        stopPendingClassificationRecovery()
        let activeClassifications = Array(activeClassificationTasks.values)
        activeClassifications.forEach { $0.cancel() }
        onWebStateChange = nil
        sharedHubClient?.onRequest = nil
        sharedHubClient?.onStateChange = nil
        sharedHubClient?.disconnect()
        coordinator?.beginShutdown()
        let task = Task { [self] in
            let closeCloud = Task { await chatGPTClient?.shutdown(); await apiKeyClassificationClient?.shutdown() }
            await classificationCoalescer.shutdown()
            for active in activeClassifications { _ = await active.value }
            await closeCloud.value
            coordinator?.setCloudEngineResolver(nil)
            inFlightVideoClassifications.removeAll(); latestCloudClassificationInputs.removeAll()
            queuedClassificationContexts.removeAll()
            latestCloudClassificationContexts.removeAll()
            activeClassificationTasks.removeAll()
            LocalStateFile.flushAllPendingWrites()
        }
        shutdownTask = task
        await task.value
    }

    var coordinator: LocalClassifierCoordinator?
    var sharedHubClient: (any SharedHubConnection)?
    var collectionDiagnostics: CollectionDiagnosticsStore?
    var providerModelCatalogStore: ProviderModelCatalogStore?
    private(set) var sourceIconCache: SourceIconCache?
    var testingProviderProfileIDs = Set<String>()
    var successfulProviderTestProfileIDs = Set<String>()
    /// Model identifiers and model-list capability signals come from explicit
    /// provider Probes. They are retained without credentials or request data.
    var providerModelCatalogs = [String: [ProviderModelCatalogEntry]]()
    var providerModelCatalogErrors = [String: String]()
    var loadingProviderModelProfileIDs = Set<String>()

    init() {
        do {
            let vaultDirectory = try VaultClassifierDirectory.prepare()
            let package = try SeedPackageLoader.bundled()
            let collectionDiagnostics = CollectionDiagnosticsStore(fileURL: vaultDirectory.appendingPathComponent("collection-diagnostics.json"))
            self.collectionDiagnostics = collectionDiagnostics
            self.sourceIconCache = SourceIconCache(
                directory: vaultDirectory.appendingPathComponent("source-icons", isDirectory: true),
                retiredDirectory: vaultDirectory.appendingPathComponent("creator-avatars", isDirectory: true)
            )
            collectionDiagnostics.record(event: "app-started", outcome: "ready")
            let coordinator = try LocalClassifierCoordinator(verifiedPackage: package, stateFile: LocalStateFile(url: vaultDirectory.appendingPathComponent("state.json")))
            self.coordinator = coordinator
            self.localState = coordinator.snapshot()
            installStorageObservation()
            let providerModelCatalogStore = ProviderModelCatalogStore(fileURL: vaultDirectory.appendingPathComponent("provider-model-catalogs.json"))
            self.providerModelCatalogStore = providerModelCatalogStore
            self.providerModelCatalogs = providerModelCatalogStore.load(allowedProfileIDs: llmProviderProfileIDs())
            let failureStore = ClassificationFailureStore(fileURL: vaultDirectory.appendingPathComponent("classification-failures.json"))
            self.classificationFailureStore = failureStore
            self.failedCloudClassifications = failureStore.load(coordinator: coordinator)
            loadBackupConfiguration(from: coordinator.snapshot().backupConfiguration)
            refreshBackupOwnerCodeStatus(reportIssue: false)
            let sharedHubClient = SharedHubClient()
            self.sharedHubClient = sharedHubClient
            VaultDevLog.shared.log("app", "launch", ["hub": SharedBrowserBridgeProtocol.address])
            sharedHubClient.onRequest = { [weak self] request in
                self?.handleSharedHubRequest(request) ?? .failure("classifier-unavailable")
            }
            sharedHubClient.onStateChange = { [weak self, weak sharedHubClient] in
                guard let self else { return }
                let hubError = sharedHubClient?.error ?? ""
                self.collectionDiagnostics?.record(
                    event: "hub-state",
                    detail: hubError.isEmpty ? nil : hubError,
                    outcome: sharedHubClient?.state.rawValue ?? "off"
                )
                // Hub connection state is not part of the web snapshot, so a
                // state change would push a byte-identical payload and force a
                // wasteful full re-render. Record the diagnostic only.
            }
            sharedHubClient.connect()
            installChatGPT(directory: vaultDirectory, coordinator: coordinator)
        } catch {
            issue = error.localizedDescription
        }
    }

    /// Hermetic construction for tests (CLASSIFIER-INDEPENDENCE §7, Phase 5):
    /// every file lives under `vaultDirectory`, and nothing touches the real
    /// app-support directory, the Keychain, the local hub, the GGUF engine, the
    /// network or the startup migrations. The coordinator runs on the stub LLM,
    /// so `webSnapshot()` / `performWebAction` can be characterised exactly.
    init(headlessVaultDirectory vaultDirectory: URL, backupOwnerCodeAccess: BackupOwnerCodeAccess = .unavailable) throws {
        self.backupOwnerCodeAccess = backupOwnerCodeAccess
        let package = try SeedPackageLoader.bundled()
        let collectionDiagnostics = CollectionDiagnosticsStore(fileURL: vaultDirectory.appendingPathComponent("collection-diagnostics.json"))
        self.collectionDiagnostics = collectionDiagnostics
        self.sourceIconCache = SourceIconCache(
            directory: vaultDirectory.appendingPathComponent("source-icons", isDirectory: true),
            retiredDirectory: vaultDirectory.appendingPathComponent("creator-avatars", isDirectory: true)
        )
        let coordinator = try LocalClassifierCoordinator(verifiedPackage: package, stateFile: LocalStateFile(url: vaultDirectory.appendingPathComponent("state.json")))
        self.coordinator = coordinator
        self.localState = coordinator.snapshot()
        installStorageObservation()
        let providerModelCatalogStore = ProviderModelCatalogStore(fileURL: vaultDirectory.appendingPathComponent("provider-model-catalogs.json"))
        self.providerModelCatalogStore = providerModelCatalogStore
        self.providerModelCatalogs = providerModelCatalogStore.load(allowedProfileIDs: llmProviderProfileIDs())
        let failureStore = ClassificationFailureStore(fileURL: vaultDirectory.appendingPathComponent("classification-failures.json"))
        self.classificationFailureStore = failureStore
        self.failedCloudClassifications = failureStore.load(coordinator: coordinator)
        loadBackupConfiguration(from: coordinator.snapshot().backupConfiguration)
        refreshBackupOwnerCodeStatus(reportIssue: false)
    }

    deinit {
        if let storagePublicationObserver { NotificationCenter.default.removeObserver(storagePublicationObserver) }
    }

    @discardableResult
    func persistFailedClassifications() -> Bool {
        do { try classificationFailureStore?.save(failedCloudClassifications); return true }
        catch { issue = error.localizedDescription; onWebStateChange?(); return false }
    }

    // Dev-only instrumentation, routed into the unified VaultDevLog file.
    static let perfEnabled = VaultDevLog.shared.isEnabled
    /// Classifications currently running, keyed by platform + entryID. Repeated
    /// pending requests for a video already on the serial LLM queue must not
    /// enqueue duplicate work — without this, every provisional re-request
    /// multiplied the queue and starved the tail of the viewport.
    var inFlightVideoClassifications = Set<String>()
    var latestCloudClassificationInputs: [String: NativeVideoTagsBatchItem] = [:]

    /// The coalescing queue at the engine boundary (see ClassificationCoalescer):
    /// requests that arrive while the engine is busy wait in the queue. Each
    /// drain pass runs bounded concurrent item requests and publishes their results
    /// independently. When idle, the first arrival waits a short window so
    /// the rest of the screen can join the queue before work starts.
    lazy var classificationCoalescer: ClassificationCoalescer<NativeVideoTagsBatchItem> = {
        let coalescer = ClassificationCoalescer<NativeVideoTagsBatchItem>(
            chunkSize: Int.max,
            arrivalWindowNanoseconds: Self.classificationArrivalWindowNanoseconds
        ) { [weak self] platformID, chunk in
            await self?.classifyChunk(platformID: platformID, chunk)
        }
        coalescer.onIdle = { [weak self] in self?.onWebStateChange?() }
        return coalescer
    }()

    /// Queue background classification for videos with no cached decision,
    /// skipping any already in flight. Each completed video is broadcast through
    /// the hub so provisional pills resolve the moment the result exists,
    /// instead of waiting for the extension's next poll.
    /// How long an idle engine waits for the rest of a screenful before it
    /// starts (a lone video pays this in full). `VAULT_ARRIVAL_WINDOW_MS`
    /// overrides it for latency measurements.
    static let classificationArrivalWindowNanoseconds: UInt64 = {
        let override = ProcessInfo.processInfo.environment["VAULT_ARRIVAL_WINDOW_MS"].flatMap(UInt64.init)
        return (override ?? 75) * 1_000_000
    }()

    /// Dev-only pipeline test mode (`ADAMANCIA_VAULT_TAG_TEST=creator-echo`):
    /// every video-tags request is answered instantly with one tag named after
    /// the video's creator, bypassing the decision cache and LLM classification
    /// entirely. This isolates the extension→hub→app→pill path from model
    /// latency and never activates outside the development environment.
    static let creatorEchoTestMode = VaultRuntimeEnvironment.current == .development
        && ProcessInfo.processInfo.environment["ADAMANCIA_VAULT_TAG_TEST"] == "creator-echo"

    /// `acceptedTags` drops pairs without readable light and dark variants.
    /// Find a neutral test pair with the same validator. Computed once, lazily.
    static let creatorEchoColors: (light: String, dark: String) = {
        for dark in stride(from: 20, through: 140, by: 2) {
            let darkHex = String(format: "#%02X%02X%02X", dark, dark, dark)
            for light in 150...250 {
                let lightHex = String(format: "#%02X%02X%02X", light, light, light)
                if TagColorAssignment.isValidThemePair(lightHex: lightHex, darkHex: darkHex) {
                    return (lightHex, darkHex)
                }
            }
        }
        return ("#E5E7EB", "#3F3F46")
    }()

    func refreshLocalState() {
        let previous = localState
        localState = coordinator?.snapshot()
        reconcileProviderModelCatalogs()
        reconcilePendingClassifications()
        if Self.browserStateChanged(from: previous, to: localState) {
            sharedHubClient?.broadcast(operation: SharedBrowserBridgeOperation.classifierStateUpdatedBroadcast, body: [:] as [String: String])
        }
    }

    // Refresh browser projections and covers without invalidating stored decisions.
    static func browserStateChanged(from previous: LocalClassifierState?, to current: LocalClassifierState?) -> Bool {
        let activation: (LocalClassifierState?) -> [String] = { state in
            (state?.workspaceCatalog.classifierTypes ?? []).map {
                "\($0.id):\($0.treeID):\($0.treeRevision):\($0.isPaused):\($0.applicablePlatformIDs.joined(separator: ",")):\($0.classificationProvider.rawValue):\($0.cloudModelVersion)"
            }.sorted()
        }
        let recording: (LocalClassifierState?) -> [String] = { state in
            (state?.workspaceCatalog.bindings ?? []).filter(\.collectionEnabled).map(\.id).sorted()
        }
        let taxonomy: (LocalClassifierState?) -> [TagTreeAsset] = { state in
            (state?.workspaceCatalog.trees ?? []).map { tree in
                var tree = tree
                tree.updatedAtMilliseconds = 0
                tree.nodes = tree.nodes.map { node in
                    var node = node
                    node.positionX = nil
                    node.positionY = nil
                    return node
                }
                return tree
            }
        }
        return previous?.settings.classificationEnabled != current?.settings.classificationEnabled
            || activation(previous) != activation(current)
            || recording(previous) != recording(current)
            || taxonomy(previous) != taxonomy(current)
    }

    struct ProviderResponseParseFailure: LocalizedError {
        let underlyingError: Error
        let statusCode: Int
        let responseShape: String
        let usage: ProviderTestUsage

        init(
            underlyingError: Error,
            statusCode: Int,
            responseShape: String,
            usage: ProviderTestUsage = .init(tokenCount: nil)
        ) {
            self.underlyingError = underlyingError
            self.statusCode = statusCode
            self.responseShape = responseShape
            self.usage = usage
        }

        var errorDescription: String? { underlyingError.localizedDescription }
    }

}

enum AppInputError: Error, LocalizedError {
    case invalidNumber(String)
    case invalidNonnegativeNumber(String)
    case invalidDecimal(String)
    case backupLocked

    var errorDescription: String? {
        switch self {
        case .invalidNumber(let label): return "\(label) must be a positive whole number."
        case .invalidNonnegativeNumber(let label): return "\(label) must be a whole number of 0 or more."
        case .invalidDecimal(let label): return "\(label) must be a positive number."
        case .backupLocked: return "Enter the local backup owner code before changing backup mode."
        }
    }
}

enum WebBridgeInputError: Error, LocalizedError {
    case missingValue(String)
    case exceedsLimit(String, Int)
    case invalidChoice(String)

    private static func label(for field: String) -> String {
        let labels = [
            "name": "the name", "houseRules": "tagging instructions",
            "minimumConfidence": "minimum tag confidence",
            "videoThumbnails": "video thumbnails", "postImages": "post images",
            "otherImages": "other content images", "postWordLimit": "the post word limit (1–1000)",
            "researchMode": "research for this group",
            "typeID": "the Classifier group",
            "treeID": "the tag tree", "nodeID": "the tag", "parentID": "the parent tag",
            "profileID": "the provider", "platformID": "the platform", "platformIDs": "platforms",
            "llmProfileID": "the research provider", "llmModelIdentifier": "the research model",
            "research providers and model": "the research provider and model",
            "grounding-capable provider": "a research provider with built-in web search",
            "modelIdentifier": "the model", "testModelIdentifier": "the test model",
            "credential": "provider credentials", "customEndpoint": "the endpoint",
            "meaning": "the description", "subject": "the subject", "creator": "the content source",
            "collection platform": "the platform", "collection keep": "history retention",
            "directory": "the folder", "ownerCode": "the backup owner code",
            "canvas coordinate": "the tag position", "action": "this action",
        ]
        return labels[field] ?? "this setting"
    }

    var errorDescription: String? {
        switch self {
        case .missingValue(let field): return "Check \(Self.label(for: field)) and try again."
        case .exceedsLimit(let field, let limit): return "Use at most \(limit) characters for \(Self.label(for: field))."
        case .invalidChoice(let field): return "Choose a supported value for \(Self.label(for: field))."
        }
    }
}
