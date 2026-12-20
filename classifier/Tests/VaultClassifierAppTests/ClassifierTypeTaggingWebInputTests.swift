import XCTest
import VaultClassifierCore
@testable import VaultClassifierApp

@MainActor
final class ClassifierTypeTaggingWebInputTests: XCTestCase {
    func testConfidenceLevelsAndInstructions() throws {
        for level in 1...5 {
            let input = try VaultClassifierViewModel.parseClassifierTypeTaggingWebInput([
                "typeID": "type", "minimumConfidence": String(level), "houseRules": "Keep my vocabulary"
            ])
            XCTAssertEqual(input.settings, TaggingSettings(minimumConfidence: level, houseRules: "Keep my vocabulary"))
        }
    }

    func testImageChoicesRequireRealBooleans() throws {
        for field in ["videoThumbnails", "postImages", "otherImages"] {
            for invalid: Any in [0, 1, NSNumber(value: 1), "true", "always", NSNull()] {
                XCTAssertThrowsError(try VaultClassifierViewModel.parseClassifierTypeTaggingWebInput([
                    "typeID": "type", field: invalid
                ]))
            }
            let result = try VaultClassifierViewModel.parseClassifierTypeTaggingWebInput(["typeID": "type", field: true])
            XCTAssertEqual(result.settings, TaggingSettings(videoThumbnails: field == "videoThumbnails",
                                                           postImages: field == "postImages", otherImages: field == "otherImages"))
        }
    }

    func testLongPostUsesWholeWordLimits() throws {
        for invalid: Any in [0, 1_001, 3.5, "0", "", "1001", true, NSNull()] {
            XCTAssertThrowsError(try VaultClassifierViewModel.parseClassifierTypeTaggingWebInput([
                "typeID": "type", "postWordLimit": invalid
            ]))
        }
        for limit in [1, 100, 1_000] {
            for raw: Any in [limit, String(limit)] {
                let input = try VaultClassifierViewModel.parseClassifierTypeTaggingWebInput([
                    "typeID": "type", "postWordLimit": raw
                ])
                XCTAssertEqual(input.settings.postWordLimit, limit)
            }
        }
    }

    func testMissingOrInvalidConfidenceIsRejected() {
        for value: Any in ["", "0", "6", "1.5", "strong", 2.5, true, NSNull()] {
            XCTAssertThrowsError(try VaultClassifierViewModel.parseClassifierTypeTaggingWebInput([
                "typeID": "type", "minimumConfidence": value
            ]))
        }
        XCTAssertThrowsError(try VaultClassifierViewModel.parseClassifierTypeTaggingWebInput(["typeID": "type"]))
        XCTAssertThrowsError(try VaultClassifierViewModel.parseClassifierTypeTaggingWebInput(["typeID": "", "minimumConfidence": "4"]))
    }
}
