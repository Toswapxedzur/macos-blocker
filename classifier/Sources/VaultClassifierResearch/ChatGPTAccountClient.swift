import Foundation
import VaultClassifierCore
#if canImport(Darwin)
import Darwin
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

public struct ChatGPTAccountStatus: Sendable {
    public init() {}
    public var accountID: String = ""
    public var email: String = ""
    public var connected = false
    public var planUsageEnabled = false
    public var signingIn = false
    public var models: [ChatGPTPlanProtocol.Model] = []
    public var requestsToday = 0
    public var needsRetry = false
    public var lastInteractiveSignIn: UUID?
    public var needsWelcome = false
    public var issue: String?
    public var recoveryAt: Date?
    public var lastProviderFailure: ChatGPTProviderFailure?
    public var lastProviderFailureAt: Date?
}

/// Carries only whether this classification reached the model transport.
/// A failed HTTP response does not prove zero plan usage. Only undispatched
/// work is eligible for continuous recovery without another appearance.
public struct ChatGPTClassificationFailure: Error, LocalizedError, @unchecked Sendable {
    public let underlying: any Error
    public let dispatched: Bool
    public let retryAt: Date?
    public init(underlying: any Error, dispatched: Bool, retryAt: Date? = nil) {
        self.underlying = (underlying as? ChatGPTRecoveryPending)?.underlying ?? underlying
        self.dispatched = dispatched
        self.retryAt = retryAt ?? (underlying as? ChatGPTRecoveryPending)?.retryAt
    }
    public var errorDescription: String? { underlying.localizedDescription }

    /// Only classification requests use this policy. Dispatch still counts
    /// against the daily budget even when no answer arrives.
    public var missingAnswer: Bool {
        if let provider = underlying as? ChatGPTProviderFailure {
            return !provider.receivedOutput && [.serviceUnavailable, .rateLimited, .usageLimit].contains(provider.kind)
        }
        return TaggingRetry.isTransient(underlying) || (underlying as? ChatGPTPlanError) == .incompleteStream
    }
    /// A cancelled admission can retain zero-dispatch proof without becoming a
    /// tagging error. Callers must settle it as cancellation, not record failure.
    public var isCancellation: Bool { underlying is CancellationError }
}

private struct ChatGPTCredential: Codable, Sendable, CustomStringConvertible {
    var schemaVersion: Int
    var clientID: String; var subject: String; var email: String?
    var accessToken: String; var refreshToken: String; var idToken: String
    var scopes: [String]; var expiresAt: Date; var earliestRefreshAt: Date?
    var accountID: String {
        ChatGPTOAuth.base64URL(Data(SHA256.hash(data: Data((clientID + "\n" + subject).utf8))))
    }
    var description: String { "ChatGPT credentials (redacted)" }
}

private struct ChatGPTAccountUsage: Codable {
    struct AdmissionHold: Codable {
        var needsRepair: Bool
        var until: Date?
        var waitStatus: Int? = nil
        var waitCode: String? = nil

        var reason: ChatGPTProviderFailure {
            var value = ChatGPTProviderFailure(statusCode: waitStatus ?? 403, code: waitCode, retryAfter: until)
            value.deniedBeforeInference = waitStatus == nil
            return value
        }
    }
    var schemaVersion: Int
    var day: String
    var requests: Int
    // Optional in v1. Keyed by the same opaque local account ID as welcome.json.
    // Commit the hold and the corrected count together, independently of diagnostics.
    var admissionHolds: [String: AdmissionHold]? = nil
}
private struct ChatGPTAccountWelcome: Codable { let schemaVersion: Int; let accounts: Set<String> }

/// A separate private store; no credential is part of LocalClassifierState.
/// macOS uses 0700/0600, Windows additionally encrypts with current-user DPAPI.
private final class ChatGPTAccountStore: @unchecked Sendable {
    private enum Snapshot: Equatable { case missing, bytes(Data) }
    private static let lock = NSLock()
    private static let maximumBytes = 262144
    private var snapshots: [String: Snapshot] = [:]
    let directory: URL
    init(directory: URL) { self.directory = directory }

    func read(_ name: String) throws -> Data? {
        try coordinated {
            let data = try readCurrent(name)
            snapshots[name] = data.map(Snapshot.bytes) ?? .missing
            return data
        }
    }

    func write(_ data: Data, name: String) throws {
        try coordinated {
            try Self.validate(data, name: name)
            let current = try readCurrent(name)
            let actual = current.map(Snapshot.bytes) ?? .missing
            if let expected = snapshots[name], expected != actual {
                throw StorageSchemaError.unsupported("ChatGPT \(name) changed since loading")
            }
            let target = directory.appendingPathComponent(name)
            #if os(Windows)
            try VaultPrivateFile.protectedData(data).write(to: target, options: .atomic)
            #else
            try data.write(to: target, options: .atomic)
            #endif
            try VaultPrivateFile.restrict(target)
            snapshots[name] = .bytes(data)
        }
    }

