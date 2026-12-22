#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Durable state for the collection, per-video LLM, settings, and
/// package-lifecycle paths. Keys left behind by removed features (the deterministic
/// classifier, audit, content-block policy — now the extension's) are simply never
/// read, and so are never written back; see LegacyStateDecodeTests.
public struct LocalClassifierState: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 10
    /// These are alpha document schemas, not beta product major numbers.
    /// Compatible unversioned/schema-1 forms reconcile once to schema 2.
    public static let minimumSupportedSchemaVersion = 0
    public var schemaVersion: Int
    public var storageMetadata: StorageMetadata?
    public var settings: ClassifierSettings
    public var workspaceCatalog: WorkspaceCatalog
    public var backupConfiguration: LocalBackupConfiguration?
    public var activeModelIdentity: ActiveModelIdentity?
    public var highestAcceptedSignedRelease: PackageReleaseStamp?
    public var signedRollbackIdentities: [ActiveModelIdentity]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        settings: ClassifierSettings = .init(),
        workspaceCatalog: WorkspaceCatalog = .starter(),
        backupConfiguration: LocalBackupConfiguration? = nil,
        activeModelIdentity: ActiveModelIdentity? = nil,
        highestAcceptedSignedRelease: PackageReleaseStamp? = nil,
        signedRollbackIdentities: [ActiveModelIdentity] = []
    ) {
        self.schemaVersion = schemaVersion
        self.storageMetadata = StorageSchemaPolicy(format: "classifier.state", currentSchema: Self.currentSchemaVersion).metadata
        self.settings = settings
        self.workspaceCatalog = workspaceCatalog
        self.backupConfiguration = backupConfiguration
        self.activeModelIdentity = activeModelIdentity
        self.highestAcceptedSignedRelease = highestAcceptedSignedRelease
        self.signedRollbackIdentities = Self.normalizedRollbackIdentities(signedRollbackIdentities)
    }

    private enum RequiredCatalogKeys: String, CodingKey { case videoClassifications, correctionExamples }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, storageMetadata, settings, workspaceCatalog, backupConfiguration
        case activeModelIdentity, highestAcceptedSignedRelease, signedRollbackIdentities
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let storedVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        guard (Self.minimumSupportedSchemaVersion...Self.currentSchemaVersion).contains(storedVersion) else {
            throw LocalStateSchemaError.unsupportedVersion(storedVersion)
        }
        let storedMetadata = try container.decodeIfPresent(StorageMetadata.self, forKey: .storageMetadata)
        if let storedMetadata, storedMetadata.schemaVersion != storedVersion { throw StorageSchemaError.unsupported("inconsistent Classifier schema") }
        let policy = StorageSchemaPolicy(format: "classifier.state", currentSchema: Self.currentSchemaVersion)
        try policy.validate(storedMetadata)
        schemaVersion = Self.currentSchemaVersion
        storageMetadata = policy.metadata
        settings = try container.decodeIfPresent(ClassifierSettings.self, forKey: .settings) ?? .init()
        if storedVersion >= 9 {
            workspaceCatalog = try container.decode(WorkspaceCatalog.self, forKey: .workspaceCatalog)
            let catalog = try container.nestedContainer(keyedBy: RequiredCatalogKeys.self, forKey: .workspaceCatalog)
            guard catalog.contains(.videoClassifications), try !catalog.decodeNil(forKey: .videoClassifications),
                  catalog.contains(.correctionExamples),
                  try !catalog.decodeNil(forKey: .correctionExamples) else {
                throw StorageSchemaError.unsupported("missing classification records")
            }
        } else {
            workspaceCatalog = try container.decodeIfPresent(WorkspaceCatalog.self, forKey: .workspaceCatalog) ?? .starter()
        }
        backupConfiguration = try container.decodeIfPresent(LocalBackupConfiguration.self, forKey: .backupConfiguration)
        activeModelIdentity = (try? container.decodeIfPresent(ActiveModelIdentity.self, forKey: .activeModelIdentity)) ?? nil
        if activeModelIdentity?.isStructurallyValid != true { activeModelIdentity = nil }
        highestAcceptedSignedRelease = (try? container.decodeIfPresent(PackageReleaseStamp.self, forKey: .highestAcceptedSignedRelease)) ?? nil
        signedRollbackIdentities = Self.normalizedRollbackIdentities(
            (try? container.decodeIfPresent([ActiveModelIdentity].self, forKey: .signedRollbackIdentities)) ?? []
        )
    }

    public mutating func rememberSignedIdentityForRollback(_ identity: ActiveModelIdentity, limit: Int = 3) {
        guard identity.kind == .signedPackage else { return }
        signedRollbackIdentities.removeAll { $0 == identity }
        signedRollbackIdentities.insert(identity, at: 0)
        signedRollbackIdentities = Self.normalizedRollbackIdentities(signedRollbackIdentities, limit: limit)
    }

    private static func normalizedRollbackIdentities(
        _ values: [ActiveModelIdentity],
        limit: Int = 3
    ) -> [ActiveModelIdentity] {
        var seen = Set<ActiveModelIdentity>()
        return values.filter {
            $0.kind == .signedPackage && $0.isStructurallyValid && seen.insert($0).inserted
        }.prefix(max(1, limit)).map { $0 }
    }
}

