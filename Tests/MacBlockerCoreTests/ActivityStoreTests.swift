import XCTest
import Darwin
@testable import MacBlockerCore

final class ActivityStoreTests: XCTestCase {
    private var root: URL!
    private var calendar: Calendar!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("activity-\(UUID().uuidString)", isDirectory: true)
        calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func store(now: Date) -> ActivityStore {
        ActivityStore(directory: root, now: { now }, calendar: calendar)
    }

    private func day(_ iso: String) -> Date {
        let f = ISO8601DateFormatter()
        return f.date(from: iso)!
    }

    private func record(_ id: String, _ category: ActivityCategory, at date: Date, seconds: Double, key: String = "k", label: String = "L") -> ActivityRecord {
        ActivityRecord(id: id, category: category, startedAt: date, seconds: seconds, key: key, label: label)
    }

    private func allEnabled(idle: Int = 60) -> ActivitySettings {
        var s = ActivitySettings(idleThresholdSeconds: idle)
        for c in ActivityCategory.allCases { s.setEnabled(true, for: c) }
        return s
    }

    func testAllUsageMapIncludesSavedWebsiteOnlyHistoryWhileRecordingIsOff() throws {
        let s = store(now: day("2026-09-20T12:00:00Z"))
        let start = day("2026-09-19T09:00:00Z")
        XCTAssertTrue(s.record(record("site", .webVisit, at: start, seconds: 100, key: "example.org"), settings: allEnabled()))
        XCTAssertTrue(s.record(record("overlap", .webVisit, at: start.addingTimeInterval(20), seconds: 50, key: "example.com"), settings: allEnabled()))
        XCTAssertNotNil(s.saveSettings(ActivitySettings()))

        let detail = s.detail(pick: .all, mapDays: 2, barDays: 2)
        XCTAssertEqual(detail.map.daySeconds, [100, 0], "Saved website time remains in All usage, with overlaps counted once")
        XCTAssertFalse(s.loadSettings().isEnabled(.appUsage))
        XCTAssertFalse(s.loadSettings().isEnabled(.webVisit))
    }

    func testAllUsageMapUnionsAppsAndWebsitesAcrossMidnightWithoutContentTime() {
        let s = store(now: day("2026-09-20T12:00:00Z"))
        let start = day("2026-09-19T23:59:50Z")
        XCTAssertTrue(s.record(record("app", .appUsage, at: start, seconds: 20, key: "browser"), settings: allEnabled()))
        XCTAssertTrue(s.record(record("site", .webVisit, at: start.addingTimeInterval(5), seconds: 30, key: "example.org"), settings: allEnabled()))
        XCTAssertTrue(s.record(record("later", .webVisit, at: day("2026-09-20T00:01:00Z"), seconds: 5), settings: allEnabled()))
        XCTAssertTrue(s.record(record("content", .contentWatched, at: day("2026-09-20T02:00:00Z"), seconds: 600), settings: allEnabled()))

        XCTAssertEqual(s.detail(pick: .all, mapDays: 2, barDays: 2).map.daySeconds, [10, 30])
        XCTAssertEqual(s.detail(pick: .item(.appUsage, "browser"), mapDays: 2, barDays: 2).map.daySeconds, [10, 10])
        XCTAssertEqual(s.detail(pick: .item(.webVisit, "example.org"), mapDays: 2, barDays: 2).map.daySeconds, [5, 25])
    }