    func delete(_ name: String) throws {
        // Disconnect is explicit user-chosen deletion, including an unsupported
        // credential document. It must not become an implicit migration/reset.
        try coordinated {
            let target = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            snapshots[name] = .missing
        }
    }

    private func coordinated<T>(_ operation: () throws -> T) throws -> T {
        Self.lock.lock(); defer { Self.lock.unlock() }
        if let attributes = try attributes(at: directory) {
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw StorageSchemaError.unsupported("ChatGPT account directory")
            }
        } else { try VaultPrivateFile.createDirectory(at: directory) }
        try VaultPrivateFile.restrict(directory, directory: true)
        #if canImport(Darwin)
        let descriptor = open(directory.appendingPathComponent(".account-store.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw StorageSchemaError.unsupported("ChatGPT account lock unavailable") }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw StorageSchemaError.unsupported("ChatGPT account lock unavailable") }
        defer { flock(descriptor, LOCK_UN) }
        #endif
        // The lock coordinates this store's writers; it cannot prevent an
        // arbitrary process from mutating files without honoring the lock.
        return try operation()
    }

    private func attributes(at url: URL) throws -> [FileAttributeKey: Any]? {
        do { return try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) { return nil }
    }

    private func readCurrent(_ name: String) throws -> Data? {
        do {
            let target = directory.appendingPathComponent(name)
            guard let attributes = try attributes(at: target) else { return nil }
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber, size.intValue <= Self.maximumBytes else {
                throw StorageSchemaError.unsupported("ChatGPT \(name)")
            }
            let handle = try FileHandle(forReadingFrom: target)
            defer { try? handle.close() }
            let stored = try handle.read(upToCount: Self.maximumBytes + 1) ?? Data()
            guard stored.count <= Self.maximumBytes else { throw StorageSchemaError.unsupported("ChatGPT \(name)") }
            #if os(Windows)
            let data = try VaultPrivateFile.protectedData(stored, decrypt: true)
            #else
            let data = stored
            #endif
            try Self.validate(data, name: name)
            return data
        } catch {
            throw StorageSchemaError.unsupported("invalid or unreadable ChatGPT \(name)")
        }
    }

    private static func validate(_ data: Data, name: String) throws {
        do {
            guard data.count <= maximumBytes else { throw StorageSchemaError.unsupported("ChatGPT \(name)") }
            let decoder = JSONDecoder()
            switch name {
            case "account.json":
                let value = try decoder.decode(ChatGPTCredential.self, from: data)
                guard value.schemaVersion == 1, !value.clientID.isEmpty, !value.subject.isEmpty,
                      !value.accessToken.isEmpty, !value.refreshToken.isEmpty, !value.idToken.isEmpty,
                      value.expiresAt.timeIntervalSinceReferenceDate.isFinite,
                      value.earliestRefreshAt?.timeIntervalSinceReferenceDate.isFinite != false else {
                    throw StorageSchemaError.unsupported("ChatGPT account")
                }
            case "usage.json":
                let value = try decoder.decode(ChatGPTAccountUsage.self, from: data)
                let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withFullDate]
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                let holds = value.admissionHolds ?? [:]
                guard holds.count <= 1024, holds.allSatisfy({ id, hold in
                    id.utf8.count == 43 && ChatGPTOAuth.decodeBase64URL(id)?.count == 32
                        && hold.until?.timeIntervalSinceReferenceDate.isFinite != false
                        && ((hold.waitStatus == nil && hold.waitCode == nil)
                            || (!hold.needsRepair && hold.waitStatus != nil
                                && hold.reason.code == hold.waitCode
                                && [.serviceUnavailable, .usageLimit, .rateLimited].contains(hold.reason.kind)))
                        && (hold.needsRepair || hold.until != nil)
                }), value.schemaVersion == 1, (0...1_000_000).contains(value.requests),
                      let day = formatter.date(from: value.day), formatter.string(from: day) == value.day else {
                    throw StorageSchemaError.unsupported("ChatGPT usage")
                }
            case "welcome.json":
                let value = try decoder.decode(ChatGPTAccountWelcome.self, from: data)
                guard value.schemaVersion == 1, value.accounts.count <= 1024 else { throw StorageSchemaError.unsupported("ChatGPT welcome") }
            case "host.json":
                let value = try decoder.decode(String.self, from: data)
                guard value.hasPrefix("urn:uuid:"), UUID(uuidString: String(value.dropFirst(9))) != nil else { throw StorageSchemaError.unsupported("ChatGPT host") }
            case "registration.json":
                guard !(try decoder.decode(String.self, from: data)).isEmpty else { throw StorageSchemaError.unsupported("ChatGPT registration") }
            case "last-request-failure.json":
                let value = try decoder.decode(ChatGPTFailureDiagnostic.self, from: data)
                let failure = ChatGPTProviderFailure(statusCode: value.statusCode, code: value.code, requestID: value.requestID, retryAfter: value.retryAfter)
                guard value.at.timeIntervalSinceReferenceDate.isFinite, (100...599).contains(value.statusCode),
                      value.code == failure.code, value.requestID == failure.requestID,
                      value.retryAfter == failure.retryAfter, value.kind == failure.kind.rawValue else {
                    throw StorageSchemaError.unsupported("ChatGPT diagnostic")
                }
            default: throw StorageSchemaError.unsupported("unknown ChatGPT account file")
            }
        } catch { throw StorageSchemaError.unsupported("invalid or unsupported ChatGPT \(name)") }
    }
}

