/* Mac Vault: one web view, one document, three scenes (owner 2026-09-28).
 * The Vault scene is this page itself — the editor synced from the extension
 * (popup.html). The Classifier and Activity scenes live beside it, each in its
 * own shadow root, so their stylesheets and the editor's never meet. Every
 * scene's header carries the same Vault / Classifier / Activity tabs; they
 * switch here, inside the page. The native side only hears which scene shows
 * (the Classifier pauses its snapshots while hidden, Activity refreshes).
 * Mac-only (not synced); sync-webui.sh adds its script tag to popup.html.
 */
(function () {
  "use strict";

  // Native saved-log consumer adapter. The popup remains a generated mirror.
  // Its browser Clear is optimistic; native persistence requires an acknowledged
  // operation and a read-only reset delivered to every current editor.
  const previousLogClear = clearLogFeed;
  let nativeLogClearPending = false;
  let nativeLogErrorGroup = null;
  function nativeLogText(key, fallback) {
    const translated = t(key);
    return translated && translated !== key ? translated : fallback;
  }
  function nativeLogFailure(reply, groupId, action) {
    if (groupId !== logFeedGroupId) return;
    const error = String(reply?.error || "");
    let message;
    if (error.includes("unknown")) {
      message = nativeLogText("native.log.errorUnknown", "Could not confirm the log change. Saved entries may have changed.");
    } else if (error.includes("queue-full") || error.includes("registration-full")) {
      message = nativeLogText("native.log.errorBusy", "The log is busy. Try again after the current operation finishes.");
    } else if (error.startsWith("rule-log-")) {
      message = nativeLogText("native.log.errorNotReady", "The log is not ready. Try again after Vault finishes loading.");
    } else {
      message = error || (action === "read"
        ? nativeLogText("native.log.errorRead", "Could not read the saved log.")
        : nativeLogText("native.log.errorClear", "Could not clear the saved log."));
    }
    nativeLogErrorGroup = groupId;
    setStatus(message, true);
  }
  loadLogFeedSnapshot = async function () {
    const groupId = logFeedGroupId;
    const requestId = ++logFeedRequestId;
    if (!logFeedList || !groupId) return;
    try {
      const reply = await chrome.runtime.sendMessage({ type: "get-log-feed", groupId });
      if (requestId !== logFeedRequestId || groupId !== logFeedGroupId) return;
      if (!reply?.ok) { nativeLogFailure(reply, groupId, "read"); return; }
      for (const entry of reply.entries || []) renderLogFeedEntry(entry);
    } catch (_) { nativeLogFailure(null, groupId, "read"); }
  };
  clearLogFeed = async function () {
    const groupId = logFeedGroupId;
    if (!groupId || nativeLogClearPending) return;
    ++logFeedRequestId;
    nativeLogClearPending = true;
    if (logFeedClear) logFeedClear.disabled = true;
    try {
      const reply = await chrome.runtime.sendMessage({ type: "clear-log-feed", groupId });
      if (!reply?.ok) nativeLogFailure(reply, groupId, "clear");
      // Do not reset on this promise's completion: a fresh post-Clear entry
      // may already have arrived. The native reset barrier supplies ordering.
    } catch (_) { nativeLogFailure(null, groupId, "clear"); }
    finally { nativeLogClearPending = false; if (logFeedClear) logFeedClear.disabled = false; }
  };
  if (logFeedClear) {
    logFeedClear.removeEventListener("click", previousLogClear);
    logFeedClear.addEventListener("click", clearLogFeed);
  }
  chrome.runtime.onMessage.addListener(message => {
    if (message?.type !== "log-feed-cleared" || message.groupId !== logFeedGroupId) return;
    ++logFeedRequestId;
    resetLogFeedView();
    if (nativeLogErrorGroup === message.groupId) { nativeLogErrorGroup = null; setStatus("", false); }
  });
  window.__cbRenderRuleLogSnapshot = function (reply, selection) {
    if (selection.groupId !== logFeedGroupId || selection.requestId !== logFeedRequestId) {
      return { applied: false, reason: "selection-changed" };
    }
    if (!reply?.ok) { nativeLogFailure(reply, selection.groupId, "read"); return { applied: true }; }
    resetLogFeedView();
    for (const entry of reply.entries || []) renderLogFeedEntry(entry);
    return { applied: true };
  };
  window.__cbRefreshRuleLogView = function () {
    if (typeof window.__cbRequestRuleLogViewSnapshot !== "function") return Promise.resolve();
    const selection = { groupId: logFeedGroupId, requestId: ++logFeedRequestId };
    return window.__cbRequestRuleLogViewSnapshot(selection).then(reply => {
      if (reply?.ok === false) nativeLogFailure(reply, selection.groupId, "read");
    }).catch(() => nativeLogFailure(null, selection.groupId, "read"));
  };
  // Covers first load when the native window attached before the adapter was
  // available. Later reattachment/key/visibility hooks use this same FIFO path.
  window.__cbRefreshRuleLogView();
  // End native saved-log consumer adapter.

  // Each scene: its stylesheets, its scripts (in order) and its mount markup.
  const SCENES = {
    classifier: {
      styles: ["classifier/app.css"],
      scripts: ["classifier/strings.js", "classifier/notice-language.js", "classifier/app.js"],
      markup: '<main id="app" aria-live="polite"></main>'
    },
    activity: {
      styles: ["activity.css"],
      scripts: ["activity-time-bins.js", "activity.js"],
      markup: '<div id="activity"></div>'
    }
  };

  const scopes = {};
  for (const [name, scene] of Object.entries(SCENES)) {
    const host = document.createElement("div");
    host.className = "vault-scene";
    host.dataset.scene = name;
    const scope = host.attachShadow({ mode: "open" });
    scope.innerHTML = ["vault-ui.css", "vault-info.css", ...scene.styles]
      .map((href) => `<link rel="stylesheet" href="${href}">`)
      .join("") + '<style>:host { background: #ffffff; }</style>' + scene.markup;
    document.body.appendChild(host);
    scopes[name] = scope;
  }

  // All pages edit the same app Settings. Content tagging belongs with app
  // behavior; AI connections have their own column because custom rules also
  // use them. Both keep the shared dialog and focus lifecycle.
  const settingsModal = document.getElementById("settingsModal");
  const updatesSection = document.createElement("section");
  updatesSection.className = "settings-group native-updates";
  updatesSection.innerHTML = '<span class="label">Updates</span>'
    + '<label class="checkbox-row compact" for="vaultAutoUpdates">'
    + '<input id="vaultAutoUpdates" type="checkbox"><span>Auto install updates</span></label>'
    + '<div class="field-actions"><button id="vaultCheckUpdates" type="button" class="secondary">Check for updates</button></div>'
    + '<p id="vaultUpdatesMoveHint" class="small-copy" hidden>Move Vault to Applications, then open it there to install updates.</p>';
  settingsModal.querySelector(".settings-col").appendChild(updatesSection);
  const conversationSection = document.createElement("section");
  conversationSection.className = "settings-group";
  conversationSection.innerHTML = '<label class="label" for="vaultConversationLimit">Saved AI conversations (MB)</label>'
    + '<input id="vaultConversationLimit" type="number" min="1" max="1000000" step="1" inputmode="numeric">'
    + '<p class="small-copy">Shared by all rules. When full, Vault removes the least recently used conversations.</p>';
  settingsModal.querySelector(".settings-col").appendChild(conversationSection);
  const conversationLimit = conversationSection.querySelector("#vaultConversationLimit");
  const conversationError = document.createElement("p");
  conversationError.id = "vaultConversationLimitError";
  conversationError.className = "small-copy conversation-storage-error";
  conversationError.setAttribute("role", "alert");
  conversationError.dataset.i18n = "settings.conversationStorageUnavailable";
  conversationError.hidden = true;
  conversationSection.appendChild(conversationError);
  let conversationWriteFailed = false, conversationReadFailed = false;
  let conversationRevision = 0, conversationWriteRevision = 0;
  const validConversationLimit = result => result?.ok === true && Number.isSafeInteger(result.limitMB)
    && result.limitMB > 0 && result.limitMB <= 1000000;
  function showConversationFailure(failed) {
    const key = "settings.conversationStorageUnavailable", translated = t(key);
    const message = translated && translated !== key ? translated
      : "Could not read or save the conversation storage limit. Check your saved files and try again.";
    if (conversationError.textContent !== message) conversationError.textContent = message;
    if (conversationError.hidden === failed) conversationError.hidden = !failed;
    conversationLimit.setAttribute("aria-invalid", String(failed));
    if (failed) conversationLimit.setAttribute("aria-describedby", conversationError.id);
    else conversationLimit.removeAttribute("aria-describedby");
  }
  async function refreshConversationLimit() {
    const revision = ++conversationRevision;
    let result;
    try { result = await window.__cbConversationSettings("status"); } catch (_) {}
    if (revision !== conversationRevision) return;
    conversationReadFailed = !validConversationLimit(result);
    if (!conversationReadFailed) conversationLimit.value = result.limitMB;
    else conversationLimit.value = "";
    showConversationFailure(conversationReadFailed || conversationWriteFailed);
  }
  conversationLimit.addEventListener("change", async () => {
    const value = Number(conversationLimit.value);
    if (!Number.isSafeInteger(value) || value <= 0 || value > 1000000) {
      await refreshConversationLimit(); return;
    }
    const revision = ++conversationRevision, writeRevision = ++conversationWriteRevision;
    let result;
    try { result = await window.__cbConversationSettings("set", value); } catch (_) {}
    if (writeRevision !== conversationWriteRevision) return;
    // Opening Settings starts a new read, but cannot acknowledge a pending save.
    conversationWriteFailed = !validConversationLimit(result);
    if (revision !== conversationRevision) {
      showConversationFailure(conversationReadFailed || conversationWriteFailed); return;
    }
    if (conversationWriteFailed) await refreshConversationLimit();
    else { conversationReadFailed = false; conversationLimit.value = result.limitMB; showConversationFailure(false); }
  });
  const autoUpdates = updatesSection.querySelector("#vaultAutoUpdates");
  const checkUpdates = updatesSection.querySelector("#vaultCheckUpdates");
  async function refreshUpdates() {
    const result = await window.__cbUpdaterRequest("status");
    autoUpdates.checked = result.autoInstall === true;
    autoUpdates.disabled = result.available !== true || result.requiresMove === true;
    checkUpdates.disabled = result.available !== true || result.checking === true;
    updatesSection.querySelector("#vaultUpdatesMoveHint").hidden = result.requiresMove !== true;
  }
  autoUpdates.addEventListener("change", async () => {
    autoUpdates.disabled = true;
    await window.__cbUpdaterRequest("set", autoUpdates.checked);
    refreshUpdates();
  });
  checkUpdates.addEventListener("click", async () => {
    checkUpdates.disabled = true;
    await window.__cbUpdaterRequest("check");
    refreshUpdates();
  });
  function settingsMount(parent, id) {
    const host = document.createElement("div");
    host.className = "native-settings-host";
    host.dataset.scene = "classifier";
    parent.appendChild(host);
    const scope = host.attachShadow({ mode: "open" });
    scope.innerHTML = ["vault-ui.css", "vault-info.css", "classifier/app.css"]
      .map(href => `<link rel="stylesheet" href="${href}">`).join("")
      + '<style>:host { background: #ffffff; }</style>'
      + `<div id="${id}" class="utility-settings-body"></div>`;
    return { scope, root: scope.getElementById(id) };
  }
  const tagging = settingsMount(settingsModal.querySelector(".settings-col"), "native-tagging-settings");
  const connectionsColumn = document.createElement("section");
  connectionsColumn.className = "settings-col ai-connections-col";
  settingsModal.querySelector(".settings-cols").appendChild(connectionsColumn);
  const connections = settingsMount(connectionsColumn, "native-settings");
  let settingsVisible = false;
  function notifyScene(scene) {
    try { window.webkit.messageHandlers.cbBridge.postMessage({ kind: "scene-shown", scene }); } catch (_) {}
  }
  function settingsChanged() {
    const visible = !settingsModal.classList.contains("hidden");
    if (visible === settingsVisible) return;
    settingsVisible = visible;
    if (visible) { refreshUpdates(); refreshConversationLimit(); }
    notifyScene(visible ? "settings" : document.body.dataset.scene || "vault");
    window.dispatchEvent(new CustomEvent("vault-settings-changed", { detail: { open: visible } }));
  }
  new MutationObserver(settingsChanged).observe(settingsModal, { attributes: true, attributeFilter: ["class"] });
  window.VaultSettings = Object.freeze({
    scope: connections.scope, root: connections.root,
    taggingScope: tagging.scope, taggingRoot: tagging.root,
    isOpen: () => !settingsModal.classList.contains("hidden"),
    open() { openSettings(); settingsChanged(); },
    close() { closeSettings(); settingsChanged(); }
  });
  window.VaultUI.observe(connections.scope);
  window.VaultUI.observe(tagging.scope);

  // A scene's script finds its shadow root here.
  window.VaultScenes = Object.freeze({ scope: (name) => scopes[name] || null });

  function loadScript(src) {
    return new Promise((resolve, reject) => {
      const script = document.createElement("script");
      script.src = src;
      script.onload = resolve;
      script.onerror = () => reject(new Error("could not load " + src));
      document.body.appendChild(script);
    });
  }

  (async () => {
    for (const scene of Object.values(SCENES)) {
      for (const src of scene.scripts) await loadScript(src);
    }
  })().catch((error) => console.error("[scenes]", error));

  function show(name) {
    if (name !== "vault" && !scopes[name]) return;
    document.body.dataset.scene = name;
    try {
      window.webkit.messageHandlers.cbBridge.postMessage({ kind: "scene-shown", scene: name });
    } catch (_) {}
  }

  // A tab in any scene's header (the click leaves its shadow root, so read the
  // original target from the event path).
  document.addEventListener("click", (event) => {
    const tab = event.composedPath().find((node) =>
      node instanceof Element && node.classList.contains("vui-tab") && node.dataset.scene);
    if (!tab) return;
    event.preventDefault();
    show(tab.dataset.scene);
  });

  document.body.dataset.scene = "vault";
})();
