# Classifier UI regressions

`autosave.mjs` serves the production assets on the selected Mini; no laptop test
execution. On Mini2 it requires john.zhu.alt1/UID503 on the registered arm64 host
and defaults to `UI_BROWSER_MODE=existing-main`; headless mode is refused.
`existing-main-browser.mjs` reports a localhost URL for one owned tab in the
existing main browser, executes the same fixture assertions in sized frames,
uses fixture-local RAM storage, and rejects missing/failing/mismatched results.
It launches no browser, context, account or profile; the operator verifies the
existing main-profile selection and closes the owned tab. Native capture supplies
screenshots. Mini1 retains its isolated headless route and guaranteed cleanup.
`UI_PLAYWRIGHT_MODULE`, `UI_BROWSER_EXECUTABLE`, `UI_WIDTH`, `UI_HEIGHT`, optional
`UI_TEST_SCRIPT` and `UI_TEST_EXPRESSION` select the existing runtime and case.

- `autosave.html`: group names/rules/confidence, key drafts, snapshots, IME,
  creation/deletion, focus, Settings and permanent-deletion semantics.
- `dropdown-layout.js`: supported reasoning choices, menu geometry/hit testing,
  four connections and absent dormant controls.
- `api-connections.js`, `chatgpt.js`: saved key/account controls, catalogs,
  model/effort autosave, always-available search, usage and Retry using synthetic state.
- `connection-settings-preview.js`, `reasoning-group-preview.js`: the actual
  desktop shell's four connections, masked key, model/effort controls and geometry.
- `integrated-settings.js`: shared Settings, language/direction, scene/focus,
  native-key drafts and independent application preferences.
- `tagging-controls.js`, `group-dials.js`, `confidence-levels.js`, `tag-create-drafts.js`:
  current group activation, rules, confidence cutoff and explicit tag creation.
- `tag-parent-actions.js`: Set parent, Remove parent and confirmed tag deletion
  through the actual Classifier click handlers and native command bridge.
- `info-popovers.js`, `language-manuals.js`, `native-notice-language.mjs`: contextual
  help, current user/code guides and native notice localization.
- `activity.html`: independent Activity renderer, retention/group drafts and paging.

Feature-only Knowledge, dictionary, research-model-picker and definition-list tests
are archived in the prior source history and hashed dormancy archive. Current tests
must not navigate to or mutate those retired surfaces. Fixtures never connect to
real accounts or billed providers.
