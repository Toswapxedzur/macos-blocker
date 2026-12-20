import XCTest
@testable import VaultClassifierCore

final class TaggingSettingsTests: XCTestCase {
    func testDefaultAndAllEvidenceLevelsRoundTrip() throws {
        XCTAssertEqual(TaggingSettings().minimumConfidence, 4)
        for level in 1...5 {
            let settings = TaggingSettings(minimumConfidence: level, houseRules: "Keep my vocabulary")
            XCTAssertEqual(try JSONDecoder().decode(TaggingSettings.self, from: JSONEncoder().encode(settings)), settings)
        }
    }

    func testOlderGroupsNeverShareImagesAndKeepTheirRules() throws {
        let old = Data(#"{"minimumConfidence":3,"houseRules":"Skip spoilers"}"#.utf8)
        let settings = try JSONDecoder().decode(TaggingSettings.self, from: old)
        XCTAssertEqual(settings, TaggingSettings(minimumConfidence: 3, houseRules: "Skip spoilers"))
        XCTAssertFalse(settings.videoThumbnails)
        XCTAssertFalse(settings.postImages)
        XCTAssertFalse(settings.otherImages)
        XCTAssertEqual(settings.postWordLimit, 100)
    }

    func testImageChoicesAndWordLimitsRoundTripIndependently() throws {
        for mask in 0...7 {
            for limit in [1, 100, 1_000] {
                let settings = TaggingSettings(videoThumbnails: mask & 1 != 0, postImages: mask & 2 != 0,
                                               otherImages: mask & 4 != 0, postWordLimit: limit)
                XCTAssertEqual(try JSONDecoder().decode(TaggingSettings.self, from: JSONEncoder().encode(settings)), settings)
            }
        }
    }

    func testMalformedSavedSharingSettingsAreRejected() {
        for json in [#"{"postWordLimit":0}"#, #"{"postWordLimit":1001}"#, #"{"postWordLimit":false}"#,
                     #"{"videoThumbnails":1}"#, #"{"postImages":"true"}"#, #"{"otherImages":[]}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(TaggingSettings.self, from: Data(json.utf8)))
        }
    }

    func testRetiredTagControlsResetToFourWithoutLosingInstructions() throws {
        for oldPosition in 1...5 {
            let json = "{\"strictness\":\(oldPosition),\"minimumTagsOverride\":1,\"maximumTagsOverride\":2,\"houseRules\":\"Keep my vocabulary\"}"
            let settings = try JSONDecoder().decode(TaggingSettings.self, from: Data(json.utf8))
            XCTAssertEqual(settings.minimumConfidence, 4)
            XCTAssertEqual(settings.houseRules, "Keep my vocabulary")
            let encoded = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
            XCTAssertFalse(encoded.contains("strictness"))
            XCTAssertFalse(encoded.contains("TagsOverride"))
        }
    }

    func testInvalidEvidenceLevelsUseTheDefault() throws {
        for json in [#"{"minimumConfidence":0}"#, #"{"minimumConfidence":6}"#,
                     #"{"minimumConfidence":1.5}"#, #"{"minimumConfidence":true}"#,
                     #"{"minimumConfidence":"high"}"#] {
            XCTAssertEqual(try JSONDecoder().decode(TaggingSettings.self, from: Data(json.utf8)).minimumConfidence, 4)
        }
    }
}
