import Foundation
import VaultClassifierCore
import VaultClassifierResearch
import VaultClassifierBridge

// Package/research settings, independent group dials and house rules, and web-input validation.
// Split out of VaultClassifierApp.swift (CLASSIFIER-INDEPENDENCE §7, Phase 5):
// same type, same behaviour — pinned by ViewModelCharacterizationTests.
@MainActor
extension VaultClassifierViewModel {
    /// A web field that is optional: blank, absent, or unparseable → nil.
    nonisolated static func optionalWebInteger(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return Int(raw)
    }

    func saveClassificationSettings(enabled: Bool, maximumConcurrentTaggingRequests: Int) {
        do {
            guard maximumConcurrentTaggingRequests > 0 else { throw WebBridgeInputError.invalidChoice("maximum simultaneous tagging requests") }
            guard let coordinator else { return }
            var settings = coordinator.snapshot().settings
            settings.classificationEnabled = enabled
            settings.maximumConcurrentTaggingRequests = maximumConcurrentTaggingRequests
            try coordinator.updateSettings(settings)
            refreshLocalState()
            issue = nil
            applyClientSettings()
        } catch { issue = error.localizedDescription }
    }

    func setClassifierTypePaused(typeID: String, paused: Bool) {
        do {
            guard var catalog = localState?.workspaceCatalog,
                  let index = catalog.classifierTypes.firstIndex(where: { $0.id == typeID }) else {
                throw WebBridgeInputError.invalidChoice("Classifier group")
            }
            catalog.classifierTypes[index].isPaused = paused
            try coordinator?.updateWorkspaceCatalog(catalog)
            refreshLocalState()
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    func saveYouTubeEntryTypes(typeID: String, enabledKinds: [String]) {
        do {
            guard var catalog = localState?.workspaceCatalog,
                  let index = catalog.classifierTypes.firstIndex(where: {
                      $0.id == typeID && $0.applicablePlatformIDs.contains("youtube")
                  }),
                  enabledKinds.allSatisfy({ ClassifierTypeAsset.youtubeEntryTypes.contains($0) }) else {
                throw WebBridgeInputError.invalidChoice("YouTube entry types")
            }
            catalog.classifierTypes[index].enabledYouTubeEntryTypes =
                ClassifierTypeAsset.cleanedYouTubeEntryTypes(enabledKinds)
            catalog.classifierTypes[index].updatedAtMilliseconds = WorkspaceCatalog.now()
            try coordinator?.updateWorkspaceCatalog(catalog)
            refreshLocalState()
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    /// Persists this group's tagging instructions, evidence threshold and content choices.
    func saveClassifierTypeTagging(typeID: String, settings: TaggingSettings) {
        do {
            guard var catalog = localState?.workspaceCatalog,
                  let index = catalog.classifierTypes.firstIndex(where: { $0.id == typeID }),
                  catalog.classifierTypes[index].applicablePlatformIDs.allSatisfy({
                      CollectionPlatformRegistry.definition(for: $0)?.supportsLocalModel == true
                  }) else {
                throw WebBridgeInputError.invalidChoice("Classifier group")
            }
            catalog.classifierTypes[index].tagging = settings
            catalog.classifierTypes[index].updatedAtMilliseconds = WorkspaceCatalog.now()
            try coordinator?.updateWorkspaceCatalog(catalog)
            refreshLocalState()
            issue = nil
        } catch {
            issue = error.localizedDescription
        }
    }

    /// UI and MCP may update individual choices. Never reset omitted fields or
    /// interpret numeric 1, strings, or a truthy value as consent to send images.
    static func parseClassifierTypeTaggingWebInput(
        _ data: [String: Any], current: TaggingSettings = .init()
    ) throws -> ClassifierTypeTaggingWebInput {
        guard let typeID = data["typeID"] as? String, !typeID.isEmpty, typeID.count <= 256 else {
            throw WebBridgeInputError.missingValue("typeID")
        }
        guard data["minimumConfidence"] != nil || data["houseRules"] != nil || data["postWordLimit"] != nil
                || data["videoThumbnails"] != nil || data["postImages"] != nil || data["otherImages"] != nil else {
            throw WebBridgeInputError.missingValue("minimumConfidence")
        }

        func integer(key: String, range: ClosedRange<Int>, existing: Int) throws -> Int {
            guard let raw = data[key] else { return existing }
            if let number = raw as? NSNumber, !Self.isJSONBoolean(number),
               number.doubleValue == Double(number.intValue), range.contains(number.intValue) {
                return number.intValue
            }
            if let raw = raw as? String, let value = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
               range.contains(value) { return value }
            throw WebBridgeInputError.invalidChoice(key)
        }
        func imageChoice(key: String, existing: Bool) throws -> Bool {
            guard let raw = data[key] else { return existing }
            guard let value = raw as? NSNumber, Self.isJSONBoolean(value) else {
                throw WebBridgeInputError.invalidChoice(key)
            }
            return value.boolValue
        }
        guard let houseRules = (data["houseRules"] ?? current.houseRules) as? String else {
            throw WebBridgeInputError.invalidChoice("houseRules")
        }
        guard houseRules.count <= TaggingSettings.maximumHouseRulesLength else {
            throw WebBridgeInputError.exceedsLimit("houseRules", TaggingSettings.maximumHouseRulesLength)
        }
        return try .init(typeID: typeID, settings: .init(
            minimumConfidence: integer(key: "minimumConfidence", range: 1...5, existing: current.minimumConfidence),
            houseRules: houseRules,
            videoThumbnails: imageChoice(key: "videoThumbnails", existing: current.videoThumbnails),
            postImages: imageChoice(key: "postImages", existing: current.postImages),
            otherImages: imageChoice(key: "otherImages", existing: current.otherImages),
            postWordLimit: integer(key: "postWordLimit", range: TaggingSettings.postWordLimitRange, existing: current.postWordLimit)
        ))
    }

    /// Foundation preserves JSON's boolean/number distinction on every host.
    /// A cast to Bool also accepts numeric 0/1 on Apple platforms, so it cannot
    /// validate a confidence field; Windows does not expose CoreFoundation.
    nonisolated private static func isJSONBoolean(_ value: NSNumber) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let json = String(data: data, encoding: .utf8) else { return false }
        return json == "[true]" || json == "[false]"
    }

    /// The per-type research form: `researchMode` is "inherit", "on" or "off".

    func positiveInteger(_ raw: String, label: String) throws -> Int {
        let digits = raw.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(digits), value > 0 else { throw AppInputError.invalidNumber(label) }
        return value
    }

    func positiveNumber(_ raw: String, label: String) throws -> Double {
        guard let value = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)), value > 0, value.isFinite else {
            throw AppInputError.invalidDecimal(label)
        }
        return value
    }

    func nonnegativeInteger(_ raw: String, label: String) throws -> Int {
        let digits = raw.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(digits), value >= 0 else { throw AppInputError.invalidNonnegativeNumber(label) }
        return value
    }
}