public actor ChatGPTAccountClient: CloudClassificationEngineResolving {
    private let store: ChatGPTAccountStore
    private let http: ChatGPTHTTPClient
    private let onChange: @Sendable () -> Void
    private var credential: ChatGPTCredential?
    private var registration: String?
    private let hostID: String
    private var models: [ChatGPTPlanProtocol.Model] = []
    private var issue: String?
    private var signInTask: Task<Void, Never>?
    private var generation = UUID()
    private var credentialRevision = UUID()
    private var signInGeneration = UUID()
    private var dataRequests: [UUID: Task<Data, Error>] = [:]
    private var isShuttingDown = false
    private var maximumConcurrentClassifications: Int
    private var modelRefreshBusy = false
    private var credentialBusy = false
    private var classificationsInFlight = 0
    private var dailyRequestLimit: Int?
    private var heldFailure: (any Error)?
    private var lastInteractiveSignIn: UUID?
    private var cooldownUntil: Date?
    private var cooldownFailure: (any Error)?
    private var canShortenDenialWait = false
    private var recoveryAttempt = 0
    private var recoveryConcurrency: Int?
    private var recoverySuccesses = 0
    private var recoveryEpoch = UUID()
    private var lastProviderFailure: ChatGPTProviderFailure?
    private var lastProviderFailureAt: Date?
    private let now: @Sendable () -> Date
    private var activeRequests: [UUID: Task<(String, Int?, [RuleAICitation]), Error>] = [:]
    private typealias Usage = ChatGPTAccountUsage
    private var usage: Usage
    private var welcomeAccounts: Set<String>
    private typealias Welcome = ChatGPTAccountWelcome

    public init(directory: URL, dailyRequestLimit: Int? = nil, maximumConcurrentClassifications: Int = ClassifierSettings.defaultMaximumConcurrentTaggingRequests, http: ChatGPTHTTPClient = .init(), now: @escaping @Sendable () -> Date = { Date() }, onChange: @escaping @Sendable () -> Void = {}) throws {
        let store = ChatGPTAccountStore(directory: directory)
        self.store = store; self.http = http; self.onChange = onChange; self.now = now
        self.dailyRequestLimit = dailyRequestLimit
        self.maximumConcurrentClassifications = max(1, maximumConcurrentClassifications)
        if let data = try store.read("host.json") {
            let id = try JSONDecoder().decode(String.self, from: data)
            guard id.hasPrefix("urn:uuid:"), UUID(uuidString: String(id.dropFirst(9))) != nil else { throw ChatGPTPlanError.invalidAuthorization }
            self.hostID = id
        } else {
            let id = "urn:uuid:" + UUID().uuidString.lowercased()
            try store.write(JSONEncoder().encode(id), name: "host.json"); self.hostID = id
        }
        let savedCredential = try store.read("account.json").map { try JSONDecoder().decode(ChatGPTCredential.self, from: $0) }
        let savedRegistration = try store.read("registration.json").map { try JSONDecoder().decode(String.self, from: $0) }
        let savedUsage = try store.read("usage.json").map { try JSONDecoder().decode(Usage.self, from: $0) } ?? Usage(schemaVersion: 1, day: Self.day(), requests: 0)
        let welcome = try store.read("welcome.json").map { try JSONDecoder().decode(Welcome.self, from: $0) } ?? Welcome(schemaVersion: 1, accounts: [])
        guard savedCredential == nil || savedCredential?.schemaVersion == 1,
              savedUsage.schemaVersion == 1, welcome.schemaVersion == 1, welcome.accounts.count <= 1024,
              (0...1_000_000).contains(savedUsage.requests) else { throw ChatGPTPlanError.invalidResponse }
        credential = savedCredential; registration = savedRegistration
        usage = savedUsage; welcomeAccounts = welcome.accounts
        if let id = savedCredential?.accountID, let hold = savedUsage.admissionHolds?[id],
           hold.needsRepair || (hold.until ?? .distantPast) > now() {
            let refusal = hold.reason
            if hold.needsRepair { heldFailure = refusal }
            if let until = hold.until, until > now() {
                cooldownUntil = until
                cooldownFailure = refusal
            }
            recoveryConcurrency = 1
            issue = refusal.localizedDescription
        }
        if let data = try? store.read("last-request-failure.json"),
           let diagnostic = try? JSONDecoder().decode(ChatGPTFailureDiagnostic.self, from: data),
           diagnostic.at.timeIntervalSinceReferenceDate.isFinite {
            lastProviderFailure = .init(statusCode: diagnostic.statusCode, code: diagnostic.code,
                requestID: diagnostic.requestID, retryAfter: diagnostic.retryAfter)
            lastProviderFailureAt = diagnostic.at
        }
    }

    private static func day(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    public func status() -> ChatGPTAccountStatus {
        var status = ChatGPTAccountStatus()
        status.accountID = credential?.accountID ?? ""; status.email = credential?.email ?? ""
        status.connected = credential != nil
        status.planUsageEnabled = credential?.scopes.contains(ChatGPTPlanProtocol.requiredPlanScope) == true
        status.signingIn = signInTask != nil; status.models = models; status.issue = issue
        status.requestsToday = usage.day == Self.day(now()) ? usage.requests : 0
        status.needsRetry = heldFailure != nil
        status.lastInteractiveSignIn = lastInteractiveSignIn
        status.recoveryAt = cooldownUntil.flatMap { $0 > now() ? $0 : nil }
        status.lastProviderFailure = lastProviderFailure
        status.lastProviderFailureAt = lastProviderFailureAt
        status.needsWelcome = status.planUsageEnabled && !welcomeAccounts.contains(status.accountID)
        return status
    }

    public func beginSignIn() throws -> URL {
        guard !isShuttingDown else { throw CancellationError() }
        signInTask?.cancel()
        signInGeneration = UUID(); let currentGeneration = signInGeneration
        let listener = try ChatGPTLoopback()
        let verifier = try ChatGPTOAuth.random()
        let attempt = try ChatGPTPlanProtocol.AuthorizationAttempt(
            callbackURL: URL(string: "http://127.0.0.1:\(listener.port)/auth/callback")!, hostID: hostID,
            state: ChatGPTOAuth.random(), nonce: ChatGPTOAuth.random(), verifier: verifier,
            s256Challenge: ChatGPTOAuth.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))), issuedClientID: registration)
        issue = nil
        signInTask = Task { [weak self] in
            do {
                let callback = try await listener.receive(attempt: attempt)
                try Task.checkCancellation()
                try await self?.completeSignIn(callback, attempt: attempt, generation: currentGeneration)
            } catch {
                await self?.signInFailed(error, generation: currentGeneration)
            }
        }
        onChange()
        return attempt.authorizationURL
    }

    private struct TokenReply: Decodable {
        let access_token: String; let refresh_token: String; let id_token: String?
        let token_type: String; let expires_in: Double; let scope: String?
        let earliest_refresh_at: Double?
    }

    private func fetch(_ request: ChatGPTPlanProtocol.Request, token: String? = nil, limit: Int = 262144) async throws -> Data {
        guard !isShuttingDown else { throw CancellationError() }
        let id = UUID()
        let work = Task { try await http.data(request, token: token, limit: limit) }
        dataRequests[id] = work
        defer { dataRequests[id] = nil }
        return try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
    }

    private func tokenReply(_ request: ChatGPTPlanProtocol.Request) async throws -> TokenReply {
        let data = try await fetch(request)
        guard let reply = try? JSONDecoder().decode(TokenReply.self, from: data),
              reply.token_type.lowercased() == "bearer", !reply.access_token.isEmpty,
              !reply.refresh_token.isEmpty, reply.expires_in > 0, reply.expires_in <= 86400 else {
            throw ChatGPTPlanError.invalidAuthorization
        }
        return reply
    }

    private func identity(_ token: String, clientID: String, nonce: String?, subject: String?) async throws -> ChatGPTOAuth.Identity {
        let request = ChatGPTPlanProtocol.Request(url: URL(string: "https://auth.openai.com/.well-known/jwks.json")!, method: "GET", contentType: nil, body: nil)
        let jwks = try await fetch(request)
        return try ChatGPTOAuth.verifyIdentity(token, jwks: jwks, clientID: clientID, nonce: nonce, expectedSubject: subject)
    }

    private func completeSignIn(_ callback: (clientID: String, request: ChatGPTPlanProtocol.Request), attempt: ChatGPTPlanProtocol.AuthorizationAttempt, generation pending: UUID) async throws {
        guard pending == signInGeneration, !isShuttingDown else { throw CancellationError() }
        // Retain dynamic registration even when code exchange expires. The
        // active identity/credentials remain untouched until validation passes.
        try store.write(JSONEncoder().encode(callback.clientID), name: "registration.json")
        registration = callback.clientID
        let reply = try await tokenReply(callback.request)
        guard let token = reply.id_token else { throw ChatGPTPlanError.invalidAuthorization }
        let identity = try await identity(token, clientID: callback.clientID, nonce: attempt.nonce, subject: credential?.subject)
        guard pending == signInGeneration, !isShuttingDown else { throw CancellationError() }
        let connected = ChatGPTCredential(schemaVersion: 1, clientID: callback.clientID, subject: identity.subject, email: identity.email,
            accessToken: reply.access_token, refreshToken: reply.refresh_token, idToken: token,
            scopes: reply.scope?.split(separator: " ").map(String.init) ?? [],
            expiresAt: now().addingTimeInterval(reply.expires_in), earliestRefreshAt: reply.earliest_refresh_at.map(Date.init(timeIntervalSince1970:)))
        try store.write(JSONEncoder().encode(connected), name: "account.json")
        credentialRevision = UUID()
        credential = connected; models = []; signInTask = nil; issue = nil; resetRecovery()
        if connected.scopes.contains(ChatGPTPlanProtocol.requiredPlanScope) {
            try repairAdmission()
            lastInteractiveSignIn = UUID()
        }
        onChange()
        try await refreshModels()
    }

    private func signInFailed(_ error: Error, generation pending: UUID) {
        guard pending == signInGeneration else { return }
        signInTask = nil
        issue = error is CancellationError ? nil : error.localizedDescription
        onChange()
    }

    public func disconnect() throws {
        generation = UUID(); credentialRevision = UUID(); signInGeneration = UUID(); signInTask?.cancel(); signInTask = nil
        activeRequests.values.forEach { $0.cancel() }
        // The dynamic OAuth client ID is public registration metadata, not a
        // credential. Reuse it after disconnect so signing back in to the same
        // verified subject preserves the account ID saved by classifier groups.
        // Tokens are still removed, and a different subject gets a different ID.
        try store.delete("account.json")
        credential = nil; models = []; issue = nil; resetRecovery(); onChange()
    }

    public func cancelSignIn() {
        signInGeneration = UUID(); signInTask?.cancel(); signInTask = nil; issue = nil; onChange()
    }

    private func repairAdmission() throws {
        guard let id = credential?.accountID, let hold = usage.admissionHolds?[id] else { return }
        var updated = usage
        let refusal = hold.reason
        if let until = hold.until, until > now() {
            if until > (cooldownUntil ?? .distantPast) {
                cooldownUntil = until
                cooldownFailure = refusal
            }
            updated.admissionHolds?[id]?.needsRepair = false
        } else {
            updated.admissionHolds?[id] = nil
        }
        do { try saveUsage(updated) }
        catch {
            if heldFailure == nil { heldFailure = refusal }
            throw error
        }
    }

    public func retryFailedRequests() {
        do { try repairAdmission() }
        catch { issue = error.localizedDescription; onChange(); return }
        // A local access-denial delay can end on explicit Retry. Never shorten
        // Retry-After, quota waits or an overlapping non-denial cooldown.
        heldFailure = nil
        if canShortenDenialWait {
            cooldownUntil = nil; cooldownFailure = nil; canShortenDenialWait = false
        }
        if cooldownUntil == nil || cooldownUntil! <= now() { issue = nil }
        onChange()
    }
    public func acknowledgePlanUsage() throws {
        guard let credential, credential.scopes.contains(ChatGPTPlanProtocol.requiredPlanScope) else { return }
        var next = welcomeAccounts; next.insert(credential.accountID)
        guard next.count <= 1024 else { throw ChatGPTPlanError.invalidResponse }
        try store.write(JSONEncoder().encode(Welcome(schemaVersion: 1, accounts: next)), name: "welcome.json")
        welcomeAccounts = next; onChange()
    }
    private func resetRecovery() {
        heldFailure = nil; cooldownUntil = nil; cooldownFailure = nil; canShortenDenialWait = false
        recoveryAttempt = 0; recoveryConcurrency = nil; recoverySuccesses = 0; recoveryEpoch = UUID()
    }
    private func checkRecovery() throws {
        if let heldFailure { throw heldFailure }
        if let until = cooldownUntil, until > now(), let reason = cooldownFailure {
            throw ChatGPTRecoveryPending(underlying: reason, retryAt: until)
        }
    }
    private func recordFailure(_ error: any Error, beforeDispatch: Bool) {
        guard !(error is CancellationError) else { return }
        if let provider = error as? ChatGPTProviderFailure {
            lastProviderFailure = provider
            lastProviderFailureAt = now()
            // Only sanitized metadata is retained; never an error body or request content.
            if let data = try? JSONEncoder().encode(ChatGPTFailureDiagnostic(at: lastProviderFailureAt!, failure: provider)) {
                try? store.write(data, name: "last-request-failure.json")
            }
        }
        let provider = error as? ChatGPTProviderFailure
        let plan = error as? ChatGPTPlanError
        let denied = provider?.kind == .accessDenied || plan == .accountUnavailable
        if provider?.kind == .signInRequired || (error as? CloudClassificationError) == .signInRequired
            || plan == .invalidAuthorization {
            heldFailure = error
        } else if let provider, provider.deniedBeforeInference {
            // Do not turn a policy restriction into periodic inference probes.
            // A concurrent sign-in failure takes priority until explicit repair.
            if heldFailure == nil { heldFailure = provider }
            canShortenDenialWait = false
            if let until = provider.retryAfter, until > now(), until > (cooldownUntil ?? .distantPast) {
                cooldownUntil = until
                cooldownFailure = provider
            }
            recoveryConcurrency = 1; recoverySuccesses = 0; recoveryEpoch = UUID()
        } else if denied || (provider?.kind == .serviceUnavailable && provider?.retryAfter != nil) || provider?.kind == .rateLimited || provider?.kind == .usageLimit || plan == .usageUnavailable
                    || (beforeDispatch && (TaggingRetry.isTransient(error) || provider?.kind == .serviceUnavailable || plan == .invalidResponse)) {
            recoveryAttempt = min(recoveryAttempt + 1, 5)
            let delay = beforeDispatch ? ChatGPTRecoveryPending.delay(attempt: recoveryAttempt)
                : (provider?.kind == .serviceUnavailable ? 1 : 60)
            // A denied renewal has spent no model request. After a denied
            // inference only other eligible work can try the account again.
            let start = now()
            let until = max(start.addingTimeInterval(delay), provider?.retryAfter ?? .distantPast)
            let previous = cooldownUntil ?? .distantPast
            canShortenDenialWait = denied && provider?.retryAfter == nil
                && (previous <= start || canShortenDenialWait)
            if until >= previous {
                cooldownUntil = until
                cooldownFailure = error
            }
            recoveryConcurrency = 1; recoverySuccesses = 0; recoveryEpoch = UUID()
        }
        // A rate limit can arrive after a parallel denial. Keep the longer
        // wait across restart regardless of which response arrived first.
        var persistenceIssue: String?
        if provider?.deniedBeforeInference != true, let id = credential?.accountID,
           let until = cooldownUntil, !canShortenDenialWait,
           until > (usage.admissionHolds?[id]?.until ?? .distantPast),
           usage.admissionHolds?[id] != nil || provider?.retryAfter != nil
               || provider?.kind == .rateLimited || provider?.kind == .usageLimit {
            var updated = usage
            if updated.admissionHolds == nil { updated.admissionHolds = [:] }
            var hold = updated.admissionHolds?[id] ?? .init(needsRepair: false)
            hold.until = until
            if !hold.needsRepair, let reason = cooldownFailure as? ChatGPTProviderFailure,
               [.serviceUnavailable, .rateLimited, .usageLimit].contains(reason.kind) {
                hold.waitStatus = reason.statusCode
                hold.waitCode = reason.code
            }
            updated.admissionHolds?[id] = hold
            do { try saveUsage(updated) }
            catch { persistenceIssue = error.localizedDescription }
        }
        // A slower sibling can fail after sign-in became necessary. The last
        // diagnostic may change, but show the action that still blocks admission.
        issue = [(heldFailure ?? error).localizedDescription, persistenceIssue].compactMap { $0 }.joined(separator: " ")
        onChange()
    }
    public func setDailyRequestLimit(_ value: Int?) { dailyRequestLimit = value }
    public func setMaximumConcurrentClassifications(_ value: Int) { maximumConcurrentClassifications = max(1, value) }
    func classificationConcurrencyLimit() -> Int { maximumConcurrentClassifications }

    private func accessToken(checkClassificationRecovery: Bool = false) async throws -> String {
        while credentialBusy { try await Task.sleep(nanoseconds: 25_000_000) }
        try Task.checkCancellation()
        guard !isShuttingDown else { throw CancellationError() }
        if checkClassificationRecovery { try checkRecovery() }
        credentialBusy = true
        defer { credentialBusy = false }
        return try await refreshedAccessToken()
    }

    /// One refresh at a time even when two inference batches need a token.
    private func refreshedAccessToken() async throws -> String {
        guard var current = credential, current.scopes.contains(ChatGPTPlanProtocol.requiredPlanScope), !isShuttingDown else {
            throw CloudClassificationError.signInRequired
        }
        if current.expiresAt.timeIntervalSince(now()) > 60 { return current.accessToken }
        if let earliest = current.earliestRefreshAt, earliest > now() {
            guard current.expiresAt > now() else { throw CloudClassificationError.signInRequired }
            return current.accessToken
        }
        let pending = generation
        let revision = credentialRevision
        let reply = try await tokenReply(ChatGPTPlanProtocol.refreshRequest(clientID: current.clientID, refreshToken: current.refreshToken))
        if let token = reply.id_token {
            _ = try await identity(token, clientID: current.clientID, nonce: nil, subject: current.subject)
            current.idToken = token
        }
        guard pending == generation, !isShuttingDown else { throw CancellationError() }
        if revision != credentialRevision { return try await refreshedAccessToken() }
        current.accessToken = reply.access_token; current.refreshToken = reply.refresh_token
        current.expiresAt = now().addingTimeInterval(reply.expires_in)
        current.earliestRefreshAt = reply.earliest_refresh_at.map(Date.init(timeIntervalSince1970:))
        if let scope = reply.scope { current.scopes = scope.split(separator: " ").map(String.init) }
        try store.write(JSONEncoder().encode(current), name: "account.json"); credential = current; credentialRevision = UUID()
        guard current.scopes.contains(ChatGPTPlanProtocol.requiredPlanScope) else { throw CloudClassificationError.signInRequired }
        return current.accessToken
    }

    private func acquireClassification(checkClassificationRecovery: Bool) async throws {
        while classificationsInFlight >= min(maximumConcurrentClassifications, recoveryConcurrency ?? maximumConcurrentClassifications) {
            if checkClassificationRecovery { try checkRecovery() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try Task.checkCancellation()
        guard !isShuttingDown else { throw CancellationError() }
        if checkClassificationRecovery { try checkRecovery() }
        classificationsInFlight += 1
    }

    public func refreshModels() async throws {
        while modelRefreshBusy { try await Task.sleep(nanoseconds: 25_000_000) }
        try Task.checkCancellation()
        guard !isShuttingDown else { throw CancellationError() }
        modelRefreshBusy = true
        defer { modelRefreshBusy = false }
        do {
            let pending = generation
            let token = try await accessToken()
            let data = try await fetch(ChatGPTPlanProtocol.modelRequest(), token: token, limit: 2_097_152)
            guard pending == generation else { throw CancellationError() }
            models = try ChatGPTPlanProtocol.parseModels(data); if heldFailure == nil && cooldownUntil == nil { issue = nil }; onChange()
        } catch { issue = error.localizedDescription; onChange(); throw error }
    }

    public func resolveCloudEngine(for type: ClassifierTypeAsset) async throws -> any ClassificationEngine {
        do {
            try type.chatGPT.validate()
            guard credential?.accountID == type.chatGPT.accountID else { throw CloudClassificationError.signInRequired }
            return ChatGPTClassificationEngine(client: self, configuration: type.chatGPT, modelVersion: type.cloudModelVersion)
        } catch {
            throw ChatGPTClassificationFailure(underlying: error, dispatched: false)
        }
    }

    public func generateForRule(configuration: ChatGPTClassificationSettings, input: RuleAIInput) async throws -> RuleAIReply {
        let result = try await infer(configuration: configuration, request: RuleAIGeneration.subscription(model: configuration.model, effort: configuration.reasoningEffort, input: input), maximumTextBytes: 48000, holdFailures: false)
        return try RuleAIReply(text: result.0, citations: result.1)
    }
    func classify(configuration: ChatGPTClassificationSettings, request: ChatGPTPlanProtocol.Request) async throws -> String {
        var dispatched = false
        do {
            return try await infer(configuration: configuration, request: request,
                onDispatch: { dispatched = true }).0
        } catch {
            if error is CancellationError && dispatched { throw error }
            throw ChatGPTClassificationFailure(underlying: error, dispatched: dispatched)
        }
    }
    /// Reserve before dispatch to enforce the cap across concurrent attempts.
    /// Release exactly one slot from the current total for a proven rejection.
    /// A later UTC day or another writer must never lose a reservation.
    private func releaseRejectedRequest(day: String, holdFor accountID: String?) throws {
        var updated = usage
        if updated.day == day && updated.requests > 0 { updated.requests -= 1 }
        if let accountID {
            if updated.admissionHolds == nil { updated.admissionHolds = [:] }
            let until = cooldownUntil.flatMap { $0 > now() ? $0 : nil }
            updated.admissionHolds?[accountID] = .init(needsRepair: true, until: until)
        }
        try saveUsage(updated)
    }

    private func saveUsage(_ updated: Usage) throws {
        try store.write(JSONEncoder().encode(updated), name: "usage.json")
        usage = updated
    }

    private func infer(configuration: ChatGPTClassificationSettings, request: ChatGPTPlanProtocol.Request, maximumTextBytes: Int = 262144, holdFailures: Bool = true, onDispatch: (() -> Void)? = nil) async throws -> (String, [RuleAICitation]) {
        try Task.checkCancellation()
        guard credential?.accountID == configuration.accountID else { throw CloudClassificationError.signInRequired }
        let pending = generation
        try await acquireClassification(checkClassificationRecovery: holdFailures)
        defer { classificationsInFlight -= 1; onChange() }
        let token: String
        do { token = try await accessToken(checkClassificationRecovery: holdFailures) }
        catch {
            if pending != generation || isShuttingDown { throw CancellationError() }
            if holdFailures && !(error is ChatGPTRecoveryPending) { recordFailure(error, beforeDispatch: true) }
            if holdFailures, let until = cooldownUntil, until > now() {
                throw ChatGPTRecoveryPending(underlying: cooldownFailure ?? error, retryAt: until)
            }
            throw error
        }
        try Task.checkCancellation()
        guard pending == generation, credential?.accountID == configuration.accountID, !isShuttingDown else { throw CancellationError() }
        if holdFailures { try checkRecovery() }
        var nextUsage = usage
        let today = Self.day(now())
        if nextUsage.day != today { nextUsage.day = today; nextUsage.requests = 0 }
        if let limit = dailyRequestLimit, nextUsage.requests >= limit {
            guard holdFailures else { throw CloudClassificationError.usageLimit }
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            let reset = calendar.startOfDay(for: now()).addingTimeInterval(86400)
            throw ChatGPTRecoveryPending(underlying: CloudClassificationError.usageLimit, retryAt: reset)
        }
        if let hold = nextUsage.admissionHolds?[configuration.accountID], !hold.needsRepair,
           let until = hold.until, until <= now() {
            nextUsage.admissionHolds?[configuration.accountID] = nil
        }
        try ClassificationDispatchGuard.checkCancellation()
        nextUsage.requests += 1
        try saveUsage(nextUsage)
        let id = UUID(), dispatchEpoch = recoveryEpoch, grant = lastInteractiveSignIn
        let work = Task { try await http.inference(request, token: token, maximumTextBytes: maximumTextBytes, withoutDeadline: true) }
        activeRequests[id] = work
        var attempted = true
        defer {
            activeRequests[id] = nil
            if attempted { onDispatch?() }
        }
        do {
            let output = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
            guard pending == generation, !isShuttingDown else { throw CancellationError() }
            if holdFailures && dispatchEpoch == recoveryEpoch {
                cooldownUntil = nil; cooldownFailure = nil; canShortenDenialWait = false; recoveryAttempt = 0
                if let limit = recoveryConcurrency {
                    recoverySuccesses += 1
                    if recoverySuccesses >= 4 {
                        recoveryConcurrency = limit + 1 >= maximumConcurrentClassifications ? nil : limit + 1
                        recoverySuccesses = 0
                    }
                }
                if heldFailure == nil { issue = nil }
            }
            return (output.0, output.2)
        } catch is ChatGPTHTTPClient.RevokedBeforeSend {
            // Consent changed after the reservation but before the sender
            // ran. This cancellation has proof of zero provider dispatches.
            attempted = false
            do { try releaseRejectedRequest(day: nextUsage.day, holdFor: nil) }
            catch { issue = error.localizedDescription }
            throw CancellationError()
        } catch {
            let rejected = (error as? ChatGPTProviderFailure)?.deniedBeforeInference == true
            let current = pending == generation && !isShuttingDown && (!rejected || grant == lastInteractiveSignIn)
            if current && holdFailures { recordFailure(error, beforeDispatch: false) }
            if rejected {
                // A late rejection still owns its slot, never a new session's hold.
                do { try releaseRejectedRequest(day: nextUsage.day,
                    holdFor: current && holdFailures ? configuration.accountID : nil) }
                catch {
                    // Preserve the original failure and conservative count on a
                    // storage conflict. Do not rewrite unknown ledger contents.
                    if current { issue = [issue, error.localizedDescription].compactMap { $0 }.joined(separator: " ") }
                }
            }
            if !current { throw CancellationError() }
            throw error
        }
    }

    public func shutdown() async {
        isShuttingDown = true; generation = UUID(); credentialRevision = UUID(); signInGeneration = UUID()
        let signIn = signInTask; signIn?.cancel(); signInTask = nil
        let data = Array(dataRequests.values); data.forEach { $0.cancel() }
        let requests = Array(activeRequests.values); requests.forEach { $0.cancel() }
        await signIn?.value
        for request in requests { _ = try? await request.value }
        for request in data { _ = try? await request.value }
    }
}
