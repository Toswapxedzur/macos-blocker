import XCTest
@testable import MacBlockerAppFeature
import MacBlockerCore

/// Linked groups share their WHOLE definition (owner 2026-09-24): the policy
/// scalars and every entry's scope lines. A member's first contribution unions
/// its entries into the shared lines; afterwards latest edit wins.
final class ClusterScopesShareTests: XCTestCase {
    private func linkedHub() -> ConnectionHub {
        let hub = ConnectionHub()
        hub.setRoster(program: "macapp", groups: [["id": "m1", "name": "Focus"]])
        hub.setRoster(program: "chrome", groups: [["id": "c1", "name": "Focus"]])
        XCTAssertNil(hub.linkGroups(program: "macapp", groupId: "m1", targetProgram: "chrome", targetGroupId: "c1"))
        return hub
    }

    private func keys(_ lines: [[String: Any]]?) -> [String] {
        (lines ?? []).map(ConnectionHub.scopeEntryKey)
    }

    /// The Mac group's shared lines as enforcement reads them (the overlay).
    private func sharedScopes(_ hub: ConnectionHub) -> [[String: Any]]? {
        let document: [String: Any] = ["blockedGroups": [["id": "m1", "name": "Focus"]]]
        let groups = hub.overlayShared(onto: document)["blockedGroups"] as? [[String: Any]]
        return groups?.first?["scopes"] as? [[String: Any]]
    }

    func testGroupsOfAnyTypeCanBeLinked() throws {
        let hub = ConnectionHub()
        hub.setRoster(program: "macapp", groups: [["id": "m1", "name": "Focus", "type": "site"]])
        hub.setRoster(program: "chrome", groups: [["id": "c1", "name": "Focus", "type": "youtube"]])
        XCTAssertNil(hub.linkGroups(program: "chrome", groupId: "c1", targetProgram: "macapp", targetGroupId: "m1"))
        hub.applySync(program: "chrome", groupId: "c1", contribution: ["scalars": ["mode": "instant"]], ts: 1)
        hub.applySync(program: "macapp", groupId: "m1", contribution: ["scopes": [[String: Any]]()], ts: 0)
        let overlaid = hub.overlayShared(onto: ["blockedGroups": [["id": "m1", "name": "Focus", "mode": "after-minutes"]]])
        XCTAssertEqual((overlaid["blockedGroups"] as? [[String: Any]])?.first?["mode"] as? String, "instant",
                       "a cluster formed although the types differ, and the Mac reads its shared policy")
    }

    func testEnforcementReadsTheLiveSharedDefinitionAndNewerSnooze() throws {
        let hub = linkedHub()
        let now = Date().timeIntervalSince1970 * 1000
        hub.applySync(program: "chrome", groupId: "c1", contribution: [
            "scalars": ["allowedMinutes": 45],
            "scopes": [["id": "site-1", "surface": "site", "platform": NSNull(), "action": "block", "sites": ["x.com"], "sitesExcept": false],
                       // A browser never brings Apps lines (the scope line): this one is dropped.
                       ["id": "apps-1", "surface": "apps", "platform": NSNull(), "action": "block", "apps": [["id": "com.hnc.Discord"]]]],
            "snooze": ["startsAtMs": now, "untilMs": now + 600_000, "cooldownUntilMs": now + 600_000, "changedAtMs": now],
            "snoozeTs": now
        ], ts: 5)
        // Both originals must arrive before any scope union can be adopted.
        hub.applySync(program: "macapp", groupId: "m1", contribution: ["scopes": [[String: Any]]()], ts: 0)
        let stored: [String: Any] = [
            "blockedGroups": [["id": "m1", "name": "Focus", "allowedMinutes": 15]],
            "groupSnoozes": ["m1": ["startsAtMs": now - 5_000, "untilMs": now - 1_000, "cooldownUntilMs": now - 1_000]]
        ]
        let overlaid = hub.overlayShared(onto: stored)
        let group = try XCTUnwrap((overlaid["blockedGroups"] as? [[String: Any]])?.first)
        XCTAssertEqual(group["allowedMinutes"] as? Int, 45, "the shared policy, even with no editor open")
        XCTAssertEqual(keys(group["scopes"] as? [[String: Any]]), ["site"], "the shared entries: the browser's own lines only")
        let snooze = try XCTUnwrap((overlaid["groupSnoozes"] as? [String: Any])?["m1"] as? [String: Any])
        XCTAssertEqual((snooze["untilMs"] as? NSNumber)?.doubleValue, now + 600_000, "a newer snooze from another device applies")
    }

