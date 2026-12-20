import Foundation
import VaultClassifierCore
import VaultClassifierResearch
import VaultClassifierBridge
#if canImport(AppKit)
import AppKit
#elseif os(Windows)
import WinSDK
#endif

@MainActor
extension VaultClassifierViewModel {
    func installChatGPT(directory: URL, coordinator: LocalClassifierCoordinator) {
        let limit = coordinator.snapshot().settings.maximumConcurrentTaggingRequests
        let apiKeys = APIKeyClassificationClient(profiles: { [weak coordinator] id in
            coordinator?.snapshot().workspaceCatalog.providerProfiles.first { $0.id == id }
        }, maximumConcurrentClassifications: limit)
        apiKeyClassificationClient = apiKeys
        coordinator.setCloudEngineResolver(apiKeys)
        do {
            let client = try ChatGPTAccountClient(directory: directory.appendingPathComponent("ChatGPT", isDirectory: true),
                dailyRequestLimit: coordinator.snapshot().settings.chatGPTDailyRequestLimit,
                maximumConcurrentClassifications: limit) { [weak self] in
                Task { @MainActor [weak self] in await self?.refreshChatGPTStatus() }
            }
            chatGPTClient = client
            coordinator.setCloudEngineResolver(ClassificationConnectionResolver(subscription: client, apiKeys: apiKeys))
            Task { [weak self] in
                await self?.refreshChatGPTStatus()
                if await client.status().connected { try? await client.refreshModels() }
            }
        } catch { issue = error.localizedDescription }
    }

    func refreshChatGPTStatus() async {
        guard !isShuttingDown else { return }
        let previous = chatGPTStatus
        if let client = chatGPTClient { chatGPTStatus = await client.status() }
        if let signIn = chatGPTStatus.lastInteractiveSignIn, signIn != previous.lastInteractiveSignIn,
           chatGPTStatus.connected && chatGPTStatus.planUsageEnabled && !chatGPTStatus.needsRetry,
           let coordinator {
            // A confirmed interactive grant repairs only rejected cards for
            // the selected account. Startup and token refresh do not arm them.
            let platforms = Set(coordinator.snapshot().workspaceCatalog.classifierTypes.filter {
                $0.classificationProvider == .chatGPT && $0.chatGPT.accountID == chatGPTStatus.accountID
            }.flatMap(\.applicablePlatformIDs))
            let prior = failedCloudClassifications
            for (key, failure) in prior where platforms.contains(failure.platform)
                && failure.deniedBeforeInference == true && failure.retryWhenSeen != true {
                failedCloudClassifications[key]?.retryWhenSeen = true
            }
            if !persistFailedClassifications() { failedCloudClassifications = prior }
        }
        apiKeyClassificationStatus = await apiKeyClassificationClient?.status()
        reconcilePendingClassifications()
        if (!previous.connected && chatGPTStatus.connected)
            || (previous.needsRetry && !chatGPTStatus.needsRetry)
            || (previous.issue != nil && chatGPTStatus.issue == nil) {
            wakePendingClassificationRecovery()
        }
        onWebStateChange?()
    }

    func connectChatGPT() {
        guard let client = chatGPTClient else { issue = "ChatGPT account service is unavailable."; return }
        Task { [weak self] in
            do {
                let url = try await client.beginSignIn()
                try Self.openChatGPTURL(url)
                await self?.refreshChatGPTStatus()
            } catch { self?.issue = error.localizedDescription; self?.onWebStateChange?() }
        }
    }

    static func openChatGPTURL(_ url: URL) throws {
        guard url.scheme == "https", ["auth.openai.com", "chatgpt.com"].contains(url.host ?? "") else { throw ChatGPTPlanError.invalidAuthorization }
        #if canImport(AppKit)
        guard NSWorkspace.shared.open(url) else { throw ChatGPTPlanError.invalidAuthorization }
        #elseif os(Windows)
        let address = Array(url.absoluteString.utf16) + [0]
        let verb = Array("open".utf16) + [0]
        let result = address.withUnsafeBufferPointer { value in verb.withUnsafeBufferPointer { verb in
            ShellExecuteW(nil, verb.baseAddress, value.baseAddress, nil, nil, SW_SHOWNORMAL)
        }}
        guard Int(bitPattern: result) > 32 else { throw ChatGPTPlanError.invalidAuthorization }
        #endif
    }