public enum LocalStateSchemaError: Error, Equatable, LocalizedError {
    case unsupportedVersion(Int)

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version):
            return "Classifier storage schema \(version) is unsupported by this build. The saved data has been preserved."
        }
    }
}

public final class LocalStateFile: @unchecked Sendable {
    public let url: URL

    private static let ioQueue = DispatchQueue(label: "com.adamancia.vault.classifier.state-io", qos: .utility)
    private static let lock = NSLock()
    private struct PendingWrite {
        var generation: UInt64
        var state: LocalClassifierState
    }
    private static var nextGeneration: UInt64 = 0
    private static var pending: [String: PendingWrite] = [:]
    private static var scheduled: Set<String> = []
    private static var inFlight: [String: LocalClassifierState] = [:]
    private static var published: [String: LocalClassifierState] = [:]
    private static var publicationStates: [String: LocalStatePublicationStatus] = [:]
    private enum PhysicalNode: Equatable {
        case absent
        case directory
        case file(bytes: Int, sha256: String)
    }
    private struct PhysicalSnapshot: Equatable {
        var nodes: [String: PhysicalNode]
    }
    private static var publishedPhysical: [String: PhysicalSnapshot] = [:]
    private static var physicalProgress: [String: PhysicalSnapshot] = [:]
    private static var unverifiedPhysical: Set<String> = []
    /// Successfully written day-file contents, including partial batch progress.
    /// This lets Retry finish or Discard reverse a failed day/main publication.
    private static var writtenDays: [String: [String: [CollectedPlatformEntry]]] = [:]
    private static var tagReceipts: [String: ClassificationPages.Receipt] = [:]
    private static var publishedDays: [String: [String: [CollectedPlatformEntry]]] = [:]

    public init(url: URL) { self.url = url }

    /// Collected entries live beside the state (owner 2026-09-30: kept for
    /// months, they would make one file rewritten on every save huge):
    /// `collected/<dataset>/<platform>/<yyyy-MM-dd>.json`, by the day an entry
    /// was first seen.
    var collectedDirectory: URL { Self.collectedDirectory(for: url) }

    static func collectedDirectory(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("collected", isDirectory: true)
    }

