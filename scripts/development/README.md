# Shared Mac Vault source integration and Mini verification

Task branches/worktrees remain independent while work is in progress. The
shared source integration branch remains `integration/local-delivery` in the
checkout registered by `vault.deliveryCheckout`. All development builds and
tests run on available Mini1 or Mini2 with suitable OS/tools, without additional permission. Preserve active work. Laptop development launch is retired; both launch scripts
refuse it when the laptop checkout has that Git setting.

The source integration command is `~/Desktop/agentic/tooling/bin/vault-delivery`:

1. Commit and push the completed task; keep unfinished work separate.
2. `vault-delivery integrate --source /absolute/path/to/task/macosBlocker`
3. Resolve any merge conflicts in the delivery checkout. Inspect the combined
   diff; run any additional relevant tests on the selected Mini.
4. `vault-delivery verify --host mini` (Mini1) or `--host mini2` exports only the committed combined tree to a
   dedicated copy on the selected Mini and runs the Mac build, autosave/disclosure and
   dropdown/model-picker suites. No tests run on the laptop.
5. Push `integration/local-delivery` normally to its upstream.

`status` reports the checkout, HEAD, verification and historical delivery
receipts. `launch` and `launch --check` both refuse laptop development. All
commands share a nonblocking lock in the common Git directory. A new merge
invalidates the old verification automatically. Do not edit old receipts.

## Explicit supported history reconciliation

An owner-approved rewrite can have equal source trees while changing Git
ancestry. The controller supports only its pinned, reviewed old/new mapping;
ordinary integration never infers equivalence from timestamps or
arbitrary equal trees. `reconcile-history --source <absolute worktree>
--old-base <exact old SHA> --new-base <exact new SHA>` is an explicit adoption
operation requiring owner approval of that mapping. Its source must be a clean
worktree in the same repository, at the exact reviewed candidate; checkout,
origin, upstream and actual remote base are checked before adoption.

Reconciliation preserves the original receipt bytes and five exact refs,
retains the original delivered record, and invalidates verification. It does
not verify, push, launch, publish, or relabel historical evidence. After
adoption, integrate subsequent verified work through ordinary merges, run
normal verification on the selected Mini for the exact combined commit, then push normally.
The original archive/ref and rewritten-lineage guards remain active after
later integrations; the preserved remote integration ref remains checked.

Existing preparation/adoption records and preservation collisions prevent
replay. If a partial operation fails, preserve its archive, refs and receipt
for reviewed recovery; do not delete evidence, edit receipts or reset refs.
Only an explicit reconciliation, approved metadata recovery or bounded Mini2
path-migration command may bootstrap from a reviewed standalone controller into the registered canonical checkout. All ordinary
commands keep the shared-checkout restriction.

## Approved metadata-rewrite recovery

Owner approval on 2026-10-27 permits the exact `metadata-rewrite-20261027` policy.
An external rewrite changed five preserved refs, the prior delivered commit and the
last verified commit while retaining their source trees. The pinned table in the
controller identifies every original/rewritten object and the exact pre-recovery
receipt digest; it never discovers or adopts arbitrary equal trees.

Run the committed, pushed task controller explicitly:

```sh
python3 /absolute/reviewed/task/scripts/development/vault-delivery.py recover-metadata-history \
  --source /absolute/reviewed/task --policy metadata-rewrite-20261027
```

Only this explicit recovery command may bootstrap from that task into the approved
shared checkout. It requires the reviewed integration/upstream/actual remote HEAD,
a clean pushed source descending from the reviewed feature, and only the listed
controller/docs/tests changes after that feature. It verifies original receipt
bytes, original and rewritten objects, all changed refs, accepted ancestry and
excluded old history before mutating anything. Drift, partial preservation or
unlisted source edits stop the operation.

The command creates new preservation refs for both object histories and an exact
archive of the current receipt; original history records and their earlier archive
remain unchanged. It records the explicit adoption through the controller, drops
old verification and ordinarily merges the reviewed task. It never resets a branch,
force-pushes, relabels test evidence or launches an app. Normal exact-commit remote
verification and a normal integration push are required afterward. Future integrate,
verify operations validate this preserved evidence and mapped ancestry.
The original five audit refs are kept at their reviewed rewritten objects; new refs
preserve every original object independently. Do not edit either receipt by hand.

`test-metadata-recovery.py` uses only disposable local Git remotes/receipts on the
selected test host. It checks preservation, fresh verification/push requirements,
wrong trees, changed receipts/remotes/source, dirty worktrees, partial recovery and
audit tampering. It is included in normal controller verification.

Verification defaults to Mini2; `verify --host mini2` is equivalent.
Mini2 verification now uses `UI_BROWSER_MODE=existing-main`: each UI check prints
an `OPEN_EXISTING_MAIN_BROWSER` localhost URL. Open it in one owned temporary tab
of the existing main browser. The fixture runs the same assertions at the requested
viewport and720px using same-profile frames and in-memory fixture storage; no
browser/account/profile is created. Preserve unrelated tabs and close the owned
tab afterward. The runner records actual test failures and times out after120s;
it cannot silently substitute a headless browser. Screenshots use native capture.

