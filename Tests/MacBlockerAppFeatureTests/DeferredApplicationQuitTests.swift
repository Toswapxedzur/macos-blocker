#if os(macOS)
import AppKit
import XCTest
@testable import MacBlockerAppFeature

@MainActor
final class DeferredApplicationQuitTests: XCTestCase {
    func testWarningCancelLeavesAdmissionAndResourcesRunning() async {
        let quit = DeferredApplicationQuit()
        var events: [String] = []
        let result = quit.request(confirm: { events.append("cancel"); return false },
            shutdown: { events.append("stop-admission"); events.append("free-resources") }, reply: { _ in events.append("reply") })
        XCTAssertEqual(result, .terminateCancel)
        XCTAssertNil(quit.task)
        await Task.yield()
        XCTAssertEqual(events, ["cancel"])
    }
    func testRepeatedQuitDefersOnceAndRepliesOnlyAfterCleanupAndFlush() async {
        let quit = DeferredApplicationQuit()
        var events: [String] = []
        var gate: CheckedContinuation<Void, Never>?
        let first = quit.request(confirm: { events.append("confirm"); return true }, shutdown: {
            events.append("stop-admission")
            await withCheckedContinuation { gate = $0 }
            events.append("free-resources")
            events.append("flush")
        }, reply: { XCTAssertTrue($0); events.append("reply") })
        XCTAssertEqual(first, .terminateLater)
        while gate == nil { await Task.yield() }
        let second = quit.request(confirm: { XCTFail("must not show warning twice"); return true },
            shutdown: { XCTFail("must not start cleanup twice") }, reply: { _ in XCTFail("must not reply twice") })
        XCTAssertEqual(second, .terminateLater)
        XCTAssertEqual(events, ["confirm", "stop-admission"])
        gate?.resume()
        await quit.task?.value
        XCTAssertEqual(events, ["confirm", "stop-admission", "free-resources", "flush", "reply"])
    }

    func testUnsavedCancelRepliesFalseBeforeShutdownAndPermitsLaterQuit() async {
        let quit = DeferredApplicationQuit()
        var events: [String] = []
        let first = quit.request(confirm: { true }, prepare: { events.append("unsaved-cancel"); return false },
            shutdown: { XCTFail("Cancel must leave the process running") },
            reply: { XCTAssertFalse($0); events.append("cancel-reply") })
        XCTAssertEqual(first, .terminateLater)
        let cancelled = quit.task
        await cancelled?.value
        XCTAssertNil(quit.task)
        let next = quit.request(confirm: { events.append("confirm-again"); return true },
            prepare: { events.append("saved"); return true },
            shutdown: { events.append("shutdown") }, reply: { XCTAssertTrue($0); events.append("quit-reply") })
        XCTAssertEqual(next, .terminateLater)
        await quit.task?.value
        XCTAssertEqual(events, ["unsaved-cancel", "cancel-reply", "confirm-again", "saved", "shutdown", "quit-reply"])
    }

    func testRepeatedQuitWhileResolvingUnsavedChangesDoesNotDuplicateDecision() async {
        let quit = DeferredApplicationQuit()
        var gate: CheckedContinuation<Bool, Never>?
        var replies: [Bool] = []
        _ = quit.request(confirm: { true }, prepare: { await withCheckedContinuation { gate = $0 } },
            shutdown: { XCTFail("This request will be cancelled") }, reply: { replies.append($0) })
        while gate == nil { await Task.yield() }
        XCTAssertEqual(quit.request(confirm: { XCTFail("Duplicate confirmation"); return true },
            shutdown: { XCTFail("Duplicate shutdown") }, reply: { _ in XCTFail("Duplicate reply") }), .terminateLater)
        let pending = quit.task
        gate?.resume(returning: false)
        await pending?.value
        XCTAssertEqual(replies, [false])
    }
}
#endif