    private final class SettingsEvents: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [ActivitySettingsSnapshot] = []
        func append(_ value: ActivitySettingsSnapshot) { lock.lock(); values.append(value); lock.unlock() }
        var snapshots: [ActivitySettingsSnapshot] { lock.lock(); defer { lock.unlock() }; return values }
    }

    func testCommittedSnapshotAllowsObserverReentryAndReturnsExactEarlierCommit() throws {
        let wall = day("2026-10-13T12:00:00Z"), s = store(now: day("2026-10-13T12:00:00Z"))
        let initial = s.settingsSnapshot(), events = SettingsEvents()
        XCTAssertEqual(initial.revision, 0)
        XCTAssertEqual(initial.changedAtMs, 0)
        XCTAssertNotNil(UUID(uuidString: initial.epoch))
        let token = s.observeSettings { snapshot in
            events.append(snapshot)
            _ = s.settingsSnapshot() // Must not run beneath the store lock.
            if snapshot.revision == 1 { s.updateSettings { $0.setEnabled(false, for: .webVisit) } }
        }
        let first = try XCTUnwrap(s.updateSettings { $0.setEnabled(true, for: .webVisit) })
        XCTAssertEqual(first.revision, 1)
        XCTAssertTrue(first.settings.isEnabled(.webVisit))
        XCTAssertEqual(first.changedAtMs, wall.timeIntervalSince1970 * 1000)
        XCTAssertEqual(events.snapshots.map(\.revision), [1, 2])
        XCTAssertEqual(s.settingsSnapshot().revision, 2)
        XCTAssertFalse(s.loadSettings().isEnabled(.webVisit))
        s.removeSettingsObserver(token)
        XCTAssertNotNil(s.saveSettings(first.settings))
        XCTAssertEqual(events.snapshots.count, 2)
        let restarted = ActivityStore(directory: root).settingsSnapshot()
        XCTAssertNotEqual(restarted.epoch, first.epoch)
        XCTAssertEqual(restarted.revision, 0)
        XCTAssertEqual(restarted.settings, first.settings)
        let file = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("settings.json"))) as! [String: Any]
        XCTAssertNil(file["epoch"])
        XCTAssertNil(file["revision"])
        XCTAssertNil(file["changedAtMs"])
        let payload = try XCTUnwrap(file["value"] as? [String: Any])
        XCTAssertNil(payload["epoch"])
        XCTAssertNil(payload["revision"])
        XCTAssertNil(payload["changedAtMs"])
    }

    func testFailedSettingsWriteNeitherNotifiesNorAdvancesRevision() throws {
        let s = store(now: day("2026-10-13T12:00:00Z")), events = SettingsEvents()
        let initial = s.settingsSnapshot(), token = s.observeSettings { events.append($0) }
        defer { s.removeSettingsObserver(token) }
        let destination = root.appendingPathComponent("settings.json")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let marker = destination.appendingPathComponent("retained")
        let bytes = Data("preserve".utf8); try bytes.write(to: marker)
        XCTAssertNil(s.updateSettings { $0.setEnabled(true, for: .webVisit) })
        XCTAssertNil(s.saveSettings(allEnabled()))
        XCTAssertTrue(events.snapshots.isEmpty)
        XCTAssertEqual(s.settingsSnapshot().revision, initial.revision)
        XCTAssertEqual(s.settingsSnapshot().epoch, initial.epoch)
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
        XCTAssertNotNil(s.storageIssue)
    }

    func testConcurrentSettingsUpdatesCaptureEveryCommitAndLoseNoFields() throws {
        let s = store(now: day("2026-10-13T12:00:00Z")), events = SettingsEvents()
        let before = s.settingsSnapshot(), token = s.observeSettings { events.append($0) }
        defer { s.removeSettingsObserver(token) }
        DispatchQueue.concurrentPerform(iterations: 20) { _ in
            _ = s.updateSettings { $0.idleThresholdSeconds += 1 }
        }
        let captured = events.snapshots.sorted { $0.revision < $1.revision }
        XCTAssertEqual(captured.map(\.revision), Array(1...20))
        XCTAssertEqual(Set(captured.map(\.epoch)), [before.epoch])
        XCTAssertEqual(captured.map { $0.settings.idleThresholdSeconds }, (1...20).map { before.settings.idleThresholdSeconds + $0 })
        XCTAssertEqual(s.settingsSnapshot(), try XCTUnwrap(captured.last))
        XCTAssertLessThanOrEqual(s.settingsSnapshot().revision, ActivitySettingsSnapshot.maxRevision)
    }

    func testLoadedEnabledBrowserGrantStartsAtThisStoreLifetime() throws {
        let base = day("2026-10-13T12:00:00Z")
        ActivityStore(directory: root).updateSettings { $0.setEnabled(true, for: .webVisit) }
        var wall = base.addingTimeInterval(100)
        let s = ActivityStore(directory: root, now: { wall }, calendar: calendar)
        let loaded = s.settingsSnapshot()
        XCTAssertEqual(loaded.revision, 0)
        let authorization = ActivityRecordAuthorization(epoch: loaded.epoch, revision: loaded.revision)
        let within = ActivityBrowserRecord(record: record("within", .webVisit, at: base.addingTimeInterval(101), seconds: 1), authorization: authorization, observedEndedAtMs: base.addingTimeInterval(102).timeIntervalSince1970 * 1000)
        let before = ActivityBrowserRecord(record: record("before", .webVisit, at: base.addingTimeInterval(99), seconds: 3), authorization: authorization, observedEndedAtMs: base.addingTimeInterval(102).timeIntervalSince1970 * 1000)
        wall = base.addingTimeInterval(110)
        XCTAssertEqual(s.recordBrowser(within), .stored)
        XCTAssertEqual(s.recordBrowser(before), .rejected)
    }

    func testAuthorizedLateBrowserUsageClipsAtOffAndCannotCreditLaterOrGappedTime() throws {
        let base = day("2026-10-13T12:00:00Z")
        var wall = base
        let s = ActivityStore(directory: root, now: { wall }, calendar: calendar)
        let enabled = try XCTUnwrap(s.updateSettings { $0.setEnabled(true, for: .webVisit) })
        let authorization = ActivityRecordAuthorization(epoch: enabled.epoch.lowercased(), revision: enabled.revision)
        func entry(_ id: String, _ start: Double, _ end: Double, seconds: Double? = nil,
                   auth: ActivityRecordAuthorization? = authorization, category: ActivityCategory = .webVisit) -> ActivityBrowserRecord {
            .init(record: record(id, category, at: base.addingTimeInterval(start), seconds: seconds ?? (end - start)),
                  authorization: auth, observedEndedAtMs: base.addingTimeInterval(end).timeIntervalSince1970 * 1000)
        }
        wall = base.addingTimeInterval(20)
        let off = try XCTUnwrap(s.updateSettings { $0.setEnabled(false, for: .webVisit) })
        wall = base.addingTimeInterval(40)
        let late = entry("late", 10, 30)
        XCTAssertEqual(s.recordBrowser(late), .stored)
        XCTAssertEqual(s.recordBrowser(late), .alreadyStored)
        XCTAssertEqual(s.records(category: .webVisit, from: base, to: wall).map(\.seconds), [10])
        XCTAssertFalse(s.record(record("legacy", .webVisit, at: base, seconds: 3)))
        XCTAssertEqual(s.recordBrowser(entry("after", 21, 30)), .rejected)
        XCTAssertEqual(s.recordBrowser(entry("off-auth", 10, 15, auth: .init(epoch: off.epoch, revision: off.revision))), .rejected)
        XCTAssertEqual(s.recordBrowser(entry("unknown", 10, 15, auth: .init(epoch: enabled.epoch, revision: 999))), .rejected)
        XCTAssertEqual(s.recordBrowser(entry("epoch", 10, 15, auth: .init(epoch: UUID().uuidString, revision: enabled.revision))), .rejected)
        XCTAssertEqual(s.recordBrowser(entry("gap", 10, 30, seconds: 1)), .rejected)
        XCTAssertEqual(s.recordBrowser(entry("future", 10, 50)), .rejected)
        XCTAssertEqual(s.recordBrowser(entry("before", -2, 10)), .rejected)
        XCTAssertEqual(s.recordBrowser(entry("missing", 10, 15, auth: nil)), .rejected)
        XCTAssertEqual(s.recordBrowser(entry("app", 10, 15, category: .appUsage)), .rejected)
        XCTAssertEqual(s.recordBrowser(entry("late", 10, 19)), .rejected, "An ID cannot acknowledge a different payload")
    }

    func testBrowserGrantsSurviveContinuousOnEditsButAreBoundedAndExternalOffFailsClosed() throws {
        let base = day("2026-10-13T12:00:00Z")
        var wall = base
        let s = ActivityStore(directory: root, now: { wall }, calendar: calendar)
        let enabled = try XCTUnwrap(s.updateSettings { $0.setEnabled(true, for: .contentWatched) })
        let old = ActivityRecordAuthorization(epoch: enabled.epoch, revision: enabled.revision)
        wall = base.addingTimeInterval(10)
        s.updateSettings { $0.retentionDays = 100 }
        wall = base.addingTimeInterval(30)
        let interval = ActivityBrowserRecord(record: record("continuous", .contentWatched, at: base.addingTimeInterval(1), seconds: 19), authorization: old, observedEndedAtMs: base.addingTimeInterval(20).timeIntervalSince1970 * 1000)
        XCTAssertEqual(s.recordBrowser(interval), .stored)
        for _ in 0..<256 { s.updateSettings { $0.idleThresholdSeconds += 1 } }
        XCTAssertEqual(s.recordBrowser(interval), .rejected, "Expired grants are not reconstructed from saved flags")
        let fresh = s.settingsSnapshot()
        let freshEntry = ActivityBrowserRecord(record: record("fresh", .contentWatched, at: wall.addingTimeInterval(1), seconds: 1), authorization: .init(epoch: fresh.epoch, revision: fresh.revision), observedEndedAtMs: wall.addingTimeInterval(2).timeIntervalSince1970 * 1000)
        wall = wall.addingTimeInterval(5)
        XCTAssertEqual(s.recordBrowser(freshEntry), .stored)
        ActivityStore(directory: root).updateSettings { $0.setEnabled(false, for: .contentWatched) }
        XCTAssertEqual(s.recordBrowser(freshEntry), .rejected, "External OFF has no authoritative known cutoff")
    }

    func testAuthorizedBrowserDestinationFailureRemainsPendingWithoutReplacingData() throws {
        let base = day("2026-10-13T12:00:00Z")
        var wall = base
        let s = ActivityStore(directory: root, now: { wall }, calendar: calendar)
        let on = try XCTUnwrap(s.updateSettings { $0.setEnabled(true, for: .webVisit) })
        let destination = root.appendingPathComponent("web-visit/2026-10-13.json")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let marker = destination.appendingPathComponent("retained"), bytes = Data("preserved".utf8)
        try bytes.write(to: marker)
        wall = base.addingTimeInterval(10)
        let entry = ActivityBrowserRecord(record: record("pending", .webVisit, at: base.addingTimeInterval(1), seconds: 3), authorization: .init(epoch: on.epoch, revision: on.revision), observedEndedAtMs: base.addingTimeInterval(4).timeIntervalSince1970 * 1000)
        XCTAssertEqual(s.recordBrowser(entry), .pending)
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
    }

    // MARK: privacy invariant

    func testWatchedFactsSaveAuthorsOnceAndFreezeTags() throws {
        let s = store(now: day("2026-09-29T12:00:00Z"))
        s.record(ActivityRecord(id: "w1", category: .contentWatched, startedAt: day("2026-09-29T09:00:00Z"), seconds: 60, key: "youtube:a", label: "A"), settings: allEnabled())
        let icon = "data:image/jpeg;base64,AAAA"
        let math = ActivityTag(id: "t1", name: "Math", color: "#2563eb")
        s.recordWatchedFacts([
            ActivityWatchedEntry(videoKey: "youtube:a", authorID: "youtube:channel:UC1", authorName: "Chan", authorIcon: icon),
            ActivityWatchedEntry(videoKey: "youtube:b", authorID: "youtube:channel:UC1", authorName: "Chan", tags: [math]),
            ActivityWatchedEntry(videoKey: "youtube:c", authorID: "youtube:channel:UC2", authorName: "Other", authorIcon: "https://not-a-data-uri")
        ])
        // Tags come later for a, once; b's tags never change after.
        s.recordWatchedFacts([
            ActivityWatchedEntry(videoKey: "youtube:a", tags: [math]),
            ActivityWatchedEntry(videoKey: "youtube:b", tags: [ActivityTag(id: "t2", name: "Music", color: "#db2777")])
        ])
        let facts = s.watchedFacts(for: ["youtube:a", "youtube:b", "youtube:c", "youtube:z"])
        XCTAssertEqual(facts["youtube:a"]?.author, ActivityAuthor(name: "Chan", icon: icon))
        XCTAssertEqual(facts["youtube:a"]?.tags, [math])
        XCTAssertEqual(facts["youtube:b"]?.author?.icon, icon)  // one icon per author
        XCTAssertEqual(facts["youtube:b"]?.tags, [math])
        XCTAssertEqual(facts["youtube:c"]?.author, ActivityAuthor(name: "Other", icon: nil))  // only data URIs
        XCTAssertNil(facts["youtube:c"]?.tags)
        XCTAssertNil(facts["youtube:z"])
        // Kept as long as the video's watched records: b and c have none.
        s.prune(settings: allEnabled())
        XCTAssertEqual(Set(s.watchedFacts(for: ["youtube:a", "youtube:b", "youtube:c"]).keys), ["youtube:a"])
        s.delete(category: .contentWatched)
        XCTAssertTrue(s.watchedFacts(for: ["youtube:a"]).isEmpty)
    }

    func testContentYearMapCountsOnlyTheFocusedTags() throws {
        let s = store(now: day("2026-09-29T12:00:00Z"))
        s.record(ActivityRecord(id: "a", category: .contentWatched, startedAt: day("2026-09-29T09:00:00Z"), seconds: 600, key: "youtube:a", label: "A"), settings: allEnabled())
        s.record(ActivityRecord(id: "b", category: .contentWatched, startedAt: day("2026-09-29T10:00:00Z"), seconds: 300, key: "youtube:b", label: "B"), settings: allEnabled())
        s.recordWatchedFacts([
            ActivityWatchedEntry(videoKey: "youtube:a", tags: [ActivityTag(id: "minecraft", name: "Minecraft", color: "#00ff00")]),
            ActivityWatchedEntry(videoKey: "youtube:b", tags: [ActivityTag(id: "music", name: "Music", color: "#ff0000")]),
        ])
        XCTAssertEqual(s.contentHistory(tagIDs: nil, days: 7).daySeconds.last, 900)
        XCTAssertEqual(s.contentHistory(tagIDs: ["gaming", "minecraft"], days: 7).daySeconds.last, 600)
        XCTAssertEqual(s.contentHistory(tagIDs: ["music"], days: 7).daySeconds.count, 7)
    }

    func testDisabledCategoryWritesNothing() throws {
        let s = store(now: day("2026-09-19T12:00:00Z"))
        // default settings = all categories OFF
        XCTAssertFalse(s.record(record("a", .appUsage, at: day("2026-09-19T09:00:00Z"), seconds: 100)))
        XCTAssertTrue(s.aggregate(category: .appUsage, from: day("2026-09-19T00:00:00Z"), to: day("2026-09-19T23:59:59Z")).isEmpty)
    }

    func testEnabledCategoryRecordsAndDisablingStopsMidStream() throws {
        let s = store(now: day("2026-09-19T12:00:00Z"))
        var settings = allEnabled()
        XCTAssertTrue(s.record(record("a", .webVisit, at: day("2026-09-19T09:00:00Z"), seconds: 30, key: "youtube.com"), settings: settings))
        settings.setEnabled(false, for: .webVisit)
        XCTAssertFalse(s.record(record("b", .webVisit, at: day("2026-09-19T09:05:00Z"), seconds: 30, key: "youtube.com"), settings: settings))
        let agg = s.aggregate(category: .webVisit, from: day("2026-09-19T00:00:00Z"), to: day("2026-09-19T23:59:59Z"))
        XCTAssertEqual(agg.map(\.seconds), [30])
    }

    func testNonPositiveSecondsIgnored() throws {
        let s = store(now: day("2026-09-19T12:00:00Z"))
        XCTAssertFalse(s.record(record("a", .appUsage, at: day("2026-09-19T09:00:00Z"), seconds: 0), settings: allEnabled()))
    }

    // MARK: idempotent replay

    func testReplayOfSameIdIsIdempotent() throws {
        let s = store(now: day("2026-09-19T12:00:00Z"))
        let r = record("dup", .contentWatched, at: day("2026-09-19T09:00:00Z"), seconds: 200, key: "youtube:abc")
        XCTAssertTrue(s.record(r, settings: allEnabled()))
        XCTAssertFalse(s.record(r, settings: allEnabled()), "same id must not double-count")
        let agg = s.aggregate(category: .contentWatched, from: day("2026-09-19T00:00:00Z"), to: day("2026-09-19T23:59:59Z"))
        XCTAssertEqual(agg.map(\.seconds), [200])
    }

    // MARK: aggregation

    func testAggregateSumsByKeyLargestFirst() throws {
        let s = store(now: day("2026-09-20T12:00:00Z"))
        let settings = allEnabled()
        s.record(record("1", .appUsage, at: day("2026-09-19T09:00:00Z"), seconds: 100, key: "com.chrome", label: "Chrome"), settings: settings)
        s.record(record("2", .appUsage, at: day("2026-09-19T10:00:00Z"), seconds: 50, key: "com.chrome", label: "Chrome"), settings: settings)
        s.record(record("3", .appUsage, at: day("2026-09-20T10:00:00Z"), seconds: 300, key: "com.code", label: "Code"), settings: settings)
        let agg = s.aggregate(category: .appUsage, from: day("2026-09-19T00:00:00Z"), to: day("2026-09-20T23:59:59Z"))
        XCTAssertEqual(agg.map(\.key), ["com.code", "com.chrome"])
        XCTAssertEqual(agg.first?.seconds, 300)
        XCTAssertEqual(agg.last?.seconds, 150)
    }

    func testSessionsCrossingMidnightAreClippedWithoutChangingStoredRecords() throws {
        let midnight = day("2026-10-07T00:00:00Z")
        let s = store(now: midnight.addingTimeInterval(600))
        for category in ActivityCategory.allCases {
            s.record(record(category.rawValue, category, at: midnight.addingTimeInterval(-300), seconds: 900), settings: allEnabled())
            let today = s.records(category: category, from: midnight, to: midnight.addingTimeInterval(600))
            XCTAssertEqual(today.count, 1)
            XCTAssertEqual(today.first?.startedAt, midnight)
            XCTAssertEqual(today.first?.seconds, 600)
            let yesterday = s.aggregate(category: category, from: midnight.addingTimeInterval(-3600), to: midnight)
            XCTAssertEqual(yesterday.first?.seconds, 300)
            let whole = s.records(category: category, from: midnight.addingTimeInterval(-3600), to: midnight.addingTimeInterval(3600))
            XCTAssertEqual(whole.first?.seconds, 900)
        }
        let dashboard = s.dashboardSnapshot(from: midnight, to: midnight.addingTimeInterval(600))
        XCTAssertEqual(dashboard.app.totalSeconds, 600)
        XCTAssertEqual(dashboard.app.bars.first?.seconds, 600)
        XCTAssertEqual(dashboard.app.timeline.first?.seconds, 600)
        XCTAssertEqual(dashboard.web.totalSeconds, 600)
        XCTAssertEqual(dashboard.watched.first?.seconds, 600)
    }

    func testMultiDaySessionAndPartialRangeCountOnlyTheirOverlap() throws {
        let midnight = day("2026-10-07T00:00:00Z")
        let s = store(now: midnight.addingTimeInterval(600))
        s.record(record("long", .appUsage, at: midnight.addingTimeInterval(-172800), seconds: 173400), settings: allEnabled())
        let partial = s.records(category: .appUsage, from: midnight.addingTimeInterval(100), to: midnight.addingTimeInterval(200))
        XCTAssertEqual(partial.first?.seconds, 100)
        XCTAssertEqual(partial.first?.startedAt, midnight.addingTimeInterval(100))
        XCTAssertTrue(s.records(category: .appUsage, from: midnight.addingTimeInterval(600), to: midnight.addingTimeInterval(1200)).isEmpty)
        XCTAssertTrue(s.records(category: .appUsage, from: midnight, to: midnight).isEmpty)
    }

    func testAggregateRespectsRangeBoundaries() throws {
        let s = store(now: day("2026-09-20T12:00:00Z"))
        let settings = allEnabled()
        s.record(record("in", .appUsage, at: day("2026-09-19T09:00:00Z"), seconds: 100), settings: settings)
        s.record(record("out", .appUsage, at: day("2026-09-17T09:00:00Z"), seconds: 999), settings: settings)
        let agg = s.aggregate(category: .appUsage, from: day("2026-09-18T00:00:00Z"), to: day("2026-09-20T00:00:00Z"))
        XCTAssertEqual(agg.map(\.seconds), [100])
    }

    // MARK: reaper

    func testPruneDeletesBeyondRetentionKeepsWithin() throws {
        let s = store(now: day("2026-09-19T12:00:00Z"))
        var settings = allEnabled()
        settings.set(ActivityCategorySettings(enabled: true, retentionDays: 7), for: .appUsage)
        s.record(record("old", .appUsage, at: day("2026-09-01T09:00:00Z"), seconds: 100), settings: settings)
        s.record(record("new", .appUsage, at: day("2026-09-18T09:00:00Z"), seconds: 100), settings: settings)
        s.prune(settings: settings)
        let agg = s.aggregate(category: .appUsage, from: day("2026-08-01T00:00:00Z"), to: day("2026-09-19T23:59:59Z"))
        XCTAssertEqual(agg.map(\.seconds), [100])
        XCTAssertEqual(s.records(category: .appUsage, from: day("2026-08-01T00:00:00Z"), to: day("2026-09-19T23:59:59Z")).map(\.id), ["new"])
    }

    func testKindsFollowTheGlobalKeepUnlessSet() throws {
        let s = store(now: day("2026-09-19T12:00:00Z"))
        var settings = allEnabled()
        settings.retentionDays = 7
        settings.set(ActivityCategorySettings(enabled: true, retentionDays: 0), for: .webVisit)
        s.record(record("oldApp", .appUsage, at: day("2026-09-01T09:00:00Z"), seconds: 100), settings: settings)
        s.record(record("oldWeb", .webVisit, at: day("2026-09-01T09:00:00Z"), seconds: 100), settings: settings)
        s.prune(settings: settings)
        let range = (day("2026-08-01T00:00:00Z"), day("2026-09-19T23:59:59Z"))
        XCTAssertTrue(s.records(category: .appUsage, from: range.0, to: range.1).isEmpty)  // follows the global 7 days
        XCTAssertEqual(s.records(category: .webVisit, from: range.0, to: range.1).map(\.id), ["oldWeb"])  // its own: forever
    }

    func testSettingsSavedBeforeTheGlobalKeepFollowIt() throws {
        let old = #"{"byCategory":{"app-usage":{"enabled":true,"retentionDays":30}},"idleThresholdSeconds":60}"#
        let settings = try JSONDecoder().decode(ActivitySettings.self, from: Data(old.utf8))
        XCTAssertEqual(settings.retentionDays, 365)
        XCTAssertNil(settings.settings(for: .appUsage).retentionDays)
        XCTAssertTrue(settings.isEnabled(.appUsage))
        XCTAssertEqual(settings.effectiveRetentionDays(for: .appUsage), 365)
    }

    func testRetentionZeroKeepsEverything() throws {
        let s = store(now: day("2026-12-31T12:00:00Z"))
        var settings = allEnabled()
        settings.set(ActivityCategorySettings(enabled: true, retentionDays: 0), for: .appUsage)
        s.record(record("ancient", .appUsage, at: day("2020-01-01T09:00:00Z"), seconds: 100), settings: settings)
        s.prune(settings: settings)
        XCTAssertEqual(s.records(category: .appUsage, from: day("2019-01-01T00:00:00Z"), to: day("2026-12-31T23:59:59Z")).map(\.id), ["ancient"])
    }

    // MARK: deletion

    func testDeleteAllAndDeleteCategory() throws {
        let s = store(now: day("2026-09-20T12:00:00Z"))
        let settings = allEnabled()
        s.record(record("1", .appUsage, at: day("2026-09-19T08:00:00Z"), seconds: 10), settings: settings)
        s.record(record("2", .webVisit, at: day("2026-09-19T08:00:00Z"), seconds: 10, key: "a"), settings: settings)
        s.delete(category: .appUsage)
        XCTAssertTrue(s.records(category: .appUsage, from: day("2026-09-19T00:00:00Z"), to: day("2026-09-19T23:59:59Z")).isEmpty)
        XCTAssertFalse(s.records(category: .webVisit, from: day("2026-09-19T00:00:00Z"), to: day("2026-09-19T23:59:59Z")).isEmpty)
        s.deleteAllRecords()
        XCTAssertTrue(s.records(category: .webVisit, from: day("2026-09-19T00:00:00Z"), to: day("2026-09-19T23:59:59Z")).isEmpty)
    }

    // MARK: settings round-trip

    func testSettingsRoundTrip() throws {
        let s = store(now: day("2026-09-19T12:00:00Z"))
        var settings = ActivitySettings(idleThresholdSeconds: 120)
        settings.set(ActivityCategorySettings(enabled: true, retentionDays: 14), for: .contentWatched)
        s.saveSettings(settings)
        let loaded = s.loadSettings()
        XCTAssertEqual(loaded.idleThresholdSeconds, 120)
        XCTAssertTrue(loaded.isEnabled(.contentWatched))
        XCTAssertEqual(loaded.settings(for: .contentWatched).retentionDays, 14)
        XCTAssertFalse(loaded.isEnabled(.appUsage))
    }

    func testDefaultsAreOffAYearSixtySecondIdle() throws {
        let settings = ActivitySettings()
        XCTAssertEqual(settings.idleThresholdSeconds, 60)
        for c in ActivityCategory.allCases {
            XCTAssertFalse(settings.isEnabled(c))
            XCTAssertNil(settings.settings(for: c).retentionDays)  // follows the global Keep
            XCTAssertEqual(settings.effectiveRetentionDays(for: c), 365)
        }
        XCTAssertEqual(settings.retentionDays, 365)
    }
    func testStorageRefusalsSurviveOtherHealthyReadsAndRecoverPerFile() throws {
        let s = store(now: day("2026-10-13T12:00:00Z"))
        XCTAssertNotNil(s.saveSettings(ActivitySettings()))
        let group = ActivityGroup(id: "retained", name: "Retained", merge: false, members: [])
        guard case .success = s.saveGroup(group) else { return XCTFail("Seed group") }
        let settingsURL = root.appendingPathComponent("settings.json")
        let groupsURL = root.appendingPathComponent("groups.json")
        let settings = try Data(contentsOf: settingsURL), groups = try Data(contentsOf: groupsURL)
        let future = Data(#"{"storageMetadata":{"format":"activity.settings","schemaVersion":99,"product":"mac","writtenByAppVersion":"4.0.3"},"value":{"retained":"future"}}"#.utf8)
        let malformed = Data("{".utf8)
        try future.write(to: settingsURL); try malformed.write(to: groupsURL)
        _ = s.loadSettings(); _ = s.groups()
        XCTAssertNil(s.updateSettings { $0.setEnabled(true, for: .appUsage) })
        XCTAssertEqual(try Data(contentsOf: settingsURL), future)
        XCTAssertEqual(try Data(contentsOf: groupsURL), malformed)
        XCTAssertNotNil(s.storageIssue)
        try settings.write(to: settingsURL)
        XCTAssertNotNil(s.updateSettings { $0.setEnabled(false, for: .appUsage) })
        XCTAssertNotNil(s.storageIssue, "Repairing settings cannot clear a different refused file")
        try groups.write(to: groupsURL)
        XCTAssertEqual(s.groups().map(\.id), ["retained"])
        XCTAssertNil(s.storageIssue)
    }

    func testReadableOldSettingsDoNotHideFailedAtomicWriteUntilSuccessfulRetry() throws {
        guard geteuid() != 0 else { throw XCTSkip("Permission refusal requires an unprivileged user") }
        let s = store(now: day("2026-10-13T12:00:00Z"))
        XCTAssertNotNil(s.saveSettings(ActivitySettings()))
        let file = root.appendingPathComponent("settings.json"), bytes = try Data(contentsOf: root.appendingPathComponent("settings.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        XCTAssertNil(s.updateSettings { $0.setEnabled(true, for: .webVisit) })
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertFalse(s.loadSettings().isEnabled(.webVisit))
        _ = s.groups()
        XCTAssertNotNil(s.storageIssue, "The page rereads old settings immediately after a refused write")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        XCTAssertNotNil(s.updateSettings { $0.setEnabled(true, for: .webVisit) })
        XCTAssertNil(s.storageIssue)
        XCTAssertTrue(s.loadSettings().isEnabled(.webVisit))
    }

    func testInaccessibleSettingsDoNotBecomeAnEmptyHealthyStore() throws {
        guard geteuid() != 0 else { throw XCTSkip("Permission refusal requires an unprivileged user") }
        let s = store(now: day("2026-10-13T12:00:00Z"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("settings.json"), malformed = Data("{".utf8)
        try malformed.write(to: file)
        _ = s.loadSettings()
        XCTAssertNotNil(s.storageIssue)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        _ = s.loadSettings()
        XCTAssertNotNil(s.storageIssue, "An unsearchable ancestor is not evidence of file absence")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        XCTAssertEqual(try Data(contentsOf: file), malformed)
        try FileManager.default.removeItem(at: file)
        _ = s.loadSettings()
        XCTAssertNil(s.storageIssue, "A confirmed missing optional settings file is a healthy fresh store")
    }

    func testRetentionSurfacesFutureRecordRefusalAndExplicitDeletionClearsIt() throws {
        let s = store(now: day("2026-10-13T12:00:00Z"))
        let folder = root.appendingPathComponent("app-usage")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("2025-01-01.json")
        let future = Data(#"{"storageMetadata":{"format":"activity.records.app-usage","schemaVersion":99,"product":"mac","writtenByAppVersion":"4.0.3"},"value":[]}"#.utf8)
        try future.write(to: file)
        s.prune(settings: allEnabled())
        XCTAssertEqual(try Data(contentsOf: file), future)
        _ = s.loadSettings(); _ = s.groups()
        XCTAssertNotNil(s.storageIssue)
        s.delete(category: .appUsage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(s.storageIssue, "An explicitly deleted refused file no longer blocks recovery")
    }

    private func replacingPayload(at file: URL, with value: Any) throws -> Data {
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        document["value"] = value
        return try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
    }

    func testMalformedRecordMembersAreNeverReplacedByAnEmptyDay() throws {
        let start = day("2026-10-13T09:00:00Z"), s = store(now: day("2026-10-13T12:00:00Z"))
        for category in ActivityCategory.allCases {
            XCTAssertTrue(s.record(record("kept", category, at: start, seconds: 10), settings: allEnabled()))
            let file = root.appendingPathComponent(category.rawValue).appendingPathComponent("2026-10-13.json")
            let healthy = try Data(contentsOf: file)
            let document = try XCTUnwrap(JSONSerialization.jsonObject(with: healthy) as? [String: Any])
            var rows = try XCTUnwrap(document["value"] as? [[String: Any]])
            rows[0]["seconds"] = "invalid but retained"
            let malformed = try replacingPayload(at: file, with: rows)
            try malformed.write(to: file)
            let incoming = record("new", category, at: start.addingTimeInterval(20), seconds: 5)
            XCTAssertFalse(s.record(incoming, settings: allEnabled()))
            XCTAssertEqual(try Data(contentsOf: file), malformed)
            XCTAssertNotNil(s.storageIssue)
            try healthy.write(to: file)
            XCTAssertTrue(s.record(incoming, settings: allEnabled()))
            XCTAssertEqual(s.records(category: category, from: start, to: start.addingTimeInterval(60)).map(\.id), ["kept", "new"])
            XCTAssertNil(s.storageIssue)
        }
    }

    func testMalformedBrowserDayStaysPendingUntilRepairThenStoresExactlyOnce() throws {
        let base = day("2026-10-13T09:00:00Z")
        var wall = base
        let s = ActivityStore(directory: root, now: { wall }, calendar: calendar)
        let enabled = try XCTUnwrap(s.updateSettings { $0.setEnabled(true, for: .webVisit) })
        let authorization = ActivityRecordAuthorization(epoch: enabled.epoch, revision: enabled.revision)
        func entry(_ id: String, _ offset: Double) -> ActivityBrowserRecord {
            .init(record: record(id, .webVisit, at: base.addingTimeInterval(offset), seconds: 2),
                  authorization: authorization, observedEndedAtMs: base.addingTimeInterval(offset + 2).timeIntervalSince1970 * 1000)
        }
        wall = base.addingTimeInterval(30)
        XCTAssertEqual(s.recordBrowser(entry("kept", 2)), .stored)
        let file = root.appendingPathComponent("web-visit/2026-10-13.json")
        let healthy = try Data(contentsOf: file)
        let malformed = try replacingPayload(at: file, with: 0)
        try malformed.write(to: file)
        let incoming = entry("pending", 10)
        XCTAssertEqual(s.recordBrowser(incoming), .pending)
        XCTAssertEqual(s.recordBrowser(incoming), .pending)
        XCTAssertEqual(try Data(contentsOf: file), malformed)
        try healthy.write(to: file)
        XCTAssertEqual(s.recordBrowser(incoming), .stored)
        XCTAssertEqual(s.recordBrowser(incoming), .alreadyStored)
        XCTAssertEqual(s.records(category: .webVisit, from: base, to: wall).map(\.id), ["kept", "pending"])
        XCTAssertNil(s.storageIssue)
    }

    func testMetadataWritersPreserveDecoderRejectedEnvelopesAndLegacyBytes() throws {
        let s = store(now: day("2026-10-13T12:00:00Z"))
        func refusesAndRecovers(_ name: String, attempt: () -> Void) throws {
            let file = root.appendingPathComponent(name), healthy = try Data(contentsOf: file)
            for malformed in [try replacingPayload(at: file, with: 0), Data("0".utf8)] {
                try malformed.write(to: file)
                attempt()
                XCTAssertEqual(try Data(contentsOf: file), malformed, name)
                XCTAssertNotNil(s.storageIssue, name)
                try healthy.write(to: file)
                attempt()
                XCTAssertNotEqual(try Data(contentsOf: file), healthy, "A repaired file must accept the same writer: \(name)")
                XCTAssertNil(s.storageIssue, name)
            }
        }
        XCTAssertNotNil(s.saveSettings(ActivitySettings()))
        try refusesAndRecovers("settings.json") { _ = s.updateSettings { $0.setEnabled(true, for: .appUsage) } }
        _ = s.saveGroup(ActivityGroup(id: "kept", name: "Kept", merge: false, members: []))
        try refusesAndRecovers("groups.json") { _ = s.saveGroup(ActivityGroup(id: "new", name: "New", merge: false, members: [])) }
        XCTAssertEqual(Set(s.groups().map(\.id)), ["kept", "new"])
        s.mergeWebIcons(["kept.example": "data:image/png;base64,YQ=="])
        try refusesAndRecovers("web-icons.json") { s.mergeWebIcons(["new.example": "data:image/png;base64,Yg=="]) }
        _ = s.colorIndices(for: ["app|kept"])
        try refusesAndRecovers("colors.json") { _ = s.colorIndices(for: ["app|new"]) }
        XCTAssertEqual(s.colorIndices(for: ["app|kept", "app|new"]), ["app|kept": 0, "app|new": 1])
        s.recordWatchedFacts([.init(videoKey: "youtube:kept", authorID: "creator", authorName: "Kept")])
        try refusesAndRecovers("watched-facts.json") { s.recordWatchedFacts([.init(videoKey: "youtube:new", authorID: "other", authorName: "New")]) }
        XCTAssertEqual(s.watchedFacts(for: ["youtube:kept", "youtube:new"]).count, 2)
    }

    func testUnreadableWatchedHistoryNeverPrunesHealthyFacts() throws {
        let start = day("2026-10-13T09:00:00Z"), s = store(now: day("2026-10-13T12:00:00Z"))
        XCTAssertTrue(s.record(record("kept", .contentWatched, at: start, seconds: 10, key: "youtube:kept"), settings: allEnabled()))
        s.recordWatchedFacts([.init(videoKey: "youtube:kept", authorID: "creator", authorName: "Kept")])
        let file = root.appendingPathComponent("content-watched/2026-10-13.json")
        let healthy = try Data(contentsOf: file), malformed = try replacingPayload(at: file, with: 0)
        let facts = root.appendingPathComponent("watched-facts.json"), before = try Data(contentsOf: facts)
        try malformed.write(to: file)
        s.prune(settings: allEnabled())
        XCTAssertEqual(try Data(contentsOf: facts), before)
        XCTAssertEqual(try Data(contentsOf: file), malformed)
        XCTAssertNotNil(s.storageIssue)
        try healthy.write(to: file)
        s.prune(settings: allEnabled())
        XCTAssertEqual(try Data(contentsOf: facts), before)
        XCTAssertNil(s.storageIssue)
    }

    func testUnreadableWatchedDirectoryNeverPrunesHealthyFacts() throws {
        guard geteuid() != 0 else { throw XCTSkip("Requires ordinary-user permission refusal") }
        let start = day("2026-10-13T09:00:00Z"), s = store(now: day("2026-10-13T12:00:00Z"))
        XCTAssertTrue(s.record(record("kept", .contentWatched, at: start, seconds: 10, key: "youtube:kept"), settings: allEnabled()))
        s.recordWatchedFacts([.init(videoKey: "youtube:kept", authorID: "creator", authorName: "Kept")])
        let folder = root.appendingPathComponent("content-watched"), facts = root.appendingPathComponent("watched-facts.json")
        let before = try Data(contentsOf: facts)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        s.prune(settings: allEnabled())
        XCTAssertEqual(try Data(contentsOf: facts), before)
        XCTAssertNotNil(s.storageIssue)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        s.prune(settings: allEnabled())
        XCTAssertEqual(try Data(contentsOf: facts), before)
        XCTAssertNil(s.storageIssue)
    }

    func testAutomaticRetentionPreservesMalformedRecordsAndUnreadablePolicy() throws {
        let s = store(now: day("2026-10-13T12:00:00Z")), old = day("2020-01-01T12:00:00Z")
        var forever = allEnabled(); forever.retentionDays = 0
        XCTAssertNotNil(s.saveSettings(forever))
        XCTAssertTrue(s.record(record("kept", .appUsage, at: old, seconds: 10), settings: forever))
        let file = root.appendingPathComponent("app-usage/2020-01-01.json"), healthy = try Data(contentsOf: file)
        let settings = root.appendingPathComponent("settings.json"), healthySettings = try Data(contentsOf: settings)
        try replacingPayload(at: settings, with: 0).write(to: settings)
        s.prune()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try? Data(contentsOf: file), healthy)
        try healthySettings.write(to: settings)
        _ = s.loadSettings()
        try healthy.write(to: file)
        let malformed = try replacingPayload(at: file, with: 0); try malformed.write(to: file)
        s.prune(settings: allEnabled())
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try? Data(contentsOf: file), malformed)
        s.delete(category: .appUsage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "Explicit user deletion remains the recovery route")
        XCTAssertNil(s.storageIssue)
    }

    func testCompatibleAlphaActivityMigratesOnceAndFutureSettingsStayUnchanged() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("settings.json")
        let original = ActivitySettings()
        try JSONEncoder().encode(original).write(to: file)
        let store = ActivityStore(directory: root)
        XCTAssertEqual(store.loadSettings(), original)
        let migrated = try Data(contentsOf: file)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: migrated) as? [String: Any])
        XCTAssertNotNil(object["storageMetadata"])
        XCTAssertEqual(store.loadSettings(), original)
        XCTAssertEqual(try Data(contentsOf: file), migrated)
        let future = Data(#"{"storageMetadata":{"format":"activity.settings","schemaVersion":99,"product":"mac","writtenByAppVersion":"9.0.0"},"value":{"future":"keep"}}"#.utf8)
        try future.write(to: file)
        _ = store.loadSettings()
        store.saveSettings(original)
        XCTAssertNotNil(store.storageIssue)
        XCTAssertEqual(try Data(contentsOf: file), future)
    }

}
