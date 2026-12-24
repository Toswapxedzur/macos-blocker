#if os(macOS)
import XCTest
@testable import MacBlockerAppFeature

final class RuleAppInventoryTests: XCTestCase {
    struct ProcessID: Hashable {
        let pid, launch: Int
    }

    func testCurrentOrderExitReturnAndReuseOfPID() {
        let a = ProcessID(pid: 1, launch: 1), b = ProcessID(pid: 2, launch: 1)
        let replacement = ProcessID(pid: 1, launch: 2)
        var cache = RuleAppInventory<ProcessID>()
        var reads = 0
        func names(_ processes: [ProcessID]) -> [String] {
            cache.snapshot(processes) { app in
                reads += 1
                return ["name": "\(app.pid)-\(app.launch)"]
            }.compactMap { $0["name"] }
        }
        XCTAssertEqual(names([a, b]), ["1-1", "2-1"])
        XCTAssertEqual(names([b, a]), ["2-1", "1-1"])
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(names([replacement]), ["1-2"])
        XCTAssertEqual(names([b]), ["2-1"])
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(names([]), [])
        XCTAssertEqual(names([b]), ["2-1"])
        XCTAssertEqual(reads, 5)
    }

    func testExpiryDoesNotSlideAndLaunchInvalidatesAnIncompleteRow() {
        var cache = RuleAppInventory<Int>()
        let start = ContinuousClock.now
        XCTAssertTrue(cache.snapshot([1], now: start) { _ in nil }.isEmpty)
        cache.invalidate(1)
        let first = ["appId": "first", "name": "First"]
        let second = ["appId": "second", "name": "Second"]
        XCTAssertEqual(cache.snapshot([1], now: start) { _ in first }, [first])
        XCTAssertEqual(cache.snapshot([1], now: start + .milliseconds(9_999)) { _ in second }, [first])
        XCTAssertEqual(cache.snapshot([1], now: start + .seconds(10)) { _ in second }, [second])
        XCTAssertTrue(cache.snapshot([1], now: start + .seconds(20)) { _ in nil }.isEmpty)
        XCTAssertEqual(cache.snapshot([1], now: start + .seconds(30)) { _ in first }, [first])
    }
}
#endif