From the registered Mini2 main account itself, `verify --host mini2 --local`
runs the identity/export/check guards locally, without a second SSH or sudo login.
It refuses other machines/accounts and records the observed hostname/execution
mode. The approved shared checkout is home-relative; historical receipts are
preserved. Mini1 retains its existing headless verification route.
If that host uses a pinned source runtime instead of Homebrew, also pass
`--runtime-prefix /absolute/remote/runtime/install`. All checks still run on
the selected host, and the receipt records that host, prefix and exact commit.
Select the available host whose OS/tools suit the task; the default does not establish availability.

When the selected test account differs from its SSH login, use
`verify --host mini2 --account john.zhu.alt1`. Every preflight, committed source
export and check uses the existing SSH connection followed by noninteractive
`sudo -n -H -u` for that account. No SSH configuration or account credentials
are changed. Mini2 requires john.zhu.alt1/UID503, /Users/john.zhu.alt1, the registered
arm64 Mini2 host and existing main browser; alternate Mini2 accounts are refused
before export. Direct UI fixture entry also refuses headless mode on Mini2.
The controller validates the selected effective account, UID and its actual home directory before copying source, then rechecks that identity before
each operation. Existing export parent/target paths must be nonsymlink directories
owned by that UID and contain no Git metadata; unsafe/foreign targets are refused
before any cleanup or copy. Export/build files stay in the selected account's
`~/vault-delivery/macosBlocker`; the SSH login's home is not substituted.

If its UI tools are installed at different existing locations, pass absolute
`--node-executable`, `--playwright-module` and `--browser-executable` paths.
The controller checks readability/executability as the selected account and
passes the module/browser through the UI harness's existing supported variables.
It does not install dependencies, download a browser or launch a visible browser.
Without overrides, home-based runtime paths are used on the selected Mini and checked before export.
Successful receipts record host, effective account/UID/home, export directory,
UI runtime paths, optional llama runtime prefix and exact tested commit. A failed
identity/runtime check cannot write a new verification receipt. These checks do
not prove native Aqua permissions or live app behavior; those remain separate
acceptance steps. The verification steps run builds and UI fixtures under the selected effective
UID/home. Mini2 uses one owned tab in the existing main browser; Mini1 retains
its headless fixture route. Noninteractive sudo is
not proof of an Aqua/audit desktop session or actual desktop input. If a future
suite needs GUI bootstrap, stop for a separately reviewed selected-user route;
never borrow the SSH login's GUI session. Optional `--jobs 2` bounds Swift build
parallelism on a constrained host. It must be a positive integer; omission
preserves the existing Swift default. Only the build command receives this limit,
and the successful receipt records the actual checks and selected job count. Explicit owner host selections take precedence for a run.

`run-mac-vault.sh` and the lower-level build script refuse to run when the
laptop Git setting exists. Mini source exports have no laptop Git setting
and can use the build script for testing.

Regression checks (on the selected available Mini):
`python3 scripts/development/test-vault-delivery.py`,
`python3 scripts/development/test-history-reconciliation.py`,
`python3 scripts/development/test-metadata-recovery.py`, and
`bash -n run-mac-vault.sh scripts/development/launch-mac-vault-build.sh`.

Safari pairing additionally requires a current Apple profile selected with
`MAC_VAULT_APP_PROVISIONING_PROFILE`. It must authorize
`com.adamancia.vault.mac.development` and
`group.com.adamancia.vault.development` under the same developer team used to
sign Safari Vault. With that explicit profile, the supported launcher wraps
the built executable in `.build/.../Mac Vault Development.app`, embeds the
profile, and signs the outer app with its shared group entitlement. It still
executes `MacBlockerPanel` in the selected Mini test checkout. Mac Vault remains unsandboxed for
its application controls.

Without a selected profile, the launcher retains its ordinary signed
development binary and reports Safari pairing unavailable. It does not invent
an App Group location or publish a secret outside the authorized container.
Production signing accepts a production profile through the same environment
variable; see [App Group signing](../signing/README.md). On a suitable Mini, metadata and
launcher fixtures are testable without credentials. Apple-authorized App Group
execution and live Safari acceptance require valid installed signing material
and remain separate verification steps.

## One-time Mini2 delivery path migration

The December4 owner migration made Mini2 source authoritative. Its copied local
Git setting may still name the laptop home, and its shared launcher may be absent.
Run the committed/pushed task controller's `migrate-mini2-checkout --source <that
same task>` once on the registered Mini2 main account. This command accepts only
the exact old laptop path to the exact home-relative canonical delivery checkout
in the same Git repository. It requires clean source/delivery, pushed source,
exact live integration upstream, descendant source and intact historical custody.
It writes separate exclusive prepared/completion records, changes only the local
path setting, and performs the normal integration merge. It never rewrites any
historical receipt/ref, resets a branch, verifies, pushes or launches an app.
Any existing migration record or partial state stops replay for inspection.
Afterward the canonical checkout's `scripts/development/vault-delivery.py` can
run ordinary commands directly if the shared launcher has not been synchronized.
Fresh exact-commit Mini verification and normal push remain required.
