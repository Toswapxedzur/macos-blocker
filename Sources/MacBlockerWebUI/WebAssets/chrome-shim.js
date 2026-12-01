/* chrome.* shim for the macosBlocker native port.
 *
 * The customBlocker editor UI (popup.html / popup.js) was written for a
 * Chrome MV3 extension. Inside a WKWebView there is no `chrome` object, so
 * this shim provides the small surface the editor actually uses:
 *
 *   - chrome.storage.local.get / set / remove
 *   - chrome.storage.onChanged
 *   - chrome.runtime.getURL / sendMessage / onMessage / id / lastError
 *   - chrome.permissions.contains / request
 *   - chrome.i18n.getMessage (best effort; the editor mostly uses its own
 *     translation/*.json loader)
 *
 * Storage is mirrored to two places:
 *   1. localStorage, so the UI works even with no native host (plain Safari).
 *   2. the native host via window.webkit.messageHandlers.cbBridge, so the
 *      Swift policy core sees the same blockedGroups / settings / usage data.
 *
 * The native host can also push an initial store snapshot by calling
 *   window.__cbApplyNativeStore(jsonString)
 * before the editor reads storage.
 */
(function () {
  // Reconcile the retired scene-only language once. The app choice wins when
  // both exist; names, rules and Classifier data are never rewritten.
  try {
    const oldLanguage = localStorage.getItem("vaultClassifier.language");
    if (!localStorage.getItem("custom-blocker-language") && /^(en|ar|bn|de|es|fr|hi|id|it|ja|ko|nl|pa|pl|pt|ru|th|tr|vi|zh)$/.test(oldLanguage || "")) {
      localStorage.setItem("custom-blocker-language", oldLanguage);
    }
    localStorage.removeItem("vaultClassifier.language");
  } catch (_) {}
  window.__CB_DESKTOP_PROGRAM_ID = window.__CB_DESKTOP_PROGRAM_ID || "macapp";
  if (window.chrome && window.chrome.__cbShim) {
    return;
  }

  var STORE_KEY = "__cb_chrome_storage__";

  function nativeBridge() {
    try {
      if (
        window.webkit &&
        window.webkit.messageHandlers &&
        window.webkit.messageHandlers.cbBridge
      ) {
        return window.webkit.messageHandlers.cbBridge;
      }
    } catch (_) {}
    return null;
  }

  // The native host parks its store snapshot on `window` at document start
  // (see BlockerWebView): it is the truth and wins over the localStorage mirror,
  // which may be stale when a native writer changed the file while the editor
  // was closed.
  function loadStore() {
    try {
      if (typeof window.__cbNativeStoreSeed === "string") {
        var seeded = JSON.parse(window.__cbNativeStoreSeed) || {};
        try { window.localStorage.setItem(STORE_KEY, JSON.stringify(seeded)); } catch (_) {}
        return seeded;
      }
    } catch (_) {}
    try {
      return JSON.parse(window.localStorage.getItem(STORE_KEY) || "{}") || {};
    } catch (_) {
      return {};
    }
  }

  // Only the keys the editor set (or removed; null) go to Mac Vault, which
  // merges them into its file — like chrome.storage, a key another writer
  // changed meanwhile (the engine, a tool) is kept.
  // Per-group maps (WebStoreDocument.perGroupMapKeys): only the entries this
  // editor changed are sent — its copy of other groups' entries may be older
  // than the engine's, and Mac Vault merges them by group.
  var PER_GROUP_KEYS = ["usageTimersMs", "usageResetAtMs", "usageBucketsMs", "groupSnoozes", "groupSnoozeTotalsMs", "parentalPinAttempts"];
  function persist(keys, before) {
    try {
      window.localStorage.setItem(STORE_KEY, JSON.stringify(store));
    } catch (_) {}
    var bridge = nativeBridge();
    if (bridge) {
      var changes = {};
      keys.forEach(function (key) {
        var value = Object.prototype.hasOwnProperty.call(store, key) ? store[key] : null;
        if (value && typeof value === "object" && before && PER_GROUP_KEYS.indexOf(key) >= 0) {
          var old = before[key] && typeof before[key] === "object" ? before[key] : {};
          var changed = {};
          Object.keys(value).forEach(function (id) {
            if (JSON.stringify(value[id]) !== JSON.stringify(old[id])) changed[id] = value[id];
          });
          value = changed;
        }
        changes[key] = value;
      });
      try {
        bridge.postMessage({ kind: "persist-store", changes: changes });
      } catch (_) {}
    }
  }

  var store = loadStore();

  // Allow the native host to seed/replace the store. Also used at RUNTIME to
  // reconcile the open editor after a native writer (e.g. an MCP tool) mutated
  // web-store.json out-of-band: replace the store, mirror it into localStorage,
  // and fire chrome.storage change listeners for the keys that actually differ —
  // WITHOUT calling persist(), so there is no write-back echo to native (mirrors
  // the safe __cbApplyNativeRuleLog / __cbApplyNativeUsage pattern). Before the
  // editor registers its listeners this is just a seed (notifyChanges no-ops).
  window.__cbApplyNativeStore = function (json) {
    try {
      var incoming = typeof json === "string" ? JSON.parse(json) : json;
      if (!incoming || typeof incoming !== "object") return;
      var previous = store;
      store = incoming;
      delete store.ruleLog;
      try {
        window.localStorage.setItem(STORE_KEY, JSON.stringify(store));
      } catch (_) {}
      var logsUpdated = pruneRuleLogs();
      var changes = {};
      var keys = {};
      var k;
      for (k in (previous || {})) {
        if (Object.prototype.hasOwnProperty.call(previous, k)) keys[k] = true;
      }
      for (k in incoming) {
        if (Object.prototype.hasOwnProperty.call(incoming, k)) keys[k] = true;
      }
      for (k in keys) {
        var oldVal = previous ? previous[k] : undefined;
        var newVal = incoming[k];
        var differs;
        try {
          differs = JSON.stringify(oldVal) !== JSON.stringify(newVal);
        } catch (_) {
          differs = true;
        }
        if (differs) changes[k] = { oldValue: oldVal, newValue: newVal };
      }
      if (Object.keys(changes).length > 0) notifyChanges(changes);
      return logsUpdated;
    } catch (_) {}
  };

  // The native macOS host seeds the installed-application inventory here so the
  // editor's app picker can search/show real apps (name + bundle id + icon).
  // Each entry: { id: <bundleId>, name: <String>, icon: <data URL or "" > }.
  // On plain Safari (no native host) this stays an empty array and the picker
  // simply shows "no apps found".
  if (!Array.isArray(window.__cbAppInventory)) {
    window.__cbAppInventory = [];
  }
  window.__cbApplyAppInventory = function (json) {
    try {
      var incoming = typeof json === "string" ? JSON.parse(json) : json;
      if (Array.isArray(incoming)) {
        window.__cbAppInventory = incoming.filter(function (entry) {
          return entry && typeof entry.id === "string" && entry.id;
        });
        if (typeof window.__cbOnAppInventory === "function") {
          try { window.__cbOnAppInventory(); } catch (_) {}
        }
        // The picker may already be open when a newly running app arrives.
        // Keep its current search and refresh the visible results in place.
        var picker = document.getElementById("appPickerModal");
        var search = document.getElementById("appPickerSearch");
        if (picker && !picker.classList.contains("hidden") && search) {
          search.dispatchEvent(new Event("input", { bubbles: true }));
        }
      }
    } catch (_) {}
  };

  // The native macOS host accrues "time spent" usage (while a blocked app is
  // frontmost — the analogue of the extension's per-page heartbeat) and pushes
  // it here every second so the editor's countdown ticks live, exactly like the
  // Chrome extension's popup. We merge the incoming usage keys and fire the
  // storage-change listeners (NOT persist) so the popup re-renders without
  // writing back to the native store.
  window.__cbApplyNativeUsage = function (json) {
    try {
      var incoming = typeof json === "string" ? JSON.parse(json) : json;
      if (!incoming || typeof incoming !== "object") return;
      var changes = {};
      ["usageTimersMs", "usageResetAtMs", "usageBucketsMs"].forEach(function (key) {
        if (incoming[key] && typeof incoming[key] === "object") {
          var oldValue = store[key];
          store[key] = incoming[key];
          changes[key] = { oldValue: oldValue, newValue: incoming[key] };
        }
      });
      if (Object.keys(changes).length === 0) return;
      try {
        window.localStorage.setItem(STORE_KEY, JSON.stringify(store));
      } catch (_) {}
      notifyChanges(changes);
    } catch (_) {}
  };

  // Rule output and explicit errors, keyed by immutable group ID. Config snapshots must
  // never overwrite this independent log store. The retired mixed buffer is ignored.
  var RULE_LOG_KEY = "__cb_rule_logs_by_group__";
  var RULE_LOG_VERSION = 1;
  var RULE_LOG_MAX_TOTAL_BYTES = 2 * 1024 * 1024;
  var ruleLogs = Object.create(null);
  var ruleLogStorageError = null;
  var ruleLogRegistration = null;
  var ruleLogViewEpoch = 0;
  var logFeedCounter = 0;
  var logFeedSession = Date.now() + "-" + Math.random().toString(36).slice(2);
  function loadRuleLogs() {
    var logs = Object.create(null);
    var versioned = true, groupsJSON = "{}";
    var rawLogs = window.localStorage.getItem(RULE_LOG_KEY);
    if (rawLogs !== null) {
      var savedDocument = JSON.parse(rawLogs);
      if (!savedDocument || Array.isArray(savedDocument) || typeof savedDocument !== "object") throw Error("Invalid rule-log storage. Saved logs are preserved.");
      var savedLogs;
      if (Object.prototype.hasOwnProperty.call(savedDocument, "version")) {
        if (savedDocument.version !== RULE_LOG_VERSION || !savedDocument.groups
            || Array.isArray(savedDocument.groups) || typeof savedDocument.groups !== "object"
            || Object.keys(savedDocument).some(function (key) { return key !== "version" && key !== "groups"; })) {
          throw Error("Unsupported rule-log storage. Saved logs are preserved.");
        }
        savedLogs = savedDocument.groups;
      } else {
        savedLogs = savedDocument; // Best-effort import of the pre-Beta unversioned map.
        versioned = false;
      }
      Object.keys(savedLogs).forEach(function (groupId) {
        var entries = savedLogs[groupId];
        if (!groupId || !Array.isArray(entries) || entries.some(function (entry) {
          return !entry || typeof entry !== "object" || Array.isArray(entry)
            || (entry.source !== "v.log" && entry.source !== "page-error")
            || entry.groupId !== groupId || (typeof entry.id !== "string" && !Number.isSafeInteger(entry.id))
            || !Number.isFinite(entry.ts) || (entry.level !== "log" && entry.level !== "error")
            || typeof entry.eventType !== "string" || typeof entry.message !== "string";
        })) throw Error("Invalid rule-log storage. Saved logs are preserved.");
        logs[groupId] = entries.slice(-200);
      });
      groupsJSON = JSON.stringify(savedLogs);
    }
    return { groups: logs, versioned: versioned, groupsJSON: groupsJSON };
  }
  try {
    ruleLogs = loadRuleLogs().groups;
  } catch (error) {
    ruleLogs = Object.create(null);
    ruleLogStorageError = String(error && error.message || error);
  }
  delete store.ruleLog;

  function trimRuleLogs() {
    Object.keys(ruleLogs).forEach(function (groupId) {
      ruleLogs[groupId] = ruleLogs[groupId].slice(-200);
      if (!ruleLogs[groupId].length) delete ruleLogs[groupId];
    });
    function bytes() {
      return new TextEncoder().encode(JSON.stringify({ version: RULE_LOG_VERSION, groups: ruleLogs })).length;
    }
    while (bytes() > RULE_LOG_MAX_TOTAL_BYTES) {
      var oldestGroup = null, oldestIndex = -1, oldestTime = Infinity;
      Object.keys(ruleLogs).forEach(function (groupId) {
        ruleLogs[groupId].forEach(function (entry, index) {
          if (entry.ts < oldestTime) { oldestGroup = groupId; oldestIndex = index; oldestTime = entry.ts; }
        });
      });
      if (oldestGroup === null) break;
      ruleLogs[oldestGroup].splice(oldestIndex, 1);
      if (!ruleLogs[oldestGroup].length) delete ruleLogs[oldestGroup];
    }
  }

  // A second editor can append or Clear while this page remains open. Always
  // start from the current saved map, never merge this page's obsolete copy:
  // merging would resurrect cleared/deleted entries. Revalidate on EVERY read
  // and write so a later unsupported/malformed document remains untouched too.
  // Only queueLocalRuleLogs may call this: localStorage itself does not make the
  // read/modify/write sequence atomic across WebContent processes.
  function updateRuleLogs(change, groupIDs) {
    if (ruleLogStorageError) return false;
    var previous = ruleLogs;
    try {
      var current = loadRuleLogs();
      ruleLogs = current.groups;
      // Another editor may already have removed a group. Its current mirror
      // wins over this page's older roster, including for late native batches.
      var ids;
      if (groupIDs !== undefined) {
        if (!Array.isArray(groupIDs) || groupIDs.some(function (id) { return typeof id !== "string" || !id; })) {
          throw Error("Invalid native rule-log groups. Saved logs are preserved.");
        }
        ids = new Set(groupIDs);
      } else {
        var rawStore = window.localStorage.getItem(STORE_KEY);
        var currentStore = rawStore === null ? store : JSON.parse(rawStore);
        if (!currentStore || Array.isArray(currentStore) || typeof currentStore !== "object"
            || (currentStore.blockedGroups !== undefined && !Array.isArray(currentStore.blockedGroups))) {
          throw Error("Invalid rule-log group snapshot. Saved logs are preserved.");
        }
        ids = new Set((currentStore.blockedGroups || []).map(function (group) { return group.id; }));
      }
      if (change) change(ids);
      Object.keys(ruleLogs).forEach(function (id) { if (!ids.has(id)) delete ruleLogs[id]; });
      trimRuleLogs();
      // A feed read or configuration refresh usually changes no log data.
      // Avoid rewriting it at all, preserving exact bytes and leaving fewer
      // opportunities for another WebKit context's write to be overwritten.
      if (!current.versioned || JSON.stringify(ruleLogs) !== current.groupsJSON) {
        window.localStorage.setItem(RULE_LOG_KEY, JSON.stringify({ version: RULE_LOG_VERSION, groups: ruleLogs }));
      }
      return true;
    } catch (error) {
      ruleLogs = previous;
      ruleLogStorageError = String(error && error.message || error);
      return false;
    }
  }

  function queueLocalRuleLogs(change, result, groupIDs) {
    if (ruleLogStorageError) return Promise.resolve({ ok: false, error: ruleLogStorageError });
    function refused(error) {
      ruleLogStorageError = String(error && error.message || error);
      return { ok: false, error: ruleLogStorageError };
    }
    try {
      // Web Locks are origin-wide, including separate WebContent processes.
      // A page-local Promise tail or a localStorage lock key cannot protect
      // Clear/prune from another page appending between its read and write.
      if (!navigator.locks || typeof navigator.locks.request !== "function") {
        return Promise.resolve(refused(Error("Rule-log synchronization unavailable. Saved logs are preserved.")));
      }
      return navigator.locks.request(RULE_LOG_KEY, function () {
        if (!updateRuleLogs(change, groupIDs)) return { ok: false, error: ruleLogStorageError };
        // Snapshot responses and publish committed entries while still holding
        // the lock, so a later Clear cannot be followed by an older delivery.
        return result ? result() : { ok: true };
      }).catch(refused);
    } catch (error) { return Promise.resolve(refused(error)); }
  }

  function pruneRuleLogs() {
    return requestRuleLogOperation({ type: "prune" });
  }

  function nativeLogToFeedEntry(e) {
    if (!e || (e.source !== "v.log" && e.source !== "page-error") || typeof e.groupId !== "string" || !e.groupId) return null;
    var ts = e.timestamp ? new Date(e.timestamp).getTime() : Date.now();
    if (!Number.isFinite(ts)) ts = Date.now();
    return {
      id: "native-" + logFeedSession + "-" + (++logFeedCounter),
      ts: ts, source: e.source, level: e.source === "page-error" || e.level === "error" ? "error" : "log", groupId: e.groupId,
      eventType: e.eventType || "", message: e.message || ""
    };
  }

  function performRuleLogOperation(operation, groupIDs, deliver) {
    switch (operation && operation.type) {
    case "prune": return queueLocalRuleLogs(null, null, groupIDs);
    case "get":
      return queueLocalRuleLogs(null, function () {
        return { ok: true, entries: (ruleLogs[operation.groupId] || []).slice() };
      }, groupIDs);
    case "clear":
      return queueLocalRuleLogs(function () { delete ruleLogs[operation.groupId]; }, function () {
        if (!nativeBridge()) {
          window.__cbDispatchRuntimeMessage({ type: "log-feed-cleared", groupId: operation.groupId });
          return { ok: true };
        }
        return nativeRequest("clear-rule-log", { groupId: operation.groupId },
          { ok: false, error: "rule-log-native-clear-result-unknown" });
      }, groupIDs);
    case "append":
      var entries = operation.entries;
      if (!Array.isArray(entries)) return Promise.resolve({ ok: false, error: "invalid-rule-log-entries" });
      var accepted = [];
      return queueLocalRuleLogs(function (ids) {
        entries.forEach(function (nativeEntry) {
          var entry = nativeLogToFeedEntry(nativeEntry);
          if (!entry || !ids.has(entry.groupId)) return;
          var feed = ruleLogs[entry.groupId] || [];
          feed.push(entry);
          ruleLogs[entry.groupId] = feed.slice(-200);
          accepted.push(entry);
        });
      }, function () {
        if (deliver) deliverRuleLogEntries(accepted);
        return { ok: true, entries: accepted };
      }, groupIDs);
    default: return Promise.resolve({ ok: false, error: "invalid-rule-log-operation" });
    }
  }

  function deliverRuleLogEntries(entries) {
    entries.forEach(function (entry) {
      window.__cbDispatchRuntimeMessage({ type: "log-feed-entry", entry: entry });
    });
  }

  function requestRuleLogOperation(operation) {
    if (!nativeBridge()) return performRuleLogOperation(operation, undefined, true);
    // The native host routes every editor to one retained document. A Web Lock
    // alone did not make separate WebContent storage caches coherent in tests.
    return (ruleLogRegistration || Promise.resolve({ ok: false, error: "rule-log-registration-unavailable" })).then(function (registration) {
      if (!registration || !registration.ok) return registration || { ok: false, error: "rule-log-registration-unavailable" };
      if (operation.type === "view-snapshot") operation = Object.assign({}, operation, { viewEpoch: ruleLogViewEpoch });
      return nativeRequest("rule-log-operation", { documentID: nativeReplyDocument, operation: operation },
        { ok: false, error: "rule-log-operation-result-unknown" });
    });
  }

  window.__cbRuleLogDocumentID = function () { return nativeReplyDocument; };

  window.__cbPerformRuleLogOperation = function (operation, groupIDs, documentID) {
    if (documentID !== nativeReplyDocument) return Promise.resolve({ ok: false, error: "rule-log-document-replaced" });
    return performRuleLogOperation(operation, groupIDs, false);
  };

  window.__cbDeliverRuleLogEntries = function (entries, documentID, viewEpoch) {
    if (documentID !== nativeReplyDocument || (viewEpoch !== undefined && viewEpoch !== ruleLogViewEpoch)) return false;
    deliverRuleLogEntries(entries);
    return true;
  };

  window.__cbDeliverRuleLogClear = function (groupId, documentID, viewEpoch) {
    if (documentID !== nativeReplyDocument || (viewEpoch !== undefined && viewEpoch !== ruleLogViewEpoch)) return false;
    window.__cbDispatchRuntimeMessage({ type: "log-feed-cleared", groupId: groupId });
    return true;
  };

  window.__cbActivateRuleLogView = function (documentID, viewEpoch) {
    if (documentID !== nativeReplyDocument || !Number.isSafeInteger(viewEpoch) || viewEpoch < ruleLogViewEpoch) return false;
    ruleLogViewEpoch = viewEpoch;
    if (typeof window.__cbRefreshRuleLogView !== "function") return false;
    Promise.resolve(window.__cbRefreshRuleLogView()).catch(function () {});
    return true;
  };
  window.__cbRequestRuleLogViewSnapshot = function (selection) {
    if (nativeBridge()) return requestRuleLogOperation({ type: "view-snapshot", selection: selection });
    return queueLocalRuleLogs(null, function () {
      var reply = { ok: true, entries: (ruleLogs[selection.groupId] || []).slice() };
      return window.__cbApplyRuleLogViewSnapshot(reply, selection, nativeReplyDocument, ruleLogViewEpoch);
    });
  };
  window.__cbApplyRuleLogViewSnapshot = function (reply, selection, documentID, viewEpoch) {
    if (documentID !== nativeReplyDocument || viewEpoch < ruleLogViewEpoch) return { applied: false, reason: "document-changed" };
    ruleLogViewEpoch = viewEpoch;
    if (typeof window.__cbRenderRuleLogSnapshot !== "function") return { applied: false, reason: "consumer-unready" };
    return window.__cbRenderRuleLogSnapshot(reply, selection);
  };

  window.__cbApplyNativeRuleLog = function (json) {
    try {
      var entries = typeof json === "string" ? JSON.parse(json) : json;
      if (!Array.isArray(entries)) return;
      return requestRuleLogOperation({ type: "append", entries: entries });
    } catch (_) {}
  };

  var changeListeners = [];

  function notifyChanges(changes) {
    for (var i = 0; i < changeListeners.length; i++) {
      try {
        changeListeners[i](changes, "local");
      } catch (_) {}
    }
  }

  function deepClone(value) {
    if (value === undefined) {
      return undefined;
    }
    try {
      return JSON.parse(JSON.stringify(value));
    } catch (_) {
      return value;
    }
  }

  function resolveQuery(query) {
    var out = {};
    if (query === null || query === undefined) {
      for (var k in store) {
        if (Object.prototype.hasOwnProperty.call(store, k)) {
          out[k] = deepClone(store[k]);
        }
      }
      return out;
    }
    if (typeof query === "string") {
      out[query] = deepClone(store[query]);
      return out;
    }
    if (Array.isArray(query)) {
      query.forEach(function (key) {
        out[key] = deepClone(store[key]);
      });
      return out;
    }
    if (typeof query === "object") {
      Object.keys(query).forEach(function (key) {
        out[key] = Object.prototype.hasOwnProperty.call(store, key)
          ? deepClone(store[key])
          : deepClone(query[key]);
      });
      return out;
    }
    return out;
  }

  function settleCallback(promiseResult, callback) {
    if (typeof callback === "function") {
      Promise.resolve(promiseResult).then(function (value) {
        callback(value);
      });
      return undefined;
    }
    return Promise.resolve(promiseResult);
  }

  var storageLocal = {
    get: function (query, callback) {
      return settleCallback(resolveQuery(query), callback);
    },
    set: function (items, callback) {
      var changes = {};
      var before = {};
      Object.keys(items || {}).forEach(function (key) {
        before[key] = store[key];
        changes[key] = {
          oldValue: deepClone(store[key]),
          newValue: deepClone(items[key])
        };
        store[key] = deepClone(items[key]);
      });
      persist(Object.keys(items || {}), before);
      notifyChanges(changes);
      return settleCallback(undefined, callback);
    },
    remove: function (keys, callback) {
      var list = Array.isArray(keys) ? keys : [keys];
      var changes = {};
      list.forEach(function (key) {
        changes[key] = { oldValue: deepClone(store[key]), newValue: undefined };
        delete store[key];
      });
      persist(list);
      notifyChanges(changes);
      return settleCallback(undefined, callback);
    }
  };

  // ----- runtime -----

  var messageListeners = [];

  // A request Mac Vault answers through window.__cbNativeReply(id, reply).
  var nativeReplies = {};
  var nativeReplySeq = 0;
  // A late reply from a replaced document must not resolve its fresh r1.
  // This is request correlation, not an authentication credential.
  var nativeReplyDocument;
  try {
    var random = new Uint32Array(4);
    window.crypto.getRandomValues(random);
    nativeReplyDocument = Array.from(random, function (value) { return value.toString(16); }).join("-");
  } catch (_) {
    nativeReplyDocument = Date.now().toString(36) + "-" + Math.random().toString(36).slice(2);
  }
  function nativeRequest(kind, message, fallback) {
    var bridge = nativeBridge();
    if (!bridge) return Promise.resolve(fallback);
    return new Promise(function (resolve) {
      var id = nativeReplyDocument + "-r" + (++nativeReplySeq);
      nativeReplies[id] = resolve;
      setTimeout(function () {
        if (nativeReplies[id]) { delete nativeReplies[id]; resolve(fallback); }
      }, 5000);
      try {
        bridge.postMessage({ kind: kind, message: message, requestId: id });
      } catch (_) {
        delete nativeReplies[id];
        resolve(fallback);
      }
    });
  }
  window.__cbNativeReply = function (id, reply) {
    var resolve = nativeReplies[id];
    if (resolve) { delete nativeReplies[id]; resolve(reply); }
  };
  window.__cbUpdaterRequest = function (action, enabled) {
    return nativeRequest("updater", { action: action, enabled: enabled }, { available: false, autoInstall: false });
  };
  window.__cbConversationSettings = function (action, limitMB) {
    return nativeRequest("conversation-settings", { action: action, limitMB: limitMB }, { ok: false });
  };

  // cbasset Blob downloads are cancelled by WebKit; save the selected log natively.
  if (window.__CB_DESKTOP_PROGRAM_ID === "macapp") {
    window.__cbSaveRuleLog = function (filename, text) {
      return nativeRequest("save-rule-log", { filename: filename, text: text }, { ok: false, error: "Log download unavailable." });
    };
  }

  function bridgeOrResolve(kind, message, fallback) {
    var bridge = nativeBridge();
    if (bridge) {
      try {
        bridge.postMessage({ kind: kind, message: message });
      } catch (_) {}
    }
    return Promise.resolve(fallback);
  }

  function handleSendMessage(message) {
    var type = message && message.type;
    switch (type) {
      case "editor-definition-edit":
        return nativeRequest("editor-definition-edit", message, { ok: false, error: "native-editor-response-unavailable" }).then(function (reply) {
          if (!reply || reply.ok !== true) return reply || { ok: false, error: "native-editor-response-unavailable" };
          if (!Array.isArray(reply.groups)) return { ok: false, error: "invalid-editor-response" };
          // The native backend has durably committed these authoritative groups.
          // Reconcile only this key, without publishing another full snapshot.
          window.__cbApplyNativeStore(Object.assign({}, store, { blockedGroups: reply.groups }));
          return reply;
        });
      case "get-log-feed":
        return requestRuleLogOperation({ type: "get", groupId: message.groupId });
      case "clear-log-feed":
        return requestRuleLogOperation({ type: "clear", groupId: message.groupId });
      case "run-custom-group":
        // The rule loads in Mac Vault's own engine; its load result comes back.
        return nativeRequest("run-custom-group", message, { ok: false, error: "rules-not-running" });
      case "fire-snooze-press":
        return nativeRequest("fire-snooze-press", message, { ok: false, error: "rules-not-running" });
      case "rule-ai-models":
        return nativeRequest("rule-ai-models", message, {ok:false,models:[],error:"ai-unavailable"});
      case "vault-classifier-tag-names":
        return nativeRequest("vault-classifier-tag-names", message, { ok: false, names: [] });
      case "reset-group-runtime":
        return bridgeOrResolve("reset-group-runtime", message, { ok: true });
      case "clusters-status":
        return bridgeOrResolve("clusters-status", message, { ok: true });
      case "group-link":
      case "group-unlink":
        return bridgeOrResolve(message.type, message, { ok: true });
      default:
        return Promise.resolve({ ok: true });
    }
  }

  var runtime = {
    id: window.__CB_DESKTOP_PROGRAM_ID === "windowsapp" ? "windows-vault" : "mac-vault",
    lastError: null,
    getURL: function (path) {
      try {
        return new URL(String(path || ""), document.baseURI).href;
      } catch (_) {
        return String(path || "");
      }
    },
    getManifest: function () {
      return window.__CB_DESKTOP_MANIFEST || { version: "2.2.10", name: "Vault" };
    },
    sendMessage: function (message, callback) {
      var result = handleSendMessage(message);
      if (typeof callback === "function") {
        result.then(callback);
        return undefined;
      }
      return result;
    },
    onMessage: {
      addListener: function (fn) {
        if (typeof fn === "function") messageListeners.push(fn);
      },
      removeListener: function (fn) {
        var i = messageListeners.indexOf(fn);
        if (i >= 0) messageListeners.splice(i, 1);
      },
      hasListener: function (fn) {
        return messageListeners.indexOf(fn) >= 0;
      }
    }
  };

  // Let the native host deliver a message into the page (e.g. log-feed push).
  window.__cbDispatchRuntimeMessage = function (message) {
    for (var i = 0; i < messageListeners.length; i++) {
      try {
        messageListeners[i](message, { id: runtime.id }, function () {});
      } catch (_) {}
    }
  };

  // ----- permissions (always granted on native; hides the site-access banner) -----

  var permissions = {
    contains: function (_query, callback) {
      return settleCallback(true, callback);
    },
    request: function (_query, callback) {
      return settleCallback(true, callback);
    }
  };

  // ----- i18n (best effort; editor primarily uses translation/*.json) -----

  var i18n = {
    getMessage: function (key) {
      return key;
    },
    getUILanguage: function () {
      try {
        return navigator.language || "en";
      } catch (_) {
        return "en";
      }
    }
  };

  window.chrome = window.chrome || {};
  window.chrome.__cbShim = true;
  window.chrome.storage = {
    local: storageLocal,
    onChanged: {
      addListener: function (fn) {
        if (typeof fn === "function") changeListeners.push(fn);
      },
      removeListener: function (fn) {
        var i = changeListeners.indexOf(fn);
        if (i >= 0) changeListeners.splice(i, 1);
      },
      hasListener: function (fn) {
        return changeListeners.indexOf(fn) >= 0;
      }
    }
  };
  window.chrome.runtime = runtime;
  window.chrome.permissions = permissions;
  window.chrome.i18n = i18n;

  var logBridge = nativeBridge();
  if (logBridge) {
    ruleLogRegistration = nativeRequest("rule-log-register", { documentID: nativeReplyDocument },
      { ok: false, error: "rule-log-registration-result-unknown" }).then(function (reply) {
      if (reply?.ok && Number.isSafeInteger(reply.viewEpoch)) ruleLogViewEpoch = reply.viewEpoch;
      return reply;
    });
  }

  // The native inventory includes running apps outside Applications. Fetch it
  // on load, each picker opening, and on return to an open picker so a newly
  // launched app appears without reloading the editor. Only the newest request
  // may replace the list; icon payloads can be large and finish out of order.
  var appInventoryRequest = 0;
  function refreshAppInventory() {
    if (typeof fetch !== "function") return;
    var request = ++appInventoryRequest;
    fetch("app-inventory.json", { cache: "no-store" })
      .then(function (response) { return response && response.ok ? response.json() : null; })
      .then(function (list) {
        if (request === appInventoryRequest && Array.isArray(list)) {
          window.__cbApplyAppInventory(list);
        }
      })
      .catch(function () {});
  }
  function watchAppPicker() {
    var picker = document.getElementById("appPickerModal");
    if (!picker || typeof MutationObserver !== "function") return;
    var refreshIfOpen = function () {
      if (!picker.classList.contains("hidden")) refreshAppInventory();
    };
    // NSWorkspace launch/quit notifications call this only while the picker is
    // visible, so a background-launched app can appear without reopening it.
    window.__cbRefreshAppInventory = refreshIfOpen;
    new MutationObserver(refreshIfOpen).observe(picker, {
      attributes: true, attributeFilter: ["class"]
    });
    window.addEventListener("focus", refreshIfOpen);
  }
  if (typeof document !== "undefined") {
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", watchAppPicker, { once: true });
    } else {
      watchAppPicker();
    }
  }
  refreshAppInventory();
})();
