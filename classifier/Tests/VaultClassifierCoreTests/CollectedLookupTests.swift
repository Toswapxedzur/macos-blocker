import Foundation
import XCTest
@testable import VaultClassifierCore

final class CollectedLookupTests: XCTestCase {
    private func entry(_ i: Int, _ platform: String = "youtube") -> CollectedPlatformEntry {
        .init(id: "row-\(i)", platformID: platform, entryID: "video-\(i)",
              creatorID: "creator", creatorName: "Creator", entryType: "video", title: "Title")
    }

    func testLargeFeedLookups() {
        let entries = (0..<20_000).map { entry($0) }
        var catalog = WorkspaceCatalog()
        let start = ProcessInfo.processInfo.systemUptime
        catalog.datasets = [.init(name: "History", collectedEntries: entries)]
        let ready = ProcessInfo.processInfo.systemUptime
        var hits = 0
        for i in 0..<200 {
            let id = "video-\(19_900 + i)"
            if LocalClassifierCoordinator.collectedEntry(platformID: "youtube", entryID: id, catalog: catalog) != nil {
                hits += 1
            }
        }
        let end = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(hits, 100)
        print("HISTORY_BENCH build=\(ready - start) reads=\(end - ready) hits=\(hits)")
    }

    func testKeepDaysRemovesExpiredKeyAndReindexesSurvivor() throws {
        var expired = entry(0)
        expired.lastObservedAtMilliseconds = 1
        var catalog = WorkspaceCatalog(datasets: [.init(id: "history", name: "History", collectedEntries: [expired, entry(1)])],
            bindings: [.init(id: "youtube", name: "YouTube", treeID: "topics", datasetID: "history", collectionKeepDays: 1)])
        XCTAssertTrue(catalog.pruneCollectedEntries(nowMilliseconds: 2 * 86_400_000))
        XCTAssertNil(catalog.datasets[0].firstObservation(platformID: "youtube", entryID: expired.entryID))
        XCTAssertEqual(catalog.datasets[0].firstObservation(platformID: "youtube", entryID: "video-1")?.id, "row-1")
        XCTAssertFalse(catalog.pruneCollectedEntries(nowMilliseconds: 2 * 86_400_000))
    }

    func testFirstMatchAfterCopyEditAndReload() throws {
        var catalog = WorkspaceCatalog()
        func title(_ c: WorkspaceCatalog, _ p: String = "youtube") -> String? {
            LocalClassifierCoordinator.collectedEntry(platformID: p, entryID: "video-1", catalog: c)?.title
        }
        var next = entry(1)
        next.title = "Later"
        catalog.datasets = [.init(name: "First", collectedEntries: [entry(1, "bilibili"), entry(1), next]),
                            .init(name: "Second", collectedEntries: [next])]
        let original = catalog
        XCTAssertEqual(title(catalog), "Title")
        catalog.datasets[0].collectedEntries.remove(at: 1)
        XCTAssertEqual(title(catalog), "Later")
        XCTAssertEqual(title(original), "Title")
        catalog.datasets[0].collectedEntries[1].entryID = "other"
        XCTAssertEqual(title(catalog), "Later")
        XCTAssertTrue(catalog.datasets[0].upsertCollectedEntry(entry(1)))
        var fresh = entry(1)
        fresh.title = "Edit"
        XCTAssertFalse(catalog.datasets[0].upsertCollectedEntry(fresh))
        XCTAssertEqual(title(catalog), "Edit")
        XCTAssertEqual(title(catalog, "bilibili"), "Title")
        let data = try JSONEncoder().encode(catalog.datasets)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(Set(json[0].keys), ["id", "name", "collectedEntries", "revision"])
        catalog.datasets = try JSONDecoder().decode([ClassificationDataset].self, from: data)
        XCTAssertEqual(title(catalog), "Edit")
        catalog.datasets[0].collectedEntries = []
        XCTAssertEqual(title(catalog), "Later")
        XCTAssertNil(title(catalog, "bilibili"))
    }
}