    func testFirstContributionsUnionEntriesThenLatestEditWins() throws {
        let hub = linkedHub()
        let youtube: [[String: Any]] = [
            ["id": "items-1", "surface": "items", "platform": "youtube", "action": "hide", "form": "all", "sourceMode": "all", "sources": [], "tagFilter": NSNull()],
            ["id": "pages-1", "surface": "pages", "platform": "youtube", "action": "block", "form": "all", "sourceMode": "all", "sources": [], "tagFilter": NSNull()]
        ]
        let apps: [[String: Any]] = [["id": "apps-1", "surface": "apps", "platform": NSNull(), "action": "block", "apps": [["id": "com.apple.Safari", "name": "Safari"]]]]

        hub.applySync(program: "chrome", groupId: "c1", contribution: ["scalars": ["mode": "instant"], "scopes": youtube], ts: 10)
        XCTAssertNil(sharedScopes(hub), "partial scopes stay withheld until the Mac contributes its original lines")
        let original: [String: Any] = ["blockedGroups": [["id": "m1", "scopes": apps]]]
        let pending = hub.overlayShared(onto: original)["blockedGroups"] as? [[String: Any]]
        XCTAssertEqual(keys(pending?.first?["scopes"] as? [[String: Any]]), ["apps"], "linking preserves the original local lines while waiting")

        hub.applySync(program: "macapp", groupId: "m1", contribution: ["scalars": ["mode": "instant"], "scopes": apps], ts: 5)
        XCTAssertEqual(keys(sharedScopes(hub)), ["youtube", "youtube", "apps"], "the Mac's first contribution adds its Apps entry even with an older ts")

        // Chrome adopted the union and now edits it: adds a site line, drops YouTube.
        let edited: [[String: Any]] = apps + [["id": "site-1", "surface": "site", "platform": NSNull(), "action": "block", "sites": ["example.com"], "sitesExcept": false]]
        hub.applySync(program: "chrome", groupId: "c1", contribution: ["scalars": ["mode": "instant"], "scopes": edited], ts: 20)
        XCTAssertEqual(keys(sharedScopes(hub)), ["apps", "site"], "a later edit replaces the shared lines wholesale (deletions propagate)")

        // A stale edit from the Mac (older ts) does not win.
        hub.applySync(program: "macapp", groupId: "m1", contribution: ["scalars": ["mode": "instant"], "scopes": youtube], ts: 15)
        XCTAssertEqual(keys(sharedScopes(hub)), ["apps", "site"], "latest edit wins")

        // A usage-only ping never touches the definition.
        hub.applySync(program: "chrome", groupId: "c1", contribution: ["usageDeltaMs": 1000.0], ts: 30)
        XCTAssertEqual(keys(sharedScopes(hub)), ["apps", "site"])
    }

    func testEachProgramChangesOnlyItsOwnLinesAndAnEmptiedListIsShared() {
        // The scope line (owner 2026-09-27): Mac Vault owns the Apps lines, a
        // browser every other; neither can change or remove the other's.
        let hub = linkedHub()
        let apps: [[String: Any]] = [["id": "apps-1", "surface": "apps", "platform": NSNull(), "action": "block", "apps": [["id": "com.example.Game"]]]]
        let site: [[String: Any]] = [["id": "site-1", "surface": "site", "platform": NSNull(), "action": "block", "sites": ["x.com"], "sitesExcept": false]]
        hub.applySync(program: "macapp", groupId: "m1", contribution: ["scalars": [:] as [String: Any], "scopes": apps], ts: 1)
        hub.applySync(program: "chrome", groupId: "c1", contribution: ["scalars": [:] as [String: Any], "scopes": site], ts: 2)
        XCTAssertEqual(keys(sharedScopes(hub)), ["apps", "site"])
        hub.applySync(program: "chrome", groupId: "c1", contribution: ["scalars": [:] as [String: Any], "scopes": [[String: Any]]()], ts: 3)
        XCTAssertEqual(keys(sharedScopes(hub)), ["apps"], "the browser emptied its lines; the Mac's stay")
        hub.applySync(program: "macapp", groupId: "m1", contribution: ["scalars": [:] as [String: Any], "scopes": [[String: Any]]()], ts: 4)
        XCTAssertEqual(sharedScopes(hub)?.count, 0, "an emptied list is shared, not ignored")
    }