    public func load(or defaultState: LocalClassifierState = .init()) throws -> LocalClassifierState {
        Self.ioQueue.sync {}
        guard let storedData = try Self.optionalData(at: url) else {
            try ClassificationPages.requireNoOrphanPages(at: url)
            let physical = try? Self.physicalSnapshot(at: url)
            Self.lock.withLock {
                if Self.published[url.path] == nil {
                    Self.published[url.path] = defaultState
                    Self.publishedDays[url.path] = [:]
                    // No main means load did not consume any collected data.
                    // Only a fully absent store can establish an empty proof.
                    let absent = physical?.nodes == ["main": .absent, "collected": .absent]
                    Self.publishedPhysical[url.path] = absent ? physical : nil
                    Self.physicalProgress[url.path] = physical
                    if !absent { Self.unverifiedPhysical.insert(url.path) }
                }
            }
            return defaultState
        }
        let tagReader = ClassificationPages.Reader(url, .load)
        var state = try ClassificationPages.decode(storedData, reader: tagReader)
        let paths = try Self.collectionPaths(for: state)
        try DormantKnowledgeArchive.preserve(from: storedData, beside: url)
        let directory = collectedDirectory
        let manager = FileManager.default
        let physicalBeforeLoad = try? Self.physicalSnapshot(at: url)
        var loadedDayFiles: [String: PhysicalNode] = [:]
        // Entries inside the state file (saved before the split) are not in any
        // day file yet: the first save then writes every day.
        let savedInside = state.workspaceCatalog.datasets.contains { !$0.collectedEntries.isEmpty }
        for index in state.workspaceCatalog.datasets.indices {
            let datasetDirectory = directory.appendingPathComponent(paths[index].dataset, isDirectory: true)
            // Entries still inside the state (saved before the split) stay; the
            // next save moves them out.
            var known = Set(state.workspaceCatalog.datasets[index].collectedEntries.map(\.id))
            for platform in try Self.optionalContents(of: datasetDirectory) where platform.lastPathComponent != ".DS_Store" {
                for day in try manager.contentsOfDirectory(at: platform, includingPropertiesForKeys: nil) where day.pathExtension == "json" {
                    let data = try Data(contentsOf: day)
                    let relative = paths[index].dataset + "/" + platform.lastPathComponent + "/" + day.lastPathComponent
                    loadedDayFiles["collected/" + relative] = Self.physicalFile(data)
                    let entries = try Self.collectedEntries(from: data)
                    for entry in entries where known.insert(entry.id).inserted {
                        state.workspaceCatalog.datasets[index].collectedEntries.append(entry)
                    }
                }
            }
        }
        // Validate entries read from day files too, even during an inline-state
        // import whose cache must remain empty until those entries are written.
        let collected = try Self.collectedDays(of: state)
        let days = savedInside ? [:] : collected
        let physical = try? Self.physicalSnapshot(at: url)
        Self.lock.lock()
        if Self.pending[url.path] == nil {
            Self.tagReceipts[url.path] = tagReader.receipt
            Self.writtenDays[url.path] = days
            Self.publishedDays[url.path] = days
            Self.published[url.path] = state
            // An optional proof is never a default-state/storage-success path.
            // If the file changed during load, Discard must not use a shortcut.
            if physical == physicalBeforeLoad,
               physical?.nodes["main"] == Self.physicalFile(storedData),
               loadedDayFiles.allSatisfy({ physical?.nodes[$0.key] == $0.value }),
               Set(physical?.nodes.keys.filter { $0.hasSuffix(".json") && $0.hasPrefix("collected/") } ?? []) == Set(loadedDayFiles.keys) {
                Self.publishedPhysical[url.path] = physical
                Self.physicalProgress[url.path] = physical
                Self.unverifiedPhysical.remove(url.path)
            } else {
                Self.publishedPhysical[url.path] = nil
                Self.physicalProgress[url.path] = nil
                Self.unverifiedPhysical.insert(url.path)
            }
        }
        Self.lock.unlock()
        // Successful decoding is the only alpha import path. Future formats
        // throw above, before any collected file or state can be rewritten.
        let disk = try JSONSerialization.jsonObject(with: storedData) as? [String: Any]
        if (disk?["schemaVersion"] as? Int) != LocalClassifierState.currentSchemaVersion || disk?["storageMetadata"] == nil { try save(state) }
        return state
    }

    public func save(_ state: LocalClassifierState) throws {
        // Report known refusals to the caller before enqueueing a replacement
        // or retention deletion. The queued writer repeats this fresh check.
        try state.workspaceCatalog.validateClassificationStores()
        _ = try Self.writePlan(for: state, url: url)
        let key = url.path
        let fileURL = url
        Self.lock.lock()
        Self.nextGeneration += 1
        let generation = Self.nextGeneration
        Self.pending[key] = .init(generation: generation, state: state)
        // Further edits replace the retained draft, without repeatedly trying
        // storage that is already known to have failed. Retry is explicit.
        let failure = Self.publicationStates[key].flatMap { $0.phase == .unsaved ? $0.issue : nil }
        Self.publicationStates[key] = .init(generation: generation, phase: failure == nil ? .saving : .unsaved, issue: failure)
        let shouldStart = failure == nil && Self.scheduled.insert(key).inserted
        Self.lock.unlock()
        Self.notifyPublicationChanged(url)
        guard shouldStart else { return }
        Self.ioQueue.async { Self.drainPendingWrites(key: key, url: fileURL) }
    }

    @discardableResult
    public func flushSynchronously() -> LocalStatePublicationStatus? {
        Self.ioQueue.sync {}
        return publicationStatus
    }
    @discardableResult
    public static func flushAllPendingWrites() -> [LocalStatePublicationStatus] {
        ioQueue.sync {}
        return lock.withLock { Array(publicationStates.values) }
    }

    public static let publicationDidChange = Notification.Name("VaultClassifierStatePublicationDidChange")

    public var publicationStatus: LocalStatePublicationStatus? {
        Self.lock.withLock { Self.publicationStates[url.path] }
    }

    var persistedSnapshot: LocalClassifierState? {
        Self.lock.withLock { Self.published[url.path] }
    }

    static func notifyPublicationChanged(_ url: URL) {
        // Never invoke an observer while holding the writer/coordinator lock or
        // synchronously on the IO queue: Discard/flush may be waiting for it.
        DispatchQueue.main.async { NotificationCenter.default.post(name: publicationDidChange, object: url) }
    }