    func disconnectChatGPT() {
        guard let client = chatGPTClient else { return }
        Task { [weak self] in
            do { try await client.disconnect(); await self?.refreshChatGPTStatus() }
            catch { self?.issue = error.localizedDescription; self?.onWebStateChange?() }
        }
    }

    func refreshChatGPTModels() {
        guard let client = chatGPTClient else { return }
        Task { [weak self] in
            do {
                try await client.refreshModels()
                await self?.resumeChatGPTClassificationsForVisibleEntries()
            }
            catch { self?.issue = error.localizedDescription }
            await self?.refreshChatGPTStatus()
        }
    }

    func saveClassificationProvider(typeID: String, providerModel: String, reasoningEffort: ClassificationReasoningEffort) throws {
        guard let coordinator else { throw CloudClassificationError.notConfigured }
        var catalog = coordinator.snapshot().workspaceCatalog
        guard let index = catalog.classifierTypes.firstIndex(where: { $0.id == typeID }) else { throw CloudClassificationError.notConfigured }
        let previousModelVersion = catalog.classifierTypes[index].cloudModelVersion
        if providerModel.hasPrefix("chatgpt:") {
            let model = String(providerModel.dropFirst(8))
            guard chatGPTStatus.planUsageEnabled, chatGPTStatus.models.contains(where: { $0.identifier == model }) else { throw CloudClassificationError.notConfigured }
            try ClassificationModelPolicy.validate(provider: nil, model: model, effort: reasoningEffort)
            catalog.classifierTypes[index].classificationProvider = .chatGPT
            catalog.classifierTypes[index].chatGPT = .init(accountID: chatGPTStatus.accountID, model: model, reasoningEffort: reasoningEffort)
        } else if providerModel.hasPrefix("api:") {
            let parts = providerModel.dropFirst(4).split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, let profile = catalog.providerProfiles.first(where: { $0.id == parts[0] }),
                  APIKeyClassificationClient.supports(profile.type), profile.credential?.isEmpty == false,
                  providerModelCatalogs[profile.id]?.contains(where: { $0.id == parts[1] }) == true else { throw CloudClassificationError.notConfigured }
            try ClassificationModelPolicy.validate(provider: profile.type, model: parts[1], effort: reasoningEffort)
            catalog.classifierTypes[index].classificationProvider = .apiKey
            catalog.classifierTypes[index].apiKey = .init(profileID: profile.id, model: parts[1], reasoningEffort: reasoningEffort)
        } else { throw CloudClassificationError.notConfigured }
        catalog.classifierTypes[index].updatedAtMilliseconds = WorkspaceCatalog.now()
        // A repaired connection/model/effort releases only this group's missing-
        // model holds, on a later browser appearance. Saving unchanged settings
        // must not rearm a retry whose durable reservation was already consumed.
        let previousFailures = failedCloudClassifications
        var nextFailures = previousFailures
        var armedFailure = false
        if catalog.classifierTypes[index].cloudModelVersion != previousModelVersion {
            let repair = FailedCloudClassification.ModelRepair(classifierTypeID: typeID,
                modelVersion: catalog.classifierTypes[index].cloudModelVersion)
            let platforms = Set(catalog.classifierTypes[index].applicablePlatformIDs)
            for (key, failure) in previousFailures where platforms.contains(failure.platform)
                && failure.code == .modelUnavailable
                && (failure.retryWhenSeen != true || (failure.retryModelRepair != nil && failure.retryModelRepair != repair)) {
                nextFailures[key]?.retryWhenSeen = true
                nextFailures[key]?.retryModelRepair = repair
                armedFailure = true
            }
        }
        // Admit eligibility first so a failure leaves the old model selected:
        // saving the same requested choice after repair/restart can finish it.
        let failureStore = classificationFailureStore
        if armedFailure {
            guard let failureStore else { throw StorageSchemaError.unsupported("tagging failure storage is unavailable") }
            do { try failureStore.save(nextFailures) }
            catch { issue = error.localizedDescription; throw error }
        }
        do { try coordinator.updateWorkspaceCatalog(catalog) }
        catch {
            if armedFailure, let failureStore {
                do { try failureStore.save(previousFailures) }
                catch let rollbackError {
                    let combined = NSError(domain: "VaultClassifier.ModelSelection", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "\(error.localizedDescription) Restoring tagging retry eligibility also failed: \(rollbackError.localizedDescription)"
                    ])
                    issue = combined.localizedDescription
                    throw combined
                }
            }
            throw error
        }
        if armedFailure { failedCloudClassifications = nextFailures }
        refreshLocalState(); issue = nil
    }

    func saveChatGPTUsageLimit(_ value: Int?) throws {
        guard value == nil || (1...100_000).contains(value!), let coordinator else { throw WebBridgeInputError.invalidChoice("daily request limit") }
        var settings = coordinator.snapshot().settings
        settings.chatGPTDailyRequestLimit = value
        try coordinator.updateSettings(settings)
        refreshLocalState(); issue = nil
        applyClientSettings(wakeRecovery: true)
    }

    func retryChatGPTClassifications() {
        Task { [weak self] in
            await self?.resumeChatGPTClassificationsForVisibleEntries()
        }
    }

    /// Resume the subscription without dispatching the saved failure queue.
    /// Only a fresh browser appearance of an eligible entry releases that
    /// entry's failure; unseen entries remain failed in the durable store.
    func resumeChatGPTClassificationsForVisibleEntries() async {
        guard !isShuttingDown, let coordinator else { return }
        let platforms = Set(coordinator.snapshot().workspaceCatalog.classifierTypes
            .filter { $0.classificationProvider == .chatGPT }.flatMap(\.applicablePlatformIDs))
        let previous = failedCloudClassifications
        for (key, failure) in previous where platforms.contains(failure.platform) {
            failedCloudClassifications[key]?.retryWhenSeen = true
            failedCloudClassifications[key]?.retryModelRepair = nil
        }
        if !persistFailedClassifications() {
            failedCloudClassifications = previous
            return
        }
        await chatGPTClient?.retryFailedRequests()
        issue = nil
        await refreshChatGPTStatus()
    }

    /// API-key connection recovery retains its explicit queue replay. ChatGPT
    /// Retry and model refresh use the selective appearance path above.
    func retryFailedClassifications(chatGPTOnly: Bool = false, profileID: String? = nil) async {
        guard !isShuttingDown, let coordinator else { return }
        if profileID == nil { await chatGPTClient?.retryFailedRequests() }
        if !chatGPTOnly { await apiKeyClassificationClient?.retryFailedRequests(profileID: profileID) }
        let types = coordinator.snapshot().workspaceCatalog.classifierTypes
        let matchingPlatforms = Set(types.filter { type in
            if chatGPTOnly { return type.classificationProvider == .chatGPT }
            if let profileID { return type.classificationProvider == .apiKey && type.apiKey.profileID == profileID }
            return true
        }.flatMap(\.applicablePlatformIDs))
        let matching = failedCloudClassifications.filter { matchingPlatforms.contains($0.value.platform) }
        // Never replay an image placeholder or stale pixels on model refresh.
        // Wait for a browser observation under the current consent settings.
        var replay: [FailedCloudClassification] = []
        for (key, failure) in matching {
            if failure.requiredImageCount > 0 || failure.item.imageOnly == true {
                failedCloudClassifications[key]?.savedImageCount = failure.requiredImageCount
                failedCloudClassifications[key]?.item.imageJPEGs = nil
                failedCloudClassifications[key]?.retryWhenSeen = true
            } else {
                failedCloudClassifications.removeValue(forKey: key)
                replay.append(failure)
            }
        }
        if !matching.isEmpty && !persistFailedClassifications() {
            for (key, value) in matching { failedCloudClassifications[key] = value }
            return
        }
        issue = nil
        // Also re-observe browser-side transport failures, which never reached
        // the native failure queue. This runs only after a user action.
        sharedHubClient?.broadcast(operation: SharedBrowserBridgeOperation.classifierStateUpdatedBroadcast,
            body: [:] as [String: String])
        for (platform, items) in Dictionary(grouping: replay, by: { $0.platform }) {
            broadcastRetryingVideoTags(platformID: platform, entryIDs: items.map { $0.item.entryID })
            queueVideoClassification(platformID: platform, items: items.map(\.item))
        }
        await refreshChatGPTStatus()
    }

}