    func testUnionRenumbersLineIdsPerSurface() {
        let existing: [[String: Any]] = [["id": "items-1", "surface": "items", "platform": "youtube"], ["id": "site-1", "surface": "site", "platform": NSNull()]]
        let incoming: [[String: Any]] = [["id": "items-1", "surface": "items", "platform": "reddit"], ["id": "site-1", "surface": "site", "platform": NSNull(), "sites": ["a.com"]]]
        let merged = ConnectionHub.unionScopes(existing, incoming: incoming)
        XCTAssertEqual(merged.map { $0["id"] as? String }, ["items-1", "items-2", "site-1"])
        XCTAssertEqual(ConnectionHub.scopeEntryKey(merged[2]), "site")
        XCTAssertEqual(merged[2]["sites"] as? [String], ["a.com"], "the incoming version of a shared entry wins")
    }

    func testScalarEditsKeepSharedScopeOrderForEitherSenderAndInitialOrder() throws {
        let apps: [[String: Any]] = [["id": "apps-1", "surface": "apps", "platform": NSNull(), "apps": [["id": "com.example.Game"]]]]
        let site: [[String: Any]] = [["id": "site-1", "surface": "site", "platform": NSNull(), "sites": ["example.com"]]]
        for order in [["macapp", "chrome"], ["chrome", "macapp"]] {
            let hub = linkedHub()
            for (index, program) in order.enumerated() {
                hub.applySync(program: program, groupId: program == "macapp" ? "m1" : "c1",
                              contribution: ["scalars": ["name": "Focus"], "scopes": program == "macapp" ? apps : site],
                              ts: Double(index + 1))
            }
            let original = try XCTUnwrap(sharedScopes(hub))
            XCTAssertEqual(keys(original), order.map { $0 == "macapp" ? "apps" : "site" })
            for (index, program) in ["macapp", "chrome", "macapp"].enumerated() {
                // Older browser frames echo the whole shared definition;
                // native frames may carry only their own Apps lines.
                let echoed = program == "macapp" ? apps : original
                hub.applySync(program: program, groupId: program == "macapp" ? "m1" : "c1",
                              contribution: ["scalars": ["name": "Renamed \(index)"], "scopes": echoed],
                              ts: Double(10 + index))
                XCTAssertEqual(WebStoreDocument.canonicalJSON(sharedScopes(hub)),
                               WebStoreDocument.canonicalJSON(original), "\(program) must not move unchanged chips")
                let document = hub.overlayShared(onto: ["blockedGroups": [["id": "m1"]]])
                XCTAssertEqual((document["blockedGroups"] as? [[String: Any]])?.first?["name"] as? String, "Renamed \(index)")
            }
        }
    }