    public func retryPendingPublication(generation: UInt64) -> Bool {
        let key = url.path, fileURL = url
        Self.lock.lock()
        guard let item = Self.pending[key], item.generation == generation,
              Self.publicationStates[key]?.phase == .unsaved, !Self.scheduled.contains(key) else {
            Self.lock.unlock(); return false
        }
        Self.publicationStates[key] = .init(generation: generation, phase: .saving, issue: nil)
        Self.scheduled.insert(key)
        Self.lock.unlock()
        Self.notifyPublicationChanged(url)
        Self.ioQueue.async { Self.drainPendingWrites(key: key, url: fileURL) }
        return true
    }

    func discardPendingPublication(generation: UInt64,
                                   restoring: (LocalClassifierState) throws -> LocalClassifierState) throws -> LocalClassifierState? {
        try Self.ioQueue.sync {
            let baseline: LocalClassifierState? = Self.lock.withLock {
                guard Self.pending[url.path]?.generation == generation,
                      Self.publicationStates[url.path]?.phase == .unsaved else { return nil }
                return Self.published[url.path]
            }
            guard let baseline else { return nil }
            let restored = try restoring(baseline)
            do {
                let physical = try Self.physicalSnapshot(at: url)
                let proofs = Self.lock.withLock { (Self.publishedPhysical[url.path], Self.physicalProgress[url.path]) }
                guard let saved = proofs.0 else {
                    throw LocalStatePublicationError.savedDataUnverified
                }
                if restored == baseline, physical == saved {
                    // Bytes/types/complete namespace (including absence) were
                    // freshly verified. Permissions/immutable flags alone do
                    // not require a replacement of an already intact baseline.
                    Self.lock.withLock {
                        Self.writtenDays[url.path] = Self.publishedDays[url.path] ?? [:]
                        Self.physicalProgress[url.path] = saved
                    }
                } else {
                    guard let progress = proofs.1, physical == progress else {
                        throw LocalStatePublicationError.savedDataUnverified
                    }
                    try Self.writeToDisk(restored, url: url, validateAllDays: true)
                }
            }
            catch {
                Self.lock.withLock {
                    if Self.pending[url.path]?.generation == generation {
                        Self.publicationStates[url.path] = .init(generation: generation, phase: .unsaved,
                            issue: LocalStatePublicationStatus.saveFailureMessage)
                    }
                }
                Self.notifyPublicationChanged(url)
                throw error
            }
            let discarded = Self.lock.withLock { () -> Bool in
                guard Self.pending[url.path]?.generation == generation else { return false }
                Self.pending[url.path] = nil
                Self.publicationStates[url.path] = nil
                return true
            }
            Self.notifyPublicationChanged(url)
            return discarded ? restored : nil
        }
    }

    var retainedModelIdentities: Set<ActiveModelIdentity> {
        Self.lock.withLock {
            Set([Self.published[url.path], Self.pending[url.path]?.state, Self.inFlight[url.path]]
                .compactMap { $0?.activeModelIdentity })
        }
    }

    static func isAbsent(_ error: Error) -> Bool {
        let error = error as NSError
        let noEntry = Int(POSIXErrorCode.ENOENT.rawValue)
        if error.domain == NSPOSIXErrorDomain { return error.code == noEntry }
        guard error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoSuchFileError else { return false }
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        guard let underlying else { return true }
        if underlying.domain == NSPOSIXErrorDomain { return underlying.code == noEntry }
        // swift-corelibs-foundation FoundationErrors.swift wraps Win32's
        // ERROR_FILE_NOT_FOUND(2)/ERROR_PATH_NOT_FOUND(3) in this domain.
        // Other cases, including an unavailable drive, are not absence proof.
        return underlying.domain == "org.swift.Foundation.WindowsError" && [2, 3].contains(underlying.code)
    }

    private static func optionalData(at url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch { if isAbsent(error) { return nil }; throw error }
    }

