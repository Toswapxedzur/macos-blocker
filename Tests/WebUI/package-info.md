# Mac Vault Activity UI regressions

`activity-storage-failure.js` checks visible and announced saved-file refusals,
late history/member status updates without request loops, retained history and
Recording state, one explicit retry, and warning removal after recovery. Its
entry point is `runActivityStorageFailureTests()` in the existing Activity fixture.
On Mini2, use `UI_BROWSER_MODE=existing-main` with the fixture runner and open its
reported localhost URL in one owned main-profile tab. The older headless mode
creates a separate context and does not satisfy the December5 owner restriction.

`activity-lists.js` loads the production Activity renderer into the existing
isolated Classifier Web UI fixture with synthetic groups, usage and content.
It verifies growing lists remain reachable inside bounded viewports.
Run on mini1 from the repository root:
`UI_TEST_SCRIPT=Tests/WebUI/activity-lists.js ~/.local/node/bin/node classifier/Tests/WebUI/autosave.mjs`.

`activity-search.js` verifies group/member/usage/tag/source/viewed-content search, identifier matching, query/caret preservation through snapshots and inventory updates, and unchanged recording/grouping state. Run on mini1 with `UI_TEST_SCRIPT=Tests/WebUI/activity-search.js UI_TEST_EXPRESSION='runActivitySearchTests()'` through the same fixture runner.

`activity-performance.js`: 10,000-entry bounded lists, dense chart/strip canvases, full search and original hover identities. Run with the Activity fixture through the Classifier autosave runner on mini1.

`activity-scroll.js`: background snapshots defer hidden-scene rendering/history requests, preserve the newest-day and manually chosen timeline positions, render current data on return, and retain the outer viewport across recording-setting snapshots. Run with `UI_TEST_SCRIPT=Tests/WebUI/activity-scroll.js UI_TEST_EXPRESSION="runActivityScrollTests()"` through the same fixture runner.

`activity-browser-accounting.js` verifies full Safari/Chrome durations beside websites, unique elapsed/group time, pie exclusion before merging, and thin browser bands in daily ordered/totals graphs. Run on owner-selected mini2 using the Activity fixture and `runBrowserAccountingTests()`.

`activity-recording-history.js` verifies saved Usage and Content stay visible while recording is off, independent ranges and filters, Other pages, unchanged explicit recording controls, and genuinely empty OFF placeholders. Run on owner-selected Mini2 with `UI_TEST_PAGE=/classifier/Tests/WebUI/activity.html UI_READY_EXPRESSION='typeof runActivityTests === "function"' UI_TEST_SCRIPT=Tests/WebUI/activity-recording-history.js UI_TEST_EXPRESSION='runRecordingHistoryTests()'` through the same fixture runner.

`conversation-storage-failure.js` uses the actual desktop shared Settings page.
It covers unreadable limits, sticky failed-save feedback across reopen, successful
retry, stale responses, healthy accessibility descriptions and all20 catalogs.
On Mini2 run through the existing-main runner with
`UI_TEST_PAGE=/Sources/MacBlockerWebUI/WebAssets/popup.html`,
`UI_READY_EXPRESSION='typeof VaultSettings === "object" && !!document.getElementById("vaultConversationLimit")'`,
`UI_TEST_SCRIPT=Tests/WebUI/conversation-storage-failure.js` and
`UI_TEST_EXPRESSION='runConversationStorageFailureTests()'`.