    func testActualScopeEditsAndOrderedTargetsStillPropagate() throws {
        let hub = linkedHub()
        let apps: [[String: Any]] = [["id": "apps-1", "surface": "apps", "apps": [["id": "com.example.First"], ["id": "com.example.Second"]]]]
        let sites: [[String: Any]] = [
            ["id": "site-1", "entryID": "site:first", "surface": "site", "sites": ["one.example", "two.example"]],
            ["id": "site-2", "entryID": "site:second", "surface": "site", "sites": ["three.example"]]
        ]
        hub.applySync(program: "macapp", groupId: "m1", contribution: ["scopes": apps], ts: 1)
        hub.applySync(program: "chrome", groupId: "c1", contribution: ["scopes": sites], ts: 2)
        let original = try XCTUnwrap(sharedScopes(hub))
        let browserLines = original.filter { $0["surface"] as? String != "apps" }
        var editedApps = apps
        editedApps[0]["apps"] = [["id": "com.example.Second"], ["id": "com.example.First"]]
        hub.applySync(program: "macapp", groupId: "m1", contribution: ["scalars": ["name": "Focus"], "scopes": editedApps], ts: 10)
        XCTAssertEqual(WebStoreDocument.canonicalJSON(sharedScopes(hub)),
                       WebStoreDocument.canonicalJSON(browserLines + editedApps), "target array order is meaningful")
        var editedSites = Array(browserLines.reversed())
        editedSites[1]["sites"] = ["two.example", "one.example"]
        hub.applySync(program: "chrome", groupId: "c1", contribution: ["scalars": ["name": "Focus"], "scopes": editedSites], ts: 20)
        XCTAssertEqual(WebStoreDocument.canonicalJSON(sharedScopes(hub)),
                       WebStoreDocument.canonicalJSON(editedApps + editedSites), "real line reordering and nested edits still win")
        hub.applySync(program: "chrome", groupId: "c1", contribution: ["scalars": ["name": "Focus"], "scopes": sites], ts: 15)
        XCTAssertEqual(WebStoreDocument.canonicalJSON(sharedScopes(hub)),
                       WebStoreDocument.canonicalJSON(editedApps + editedSites), "stale line edits stay refused")
    }

    func testScalarEditScopeOrderSurvivesRegistryRestore() throws {
        let suite = "ClusterScopesShareTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hub = ConnectionHub(registryDefaults: defaults)
        hub.setRoster(program: "macapp", groups: [["id": "m1", "name": "Focus"]])
        hub.setRoster(program: "chrome", groups: [["id": "c1", "name": "Focus"]])
        XCTAssertNil(hub.linkGroups(program: "macapp", groupId: "m1", targetProgram: "chrome", targetGroupId: "c1"))
        let apps: [[String: Any]] = [["id": "apps-1", "surface": "apps", "apps": [["id": "com.example.Game"]]]]
        let site: [[String: Any]] = [["id": "site-1", "surface": "site", "sites": ["example.com"]]]
        hub.applySync(program: "macapp", groupId: "m1", contribution: ["scopes": apps], ts: 1)
        hub.applySync(program: "chrome", groupId: "c1", contribution: ["scopes": site], ts: 2)
        let original = try XCTUnwrap(sharedScopes(hub))
        hub.applySync(program: "macapp", groupId: "m1", contribution: ["scalars": ["name": "Renamed"], "scopes": apps], ts: 10)
        let restarted = ConnectionHub(registryDefaults: defaults)
        restarted.restoreClustersLocked()
        XCTAssertEqual(WebStoreDocument.canonicalJSON(sharedScopes(restarted)),
                       WebStoreDocument.canonicalJSON(original), "the saved registry keeps the visible order across restart")
        let restored = restarted.overlayShared(onto: ["blockedGroups": [["id": "m1"]]])
        XCTAssertEqual((restored["blockedGroups"] as? [[String: Any]])?.first?["name"] as? String, "Renamed")
    }
    func testRepeatedPlatformEntriesMergeByIdentity() {
        let existing: [[String: Any]] = [
            ["surface": "items", "platform": "youtube", "entryID": "youtube:shorts", "form": "short"],
            ["surface": "items", "platform": "youtube", "entryID": "youtube:creator", "sources": ["old"]]
        ]
        let incoming: [[String: Any]] = [
            ["surface": "items", "platform": "youtube", "entryID": "youtube:creator", "sources": ["new"]]
        ]
        let merged = ConnectionHub.unionScopes(existing, incoming: incoming)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0]["form"] as? String, "short")
        XCTAssertEqual(merged[1]["sources"] as? [String], ["new"])
        XCTAssertEqual(merged.map(ConnectionHub.scopeEntryKey), ["youtube:shorts", "youtube:creator"])
    }

}