    private static func optionalContents(of directory: URL) throws -> [URL] {
        do { return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch { if isAbsent(error) { return [] }; throw error }
    }

    private static func physicalFile(_ data: Data) -> PhysicalNode {
        .file(bytes: data.count, sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    /// Complete, read-only namespace proof. Never follows symbolic links and
    /// never treats unreadable/unsupported bytes as an absent/default snapshot.
    /// Called for load and explicit Discard, not for every ordinary autosave.
    private static func physicalSnapshot(at url: URL) throws -> PhysicalSnapshot {
        let manager = FileManager.default
        var nodes: [String: PhysicalNode] = [:]
        func attributes(_ path: URL) throws -> [FileAttributeKey: Any]? {
            do { return try manager.attributesOfItem(atPath: path.path) }
            catch { if isAbsent(error) { return nil }; throw error }
        }
        func identity(_ a: [FileAttributeKey: Any]) -> [String] {
            [.type, .systemNumber, .systemFileNumber, .size, .modificationDate].map { String(describing: a[$0]) }
        }
        func readNode(_ path: URL, key: String, main: Bool = false) throws {
            guard let before = try attributes(path) else { nodes[key] = .absent; return }
            if before[.type] as? FileAttributeType == .typeDirectory, !main {
                nodes[key] = .directory
                let names = try manager.contentsOfDirectory(atPath: path.path).sorted()
                for name in names { try readNode(path.appendingPathComponent(name), key: key + "/" + name) }
                guard names == (try manager.contentsOfDirectory(atPath: path.path).sorted()),
                      let after = try attributes(path), identity(before) == identity(after) else {
                    throw LocalStatePublicationError.savedDataUnverified
                }
            } else {
                guard before[.type] as? FileAttributeType == .typeRegular else {
                    throw LocalStatePublicationError.savedDataUnverified
                }
                let data = try Data(contentsOf: path)
                if main {
                    let state = try ClassificationPages.decode(data, reader: .init(url, .verify))
                    _ = try collectionPaths(for: state)
                } else if path.pathExtension == "json" { _ = try collectedEntries(from: data) }
                guard let after = try attributes(path), identity(before) == identity(after) else {
                    throw LocalStatePublicationError.savedDataUnverified
                }
                nodes[key] = physicalFile(data)
            }
        }
        try readNode(url, key: "main", main: true)
        try readNode(collectedDirectory(for: url), key: "collected")
        return .init(nodes: nodes)
    }

    /// Advance only from our own successful IO. An unobserved external node is
    /// never silently incorporated into the trusted baseline for a no-write Discard.
    private static func recordPhysicalFile(_ data: Data, relative: String, url: URL) {
        let node = physicalFile(data)
        lock.withLock {
            guard physicalProgress[url.path] != nil else { return }
            if relative != "main" {
                var parent = (relative as NSString).deletingLastPathComponent
                while !parent.isEmpty {
                    physicalProgress[url.path]?.nodes[parent] = .directory
                    parent = (parent as NSString).deletingLastPathComponent
                }
            }
            physicalProgress[url.path]?.nodes[relative] = node
        }
    }

    private static func recordPhysicalDirectory(_ relative: String, url: URL) {
        lock.withLock {
            guard physicalProgress[url.path] != nil else { return }
            var directory = relative
            while !directory.isEmpty {
                physicalProgress[url.path]?.nodes[directory] = .directory
                directory = (directory as NSString).deletingLastPathComponent
            }
        }
    }

    private static func validateCollectedDestination(_ url: URL) throws {
        guard let data = try optionalData(at: url) else { return }
        _ = try collectedEntries(from: data)
    }

    private static func collectedEntries(from data: Data) throws -> [CollectedPlatformEntry] {
        let payload = try StorageSchemaPolicy(format: "classifier.collected").payload(from: data)
        let entries = try JSONDecoder().decode([CollectedPlatformEntry].self, from: payload)
        _ = try platformPaths(for: entries)
        return entries
    }

    private static func writePlan(for state: LocalClassifierState, url: URL) throws
        -> (days: [String: [CollectedPlatformEntry]], previous: [String: [CollectedPlatformEntry]]) {
        try validateStateDestination(url)
        let days = try collectedDays(of: state)
        lock.lock()
        let previous = writtenDays[url.path] ?? [:]
        lock.unlock()
        // A case-only rename can write through the old file's alias and then
        // delete that same file as a retired path. Refuse before any write.
        let removed = previous.keys.filter { days[$0] == nil }
        if !removed.isEmpty {
            let added = days.keys.filter { previous[$0] == nil }
            if !added.isEmpty {
                let retiredNames = Set(removed.map(collectionPathKey))
                guard added.allSatisfy({ !retiredNames.contains(collectionPathKey($0)) }) else {
                    throw StorageSchemaError.unsupported("ambiguous Classifier collection path transition")
                }
            }
        }
        let directory = collectedDirectory(for: url)
        // Check all replacements/removals before the first write; a schema
        // header alone does not establish that a payload is safe to replace.
        for relative in Set(days.keys).union(previous.keys) {
            if let entries = days[relative], previous[relative] == entries { continue }
            try validateCollectedDestination(directory.appendingPathComponent(relative))
        }
        return (days, previous)
    }

    private static func validateStateDestination(_ url: URL, verifying previous: ClassificationPages.Receipt? = nil) throws {
        let reader = ClassificationPages.Reader(url, previous == nil ? .header : .verify, previous: previous ?? .init())
        if let data = try optionalData(at: url) {
            let state = try ClassificationPages.decode(data, reader: reader)
            _ = try collectionPaths(for: state)
        }
        if let previous, previous.manifest != reader.receipt.manifest {
            throw LocalStatePublicationError.savedDataUnverified
        }
    }

    private static func drainPendingWrites(key: String, url: URL) {
        while true {
            lock.lock()
            guard let item = pending[key] else {
                scheduled.remove(key)
                lock.unlock()
                return
            }
            inFlight[key] = item.state
            lock.unlock()
            var failure: Error?
            do { try writeToDisk(item.state, url: url) } catch { failure = error }
            lock.lock()
            inFlight[key] = nil
            if pending[key]?.generation == item.generation {
                if failure == nil {
                    pending[key] = nil
                    publicationStates[key] = nil
                } else {
                    publicationStates[key] = .init(generation: item.generation, phase: .unsaved,
                        issue: LocalStatePublicationStatus.saveFailureMessage)
                }
                scheduled.remove(key)
                lock.unlock()
                notifyPublicationChanged(url)
                return // A failed latest generation is retained, never spun.
            }
            lock.unlock() // A newer admitted generation superseded this result.
        }
    }

    private static func writeToDisk(_ state: LocalClassifierState, url: URL, validateAllDays: Bool = false) throws {
        let manager = FileManager.default
        let policy = StorageSchemaPolicy(format: "classifier.state", currentSchema: LocalClassifierState.currentSchemaVersion)
        let (days, previous) = try writePlan(for: state, url: url)
        let oldTags = lock.withLock { tagReceipts[url.path] ?? .init() }
        if try optionalData(at: url) == nil { try ClassificationPages.requireNoOrphanPages(at: url) }
        try validateStateDestination(url, verifying: oldTags)
        if lock.withLock({ physicalProgress[url.path] == nil && !unverifiedPhysical.contains(url.path) }) {
            let physical = try? physicalSnapshot(at: url)
            lock.withLock { if physicalProgress[url.path] == nil { physicalProgress[url.path] = physical } }
        }
        if validateAllDays {
            for relative in Set(days.keys).union(previous.keys) {
                try validateCollectedDestination(collectedDirectory(for: url).appendingPathComponent(relative))
            }
        }
        try VaultPrivateFile.createDirectory(at: url.deletingLastPathComponent(), fileManager: manager)
        // The collected entries go to their day files; the state file holds the rest.
        var slim = state
        slim.schemaVersion = LocalClassifierState.currentSchemaVersion
        slim.storageMetadata = policy.metadata
        for index in slim.workspaceCatalog.datasets.indices { slim.workspaceCatalog.datasets[index].collectedEntries = [] }
        let staging = ClassificationPages.Staging()
        defer { staging.cancel() }
        let newTags = try ClassificationPages.stage(slim.workspaceCatalog.classificationIndex, at: url,
                                                     previous: oldTags, staging: staging)
        let encoder = JSONEncoder()
        encoder.userInfo[.tagPages] = newTags.manifest
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let directory = collectedDirectory(for: url)
        let compact = JSONEncoder()
        for (relative, entries) in days {
            guard previous[relative] != entries else { continue }
            let file = directory.appendingPathComponent(relative)
            try VaultPrivateFile.createDirectory(at: file.deletingLastPathComponent(), fileManager: manager)
            recordPhysicalDirectory("collected/" + (relative as NSString).deletingLastPathComponent, url: url)
            let dayPolicy = StorageSchemaPolicy(format: "classifier.collected")
            try validateCollectedDestination(file)
            let data = try dayPolicy.wrap(compact.encode(entries))
            try data.write(to: file, options: .atomic)
            recordPhysicalFile(data, relative: "collected/" + relative, url: url)
            lock.withLock { writtenDays[url.path, default: [:]][relative] = entries }
            try VaultPrivateFile.restrict(file, fileManager: manager)
        }
        for relative in previous.keys where days[relative] == nil {
            let file = directory.appendingPathComponent(relative)
            if try optionalData(at: file) != nil {
                try validateCollectedDestination(file)
                try manager.removeItem(at: file)
                lock.withLock { writtenDays[url.path]?[relative] = nil }
            }
            lock.withLock { physicalProgress[url.path]?.nodes["collected/" + relative] = nil }
        }
        // Day processing can take time. Refuse a newly unsupported main
        // destination too, and don't advance its cache before persistence.
        let mainData = try encoder.encode(slim)
        try validateStateDestination(url, verifying: oldTags)
        try ClassificationPages.verifyStaged(newTags, previous: oldTags, at: url)
        try mainData.write(to: url, options: .atomic)
        staging.committed()
        lock.withLock { tagReceipts[url.path] = newTags }
        recordPhysicalFile(mainData, relative: "main", url: url)
        try VaultPrivateFile.restrict(url, fileManager: manager)
        lock.lock()
        writtenDays[url.path] = days
        publishedDays[url.path] = days
        published[url.path] = state
        let expectedJSON = Set(days.keys.map { "collected/" + $0 })
        let actualJSON = Set(physicalProgress[url.path]?.nodes.keys.filter { $0.hasPrefix("collected/") && $0.hasSuffix(".json") } ?? [])
        publishedPhysical[url.path] = !unverifiedPhysical.contains(url.path) && expectedJSON == actualJSON ? physicalProgress[url.path] : nil
        lock.unlock()
        ClassificationPages.retire(oldTags, keeping: newTags, at: url)
    }

    /// Collected entries grouped by their day file ("<dataset>/<platform>/<day>.json").
    static func collectedDays(of state: LocalClassifierState) throws -> [String: [CollectedPlatformEntry]] {
        let paths = try collectionPaths(for: state)
        var days: [String: [CollectedPlatformEntry]] = [:]
        var dayNames: [Int64: String] = [:]
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        for (index, dataset) in state.workspaceCatalog.datasets.enumerated() {
            let datasetPart = paths[index].dataset
            for entry in dataset.collectedEntries {
                let dayNumber = entry.firstObservedAtMilliseconds / 86_400_000
                let dayName = dayNames[dayNumber] ?? {
                    let name = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(dayNumber) * 86_400))
                    dayNames[dayNumber] = name
                    return name
                }()
                guard let platformPart = paths[index].platforms[entry.platformID] else {
                    throw StorageSchemaError.unsupported("invalid Classifier collection path")
                }
                days["\(datasetPart)/\(platformPart)/\(dayName).json", default: []].append(entry)
            }
        }
        return days
    }

    /// Preserve established names, but refuse identifiers that collapse path
    /// levels or share a directory on default case-insensitive filesystems.
    /// Validate each distinct platform once, rather than folding every entry.
    private static func collectionPaths(for state: LocalClassifierState) throws
        -> [(dataset: String, platforms: [String: String])] {
        var datasetNames = Set<String>()
        return try state.workspaceCatalog.datasets.map { dataset in
            let part = try checkedPathComponent(dataset.id)
            guard datasetNames.insert(collectionPathKey(part)).inserted else {
                throw StorageSchemaError.unsupported("ambiguous Classifier dataset paths")
            }
            return (part, try platformPaths(for: dataset.collectedEntries))
        }
    }

    private static func platformPaths(for entries: [CollectedPlatformEntry]) throws -> [String: String] {
        var platforms: [String: String] = [:]
        var names = Set<String>()
        for entry in entries where platforms[entry.platformID] == nil {
            let part = try checkedPathComponent(entry.platformID)
            let key = collectionPathKey(part)
            guard key != ".ds_store", names.insert(key).inserted else {
                throw StorageSchemaError.unsupported("ambiguous or reserved Classifier platform paths")
            }
            platforms[entry.platformID] = part
        }
        return platforms
    }

    private static func checkedPathComponent(_ value: String) throws -> String {
        let part = pathComponent(value)
        guard !part.isEmpty, part != ".", part != ".." else {
            throw StorageSchemaError.unsupported("invalid Classifier collection path")
        }
        return part
    }

    private static func collectionPathKey(_ component: String) -> String {
        component.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    static func pathComponent(_ value: String) -> String {
        String(value.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." ? $0 : "_" })
    }
}

public enum PlatformCollectionError: Error, Equatable, LocalizedError, Sendable {
    case disabled(String)
    case missingEntryIdentifier
    case missingCreatorIdentifier
    case missingTitle
    case advertisement

    public var errorDescription: String? {
        switch self {
        case .disabled: return "Collection is not enabled for this platform."
        case .missingEntryIdentifier: return "The platform did not provide a stable entry identifier."
        case .missingCreatorIdentifier: return "The platform did not provide a stable creator identifier."
        case .missingTitle: return "The platform entry does not contain a title."
        case .advertisement: return "Advertisements are not collected."
        }
    }
}

public enum CorrectionSubmissionError: Error, Equatable, LocalizedError, Sendable {
    case invalidClassifierType
    case missingCollectedEntry
    case invalidTagSelection

    public var errorDescription: String? {
        switch self {
        case .invalidClassifierType: return "The Classifier group cannot correct this platform."
        case .missingCollectedEntry: return "The collected content is no longer available."
        case .invalidTagSelection: return "The correction contains a tag that is not eligible for this Classifier group."
        }
    }
}

/// Coordinates collection, per-video on-device LLM classification, settings,
/// backups, and signed taxonomy-package lifecycle.
public final class LocalClassifierCoordinator: @unchecked Sendable {
    let stateFile: LocalStateFile
    let lock = NSLock()
    var activeVerifiedPackage: VerifiedSeedPackage
    var verifiedPackagesForPublication: [ActiveModelIdentity: VerifiedSeedPackage] = [:]
    var state: LocalClassifierState
    let shutdownSignal = ClassifierShutdownSignal()
    var classificationEngine: any ClassificationEngine = UnconfiguredClassificationEngine()
    var cloudEngineResolver: (any CloudClassificationEngineResolving)?
    /// When the collection Keep was last applied (see `collect`).
    var lastCollectionPrune: Int64 = 0
    var onVideoReclassifiedCallback: (@Sendable (String, String, VideoTagsProjection) -> Void)?

    public var isShuttingDown: Bool { shutdownSignal.isRequested }

    /// Serializes shutdown admission against the final classification save.
    public func beginShutdown() {
        lock.withLock {
            shutdownSignal.request()
            onVideoReclassifiedCallback = nil
        }
    }

    public convenience init(
        verifiedPackage: VerifiedSeedPackage,
        stateFile: LocalStateFile
    ) throws {
        try self.init(
            verifiedPackage: verifiedPackage,
            activeManifest: nil,
            stateFile: stateFile
        )
    }

    public convenience init(
        verifiedModelPackage: VerifiedModelPackage,
        stateFile: LocalStateFile
    ) throws {
        try self.init(
            verifiedPackage: verifiedModelPackage.seedPackage,
            activeManifest: verifiedModelPackage.manifest,
            stateFile: stateFile
        )
    }

    public convenience init(
        lifecycle: LocalPackageLifecycle,
        fallbackVerifiedSeedPackage: VerifiedSeedPackage,
        stateFile: LocalStateFile
    ) throws {
        if let active = try lifecycle.activePackage() {
            try self.init(verifiedModelPackage: active, stateFile: stateFile)
        } else {
            try self.init(verifiedPackage: fallbackVerifiedSeedPackage, stateFile: stateFile)
        }
    }

    private init(
        verifiedPackage: VerifiedSeedPackage,
        activeManifest: ModelPackageManifest?,
        stateFile: LocalStateFile
    ) throws {
        let identity = activeManifest.map {
            ActiveModelIdentity(
                kind: .signedPackage,
                packageID: $0.packageID,
                taxonomyVersion: $0.taxonomyVersion,
                modelVersion: $0.modelVersion,
                seedChecksum: nil,
                releaseSequence: $0.releaseSequence,
                payloadSHA256: $0.payloadSHA256
            )
        } ?? ActiveModelIdentity(seed: verifiedPackage)
        guard identity.isStructurallyValid else { throw PackageManifestValidationError.storedPackageMismatch }

        var loaded = try stateFile.load()
        let original = loaded
        loaded.workspaceCatalog.reconcileClassifierTypes()
        loaded.workspaceCatalog.pruneCollectedEntries()
        try loaded.workspaceCatalog.validate()
        loaded.activeModelIdentity = identity

        if let activeManifest {
            let stamp = PackageReleaseStamp(manifest: activeManifest)
            if let highWater = loaded.highestAcceptedSignedRelease,
               stamp != highWater,
               !stamp.isStrictlyNewer(than: highWater),
               !loaded.signedRollbackIdentities.contains(identity) {
                throw PackageManifestValidationError.nonMonotonicUpdate(current: highWater, candidate: stamp)
            }
            if loaded.highestAcceptedSignedRelease.map({ stamp.isStrictlyNewer(than: $0) }) ?? true {
                loaded.highestAcceptedSignedRelease = stamp
            }
            loaded.rememberSignedIdentityForRollback(identity)
        }

        if loaded != original { try stateFile.save(loaded) }
        self.stateFile = stateFile
        self.activeVerifiedPackage = verifiedPackage
        self.verifiedPackagesForPublication[identity] = verifiedPackage
        self.state = loaded

    }


    public func setClassificationEngine(_ llm: any ClassificationEngine) {
        lock.lock()
        defer { lock.unlock() }
        classificationEngine = llm
    }

    public func setCloudEngineResolver(_ resolver: (any CloudClassificationEngineResolving)?) {
        lock.withLock { cloudEngineResolver = resolver }
    }

    public func setOnVideoReclassified(
        _ callback: (@Sendable (String, String, VideoTagsProjection) -> Void)?
    ) {
        lock.withLock { onVideoReclassifiedCallback = callback }
    }

    /// Every tag id defined across the user's classifier trees — the id space a
    /// content-block policy actually acts on (the classifier emits these), so
    /// policy validation must accept them alongside the seed taxonomy.

    enum SignedActivationDisposition { case forward, explicitRollback }

    public func snapshot() -> LocalClassifierState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }
}
