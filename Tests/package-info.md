# Mac Vault tests

- `ActivityTimeBins.test.js`: isolated script regression.
- `MacBlockerAppFeatureTests/`: native contract test sources.
- `MacBlockerCoreTests/`: native contract test sources.
- `MacBlockerMacControlTests/`: native contract test sources.
- `NativeEditorShim.test.js`: isolated script regression.
- `RuleLogShim.test.js`: isolated script regression.
- `RuleLogContexts.test.js`: actual-shim shared-storage regressions for simultaneous editor contexts, Clear/deletion, current-byte refusal and log caps.
- `NativeRuleLogHostProbe.swift`: standalone Mini-only hidden, ephemeral actual-host regression; compile with `NativeRuleLogDocumentHost.swift`, pass the exact shim path and SHA256. No installed-app acceptance.
- `NativeRuleLogRefreshProbe.swift`: focused actual-host Mini regression for pre-admission blocked/full-queue snapshot refusals and admitted snapshot abandonment; real WK owner reload recovery, secondary reattachment and all-editor Clear, with hidden nonpersistent views.
- `NativeRuleLogWindowProbe.swift`: Mini-only actual hidden zero-alpha NSWindow close/reopen with the same WKWebView, retained owner FIFO, actual popup consumers and Mac adapter; no SwiftUI reuse or installed-app claim. The leased runner stages hash-pinned consumer fixtures.
- `NativeRuleLogUI.test.js`: actual generated popup log functions plus Mac-only scenes adapter, with isolated DOM/transport adapters.
- `WebUI/`: native contract test sources.

`MacBlockerAppFeatureTests/ManagedRuleTimeChecks.swift` shares native timer/hub/persistence checks between XCTest and a disposable CLI probe on hosts without XCTest. `ManagedRuleTimeTests.swift` registers them with XCTest. These checks do not start a listener or a GUI app.

`MacBlockerAppFeatureTests/BootstrapUsageTests.swift` exercises split definition/original-usage admission, pending retention across restart and failed saves, fixed/rolling expiry, schema migration and legacy rolling refusal. It is also run unchanged through the Mini2 CLI adapter.

`MacBlockerAppFeatureTests/RuleRecordTests.swift` checks generic record transactions through native persistence, group isolation, future-data preservation, stable configuration revisions, stale reply rejection and actual bridge delivery from a user event.
