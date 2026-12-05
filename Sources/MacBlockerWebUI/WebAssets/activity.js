/* Mac Vault's Activity scene (see ACTIVITY-LOG.md). A renderer only: Mac
 * Vault computes everything (ActivityDashboard) and pushes it with
 * window.activityApply(snapshot, icons). It lives in a shadow root beside the
 * Vault editor in the one document (scenes.js).
 */
"use strict";
(function () {
  // The scene's shadow root (Mac Vault's scenes.js): the page is built and
  // listened to inside it.
  var scope = window.VaultScenes.scope("activity");
  function language() { return document.documentElement.lang || "en"; }
  function at(key, fallback, values) {
    var fullKey = "activity." + key, translated = window.VaultTranslate && window.VaultTranslate(fullKey, values || {});
    var result = translated && translated !== fullKey ? translated : fallback;
    Object.keys(values || {}).forEach(function (name) { result = result.replaceAll("{" + name + "}", String(values[name])); });
    return result;
  }
  function kindLabel(kind) { return at("kind." + kind, kind); }
  function refreshHeaderLanguage() {
    scope.querySelectorAll("[data-i18n]").forEach(function (node) { node.textContent = window.VaultTranslate ? window.VaultTranslate(node.dataset.i18n) : node.textContent; });
    scope.querySelectorAll("[data-i18n-aria-label]").forEach(function (node) { if (window.VaultTranslate) node.setAttribute("aria-label", window.VaultTranslate(node.dataset.i18nAriaLabel)); });
  }

  scope.getElementById("activity").innerHTML = [
    '<header class="vui-topbar">',
    '<nav class="vui-tabs" data-i18n-aria-label="activity.scene" aria-label="Scene">',
    '<button type="button" class="vui-tab" data-scene="vault" data-i18n="scene.vault">Vault</button>',
    '<button type="button" class="vui-tab" data-scene="classifier" data-i18n="scene.classifier">Classifier</button>',
    '<button type="button" class="vui-tab is-active" data-scene="activity" data-i18n="scene.activity">Activity</button>',
    "</nav>",
    '<div class="vui-topbar-links"><button type="button" class="secondary" id="activityManualButton" data-i18n="manual.title">User manual</button><button type="button" class="secondary" id="activitySettingsButton" data-i18n="settings.button">Settings</button></div>',
    "</header>",
    '<p id="activityStorageIssue" class="storage-issue" role="alert" hidden></p>',
    '<main><div class="page" id="page"><p class="empty">Loading…</p></div></main>'
  ].join("");
  scope.getElementById("activitySettingsButton").addEventListener("click", function () { window.VaultSettings.open(); });
  scope.getElementById("activityManualButton").addEventListener("click", function () { window.VaultManual.open("user", "Activity"); });
  var RETENTIONS = [[7, "7 days"], [30, "30 days"], [90, "90 days"], [180, "180 days"], [365, "365 days"], [0, "Forever"]];
  // What is recorded (each kind has its own switch under Recording).
  var KINDS = [
    { id: "appUsage", key: "app-usage", title: "Apps" },
    { id: "webVisit", key: "web-visit", title: "Websites" },
    { id: "contentWatched", key: "content-watched", title: "Content" }
  ];
  var snapshot = null;       // the Usage range's snapshot (and groups, settings)
  var storageUnavailable = false;
  var contentSnap = null;    // the Content range's snapshot
  var usageItemsShown = [];  // the Usage rows (merge groups folded in)
  var usageItemsRaw = [];    // the same before folding (a group's members)
  // Groups (owner 2026-09-29): member id -> its merge group, for this render.
  var mergeOf = {};
  var editing = null;        // { id, name, merge, members, message, conflicts }
  var knownItemByID = new Map();
  var knownItems = null;     // what a group can hold (Mac Vault's list)
  var groupSearch = "";
  var armedDeletes = new Map();

  // Confirmation belongs to the entity, so rebuilding the page does not
  // discard a first click. Expiry updates whichever button is now on screen.
  function deleteButton(label, key, action) {
    var armed = armedDeletes.get(key);
    var button = textButton(armed && armed.until > Date.now() ? CLICK_AGAIN : label, function () {
      var current = armedDeletes.get(key);
      if (current && current.until > Date.now()) {
        clearTimeout(current.timer);
        armedDeletes.delete(key);
        action();
        return;
      }
      if (current) clearTimeout(current.timer);
      var next = { until: Date.now() + 4000 };
      next.timer = setTimeout(function () {
        if (armedDeletes.get(key) !== next) return;
        armedDeletes.delete(key);
        scope.querySelectorAll("[data-confirm-key]").forEach(function (node) {
          if (node.dataset.confirmKey === key) node.textContent = label;
        });
      }, 4000);
      armedDeletes.set(key, next);
      button.textContent = CLICK_AGAIN;
    }, "danger");
    button.dataset.confirmKey = key;
    return button;
  }
  var icons = {};
  // Watched (owner 2026-09-29): videos, authors and tags; per watched key
  // { creator, creatorIcon, tags: [{ id, name, color }] } (Mac Vault records
  // the author when the video is watched; the tags are the classifier's).
  var watchedFacts = {};
  var knownIcons = {};       // the editor's items' icons (Mac Vault sends them with the list)

  function send(msg) {
    try {
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.activity) {
        window.webkit.messageHandlers.activity.postMessage(msg);
      } else if (window.chrome && window.chrome.webview) {
        window.chrome.webview.postMessage(msg);
      }
    } catch (_) {}
  }

  var CLICK_AGAIN = at("clickAgain", "Click again to delete");

  // Durations read as the Vault editor's (owner 2026-09-30): 01:20:00.
  function fmt(seconds) {
    var s = Math.max(0, Math.round(seconds));
    return [Math.floor(s / 3600), Math.floor((s % 3600) / 60), s % 60]
      .map(function (n) { return String(n).padStart(2, "0"); }).join(":");
  }
  function el(tag, cls, text) { var e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; }
  // Every item on the page has its own colour index (Mac Vault numbers apps,
  // then sites, then watched videos). The first twelve are the base palette;
  // past it, golden-angle hues keep every further colour different.
  var PALETTE = ["#5b7fc7", "#e8914a", "#5fa86a", "#d9656a", "#6fb3ae", "#d9b945",
    "#a27bb0", "#e99aa6", "#9a7a64", "#8ccf7f", "#86b8c7", "#c97aa0"];
  function colorOf(i) {
    if (i >= 0 && i < PALETTE.length) return PALETTE[i];
    var n = i - PALETTE.length;
    return "hsl(" + ((n * 137.508 + 20) % 360).toFixed(1) + ", " + (n % 3 === 1 ? 45 : 58) + "%, " + (n % 2 ? 62 : 50) + "%)";
  }
  function paint(node, i) { node.style.background = colorOf(i); return node; }
  function searchable(node, key, label, items) {
    node.dataset.vuiSearch = key;
    node.dataset.vuiSearchLabel = label;
    node.dataset.vuiSearchItems = items;
    return node;
  }

  function paged(list, items, text, render, pageSize) {
    return window.VaultUI.renderList(list, { scope: scope, key: list.dataset.vuiSearch,
      items: items, text: text, render: render, pageSize: pageSize || 40 });
  }

  function textButton(label, onClick, cls) { var b = el("button", cls || null, label); b.type = "button"; b.addEventListener("click", onClick); return b; }

  function iconURI(key) { return icons[key] || knownIcons[key] || null; }
  function initial(text) { return ((text || "?").trim()[0] || "?").toUpperCase(); }

  function icon(key, label) {
    if (key && key.indexOf("group|") === 0) {
      var g = groupsList().filter(function (x) { return "group|" + x.id === key; })[0];
      if (g) return groupIcon(g);
    }
    var box = el("span", "icon");
    if (iconURI(key)) { var img = el("img"); img.src = iconURI(key); img.alt = ""; box.appendChild(img); }
    else box.textContent = initial(label || key);
    return box;
  }

  // A group's icon is made of slices of its members' icons (owner
  // 2026-09-29): 1 whole, 2 halves, 3 wedges from the centre, 4 quarters;
  // more than 4 = three members and "+N". Each slice shows the middle of its
  // member's icon (a real corner of an icon is mostly empty).
  var SLICES = {
    1: [["0 0, 100% 0, 100% 100%, 0 100%", 50, 50]],
    2: [["0 0, 50% 0, 50% 100%, 0 100%", 25, 50], ["50% 0, 100% 0, 100% 100%, 50% 100%", 75, 50]],
    3: [["50% 50%, 50% 0, 0 0, 0 78.9%", 24, 34], ["50% 50%, 50% 0, 100% 0, 100% 78.9%", 76, 34],
        ["50% 50%, 100% 78.9%, 100% 100%, 0 100%, 0 78.9%", 50, 80]],
    4: [["0 0, 50% 0, 50% 50%, 0 50%", 25, 25], ["50% 0, 100% 0, 100% 50%, 50% 50%", 75, 25],
        ["0 50%, 50% 50%, 50% 100%, 0 100%", 25, 75], ["50% 50%, 100% 50%, 100% 100%, 50% 100%", 75, 75]]
  };
  function groupIcon(g, big) {
    var box = el("span", big ? "icon group-icon big" : "icon group-icon");
    var members = g.members || [];
    if (!members.length) { box.textContent = initial(g.name); return box; }
    var shown = members.length > 4 ? members.slice(0, 3) : members;
    var slices = SLICES[Math.min(members.length, 4)];
    shown.forEach(function (id, i) {
      var slice = el("span", "slice");
      slice.style.clipPath = "polygon(" + slices[i][0] + ")";
      var key = id.slice(4);
      if (iconURI(key)) {
        var face = el("img", "face");
        face.src = iconURI(key);
        face.alt = "";
        face.style.left = (slices[i][1] - 50) + "%";
        face.style.top = (slices[i][2] - 50) + "%";
        slice.appendChild(face);
      } else {
        // no icon: its letter, at the slice's middle
        slice.classList.add("lettered");
        var letter = el("span", "letter", initial(memberLabel(id)));
        letter.style.left = slices[i][1] + "%";
        letter.style.top = slices[i][2] + "%";
        if (members.length === 1) letter.style.fontSize = "14px";
        slice.appendChild(letter);
      }
      box.appendChild(slice);
    });
    if (members.length > 4) {
      var more = el("span", "slice more");
      more.style.clipPath = "polygon(" + slices[3][0] + ")";
      var label = el("span", "letter", "+" + (members.length - 3));
      label.style.left = "75%"; label.style.top = "75%";
      more.appendChild(label);
      box.appendChild(more);
    }
    return box;
  }

  // Usage retains full app durations and the overlapping website breakdown.
  // Pie inputs are selected separately so browsers never become extra slices.
  function usageItems(apps, sites, attribution, spanSeconds) {
    var items = [];
    apps.forEach(function (b) {
      var overlaps = {}, inSites = attribution.byBrowser[b.key] || {};
      Object.keys(inSites).forEach(function (key) { overlaps[key] = inSites[key] * spanSeconds; });
      if (b.seconds >= 1) items.push({ item: b, seconds: b.seconds, kind: "App", browser: !!isBrowserApp(b.key), siteSeconds: overlaps });
    });
    sites.forEach(function (b) { items.push({ item: b, seconds: b.seconds, kind: "Website" }); });
    return items.sort(function (x, y) { return y.seconds - x.seconds; });
  }

  // A browser and its selected sites describe overlapping usage, not two clocks.
  function usageGroupSeconds(items, members) {
    var set = new Set(members), seconds = 0;
    items.forEach(function (entry) {
      if (!set.has(entryID(entry))) return;
      seconds += entry.seconds;
      if (entry.browser) Object.keys(entry.siteSeconds || {}).forEach(function (key) {
        if (set.has("web|" + key)) seconds -= entry.siteSeconds[key];
      });
    });
    return Math.max(0, seconds);
  }

  // The main daily stack partitions elapsed time; the narrow browser lane
  // additionally shows each browser's full duration beside its websites.
  function usagePartitionItems(items, members) {
    var selected = members ? new Set(members) : null;
    return items.map(function (entry) {
      if (!entry.browser) return entry;
      var seconds = entry.seconds - Object.keys(entry.siteSeconds || {}).reduce(function (sum, key) { return sum + (!selected || selected.has("web|" + key) ? entry.siteSeconds[key] : 0); }, 0);
      return Object.assign({}, entry, { seconds: Math.max(0, seconds), siteSeconds: {} });
    }).filter(function (entry) { return entry.seconds >= 1; });
  }

  // ── Groups ──────────────────────────────────────────────────────────────

  function groupsList() { return (snapshot && snapshot.groups) || []; }

  function refreshMergeMap() {
    mergeOf = {};
    groupsList().forEach(function (g) {
      if (g.merge) g.members.forEach(function (m) { if (!mergeOf[m]) mergeOf[m] = g; });
    });
  }

  // A merge group's members take its colour everywhere (one colour).
  function colorIndexFor(lens, key, own) {
    var g = mergeOf[lens + "|" + key];
    return g ? g.colorIndex : own;
  }

  function entryID(entry) {
    if (entry.kind === "Group") return entry.item.key;
    return (entry.kind === "Website" ? "web|" : "app|") + entry.item.key;
  }

  // A merge group stands in for its members: one "Group" row with their time.
  function mergeItems(items) {
    var out = [], byGroup = {};
    items.forEach(function (entry) {
      var g = mergeOf[entryID(entry)];
      if (!g) { out.push(entry); return; }
      var merged = byGroup[g.id];
      if (!merged) {
        merged = byGroup[g.id] = { item: { key: "group|" + g.id, label: g.name, colorIndex: g.colorIndex }, seconds: 0, kind: "Group", group: g };
        out.push(merged);
      }
      merged.seconds += entry.seconds;
      if (entry.browser) Object.keys(entry.siteSeconds || {}).forEach(function (key) {
        if (g.members.indexOf("web|" + key) !== -1) merged.seconds -= entry.siteSeconds[key];
      });
    });
    return out.sort(function (x, y) { return y.seconds - x.seconds; });
  }

  // The sites visited while a browser was in front: each site segment clipped
  // to each browser segment (fractions of the range). `pieces` feed the strip,
  // `byBrowser` the browsers' own time in the list.
  function attributeSites(apps, sites) {
    var pieces = [], byBrowser = {}, covered = new Map();
    // Sites by start; each browser block looks only at the sites that can
    // overlap it (every pair was ~6 M checks for 90 days).
    var sorted = sites.slice().sort(function (a, b) { return a.startFraction - b.startFraction; });
    var starts = sorted.map(function (w) { return w.startFraction; });
    var longest = sorted.reduce(function (m, w) { return Math.max(m, w.widthFraction); }, 0);
    apps.forEach(function (s) {
      if (!isBrowserApp(s.key)) return;
      var from = s.startFraction, to = s.startFraction + s.widthFraction;
      // first site that could still be running at `from`
      var lo = 0, hi = starts.length, bound = from - longest;
      while (lo < hi) { var mid = (lo + hi) >> 1; if (starts[mid] < bound) lo = mid + 1; else hi = mid; }
      for (var i = lo; i < sorted.length && sorted[i].startFraction < to; i++) {
        var w = sorted[i];
        var a = Math.max(from, w.startFraction), b = Math.min(to, w.startFraction + w.widthFraction);
        if (b <= a) continue;
        pieces.push({ from: a, to: b, site: w, browser: s });
        var intervals = covered.get(w) || []; intervals.push([a, b]); covered.set(w, intervals);
        var perSite = byBrowser[s.key] || (byBrowser[s.key] = {});
        perSite[w.key] = (perSite[w.key] || 0) + (b - a);
      }
    });
    sites.forEach(function (w) {
      var cursor = w.startFraction, end = cursor + w.widthFraction;
      (covered.get(w) || []).sort(function (a, b) { return a[0] - b[0]; }).forEach(function (interval) {
        if (interval[0] > cursor) pieces.push({ from: cursor, to: interval[0], site: w, browser: null });
        cursor = Math.max(cursor, interval[1]);
      });
      if (cursor < end) pieces.push({ from: cursor, to: end, site: w, browser: null });
    });
    return { pieces: pieces, byBrowser: byBrowser };
  }

  // One formatter each: building one per call cost ~0.2 ms, thousands of
  // times per render.
  var CLOCK = new Intl.DateTimeFormat(language(), { hour: "numeric", minute: "2-digit" });
  var DAY = new Intl.DateTimeFormat(language(), { month: "short", day: "numeric" });
  function clock(ms) { return CLOCK.format(ms); }
  function day(ms) { return DAY.format(ms); }

  // Browsers (by bundle id): in the Apps strip their time is split — the sites
  // visited on top, a thin band in the browser's own colour below.
  var BROWSERS = {
    "com.google.Chrome": 1, "com.google.Chrome.beta": 1, "com.google.Chrome.canary": 1,
    "com.google.Chrome.for.Testing": 1, "org.chromium.Chromium": 1, "com.microsoft.edgemac": 1,
    "com.brave.Browser": 1, "company.thebrowser.Browser": 1, "com.vivaldi.Vivaldi": 1,
    "com.operasoftware.Opera": 1, "com.apple.Safari": 1, "org.mozilla.firefox": 1
  };
  // Windows records unpackaged apps by executable path, rather than a Mac bundle ID.
  var WINDOWS_BROWSERS = new Set(["chrome.exe", "msedge.exe", "firefox.exe", "opera.exe", "brave.exe", "vivaldi.exe", "iexplore.exe"]);
  function isBrowserApp(key) {
    if (BROWSERS[key]) return true;
    return window.__CB_DESKTOP_PROGRAM_ID === "windowsapp" && WINDOWS_BROWSERS.has(String(key || "").split(/[\\/]/).pop().toLowerCase());
  }


  // ── Hover card (owner 2026-09-29: hover any bar or pie for details) ──
  // Our own card, not the system tooltip. A chart part registers what it
  // shows: { title, color, key, lines: [text], list: [[label, time]] }.
  var hoverInfo = new WeakMap();
  var hot = null;
  // `info` may be a function: it is built on first hover (a strip holds
  // thousands of blocks, most never hovered).
  function hoverable(node, info) { hoverInfo.set(node, info); return node; }
  function share(part, whole, of) {
    var p = part / whole * 100;
    return at("shareOf", "{percent} of {total}", { percent: p > 0 && p < 1 ? "<1%" : Math.round(p) + "%", total: of });
  }
  function timeSpan(fromMs, toMs, withDay) {
    var text = clock(fromMs) + " – " + clock(toMs);
    return withDay ? day(fromMs) + ", " + text : text;
  }

  function hideHover() {
    var card = scope.getElementById("hovercard");
    if (card) card.hidden = true;
    if (hot) { hot.classList.remove("is-hot"); hot = null; }
  }

  function showHover(node, info, x, y) {
    var card = scope.getElementById("hovercard");
    if (!card) {
      card = el("div", "hovercard");
      card.id = "hovercard";
      scope.getElementById("activity").appendChild(card);
    }
    if (hot !== node) {
      if (hot) hot.classList.remove("is-hot");
      hot = node;
      node.classList.add("is-hot");
      card.textContent = "";
      var head = el("div", "hover-head");
      if (info.key) head.appendChild(icon(info.key, info.title));
      else if (info.color) { var dot = el("span", "dot"); dot.style.background = info.color; head.appendChild(dot); }
      head.appendChild(el("span", "hover-title", info.title));
      card.appendChild(head);
      (info.lines || []).forEach(function (line) { if (line) card.appendChild(el("div", "hover-line", line)); });
      if (info.list && info.list.length) {
        var list = el("div", "hover-list");
        info.list.forEach(function (pair) {
          var item = el("div", "hover-item");
          item.appendChild(el("span", "hover-item-label", pair[0]));
          item.appendChild(el("span", "hover-item-time", pair[1]));
          list.appendChild(item);
        });
        card.appendChild(list);
      }
    }
    card.hidden = false;
    var w = card.offsetWidth, h = card.offsetHeight;
    var left = x + 14, top = y + 14;
    if (left + w > window.innerWidth - 8) left = Math.max(8, x - w - 14);
    if (top + h > window.innerHeight - 8) top = Math.max(8, y - h - 14);
    card.style.left = left + "px";
    card.style.top = top + "px";
  }

  scope.addEventListener("mousemove", function (event) {
    var path = event.composedPath();
    for (var i = 0; i < path.length; i++) {
      var info = hoverInfo.get(path[i]);
      if (typeof info === "function") { info = info(); hoverInfo.set(path[i], info); }
      if (info) { showHover(path[i], info, event.clientX, event.clientY); return; }
    }
    hideHover();
  });
  scope.addEventListener("mouseout", function (event) { if (!event.relatedTarget) hideHover(); });
  scope.addEventListener("scroll", hideHover, true);

  // A strip segment: an app's or site's stretch of time.
  function segmentInfo(s, kind, fromMs, toMs, multiDay, browser) {
    return {
      title: s.label || s.key,
      key: s.key,
      lines: [browser ? at("kindInBrowser", "{kind} · in {browser}", { kind: kindLabel(kind), browser: browser.label || browser.key }) : kindLabel(kind),
        timeSpan(fromMs, toMs, multiDay) + " · " + fmt((toMs - fromMs) / 1000)]
    };
  }

  // A Usage entry: an app, a website or a merge group.
  function entryInfo(entry, lines) {
    var kind = entry.kind === "Group"
      ? at("mergeMembers", "Merge group · {count} members", { count: entry.group.members.length })
      : entry.browser ? at("appBrowser", "App · browser")
      : entry.videos ? kindLabel(entry.kind) + " · " + at("itemsCount", "{count} items", { count: entry.videos.length }) : kindLabel(entry.kind);
    if (entry.item.color) return { title: entry.item.label, color: entry.item.color, lines: [kind].concat(lines) };
    return { title: entry.item.label || entry.item.key, key: entry.item.key, lines: [kind].concat(lines) };
  }

  function place(node, from, to) {
    node.style.left = (from * 100) + "%";
    node.style.width = ((to - from) * 100) + "%";
  }

  function notRecorded(categories) {
    var off = el("div", "off");
    off.appendChild(el("span", null, at("notRecorded", "Not recorded.")));
    off.appendChild(textButton(at("turnOn", "Turn on"), function () {
      categories.forEach(function (category) { send({ kind: "setSettings", category: category, enabled: true }); });
    }));
    return off;
  }

  function infoField(anchor, key, label, text) {
    anchor.dataset.infoKey = key;
    anchor.dataset.infoLabel = label;
    anchor.dataset.infoCopy = text;
    return anchor;
  }
  function infoControl(control, key, label, text) {
    var row = infoField(el("div", "vui-info-field"), key, label, text);
    row.appendChild(control);
    return row;
  }

  function keepSelect(value, follow, onChange) {
    var sel = el("select");
    var choices = (follow ? [[-1, at("sameAsAll", "Same as all ({setting})", { setting: follow })]] : []).concat(RETENTIONS);
    choices.forEach(function (r) { var o = el("option", null, at("label." + r[1], r[1])); o.value = String(r[0]); o.selected = r[0] === value; sel.appendChild(o); });
    sel.addEventListener("change", function () { onChange(parseInt(sel.value, 10)); });
    return sel;
  }

  var recordingOpen = false; // the Recording expand stays open across updates
  var platformFeeds = {};    // what each platform records for the classifier

  function settingsPanel(s) {
    var box = el("details", "vui-expand settings");
    box.open = recordingOpen;
    box.addEventListener("toggle", function () { recordingOpen = box.open; });
    box.appendChild(el("summary", null, at("recording", "Recording")));
    // The global Keep (owner 2026-09-29); each kind follows it unless set.
    var global = typeof s.retentionDays === "number" ? s.retentionDays : 180;
    var globalName = (RETENTIONS.filter(function (r) { return r[0] === global; })[0] || [0, at("days", "{count} days", { count: global })])[1];
    var all = el("div", "settings-row");
    all.appendChild(el("span", "name", at("allHistory", "All history")));
    var allKeep = el("label"); allKeep.appendChild(document.createTextNode(at("keep", "Keep")));
    allKeep.appendChild(keepSelect(global, null, function (days) { send({ kind: "setSettings", retentionDays: days }); }));
    infoField(allKeep, "retention:all", at("keepAllHistory", "Keep all history"), at("howLongRecordedHistoryIsRetainedCategoriesAndPlatformFeedsFollowThisValueUnlessTheyHaveTheirOwnSettingOlderRecordsAreDeletedAutomatically", "How long recorded history is retained. Categories and platform feeds follow this value unless they have their own setting. Older records are deleted automatically."));
    all.appendChild(allKeep);
    box.appendChild(all);
    KINDS.forEach(function (c) {
      var cat = s[c.id] || { enabled: false, retentionDays: null };
      var row = el("div", "settings-row");
      row.appendChild(el("span", "name", at("label." + c.title, c.title)));
      var rec = el("label"); var sw = el("input"); sw.type = "checkbox"; sw.checked = !!cat.enabled;
      sw.addEventListener("change", function () { send({ kind: "setSettings", category: c.key, enabled: sw.checked }); });
      infoField(rec, "record:" + c.key, at("recordCategory", "Record {category}", { category: at("label." + c.title, c.title) }), at("recordCategoryInfo", "Record new {category} history. Turning recording off leaves saved history in place.", { category: at("label." + c.title, c.title) }));
      rec.appendChild(sw); rec.appendChild(document.createTextNode(at("record", "Record"))); row.appendChild(rec);
      var keep = el("label"); keep.appendChild(document.createTextNode(at("keep", "Keep")));
      var own = typeof cat.retentionDays === "number" ? cat.retentionDays : -1;
      keep.appendChild(keepSelect(own, at("label." + globalName, globalName), function (days) {
        send({ kind: "setSettings", category: c.key, retentionDays: days });
      }));
      infoField(keep, "keep:" + c.key, at("keepCategory", "Keep {category}", { category: at("label." + c.title, c.title) }), at("howLongThisCategorySHistoryIsRetainedChooseSameAsAllToFollowTheSharedRetentionSettingOlderRecordsAreDeletedAutomatically", "How long this category’s history is retained. Choose Same as all to follow the shared retention setting; older records are deleted automatically."));
      row.appendChild(keep);
      // Every delete asks once more (VaultUI.confirmClick, as in every section).
      var del = deleteButton(at("deleteHistory", "Delete history"), "history:" + c.key, function () {
        send({ kind: "delete", scope: "category", category: c.key });
      });
      row.appendChild(del);
      box.appendChild(row);
    });
    box.appendChild(feedsGroup(globalName));
    return box;
  }

  // Platform feeds (owner 2026-09-30): what the classifier records from each
  // platform's pages — everything shown, opened or not — to tag it. Only the
  // platforms that classify need it; each keeps at("keepAllHistory", "Keep all history") unless set.
  function feedsGroup(globalName) {
    var group = el("div", "feeds");
    group.appendChild(el("div", "feeds-title", at("platformFeeds", "Platform feeds")));
    group.appendChild(el("p", "feeds-hint", at("recordContentShownOnPlatformPagesWhetherOpenedOrNotLocalTaggingIsSupportedOnTheIndicatedPlatformsAndRequiresFeedRecordingToBeOn", "Record content shown on platform pages, whether opened or not. Local tagging is supported on the indicated platforms and requires feed recording to be on.")));
    (platformFeeds.platforms || []).forEach(function (p) {
      var row = el("div", "settings-row");
      var name = el("span", "name");
      name.appendChild(el("span", null, p.name));
      name.appendChild(el("span", "feeds-meta", (p.classifies ? at("taggingSupported", "Tagging supported") : at("taggingNotSupported", "Tagging not supported")) + " · " + at("entriesCount", "{count} entries", { count: p.entries })));
      row.appendChild(name);
      var rec = el("label"); var sw = el("input"); sw.type = "checkbox"; sw.checked = !!p.record;
      sw.addEventListener("change", function () { send({ kind: "collection-record", platformID: p.id, record: sw.checked }); });
      infoField(rec, "feed-record:" + p.id, at("recordPlatform", "Record {platform}", { platform: p.name }), at("recordContentSeenOnThisPlatformForTheClassifierContentIsTaggedOnlyWhileItsPlatformFeedIsRecorded", "Record content seen on this platform for the Classifier. Content is tagged only while its platform feed is recorded."));
      rec.appendChild(sw); rec.appendChild(document.createTextNode(at("record", "Record"))); row.appendChild(rec);
      var keep = el("label"); keep.appendChild(document.createTextNode(at("keep", "Keep")));
      keep.appendChild(keepSelect(typeof p.keepDays === "number" ? p.keepDays : -1, at("label." + globalName, globalName), function (days) {
        send({ kind: "collection-keep", platformID: p.id, days: days });
      }));
      infoField(keep, "feed-keep:" + p.id, at("keepPlatform", "Keep {platform}", { platform: p.name }), at("howLongThisPlatformSFeedEntriesAreRetainedChooseSameAsAllToFollowTheSharedRetentionSettingOlderEntriesAreDeletedAutomatically", "How long this platform’s feed entries are retained. Choose Same as all to follow the shared retention setting; older entries are deleted automatically."));
      row.appendChild(keep);
      var del = deleteButton(at("deleteCollectedData", "Delete collected data"), "feed:" + p.id, function () {
        send({ kind: "collection-clear", platformID: p.id });
      });
      del.disabled = !p.entries;
      row.appendChild(del);
      group.appendChild(row);
    });
    return group;
  }

  var NAVY = [30, 58, 138];
  function navy(alpha) { return "rgba(" + NAVY.join(",") + "," + alpha + ")"; }
  var DAY_NAMES, MONTHS, MONTH_NAMES;
  function refreshDateNames() {
    var weekday = new Intl.DateTimeFormat(language(), { weekday: "short" });
    var month = new Intl.DateTimeFormat(language(), { month: "short" });
    var fullMonth = new Intl.DateTimeFormat(language(), { month: "long" });
    DAY_NAMES = Array.from({ length: 7 }, function (_, i) { return weekday.format(new Date(2023, 0, i + 1, 12)); });
    MONTHS = Array.from({ length: 12 }, function (_, i) { return month.format(new Date(2023, i, 1, 12)); });
    MONTH_NAMES = Array.from({ length: 12 }, function (_, i) { return fullMonth.format(new Date(2023, i, 1, 12)); });
  }
  refreshDateNames();

  function svg(tag, attrs) {
    var node = document.createElementNS("http://www.w3.org/2000/svg", tag);
    for (var name in attrs) node.setAttribute(name, attrs[name]);
    return node;
  }

  // GitHub-style: one column per week (Monday on top), one square per day,
  // darker = more time.
  function dayMap(h, name, section) {
    var wrap = el("div", "chart");
    wrap.appendChild(el("div", "chart-title", at("lastDays", "Last {count} days", { count: h.daySeconds.length })));
    var max = Math.max.apply(null, h.daySeconds.concat([1]));
    var cell = 13, gap = 3, top = 16, left = 28;
    var firstDay = new Date(h.dayStartsMs[0]);
    var lead = (firstDay.getDay() + 6) % 7; // Monday = 0
    var weeks = Math.ceil((lead + h.daySeconds.length) / 7);
    var width = left + weeks * (cell + gap), height = top + 7 * (cell + gap);
    var chart = svg("svg", { viewBox: "0 0 " + width + " " + height, width: width, height: height, class: "map" });
    [DAY_NAMES[1], DAY_NAMES[3], DAY_NAMES[5]].forEach(function (name, i) {
      var label = svg("text", { x: 0, y: top + (i * 2) * (cell + gap) + cell - 2, class: "axis-label" });
      label.textContent = name;
      chart.appendChild(label);
    });
    var lastMonth = -1;
    h.daySeconds.forEach(function (seconds, i) {
      var slot = lead + i, week = Math.floor(slot / 7), weekday = slot % 7;
      var date = new Date(h.dayStartsMs[i]);
      if (weekday === 0 || i === 0) {
        if (date.getMonth() !== lastMonth && week * (cell + gap) + left < width - 20) {
          var month = svg("text", { x: left + week * (cell + gap), y: 10, class: "axis-label" });
          month.textContent = MONTHS[date.getMonth()];
          chart.appendChild(month);
          lastMonth = date.getMonth();
        }
      }
      var level = seconds <= 0 ? 0 : Math.min(4, Math.ceil((seconds / max) * 4));
      var square = svg("rect", {
        x: left + week * (cell + gap), y: top + weekday * (cell + gap), width: cell, height: cell, rx: 3,
        fill: level === 0 ? "#e8ecf2" : navy([0, 0.3, 0.5, 0.72, 1][level])
      });
      hoverable(square, {
        title: DAY_NAMES[date.getDay()] + " " + MONTHS[date.getMonth()] + " " + date.getDate() + ", " + date.getFullYear(),
        color: level === 0 ? "#e8ecf2" : navy([0, 0.3, 0.5, 0.72, 1][level]),
        lines: [name + ": " + (seconds > 0 ? fmt(seconds) : at("notUsed", "not used")),
          seconds > 0 ? share(seconds, max, at("theBusiestDay", "the busiest day")) : null]
      });
      square.style.cursor = "pointer";
      square.addEventListener("click", function () { setRange(section, "since:" + dayStart(h.dayStartsMs[i])); });
      chart.appendChild(square);
    });
    var scroller = el("div", "map-scroll");
    scroller.appendChild(chart);
    wrap.appendChild(scroller);
    return wrap;
  }

  // Other combines items below 2% and limits the named slice count.
  // Browser entries have already been excluded from Usage pie inputs.
  var OTHER_SHARE = 0.02, MAX_NAMED = 12;
  function splitSlices(items, total) {
    var named = [], other = [];
    items.forEach(function (entry) {
      if (entry.seconds / total >= OTHER_SHARE && named.length < MAX_NAMED) named.push(entry);
      else other.push(entry);
    });
    var otherSeconds = other.reduce(function (sum, entry) { return sum + entry.seconds; }, 0);
    while (named.length < MAX_NAMED && otherSeconds > 0) {
      var smallest = named.length ? named[named.length - 1].seconds : 0;
      if (otherSeconds < smallest) break;
      var index = other.length ? 0 : -1;
      if (index < 0) break;
      var promoted = other.splice(index, 1)[0];
      named.push(promoted);
      otherSeconds -= promoted.seconds;
    }
    return { named: named, other: other, otherSeconds: otherSeconds };
  }

  // Share of the chosen range (Today / 7 / 30 days): the Usage rows.
  function pie(items, title, searchKey) {
    var wrap = el("div", "chart");
    wrap.appendChild(el("div", "chart-title", title || at("share", "Share")));
    var total = items.reduce(function (sum, entry) { return sum + entry.seconds; }, 0);
    if (!total) { wrap.appendChild(el("p", "empty", at("nothingInThisRange", "Nothing in this range."))); return wrap; }
    var split = splitSlices(items, total);
    var slices = split.named.map(function (entry) {
      var label = entry.item.label || entry.item.key;
      return { label: label, entry: entry, seconds: entry.seconds, color: entry.item.color || colorOf(entry.item.colorIndex) };
    });
    if (split.otherSeconds > 0) {
      slices.push({
        label: at("otherItems", "Other · {count} items", { count: split.other.length }),
        other: split.other,
        seconds: split.otherSeconds,
        color: "#cbd5e1"
      });
    }
    function sliceInfo(slice) {
      var line = fmt(slice.seconds) + " · " + share(slice.seconds, total, at("totalDuration", "the total ({time})", { time: fmt(total) }));
      if (slice.entry) return entryInfo(slice.entry, [line]);
      var list = slice.other.slice(0, 12).map(function (entry) {
        return [entry.item.label || entry.item.key, fmt(entry.seconds)];
      });
      if (slice.other.length > 12) list.push([at("moreCount", "and {count} more", { count: slice.other.length - 12 }), ""]);
      var why = [];
      if (slice.other.length) why.push(at("itemsUnder2Each", "items under 2% each"));
      return { title: slice.label, color: slice.color, lines: [line, why.join(at("andSeparator", ", and "))], list: list };
    }
    var size = 140, r = 64, c = size / 2;
    var chart = svg("svg", { viewBox: "0 0 " + size + " " + size, width: size, height: size, class: "pie" });
    var angle = -Math.PI / 2;
    slices.forEach(function (slice) {
      var part = slice.seconds / total, next = angle + part * Math.PI * 2;
      var shape;
      if (part >= 0.9999) {
        shape = svg("circle", { cx: c, cy: c, r: r, fill: slice.color });
      } else {
        var large = part > 0.5 ? 1 : 0;
        shape = svg("path", {
          d: "M" + c + "," + c + " L" + (c + r * Math.cos(angle)) + "," + (c + r * Math.sin(angle)) +
             " A" + r + "," + r + " 0 " + large + " 1 " + (c + r * Math.cos(next)) + "," + (c + r * Math.sin(next)) + " Z",
          fill: slice.color, stroke: "#ffffff", "stroke-width": 1
        });
      }
      hoverable(shape, sliceInfo(slice));
      chart.appendChild(shape);
      angle = next;
    });
    var body = el("div", "pie-body");
    body.appendChild(chart);
    var legend = el("div", "pie-legend");
    searchable(legend, searchKey, at("searchChartItems", "Search chart items"), ".legend-item");
    paged(legend, slices, function (slice) { return slice.label; }, function (slice) {
      var item = el("div", "legend-item");
      item.dataset.vuiSearchText = slice.label;
      hoverable(item, sliceInfo(slice));
      var dot = el("span", "dot");
      dot.style.background = slice.color;
      item.appendChild(dot);
      item.appendChild(el("span", "legend-label", slice.label));
      item.appendChild(el("span", "legend-note", Math.round((slice.seconds / total) * 100) + "%"));
      return item;
    });
    body.appendChild(legend);
    wrap.appendChild(body);
    return wrap;
  }

  // Group editor helpers.

  // An app's or website's name: from this range's rows, the editor's list,
  // or else its bundle id's last part / its domain.
  function memberLabel(id) {
    var entry = usageItemsRaw.filter(function (x) { return entryID(x) === id; })[0];
    if (entry) return entry.item.label || entry.item.key;
    var known = knownItemByID.get(id);
    if (known) return known.label;
    return id.indexOf("app|") === 0 ? id.slice(4).split(".").pop() : id.slice(4);
  }

  function saveGroup(group, move, request) {
    send({ kind: "group-save", group: { id: group.id || "", name: group.name, merge: !!group.merge, members: group.members }, move: !!move, request: request });
  }

  window.activityKnownItems = function (list, iconMap) {
    knownItems = list || []; knownItemByID = new Map(knownItems.map(item => [item.id, item]));
    knownIcons = iconMap || {};
    if (editing) refreshGroups();
  };

  // Mac Vault's answer to a save: saved (the snapshot follows), or refused —
  // a merge group's member already in another merge group can be moved.
  window.activityGroupSaved = function (answer) {
    var target = editing;
    if (answer.ok) { editing = null; return; }
    if (!target) return;
    target.message = answer.message || at("notSaved", "Not saved.");
    target.conflicts = answer.conflicts || null;
    refreshGroups();
  };

  function openEditor(group) {
    editing = group
      ? { id: group.id, name: group.name, merge: group.merge, members: group.members.slice() }
      : { id: "", name: "", merge: false, members: [] };
    groupSearch = "";
    send({ kind: "known-items" });
    refreshGroups();
    var panel = scope.getElementById("groups");
    if (panel) panel.scrollIntoView({ block: "nearest", behavior: "smooth" });
  }

  // The Groups panel (owner 2026-09-30): always shown, the page's top, one
  // fixed height; the groups side by side as cards (scrolling sideways), or
  // the editor in columns.
  function groupsPanel() {
    var box = el("section", "panel groups" + (editing ? " is-editing" : ""));
    box.id = "groups";
    box.dataset.editingId = editing ? editing.id : "";
    var head = el("div", "column-head");
    head.appendChild(el("h2", null, at("groups", "Groups")));
    if (!editing) head.appendChild(textButton(at("newGroup", "New group"), function () { openEditor(null); }, "head-button"));
    box.appendChild(head);
    if (editing) { box.appendChild(groupForm()); return box; }
    var list = groupsList().map(function (g) {
      var seconds = usageGroupSeconds(usageItemsRaw, g.members);
      return { g: g, seconds: seconds };
    }).sort(function (x, y) { return y.seconds - x.seconds; });   // merge or not, by time (owner 2026-09-30)
    if (!list.length) {
      box.appendChild(el("p", "empty", at("noGroupsYetAGroupShowsItsAppsAndWebsitesTogetherInUsageAMergeGroupAlsoStandsInForThemEverywhere", "No groups yet. A group shows its apps and websites together in Usage; a merge group also stands in for them everywhere.")));
      return box;
    }
    var cards = el("div", "group-cards");
    searchable(cards, "activity-groups", at("searchGroups", "Search groups"), ".group-card");
    var top = Math.max.apply(null, list.map(function (x) { return x.seconds; }).concat([1]));
    paged(cards, list, function (x) { return x.g.name; }, function (x) {
      var g = x.g;
      var card = el("div", usageFocus === "group|" + g.id ? "group-card is-focus" : "group-card");
      card.dataset.vuiSearchText = g.name;
      card.addEventListener("click", function () { pick("group|" + g.id); });
      var name = el("div", "group-card-top");
      name.appendChild(groupIcon(g));
      var label = el("div", "group-card-name");
      label.appendChild(el("span", "row-label", g.name));
      label.appendChild(el("span", "row-kind", g.merge ? at("merge", "Merge") : at("view", "View")));
      name.appendChild(label);
      card.appendChild(name);
      var bar = el("div", "row-bar"), fill = paint(el("span"), g.colorIndex);
      fill.style.width = Math.max(1.5, x.seconds / top * 100) + "%";
      bar.appendChild(fill);
      card.appendChild(bar);
      var foot = el("div", "group-card-foot");
      foot.appendChild(el("span", null, at("membersCount", "{count} members", { count: g.members.length }) + " · " + fmt(x.seconds)));
      var edit = textButton(at("edit", "Edit"), function (event) { event.stopPropagation(); openEditor(g); }, "secondary");
      foot.appendChild(edit);
      card.appendChild(foot);
      return card;
    });
    box.appendChild(cards);
    return box;
  }

  // Redraw only the Groups panel (the editor's own changes).
  function refreshGroups() {
    var old = scope.getElementById("groups");
    if (old) {
      var searchFocus = window.VaultUI.captureSearch(scope);
      var focus = captureGroupFocus(old);
      var positions = captureGroupScrolls(old), next = groupsPanel();
      old.replaceWith(next);
      restoreGroupFocus(next, focus);
      window.VaultUI.restoreSearch(scope, searchFocus);
      restoreGroupScrolls(next, positions);
    }
  }

  function captureGroupFocus(panel) {
    var active = scope.activeElement;
    if (!panel || !panel.contains(active) || !active.dataset.groupField) return null;
    return { editingId: panel.dataset.editingId, field: active.dataset.groupField,
      start: active.selectionStart, end: active.selectionEnd, direction: active.selectionDirection };
  }

  function restoreGroupFocus(panel, focus) {
    if (!panel || !focus || panel.dataset.editingId !== focus.editingId) return;
    var input = panel.querySelector('[data-group-field="' + focus.field + '"]');
    if (!input) return;
    input.focus({ preventScroll: true });
    if (focus.start !== null) input.setSelectionRange(focus.start, focus.end, focus.direction);
  }

  function captureGroupScrolls(panel) {
    if (!panel) return null;
    var positions = { editingId: panel.dataset.editingId, lists: {} };
    ["group-cards", "group-selected-members", "group-members"].forEach(function (name) {
      var list = panel.querySelector("." + name);
      if (list) positions.lists[name] = [list.scrollLeft, list.scrollTop];
    });
    return positions;
  }

  function restoreGroupScrolls(panel, positions) {
    if (!panel || !positions || panel.dataset.editingId !== positions.editingId) return;
    // Info enhancement removes inline help from the flex columns. Complete it
    // before setting scroll positions so the final viewport does not clamp them.
    window.VaultInfo.refresh(scope);
    Object.keys(positions.lists).forEach(function (name) {
      var list = panel.querySelector("." + name), position = positions.lists[name];
      if (list) { list.scrollLeft = position[0]; list.scrollTop = position[1]; }
    });
  }

  function groupForm() {
    var form = el("div", "group-form");
    var first = el("div", "group-col group-details"), second = el("div", "group-col"), third = el("div", "group-col group-add");
    form.appendChild(first); form.appendChild(second); form.appendChild(third);
    var top = el("div", "group-top");
    top.appendChild(groupIcon(editing, true));
    var name = el("input");
    name.type = "text";
    name.dataset.groupField = "name";
    name.placeholder = at("groupName", "Group name");
    name.value = editing.name;
    name.addEventListener("input", function () { editing.name = name.value; });
    top.appendChild(infoControl(name, "activity-group-name", at("groupName", "Group name"), at("theNameShownForThisActivityGroupTheChangeIsSavedWhenYouClickSave", "The name shown for this Activity group. The change is saved when you click Save.")));
    first.appendChild(top);
    var mergeRow = el("label", "group-merge");
    var merge = el("input");
    merge.type = "checkbox";
    merge.checked = editing.merge;
    merge.addEventListener("change", function () { editing.merge = merge.checked; });
    mergeRow.appendChild(merge);
    mergeRow.appendChild(document.createTextNode(at("mergeShowAsOneInOneColorEverywhere", "Merge — show as one, in one color, everywhere")));
    infoField(mergeRow, "activity-group-merge", at("mergeGroup", "Merge group"), at("showTheGroupSMembersAsOneItemWithOneSharedColorThroughoutActivityAViewGroupKeepsEachMemberSeparateSavedWhenYouClickSave", "Show the group’s members as one item with one shared color throughout Activity. A view group keeps each member separate. Saved when you click Save."));
    first.appendChild(mergeRow);

    var chips = el("div", "chips vui-list-box group-selected-members");
    searchable(chips, "activity-members:" + (editing.id || "new"), at("searchSelectedMembers", "Search selected members"), ".chip");
    chips.tabIndex = 0;
    chips.setAttribute("aria-label", at("members", "Members"));
    if (!editing.members.length) chips.appendChild(el("span", "vui-muted", at("noMembersYet", "No members yet.")));
    paged(chips, editing.members, function (id) { return memberLabel(id) + " " + id; }, function (id) {
      var chip = el("span", "chip");
      chip.dataset.vuiSearchText = memberLabel(id) + " " + id;
      chip.appendChild(icon(id.slice(4), memberLabel(id)));
      chip.appendChild(el("span", "chip-label", memberLabel(id)));
      chip.appendChild(el("span", "row-kind", id.indexOf("web|") === 0 ? "Website" : "App"));
      chip.appendChild(textButton("×", function () {
        editing.members = editing.members.filter(function (m) { return m !== id; });
        refreshGroups();
      }, "chip-remove"));
      return chip;
    });
    second.appendChild(infoField(el("div", "chart-subtitle", at("members", "Members")), "activity-group-members", at("members", "Members"), at("theAppsAndWebsitesIncludedInThisActivityGroupAddFromTheSearchResultsOrRemoveWithTheCrossThenClickSave", "The apps and websites included in this Activity group. Add from the search results or remove with the cross, then click Save.")));
    second.appendChild(chips);

    var search = el("input");
    search.type = "search";
    search.dataset.groupField = "search";
    search.placeholder = at("addAnAppOrWebsite", "Add an app or website");
    search.value = groupSearch;
    third.appendChild(infoControl(search, "activity-member-search", at("findMembers", "Find members"), at("findAnAppOrWebsiteToAddToThisActivityGroup", "Find an app or website to add to this Activity group.")));
    var found = el("div", "group-members");
    function fill() {
      found.textContent = "";
      if (!knownItems) { found.appendChild(el("p", "empty", at("loading", "Loading…"))); return; }
      var q = groupSearch.trim().toLowerCase();
      var selected = new Set(editing.members);
      var matches = knownItems.filter(function (item) {
        return !selected.has(item.id) && (!q || (item.label + " " + item.id).toLowerCase().indexOf(q) >= 0);
      });
      if (!matches.length) found.appendChild(el("p", "empty", q ? at("nothingMatches", "Nothing matches.") : at("everythingIsIn", "Everything is in.")));
      window.VaultUI.renderList(found, { scope: scope, key: "activity-member-results", searchable: false, items: matches, text: item => item.label + " " + item.id, pageSize: 60, render: function (item) {
        var line = el("button", "member-row");
        line.type = "button";
        line.appendChild(icon(item.id.slice(4), item.label));
        line.appendChild(el("span", "name", item.label));
        line.appendChild(el("span", "row-kind", item.id.indexOf("web|") === 0 ? "Website" : "App"));
        if (item.seconds) line.appendChild(el("span", "group-count", fmt(item.seconds)));
        line.addEventListener("click", function () {
          editing.members.push(item.id);
          refreshGroups();
          var again = scope.querySelector("#groups input[type=search]");
          if (again) again.focus();
        });
        return line;
      } });
    }
    search.addEventListener("input", function () { groupSearch = search.value; fill(); });
    fill();
    third.appendChild(found);

    if (editing.message) {
      var note = el("div", "group-note", editing.message + ".");
      if (editing.conflicts) {
        note.appendChild(textButton(at("moveThemHere", "Move them here"), function () { saveGroup(editing, true, "editor"); }, "secondary"));
      }
      first.appendChild(note);
    }
    var actions = el("div", "group-actions");
    actions.appendChild(textButton(at("save", "Save"), function () { editing.message = null; saveGroup(editing, false, "editor"); }));
    actions.appendChild(textButton(at("cancel", "Cancel"), function () { editing = null; refreshGroups(); }, "secondary"));
    if (editing.id) {
      var id = editing.id;
      var del = deleteButton(at("deleteGroup", "Delete group"), "group:" + id, function () {
        editing = null;
        send({ kind: "group-delete", id: id });
      });
      actions.appendChild(del);
    }
    first.appendChild(actions);
    return form;
  }

  // ══ The page (owner 2026-09-30): Groups on top, then two stacked sections,
  // Usage and Content, each with its own range (Today / A week / A month /
  // since a custom date, picked in our date picker or on a year map) and its
  // own focus; Recording last, collapsed. Panels keep a fixed size and scroll
  // inside. "Empty" is every hour not used (all 24 h of a day). ══

  var UNTAGGED = { id: "", name: at("untagged", "Untagged"), color: "#94a3b8" };
  var EMPTY_COLOR = "#e2e8f0";
  var OTHER_PAGES = { id: "other-pages", name: at("otherPages", "Other pages"), color: "#cbd5e1" };
  var PLATFORM_NAMES = { youtube: "YouTube", bilibili: "Bilibili", twitch: "Twitch", reddit: "Reddit",
    twitter: "X", instagram: "Instagram", facebook: "Facebook", discord: "Discord" };
  // The sites of the platforms content is recorded on (their pages that are
  // no one piece of content are at("otherPages", "Other pages")).
  var PLATFORM_SITES = [["youtube.com", "youtube"], ["bilibili.com", "bilibili"], ["twitch.tv", "twitch"], ["reddit.com", "reddit"],
    ["x.com", "twitter"], ["twitter.com", "twitter"], ["instagram.com", "instagram"], ["facebook.com", "facebook"], ["discord.com", "discord"]];
  // One colour per weekday (the authors' per-day segments).
  var WEEKDAY_COLORS = ["#d9656a", "#5b7fc7", "#e8914a", "#5fa86a", "#9b6fb0", "#6fb3ae", "#c79a3f"];
  var DAY_MS = 86400000;

  var ranges = { usage: "today", content: "today" };   // today | 7d | 30d | since:<ms>
  var USAGE_BLOCK_KEY = "adamancia.activity.usage-block-minutes";
  function savedBlockMinutes() {
    try {
      var stored = window.localStorage.getItem(USAGE_BLOCK_KEY);
      if (stored !== null) {
        var minutes = Number(stored);
        if (minutes === 0 || window.ActivityTimeBins.choices.indexOf(minutes) >= 0) return minutes;
      }
    } catch (_) {}
    return 30;
  }
  var usageBlockMinutes = savedBlockMinutes(); // 0 = exact sessions
  var usageFocus = "all";       // all | app|<key> | web|<key> | group|<id>
  var contentFocus = "all";     // all | tag|<id>
  var usageHistory = null;      // { map, days } for usageFocus over the range
  var contentYear = null;       // the content year map for contentFocus
  var tagNodes = [];            // the classifier's tags: { id, name, color, parentID }

  function dayStart(ms) { var d = new Date(ms); d.setHours(0, 0, 0, 0); return d.getTime(); }
  function rangeDayStarts(snap) {
    var out = [];
    if (!snap) return out;
    var d = new Date(dayStart(snap.rangeStartMs));
    for (; d.getTime() <= snap.rangeEndMs; d.setDate(d.getDate() + 1)) out.push(d.getTime());
    return out;
  }
  function dayName(ms) {
    var d = new Date(ms);
    return dayStart(ms) === dayStart(Date.now()) ? "Today" : DAY_NAMES[d.getDay()] + " " + MONTHS[d.getMonth()] + " " + d.getDate();
  }

  // ── Usage ──

  function focusName(id) {
    if (id === "all") return at("allUsage", "All usage");
    if (id.indexOf("group|") === 0) {
      var g = groupsList().filter(function (x) { return "group|" + x.id === id; })[0];
      return g ? g.name : "Group";
    }
    return memberLabel(id);
  }
  function pick(id) { setUsageFocus(id); }

  // The ids the usage focus covers (null = everything).
  function usageFocusSet() {
    if (usageFocus === "all") return null;
    if (usageFocus.indexOf("group|") === 0) {
      var g = groupsList().filter(function (x) { return "group|" + x.id === usageFocus; })[0];
      return new Set(g ? g.members : []);
    }
    return new Set([usageFocus]);
  }

  // The range's apps and sites (merge groups folded in unless one is focused).
  function usageData() {
    var apps = snapshot.app || { totalSeconds: 0, bars: [], timeline: [] };
    var web = snapshot.web || { totalSeconds: 0, bars: [], timeline: [] };
    var attribution = attributeSites(apps.timeline, web.timeline);
    var spanSeconds = (snapshot.rangeEndMs - snapshot.rangeStartMs) / 1000;
    usageItemsRaw = usageItems(apps.bars, web.bars, attribution, spanSeconds);
    var set = usageFocusSet();
    var items = set ? usageItemsRaw.filter(function (entry) { return set.has(entryID(entry)); }) : mergeItems(usageItemsRaw);
    usageItemsShown = items;
    var segments = apps.timeline.filter(function (s) { return !set || set.has("app|" + s.key); });
    var pieces = attribution.pieces.filter(function (p) { return !set || set.has("web|" + p.site.key) || (p.browser && set.has("app|" + p.browser.key)); });
    // Recorded websites remain real usage when Apps recording has gaps or is off.
    // Merge the selected intervals so overlapping app/site clocks count once.
    var intervals = segments.map(function (s) { return [s.startFraction, s.startFraction + s.widthFraction]; })
      .concat(pieces.map(function (p) { return [p.from, p.to]; }))
      .sort(function (a, b) { return a[0] - b[0]; });
    var usedFraction = 0, cursor = -Infinity;
    intervals.forEach(function (interval) {
      var from = Math.max(0, interval[0], cursor), to = Math.min(1, interval[1]);
      if (to > from) usedFraction += to - from;
      cursor = Math.max(cursor, to);
    });
    var used = usedFraction * spanSeconds;
    var pieRaw = usageItemsRaw.filter(function (entry) { return !entry.browser && (!set || set.has(entryID(entry))); });
    var pieItems = set ? pieRaw : mergeItems(pieRaw);
    return { items: items, pieItems: pieItems, segments: segments, pieces: pieces, used: used, empty: Math.max(0, spanSeconds - used) };
  }

  // A time strip over the whole range, one fixed width per day, scrolling
  // sideways when the range is long.
  function stripFrame(height, snap) {
    var days = rangeDayStarts(snap).length;
    var perDay = days <= 1 ? 0 : days <= 2 ? 720 : days <= 7 ? 360 : days <= 31 ? 200 : 110;
    var scroller = el("div", "strip-scroll");
    var track = el("div", "strip");
    track.style.height = height + "px";
    if (perDay) track.style.width = (days * perDay) + "px";
    var axis = el("div", "axis strip-axis");
    if (perDay) axis.style.width = (days * perDay) + "px";
    var span = snap.rangeEndMs - snap.rangeStartMs;
    if (days > 1) {
      rangeDayStarts(snap).forEach(function (start, i) {
        if (i > 0) { var line = el("div", "day"); line.style.left = ((start - snap.rangeStartMs) / span * 100) + "%"; track.appendChild(line); }
        var label = el("span", "strip-day", dayName(start));
        label.style.left = (Math.max(0, start - snap.rangeStartMs) / span * 100) + "%";
        axis.appendChild(label);
      });
    } else {
      axis.appendChild(el("span", null, clock(snap.rangeStartMs)));
      axis.appendChild(el("span", null, clock(snap.rangeEndMs)));
    }
    scroller.appendChild(track);
    scroller.appendChild(axis);
    return { node: scroller, track: track, span: span, multiDay: days > 1 };
  }

  function stripCanvas(frame, entries, height) {
    const chart = svg("svg", { height }); chart.style.cssText = "position:absolute;left:0;top:0;height:100%;width:100%";
    const layer = svg("g"); chart.appendChild(layer); frame.track.appendChild(chart);
    const ordered = entries.map((entry, order) => ({ ...entry, order })).sort((a,b) => a.from - b.from), prefix = [];
    ordered.forEach((entry, index) => prefix.push(Math.max(entry.to, prefix[index - 1] || 0)));
    let previous = "";
    const lower = (value, getter) => { let lo = 0, hi = ordered.length; while (lo < hi) { const mid = (lo + hi) >> 1; if (getter(mid) < value) lo = mid + 1; else hi = mid; } return lo; };
    frame.node.__updateStripWindow = () => {
      const width = frame.track.clientWidth || parseFloat(frame.track.style.width) || window.innerWidth;
      const left = Math.max(0, frame.node.scrollLeft - 200), visibleWidth = (frame.node.clientWidth || window.innerWidth) + 400;
      const key = width + ":" + Math.floor(left / 100);
      if (key === previous) return; previous = key;
      const first = lower(left / width, index => prefix[index]), last = lower((left + visibleWidth) / width, index => ordered[index].from);
      layer.replaceChildren(); layer.__dayRects = ordered.slice(first, last).sort((a,b) => a.order - b.order).map(entry => ({attrs:{x:entry.from * width,y:0,width:Math.max(2,(entry.to-entry.from)*width),height:entry.height || height,fill:entry.color},info:entry.info}));
      chart.setAttribute("width", width); chart.setAttribute("viewBox", "0 0 " + width + " " + height);
      paintDayRects(layer, chart, left, visibleWidth);
    };
    let scheduled = false;
    frame.node.addEventListener("scroll", () => { if (scheduled) return; scheduled = true; requestAnimationFrame(() => { scheduled = false; frame.node.__updateStripWindow(); }); }, {passive:true});
    frame.node.__updateStripWindow(); requestAnimationFrame(frame.node.__updateStripWindow);
    return frame.node;
  }
  function usageStrip(data) {
    var f = stripFrame(44, snapshot);
    if (data.segments.length + data.pieces.length > 128) return stripCanvas(f, [
      ...data.segments.map(s => ({from:s.startFraction,to:s.startFraction+s.widthFraction,color:colorOf(colorIndexFor("app",s.key,s.colorIndex)),info:()=>segmentInfo(s,isBrowserApp(s.key) ? at("appBrowser", "App · browser") : "App",s.startedAtMs,s.startedAtMs+s.seconds*1000,f.multiDay)})),
      ...data.pieces.map(piece => ({from:piece.from,to:piece.to,height:piece.browser ? 44*.85 : 44,color:colorOf(colorIndexFor("web",piece.site.key,piece.site.colorIndex)),info:()=>segmentInfo(piece.site,"Website",snapshot.rangeStartMs+piece.from*f.span,snapshot.rangeStartMs+piece.to*f.span,f.multiDay,piece.browser)}))
    ],44);
    data.segments.forEach(function (s) {
      var seg = paint(el("div", "seg"), colorIndexFor("app", s.key, s.colorIndex));
      place(seg, s.startFraction, s.startFraction + s.widthFraction);
      hoverable(seg, function () { return segmentInfo(s, isBrowserApp(s.key) ? at("appBrowser", "App · browser") : "App", s.startedAtMs, s.startedAtMs + s.seconds * 1000, f.multiDay); });
      f.track.appendChild(seg);
    });
    data.pieces.forEach(function (piece) {
      var w = piece.site;
      var site = paint(el("div", "seg site"), colorIndexFor("web", w.key, w.colorIndex));
      if (!piece.browser) site.style.height = "100%";
      place(site, piece.from, piece.to);
      hoverable(site, function () { return segmentInfo(w, "Website", snapshot.rangeStartMs + piece.from * f.span, snapshot.rangeStartMs + piece.to * f.span, f.multiDay, piece.browser); });
      f.track.appendChild(site);
    });
    return f.node;
  }

  // The colour map: every app and site in view with its colour and time,
  // and Empty. Clicking one focuses it.
  function colourMap(entries, empty, onPick, emptyLabel) {
    var box = el("div", "colour-map");
    searchable(box, emptyLabel === at("noRecordedUsage", "No recorded usage") ? "activity-usage-items" : "activity-content-tags", emptyLabel === at("noRecordedUsage", "No recorded usage") ? at("searchAppsAndWebsites", "Search apps and websites") : at("searchTags", "Search tags"), ".colour-row");
    paged(box, entries, function (entry) { return (entry.item.label || "") + " " + (entry.item.key || ""); }, function (entry) {
      var line = el("button", "colour-row");
      line.dataset.vuiSearchText = (entry.item.label || "") + " " + (entry.item.key || "");
      line.type = "button";
      var swatch = el("span", "swatch");
      swatch.style.background = entry.item.color || colorOf(entry.item.colorIndex);
      line.appendChild(swatch);
      if (entry.item.key) line.appendChild(icon(entry.item.key, entry.item.label));
      line.appendChild(el("span", "colour-name", entry.item.label || entry.item.key));
      if (entry.kind && entry.kind !== "Tag") line.appendChild(el("span", "row-kind", entry.kind));
      line.appendChild(el("span", "colour-time", fmt(entry.seconds)));
      hoverable(line, entryInfo(entry, [fmt(entry.seconds)]));
      if (onPick) line.addEventListener("click", function () { onPick(entry); });
      return line;
    });
    if (empty) {
      var row = el("div", "colour-row is-empty");
      var sw = el("span", "swatch"); sw.style.background = empty.color; row.appendChild(sw);
      row.appendChild(el("span", "colour-name", emptyLabel));
      row.appendChild(el("span", "colour-time", fmt(empty.seconds)));
      box.appendChild(row);
    }
    if (!entries.length && !empty) box.appendChild(el("p", "empty", at("nothingInThisRange", "Nothing in this range.")));
    return box;
  }

  // Per-day totals: stacked, largest first; `rest` tops each bar (Empty up to
  // the day's 24 h, or Other pages). Scrolls sideways when there are many days.
  // The two day graphs share one layout so their days line up (owner
  // 2026-09-30: the ordered graph above, the unordered totals below).
  function dayLayout(days, availableWidth) {
    // Use actual pixels in both axes. Scaling an 820 px SVG to fill a wide
    // window enlarged its height, labels and bars along with its width.
    var left = 44;
    var barGap = Math.max(days <= 7 ? 72 : 40,
      (Math.max(820, availableWidth) - left) / Math.max(1, days));
    return { days: days, barGap: barGap, width: left + days * barGap,
      left: left, barWidth: Math.min(days <= 7 ? 54 : 32, barGap * 0.6) };
  }
  function dayLabelText(start, days) {
    var date = new Date(start);
    return days > 14 ? String(date.getDate()) : dayName(start).replace(/^\w+ /, days > 7 ? "" : "$&");
  }

  function appendDayRect(layer, attrs, info) { layer.__dayRects.push({ attrs, info }); }
  function paintDayRects(layer, chart, left, width) {
    const rects = layer.__dayRects;
    if (rects.length <= 128) {
      for (const entry of rects) { const rect = svg("rect", entry.attrs); if (entry.info) hoverable(rect, entry.info); layer.appendChild(rect); }
      return;
    }
    // Dense exact charts retain every original rectangle and hover identity,
    // painted into one viewport-sized canvas rather than one DOM node per entry.
    const height = Number(chart.getAttribute("height")), foreign = svg("foreignObject", { x: left, y: 0, width, height });
    const canvas = document.createElement("canvas"), ratio = Math.min(2, window.devicePixelRatio || 1);
    canvas.width = Math.ceil(width * ratio); canvas.height = Math.ceil(height * ratio);
    canvas.style.width = width + "px"; canvas.style.height = height + "px";
    foreign.appendChild(canvas); layer.appendChild(foreign);
    const context = canvas.getContext("2d"), cells = new Map(); context.scale(ratio, ratio);
    rects.forEach((entry, index) => {
      const a = entry.attrs; context.fillStyle = a.fill; context.fillRect(a.x - left, a.y, a.width, a.height);
      if (!entry.info) return;
      for (let x = Math.max(0, Math.floor((a.x - left) / 16)); x <= Math.min(Math.ceil(width / 16), Math.floor((a.x + a.width - left) / 16)); x++) for (let y = Math.max(0, Math.floor(a.y / 8)); y <= Math.min(Math.ceil(height / 8), Math.floor((a.y + a.height) / 8)); y++) {
        const key = x + ":" + y; if (!cells.has(key)) cells.set(key, []); cells.get(key).push(index);
      }
    });
    let lastHit = -1;
    canvas.addEventListener("mousemove", event => {
      const box = canvas.getBoundingClientRect(), x = event.clientX - box.left, y = event.clientY - box.top;
      const indices = cells.get(Math.floor(x / 16) + ":" + Math.floor(y / 8)) || [];
      let hit = -1;
      for (let i = indices.length - 1; i >= 0; i--) {
        const a = rects[indices[i]].attrs;
        if (x + left >= a.x && x + left <= a.x + a.width && y >= a.y && y <= a.y + a.height) { hit = indices[i]; break; }
      }
      if (hit !== lastHit) { hideHover(); lastHit = hit; }
      if (hit < 0) hoverInfo.delete(canvas); else hoverInfo.set(canvas, rects[hit].info);
    });
  }
  function virtualDays(chart, perDay, layout, draw) {
    const layer = svg("g"); chart.appendChild(layer);
    let previous = "";
    chart.__updateDayWindow = () => {
      const viewport = chart.closest(".totals-scroll");
      const left = viewport?.scrollLeft || 0, width = viewport?.clientWidth || window.innerWidth;
      const first = Math.max(0, Math.floor((left - layout.left) / layout.barGap) - 2);
      const last = Math.min(perDay.length, Math.ceil((left + width - layout.left) / layout.barGap) + 2);
      const key = first + ":" + last;
      if (viewport && !viewport.__dayWindowBound) {
        viewport.__dayWindowBound = true;
        let scheduled = false;
        viewport.addEventListener("scroll", () => { if (scheduled) return; scheduled = true; requestAnimationFrame(() => { scheduled = false; viewport.querySelectorAll("svg").forEach(chart => chart.__updateDayWindow?.()); }); }, { passive: true });
      }
      if (previous === key) return; previous = key; layer.replaceChildren(); layer.__dayRects = [];
      for (let index = first; index < last; index++) draw(layer, perDay[index], index);
      paintDayRects(layer, chart, Math.max(0, left - layout.barGap * 2), width + layout.barGap * 4);
    };
    chart.__updateDayWindow();
  }
  // Unordered: each day's items stacked, largest first, `rest` on top.
  function dayTotalsChart(perDay, rest, fixedDayScale, layout) {
    var days = perDay.length;
    var width = layout.width, height = 210, left = layout.left, top = 8, bottom = 24, barGap = layout.barGap;
    var plot = height - top - bottom, base = height - bottom;
    var totals = perDay.map(function (d) { return d.items.reduce(function (s, e) { return s + e.seconds; }, 0) + (d.rest || 0); });
    var topSeconds = fixedDayScale ? 86400 : Math.max(3600, Math.max.apply(null, totals.concat([0])));
    var step = topSeconds > 12 * 3600 ? 6 * 3600 : topSeconds > 6 * 3600 ? 2 * 3600 : 3600;
    // Few days fill the width; many scroll sideways at a fixed spacing.
    var chart = svg("svg", { viewBox: "0 0 " + width + " " + height, width: width, height: height, class: "days" });
    for (var t = 0; t <= topSeconds + 1; t += step) {
      var y = base - (t / topSeconds) * plot;
      chart.appendChild(svg("line", { x1: left, x2: width, y1: y, y2: y, stroke: "#eef1f6", "stroke-width": 1 }));
      var label = svg("text", { x: 0, y: y + 3, class: "axis-label" });
      label.textContent = t === 0 ? "0" : at("hoursShort", "{hours} h", { hours: t / 3600 });
      chart.appendChild(label);
    }
    var barWidth = layout.barWidth;
    virtualDays(chart, perDay, layout, function (chart, d, i) {
      var x = left + i * barGap + (barGap - barWidth) / 2, yy = base;
      var dayTotal = totals[i];
      d.items.forEach(function (entry) {
        var h = entry.seconds / topSeconds * plot;
        yy -= h;
        var color = entry.item.color || colorOf(entry.item.colorIndex);
        var rect = { x: x, y: yy, width: barWidth, height: Math.max(0.6, h), fill: color };
        appendDayRect(chart, rect, function () {
          var info = entryInfo(entry, [dayName(d.start), fmt(entry.seconds) + " · " + share(entry.seconds, dayTotal, "the day")]);
          info.color = color;
          return info;
        });

      });
      var browserY = base;
      (d.browsers || []).forEach(function (entry) {
        var h = entry.seconds / topSeconds * plot;
        browserY -= h;
        appendDayRect(chart, { x: x + barWidth * .85, y: browserY, width: barWidth * .15, height: Math.max(.6, h), fill: colorOf(colorIndexFor("app", entry.item.key, entry.item.colorIndex)) }, function () {
          return entryInfo(entry, [dayName(d.start), fmt(entry.seconds)]);
        });
      });
      if (d.rest > 0) {
        var h = d.rest / topSeconds * plot;
        yy -= h;
        var restRect = { x: x, y: yy, width: barWidth, height: h, fill: rest.color };
        appendDayRect(chart, restRect, function () { return { title: rest.name, color: rest.color, lines: [dayName(d.start), fmt(d.rest)] }; });

      }
      var dl = svg("text", { x: x + barWidth / 2, y: height - 8, "text-anchor": "middle", class: "axis-label" });
      dl.textContent = dayLabelText(d.start, days);
      chart.appendChild(dl);
    });
    return chart;
  }

  // Ordered: each day on a 24-hour scale, 00:00 at the bottom — every block
  // at its time, the gaps empty. `narrow` blocks (sites inside a browser)
  // leave the browser's colour showing beside them.
  function dayOrderChart(perDay, layout, grouped, isUsage) {
    var days = perDay.length;
    var width = layout.width, height = isUsage ? 320 : 210, left = layout.left, top = 8, bottom = 24, barGap = layout.barGap;
    var plot = height - top - bottom, base = height - bottom, barWidth = layout.barWidth;
    var chart = svg("svg", { viewBox: "0 0 " + width + " " + height, width: width, height: height, class: "days" });
    [0, 6, 12, 18, 24].forEach(function (h) {
      var y = base - (h / 24) * plot;
      chart.appendChild(svg("line", { x1: left, x2: width, y1: y, y2: y, stroke: "#eef1f6", "stroke-width": 1 }));
      var label = svg("text", { x: 0, y: y + 3, class: "axis-label" });
      label.textContent = h + ":00";
      chart.appendChild(label);
    });
    virtualDays(chart, perDay, layout, function (chart, d, i) {
      var x = left + i * barGap + (barGap - barWidth) / 2;
      chart.appendChild(svg("rect", { x: x, y: top, width: barWidth, height: plot, rx: 4, fill: "#f1f4f8" }));
      if (grouped) {
        (d.bins || []).forEach(function (bin) {
          var blockSeconds = usageBlockMinutes * 60;
          // Adjacent time slots meet exactly; a fixed gap would split even
          // uninterrupted usage into separate-looking strips.
          var y = base - bin.to * plot, h = (bin.to - bin.from) * plot;
          var info = function () {
            var shown = bin.items.slice(0, 7).map(function (item) { return [item.label, fmt(item.seconds)]; });
            if (bin.items.length > 7) shown.push([at("moreItems", "More items"), at("inspectExact", "{count} · choose Exact to inspect", { count: bin.items.length - 7 })]);
            return { title: hourMinute(bin.from) + " – " + hourMinute(bin.to),
              lines: [dayName(d.start), at("usageSummary", "{used} used · {unrecorded} not recorded", { used: fmt(bin.usedSeconds), unrecorded: fmt(bin.idleSeconds) })], list: shown };
          };
          var background = { x: x, y: y, width: barWidth, height: h, fill: "#e5eaf1" };
          appendDayRect(chart, background, info);

          // Keep the two largest identities; the remaining time is one
          // neutral aggregate so a busy block never becomes hairlines again.
          var prominent = bin.items.slice(0, 2), others = bin.items.slice(2);
          var pieces = prominent.map(function (item) { return { seconds: item.seconds, color: item.color }; });
          if (others.length) pieces.push({ seconds: others.reduce(function (sum, item) { return sum + item.seconds; }, 0), color: "#aeb9c8" });
          // Each interval retains the full day-column width. Stack its time
          // shares upward from the interval's start, leaving idle time above.
          var cursor = y + h;
          pieces.forEach(function (piece) {
            var pieceHeight = h * piece.seconds / blockSeconds;
            if (pieceHeight <= 0) return;
            cursor -= pieceHeight;
            var rect = { x: x, y: cursor, width: barWidth * ((d.browserBlocks || []).length ? .85 : 1), height: pieceHeight, fill: piece.color };
            appendDayRect(chart, rect, info);

          });
        });
        (d.browserBlocks || []).forEach(function (b) {
          appendDayRect(chart, { x: x + barWidth * .85, y: base - b.to * plot, width: barWidth * .15, height: Math.max(.6, (b.to - b.from) * plot), fill: b.color }, b.info);
        });
      } else {
        d.blocks.forEach(function (b) {
          var rect = { x: x, y: base - b.to * plot, width: barWidth * (b.narrow ? 0.85 : 1), height: Math.max(0.6, (b.to - b.from) * plot), fill: b.color };
          appendDayRect(chart, rect, b.info);

        });
      }
      var dl = svg("text", { x: x + barWidth / 2, y: height - 8, "text-anchor": "middle", class: "axis-label" });
      dl.textContent = dayLabelText(d.start, days);
      chart.appendChild(dl);
    });
    return chart;
  }

  // at("dayByDay", "Day by day"): the ordered graph over the totals, scrolling together.
  var activeDayCharts = [];
  var chartResizePending = false;
  window.addEventListener("resize", function () {
    if (chartResizePending) return;
    chartResizePending = true;
    window.requestAnimationFrame(function () {
      chartResizePending = false;
      activeDayCharts = activeDayCharts.filter(function (entry) { return entry.node.isConnected; });
      activeDayCharts.forEach(function (entry) { entry.draw(); });
      scope.querySelectorAll(".strip-scroll").forEach(node => node.__updateStripWindow?.());
    });
  });
  function dayCharts(ordered, totals, rest, fixedDayScale, isUsage) {
    var box = el("div", "chart");
    box.appendChild(el("div", "chart-title", at("dayByDay", "Day by day")));
    var scroller = el("div", "totals-scroll");
    var toolbar = el("div", "day-chart-toolbar");
    toolbar.appendChild(el("div", "chart-subtitle", at("timeline", "Timeline")));
    if (isUsage) {
      var control = el("label", "block-length-control");
      control.appendChild(infoField(el("span", null, at("timeInterval", "Time interval")), "activity-time-interval", at("timeInterval", "Time interval"), at("groupTimelineUsageIntoVerticalTimeIntervalsToReduceThinSegmentsExactShowsTheOriginalIntervalsThisChangesTheChartNotRecordedUsage", "Group timeline usage into vertical time intervals to reduce thin segments. Exact shows the original intervals. This changes the chart, not recorded usage.")));
      var select = el("select");
      select.setAttribute("aria-label", at("activityTimeInterval", "Activity time interval"));
      [[0, at("exact", "Exact")], [5, at("5Min", "5 min")], [15, at("15Min", "15 min")], [30, at("30Min", "30 min")], [60, at("1Hour", "1 hour")]].forEach(function (choice) {
        var option = el("option", null, choice[1]);
        option.value = String(choice[0]);
        option.selected = choice[0] === usageBlockMinutes;
        select.appendChild(option);
      });
      select.addEventListener("change", function () {
        usageBlockMinutes = Number(select.value);
        try { window.localStorage.setItem(USAGE_BLOCK_KEY, String(usageBlockMinutes)); } catch (_) {}
        var target = scope.getElementById("usage-totals");
        if (!target) return;
        var old = target.querySelector(".totals-scroll"), oldLeft = old ? old.scrollLeft : 0;
        target.textContent = "";
        target.appendChild(usageTotals());
        window.requestAnimationFrame(function () {
          var next = target.querySelector(".totals-scroll");
          if (next) next.scrollLeft = oldLeft;
        });
      });
      control.appendChild(select);
      toolbar.appendChild(control);
    }
    scroller.appendChild(toolbar);
    var orderedSlot = el("div");
    scroller.appendChild(orderedSlot);
    scroller.appendChild(el("div", "chart-subtitle", at("totals", "Totals")));
    var totalsSlot = el("div");
    scroller.appendChild(totalsSlot);
    box.appendChild(scroller);
    var drawnWidth = 0;
    function draw() {
      var layout = dayLayout(totals.length, scroller.clientWidth || 820);
      if (layout.width === drawnWidth && orderedSlot.firstChild) return;
      drawnWidth = layout.width;
      orderedSlot.textContent = "";
      orderedSlot.appendChild(dayOrderChart(ordered, layout, isUsage && usageBlockMinutes > 0, isUsage));
      totalsSlot.textContent = "";
      totalsSlot.appendChild(dayTotalsChart(totals, rest, fixedDayScale, layout));
    }
    draw();
    activeDayCharts.push({ node: box, draw: draw });
    window.requestAnimationFrame(function () {
      activeDayCharts = activeDayCharts.filter(function (entry) { return entry.node.isConnected; });
      if (box.isConnected) draw();
    });
    return box;
  }

  function hourMinute(fraction) {
    var minutes = Math.round(fraction * 1440);
    return Math.floor(minutes / 60) + ":" + String(minutes % 60).padStart(2, "0");
  }

  function usageTotals() {
    if (!usageHistory) {
      var loading = el("div", "chart");
      loading.appendChild(el("div", "chart-title", at("dayByDay", "Day by day")));
      loading.appendChild(el("p", "empty", at("loading", "Loading…")));
      return loading;
    }
    var set = usageFocusSet();
    var now = Date.now();
    var ordered = [], totals = [];
    usageHistory.days.forEach(function (day) {
      var attribution = attributeSites(day.app, day.web);
      var raw = usageItems(barsOf(day.app), barsOf(day.web), attribution, 86400);
      var partition = usagePartitionItems(raw, set);
      var items = (set ? partition.filter(function (entry) { return set.has(entryID(entry)); }) : mergeItems(partition))
        .filter(function (entry) { return entry.seconds >= 1; })
        .sort(function (a, b) { return b.seconds - a.seconds; });
      var used = items.reduce(function (sum, e) { return sum + e.seconds; }, 0);
      var elapsed = Math.min(86400, Math.max(0, (now - day.dayStartMs) / 1000));
      totals.push({ start: day.dayStartMs, items: items, browsers: raw.filter(function (entry) { return entry.browser && (!set || set.has(entryID(entry))); }), rest: Math.max(0, elapsed - used) });
      var blocks = [], binApps = [], binSites = [];
      day.app.forEach(function (seg) {
        if (set && !set.has("app|" + seg.key)) return;
        var color = colorOf(colorIndexFor("app", seg.key, seg.colorIndex));
        binApps.push({ key: seg.key, label: seg.label || seg.key, from: seg.startFraction, to: seg.startFraction + seg.widthFraction, color: color });
        blocks.push({ from: seg.startFraction, to: seg.startFraction + seg.widthFraction, color: color, browser: !!isBrowserApp(seg.key),
          info: function () { return { title: seg.label || seg.key, key: seg.key, lines: [(isBrowserApp(seg.key) ? at("appBrowser", "App · browser") : "App") + " · " + dayName(day.dayStartMs),
            hourMinute(seg.startFraction) + " – " + hourMinute(seg.startFraction + seg.widthFraction) + " · " + fmt(seg.widthFraction * 86400)] }; } });
      });
      attribution.pieces.forEach(function (piece) {
        if (set && !set.has("web|" + piece.site.key) && !(piece.browser && set.has("app|" + piece.browser.key))) return;
        var color = colorOf(colorIndexFor("web", piece.site.key, piece.site.colorIndex));
        binSites.push({ key: piece.site.key, label: piece.site.label || piece.site.key, browserKey: piece.browser ? piece.browser.key : null,
          from: piece.from, to: piece.to, color: color });
        blocks.push({ from: piece.from, to: piece.to, narrow: !!piece.browser, color: color,
          info: function () { return { title: piece.site.label || piece.site.key, key: piece.site.key, lines: [(piece.browser ? at("websiteIn", "Website · in {browser}", { browser: piece.browser.label || piece.browser.key }) : at("kind.Website", "Website")) + " · " + dayName(day.dayStartMs),
            hourMinute(piece.from) + " – " + hourMinute(piece.to) + " · " + fmt((piece.to - piece.from) * 86400)] }; } });
      });
      ordered.push({ start: day.dayStartMs, blocks: blocks, browserBlocks: blocks.filter(function (block) { return block.browser; }),
        bins: usageBlockMinutes ? window.ActivityTimeBins.aggregate(binApps, binSites, usageBlockMinutes) : [] });
    });
    return dayCharts(ordered, totals, { name: at("noRecordedUsage", "No recorded usage"), color: EMPTY_COLOR }, true, true);
  }

  // A day's segments as bars (seconds per key).
  function barsOf(segments) {
    var by = {};
    segments.forEach(function (seg) {
      var bar = by[seg.key] || (by[seg.key] = { key: seg.key, label: seg.label, colorIndex: seg.colorIndex, seconds: 0 });
      bar.seconds += seg.widthFraction * 86400;
    });
    return Object.keys(by).map(function (k) { return by[k]; }).sort(function (x, y) { return y.seconds - x.seconds; });
  }

  function usageFocusSelect() {
    var select = el("select");
    var choices = [["all", at("allUsage", "All usage")]];
    groupsList().forEach(function (g) { choices.push(["group|" + g.id, g.name + " · " + (g.merge ? at("mergeGroup", "Merge group") : at("viewGroup", "View group"))]); });
    usageItemsRaw.forEach(function (entry) { choices.push([entryID(entry), (entry.item.label || entry.item.key) + " · " + entry.kind]); });
    if (!choices.some(function (c) { return c[0] === usageFocus; })) choices.push([usageFocus, focusName(usageFocus)]);
    window.VaultUI.setSelectOptions(select, choices, usageFocus);
    select.addEventListener("change", function () { setUsageFocus(select.value); });
    return infoControl(select, "activity-usage-filter", at("usageFilter", "Usage filter"), at("showAllUsageOneAppOrWebsiteOrAnActivityGroupFilteringDoesNotChangeRecordedHistory", "Show all usage, one app or website, or an Activity group. Filtering does not change recorded history."));
  }

  function setUsageFocus(id) {
    usageFocus = id;
    usageHistory = null;
    renderSection("usage");
    if (!editing) refreshGroups();
    requestUsageHistory();
  }

  function usageSection(s) {
    var section = el("section", "panel act-section");
    var data = usageData();
    var head = el("div", "section-head");
    head.appendChild(el("h2", null, at("usage", "Usage")));
    head.appendChild(usageFocusSelect());
    head.appendChild(rangeTabs("usage"));
    var appsOn = s.appUsage && s.appUsage.enabled, webOn = s.webVisit && s.webVisit.enabled;
    // Recording controls future collection; saved rows remain readable while off.
    if (!appsOn && !webOn && !usageItemsRaw.length) {
      section.appendChild(head);
      section.appendChild(notRecorded(["app-usage", "web-visit"]));
      return section;
    }
    var summary = el("span", "section-summary");
    summary.appendChild(el("strong", null, fmt(data.used)));
    summary.appendChild(document.createTextNode(at("usageSummarySuffix", " used · {unrecorded} not recorded", { unrecorded: fmt(data.empty) })));
    head.appendChild(summary);
    section.appendChild(head);
    section.appendChild(usageStrip(data));
    var grid = el("div", "act-grid");
    var mapPanel = el("div", "act-cell");
    mapPanel.appendChild(el("div", "chart-title", at("colors", "Colors")));
    mapPanel.appendChild(colourMap(data.items, { seconds: data.empty, color: EMPTY_COLOR }, function (entry) {
      setUsageFocus(entryID(entry));
    }, at("noRecordedUsage", "No recorded usage")));
    grid.appendChild(mapPanel);
    var pieCell = el("div", "act-cell");
    pieCell.appendChild(pie(data.pieItems, at("share", "Share"), "activity-usage-share"));
    grid.appendChild(pieCell);
    var year = el("div", "act-cell");
    year.id = "usage-year";
    fillYear(year, usageHistory && usageHistory.map, focusName(usageFocus), "usage");
    grid.appendChild(year);
    section.appendChild(grid);
    var totals = el("div", "act-wide");
    totals.id = "usage-totals";
    totals.appendChild(usageTotals());
    section.appendChild(totals);
    return section;
  }

  function fillYear(box, history, name, section) {
    box.textContent = "";
    if (!history) { box.appendChild(el("div", "chart-title", at("last365Days", "Last 365 days"))); box.appendChild(el("p", "empty", at("loading", "Loading…"))); return; }
    box.appendChild(dayMap(history, name, section));
    box.appendChild(el("p", "chart-note", at("chooseADayToViewActivityFromThenUntilNow", "Choose a day to view activity from then until now.")));
    [].forEach.call(box.querySelectorAll(".map-scroll"), scrollToNewest);
  }

  // ── Content ──

  var indexedTags = null, tagIndex = {}, tagChildren = new Map();
  function tagByID() {
    if (indexedTags !== tagNodes) {
      indexedTags = tagNodes; tagIndex = {}; tagChildren = new Map();
      for (const node of tagNodes) {
        tagIndex[node.id] = node;
        if (node.parentID) { if (!tagChildren.has(node.parentID)) tagChildren.set(node.parentID, []); tagChildren.get(node.parentID).push(node.id); }
      }
    }
    return tagIndex;
  }
  function tagFamily(id) {
    tagByID();
    const out = new Set(), pending = [id];
    while (pending.length) { const next = pending.pop(); if (out.has(next)) continue; out.add(next); pending.push(...(tagChildren.get(next) || [])); }
    return out;
  }
  function contentFocusSet() { return contentFocus === "all" ? null : tagFamily(contentFocus.slice(4)); }
  function tagsOf(key) { return ((watchedFacts[key] || {}).tags || []).filter(function (t) { return t && t.id; }); }

  // The content in the range: pieces (with their tags) and the platforms'
  // other pages (their time not on any one piece).
  function contentData() {
    var set = contentFocusSet();
    var recorded = contentSnap.watchedTimeline || [];
    var sites = (contentSnap.web && contentSnap.web.timeline || []).filter(function (w) {
      return PLATFORM_SITES.some(function (p) { return w.key === p[0] || w.key.endsWith("." + p[0]); });
    });
    var pieces = recorded.map(function (s) {
      var tags = tagsOf(s.key);
      var shown = set ? tags.filter(function (t) { return set.has(t.id); }) : tags;
      return { seg: s, startMs: s.startedAtMs, endMs: s.startedAtMs + s.seconds * 1000, tags: shown.length ? shown : [UNTAGGED] };
    }).filter(function (p) { return !set || p.tags[0] !== UNTAGGED; });
    var other = [];
    if (!set) {
      sites.forEach(function (w) {
        var start = w.startedAtMs, end = w.startedAtMs + w.seconds * 1000;
        var cuts = pieces.filter(function (p) { return p.endMs > start && p.startMs < end; })
          .sort(function (a, b) { return a.startMs - b.startMs; });
        var cursor = start;
        cuts.forEach(function (p) {
          if (p.startMs > cursor) other.push({ startMs: cursor, endMs: Math.min(p.startMs, end), site: w });
          cursor = Math.max(cursor, p.endMs);
        });
        if (cursor < end) other.push({ startMs: cursor, endMs: end, site: w });
      });
    }
    // Tag totals: a piece with several tags gives each an equal share.
    var byTag = {};
    pieces.forEach(function (p) {
      var sec = (p.endMs - p.startMs) / 1000 / p.tags.length;
      p.tags.forEach(function (t) {
        var e = byTag[t.id] || (byTag[t.id] = { item: { key: "", label: t.name, color: t.color || "#94a3b8", tagID: t.id }, seconds: 0, kind: "Tag" });
        e.seconds += sec;
      });
    });
    var tagEntries = Object.keys(byTag).map(function (k) { return byTag[k]; }).sort(function (a, b) { return b.seconds - a.seconds; });
    var watched = pieces.reduce(function (sum, p) { return sum + (p.endMs - p.startMs) / 1000; }, 0);
    var otherSeconds = other.reduce(function (sum, o) { return sum + (o.endMs - o.startMs) / 1000; }, 0);
    return { pieces: pieces, other: other, tags: tagEntries, watched: watched, otherSeconds: otherSeconds, hasHistory: recorded.length > 0 || sites.length > 0 };
  }

  function contentStrip(data) {
    var f = stripFrame(30, contentSnap);
    var fraction = function (ms) { return (ms - contentSnap.rangeStartMs) / f.span; };
    if (data.other.length + data.pieces.length > 128) return stripCanvas(f, [
      ...data.other.map(o => ({from:fraction(o.startMs),to:fraction(o.endMs),color:OTHER_PAGES.color,info:()=>({title:at("otherPages", "Other pages"),color:OTHER_PAGES.color,lines:[o.site.label||o.site.key,timeSpan(o.startMs,o.endMs,f.multiDay)+" · "+fmt((o.endMs-o.startMs)/1000)]})})),
      ...data.pieces.map(p => ({from:fraction(p.startMs),to:fraction(p.endMs),color:p.tags[0].color||"#94a3b8",info:()=>{const fact=watchedFacts[p.seg.key]||{};return {title:p.seg.label||p.seg.key,key:p.seg.key,lines:[(PLATFORM_NAMES[String(p.seg.key).split(":")[0]]||"")+(fact.creator?" · "+fact.creator:""),p.tags.map(t=>t.name).join(", "),timeSpan(p.startMs,p.endMs,f.multiDay)+" · "+fmt((p.endMs-p.startMs)/1000)]};}}))
    ],30);
    data.other.forEach(function (o) {
      var seg = el("div", "seg");
      seg.style.background = OTHER_PAGES.color;
      place(seg, fraction(o.startMs), fraction(o.endMs));
      hoverable(seg, function () { return { title: at("otherPages", "Other pages"), color: OTHER_PAGES.color, lines: [o.site.label || o.site.key, timeSpan(o.startMs, o.endMs, f.multiDay) + " · " + fmt((o.endMs - o.startMs) / 1000)] }; });
      f.track.appendChild(seg);
    });
    data.pieces.forEach(function (p) {
      var seg = el("div", "seg");
      seg.style.background = p.tags[0].color || "#94a3b8";
      place(seg, fraction(p.startMs), fraction(p.endMs));
      var fact = watchedFacts[p.seg.key] || {};
      hoverable(seg, function () { return { title: p.seg.label || p.seg.key, key: p.seg.key, lines: [
        (PLATFORM_NAMES[String(p.seg.key).split(":")[0]] || "") + (fact.creator ? " · " + fact.creator : ""),
        p.tags.map(function (t) { return t.name; }).join(", "),
        timeSpan(p.startMs, p.endMs, f.multiDay) + " · " + fmt((p.endMs - p.startMs) / 1000)] }; });
      f.track.appendChild(seg);
    });
    return f.node;
  }

  // Seconds of [startMs, endMs) falling on each range day.
  function splitByDay(startMs, endMs, starts, add) {
    starts.forEach(function (s, i) {
      var a = Math.max(startMs, s), b = Math.min(endMs, s + DAY_MS);
      if (b > a) add(i, (b - a) / 1000);
    });
  }

  function contentTotals(data) {
    var starts = rangeDayStarts(contentSnap);
    var perDay = starts.map(function (st) { return { start: st, byTag: {}, rest: 0 }; });
    var ordered = starts.map(function (st) { return { start: st, blocks: [] }; });
    var addBlock = function (startMs, endMs, color, info, narrow) {
      starts.forEach(function (st, i) {
        var a = Math.max(startMs, st), b = Math.min(endMs, st + DAY_MS);
        if (b > a) ordered[i].blocks.push({ from: (a - st) / DAY_MS, to: (b - st) / DAY_MS, color: color, info: info, narrow: narrow });
      });
    };
    data.other.forEach(function (o) {
      splitByDay(o.startMs, o.endMs, starts, function (i, sec) { perDay[i].rest += sec; });
      addBlock(o.startMs, o.endMs, OTHER_PAGES.color, function () { return { title: at("otherPages", "Other pages"), color: OTHER_PAGES.color, lines: [o.site.label || o.site.key, clock(o.startMs) + " – " + clock(o.endMs) + " · " + fmt((o.endMs - o.startMs) / 1000)] }; });
    });
    data.pieces.forEach(function (p) {
      splitByDay(p.startMs, p.endMs, starts, function (i, sec) {
        p.tags.forEach(function (t) {
          var e = perDay[i].byTag[t.id] || (perDay[i].byTag[t.id] = { item: { key: "", label: t.name, color: t.color || "#94a3b8" }, seconds: 0, kind: "Tag" });
          e.seconds += sec / p.tags.length;
        });
      });
      addBlock(p.startMs, p.endMs, p.tags[0].color || "#94a3b8", function () { return { title: p.seg.label || p.seg.key, key: p.seg.key, lines: [
        p.tags.map(function (t) { return t.name; }).join(", "),
        clock(p.startMs) + " – " + clock(p.endMs) + " · " + fmt((p.endMs - p.startMs) / 1000)] }; });
    });
    var totals = perDay.map(function (d) {
      return { start: d.start, rest: d.rest, items: Object.keys(d.byTag).map(function (k) { return d.byTag[k]; }).sort(function (a, b) { return b.seconds - a.seconds; }) };
    });
    return dayCharts(ordered, totals, OTHER_PAGES, false);
  }

  // Authors: total time, the bar split per day (one colour per weekday).
  function authorsList(data) {
    var box = el("div", "act-cell act-list");
    box.appendChild(el("div", "chart-title", at("contentSources", "Content sources")));
    var legend = el("div", "chart-legend");
    [DAY_NAMES[1], DAY_NAMES[2], DAY_NAMES[3], DAY_NAMES[4], DAY_NAMES[5], DAY_NAMES[6], DAY_NAMES[0]].forEach(function (name, i) {
      var item = el("span", "legend-item"); var dot = el("span", "dot"); dot.style.background = WEEKDAY_COLORS[(i + 1) % 7];
      item.appendChild(dot); item.appendChild(el("span", null, name)); legend.appendChild(item);
    });
    box.appendChild(legend);
    var starts = rangeDayStarts(contentSnap);
    var by = {};
    data.pieces.forEach(function (p) {
      var fact = watchedFacts[p.seg.key] || {};
      var name = fact.creator || at("unknownSource", "Unknown source");
      var a = by[name] || (by[name] = { name: name, key: fact.creator ? "author|" + fact.creator : "", seconds: 0, days: starts.map(function () { return 0; }), items: 0 });
      a.items += 1;
      splitByDay(p.startMs, p.endMs, starts, function (i, sec) { a.days[i] += sec; a.seconds += sec; });
    });
    var authors = Object.keys(by).map(function (k) { return by[k]; }).sort(function (a, b) { return b.seconds - a.seconds; });
    var top = Math.max(1, authors.length ? authors[0].seconds : 1);
    var list = el("div", "scroll-list");
    searchable(list, "activity-authors", at("searchContentSources", "Search content sources"), ".author-row");
    paged(list, authors, function (a) { return a.name + " " + a.key; }, function (a) {
      var line = el("div", "author-row");
      line.dataset.vuiSearchText = a.name + " " + a.key;
      line.appendChild(icon(a.key, a.name));
      var body = el("div", "row-body");
      var name = el("div", "row-name");
      name.appendChild(el("span", "row-label", a.name));
      name.appendChild(el("span", "row-count", at("itemsCount", "{count} items", { count: a.items })));
      body.appendChild(name);
      var bar = el("div", "day-bar");
      bar.style.width = Math.max(2, a.seconds / top * 100) + "%";
      a.days.forEach(function (sec, i) {
        if (sec <= 0) return;
        var part = el("span");
        part.style.flex = String(sec);
        part.style.background = WEEKDAY_COLORS[new Date(starts[i]).getDay()];
        hoverable(part, { title: a.name, color: part.style.background, lines: [dayName(starts[i]), fmt(sec)] });
        bar.appendChild(part);
      });
      body.appendChild(bar);
      line.appendChild(body);
      line.appendChild(el("div", "row-time", fmt(a.seconds)));
      return line;
    });
    if (!authors.length) list.appendChild(el("p", "empty", at("nothingInThisRange", "Nothing in this range.")));
    box.appendChild(list);
    return box;
  }

  // Everything watched, newest first, with its platform, author and tags.
  function rawList(data) {
    var box = el("div", "act-cell act-list");
    box.appendChild(el("div", "chart-title", at("contentViewed", "Content viewed")));
    var list = el("div", "scroll-list");
    searchable(list, "activity-watched", at("searchViewedContent", "Search viewed content"), ".raw-row");
    paged(list, data.pieces.slice().sort(function (a, b) { return b.startMs - a.startMs; }), function (p) {
      var fact = watchedFacts[p.seg.key] || {};
      return (p.seg.label || "") + " " + p.seg.key + " " + (fact.creator || "") + " " + p.tags.map(tag => tag.name).join(" ");
    }, function (p) {
      var fact = watchedFacts[p.seg.key] || {};
      var line = el("div", "raw-row");
      line.dataset.vuiSearchText = (p.seg.label || "") + " " + p.seg.key + " " + (fact.creator || "") + " " + p.tags.map(function (tag) { return tag.name; }).join(" ");
      line.appendChild(icon(p.seg.key, p.seg.label));
      var body = el("div", "row-body");
      body.appendChild(el("div", "raw-title", p.seg.label || p.seg.key));
      var meta = el("div", "raw-meta");
      meta.appendChild(el("span", "row-kind", PLATFORM_NAMES[String(p.seg.key).split(":")[0]] || "Content"));
      meta.appendChild(el("span", null, fact.creator || at("unknownSource", "Unknown source")));
      meta.appendChild(el("span", "vui-muted", dayName(p.startMs) + " " + clock(p.startMs)));
      p.tags.forEach(function (t) {
        var chip = el("span", "tag-chip", t.name);
        chip.style.background = t.color || "#94a3b8";
        meta.appendChild(chip);
      });
      body.appendChild(meta);
      line.appendChild(body);
      line.appendChild(el("div", "row-time", fmt((p.endMs - p.startMs) / 1000)));
      return line;
    });
    if (!data.pieces.length) list.appendChild(el("p", "empty", at("nothingInThisRange", "Nothing in this range.")));
    box.appendChild(list);
    return box;
  }

  function contentFocusSelect() {
    var select = el("select");
    var choices = [["all", at("allContent", "All content")]];
    // Iterative preorder avoids quadratic depth walks and deep-tree stack overflows.
    var byID = tagByID(), children = {}, seen = new Set();
    tagNodes.forEach(function (n) { var parent = byID[n.parentID] ? n.parentID : ""; (children[parent] = children[parent] || []).push(n); });
    function walk(nodes) {
      var stack = nodes.slice().reverse().map(function (node) { return [node, 0]; });
      while (stack.length) {
        var pair = stack.pop(), n = pair[0], depth = pair[1];
        if (seen.has(n.id)) continue; seen.add(n.id);
        choices.push(["tag|" + n.id, "   ".repeat(Math.min(20, depth)) + (depth > 20 ? "… " : "") + n.name]);
        (children[n.id] || []).slice().reverse().forEach(function (child) { stack.push([child, depth + 1]); });
      }
    }
    walk(children[""] || []);
    walk(tagNodes.filter(function (node) { return !seen.has(node.id); })); // safe orphan/cycle guard
    window.VaultUI.setSelectOptions(select, choices, contentFocus);
    select.addEventListener("change", function () { setContentFocus(select.value); });
    return infoControl(select, "activity-content-filter", at("contentFilter", "Content filter"), at("showAllViewedContentOrContentWithTheSelectedTagFilteringDoesNotChangeRecordedHistory", "Show all viewed content or content with the selected tag. Filtering does not change recorded history."));
  }

  function setContentFocus(id) {
    contentFocus = id;
    contentYear = null;
    renderSection("content");
    requestContentHistory();
  }

  function contentSection(s) {
    var section = el("section", "panel act-section");
    var head = el("div", "section-head");
    head.appendChild(el("h2", null, at("label.Content", "Content")));
    head.appendChild(contentFocusSelect());
    head.appendChild(rangeTabs("content"));
    var data = contentData();
    if (!(s.contentWatched && s.contentWatched.enabled) && !data.hasHistory) {
      section.appendChild(head);
      section.appendChild(notRecorded(["content-watched"]));
      return section;
    }
    var summary = el("span", "section-summary");
    summary.appendChild(el("strong", null, fmt(data.watched)));
    summary.appendChild(document.createTextNode(at("contentSummarySuffix", " on content") + (contentFocus === "all" ? " · " + at("timeOnOtherPages", "{time} other pages", { time: fmt(data.otherSeconds) }) : "")));
    head.appendChild(summary);
    section.appendChild(head);
    section.appendChild(contentStrip(data));
    var grid = el("div", "act-grid");
    var mapCell = el("div", "act-cell");
    mapCell.appendChild(el("div", "chart-title", at("tags", "Tags")));
    mapCell.appendChild(colourMap(data.tags, contentFocus === "all" ? { seconds: data.otherSeconds, color: OTHER_PAGES.color } : null, function (entry) {
      if (entry.item.tagID) setContentFocus("tag|" + entry.item.tagID);
    }, at("otherPages", "Other pages")));
    grid.appendChild(mapCell);
    var pieCell = el("div", "act-cell");
    pieCell.appendChild(pie(data.tags, at("share", "Share"), "activity-content-share"));
    grid.appendChild(pieCell);
    var year = el("div", "act-cell");
    year.id = "content-year";
    fillYear(year, contentYear, contentFocus === "all" ? at("allContent", "All content") : (tagByID()[contentFocus.slice(4)] || { name: "Tag" }).name, "content");
    grid.appendChild(year);
    section.appendChild(grid);
    var totals = el("div", "act-wide");
    totals.appendChild(contentTotals(data));
    section.appendChild(totals);
    var lists = el("div", "act-grid two");
    lists.appendChild(authorsList(data));
    lists.appendChild(rawList(data));
    section.appendChild(lists);
    return section;
  }

  // ── The page ──

  function sceneVisible() {
    return !document.body.dataset.scene || document.body.dataset.scene === "activity";
  }

  function renderStorageStatus() {
    var storageStatus = scope.getElementById("activityStorageIssue");
    var storageMessage = storageUnavailable ? at("storageUnavailable", "Activity data could not be read or saved. Existing files were preserved. Restore access or a backup, or use a compatible Vault version, then try again.") : "";
    if (storageStatus.hidden !== !storageUnavailable) storageStatus.hidden = !storageUnavailable;
    if (storageStatus.textContent !== storageMessage) storageStatus.textContent = storageMessage;
  }

  function render() {
    // Hidden scenes report zero scroll offsets. Keep their DOM until the
    // native scene-shown refresh, so a background snapshot cannot erase the
    // user's place (or consume the initial newest-day positioning).
    if (!sceneVisible()) return false;
    renderStorageStatus();
    var page = scope.getElementById("page");
    var pageScroller = page.parentNode;
    var pagePosition = [pageScroller.scrollLeft, pageScroller.scrollTop];
    var searchFocus = window.VaultUI.captureSearch(scope);
    var groupFocus = captureGroupFocus(scope.getElementById("groups"));
    var groupScrolls = captureGroupScrolls(scope.getElementById("groups"));
    // Panels that scroll keep their place across updates.
    var scrolls = {};
    [].forEach.call(page.querySelectorAll(".scroll-list, .colour-map, .strip-scroll, .totals-scroll, .map-scroll"), function (node, i) { scrolls[i] = [node.scrollLeft, node.scrollTop]; });
    page.textContent = "";
    if (!snapshot) { page.appendChild(el("p", "empty", at("loading", "Loading…"))); return; }
    refreshMergeMap();
    var s = snapshot.settings || {};
    var usage = usageSection(s); usage.id = "usage-section";
    page.appendChild(groupsPanel());
    page.appendChild(usage);
    var content = contentSection(s); content.id = "content-section"; page.appendChild(content);
    // Recording: always last, one collapsed line (owner 2026-09-30).
    var recording = el("div", "panel settings-panel");
    recording.appendChild(settingsPanel(s));
    page.appendChild(recording);
    [].forEach.call(page.querySelectorAll(".scroll-list, .colour-map, .strip-scroll, .totals-scroll, .map-scroll"), function (node, i) {
      var section = node.closest("#content-section") ? "content" : "usage";
      if (scrolls[i] && !freshScroll[section]) { node.scrollLeft = scrolls[i][0]; node.scrollTop = scrolls[i][1]; }
      else scrollToNewest(node);
    });
    freshScroll = { usage: false, content: false };
    restoreGroupFocus(scope.getElementById("groups"), groupFocus);
    window.VaultUI.restoreSearch(scope, searchFocus);
    restoreGroupScrolls(scope.getElementById("groups"), groupScrolls);
    // Replacing the page can clamp the outer viewport or move its anchor.
    // Keep the customer's place, including the recording controls at the end.
    pageScroller.scrollLeft = pagePosition[0];
    pageScroller.scrollTop = pagePosition[1];
    requestAnimationFrame(() => scope.querySelectorAll("svg").forEach(chart => chart.__updateDayWindow?.()));
    return true;
  }

  // The range's days, as Mac Vault answers them (at most a year).
  function historyDays() { return Math.max(1, Math.min(365, rangeDayStarts(snapshot).length)); }

  // A new range (or first view) opens the time charts at the newest day.
  var freshScroll = { usage: true, content: true };
  function scrollToNewest(node) {
    if (node.matches(".strip-scroll, .totals-scroll, .map-scroll")) node.scrollLeft = node.scrollWidth;
    node.__updateStripWindow?.();
    node.querySelectorAll("svg").forEach(chart => chart.__updateDayWindow?.());
  }

  // A focus change redraws only its own section (the other keeps its place).
  function renderSection(name) {
    var old = scope.getElementById(name + "-section");
    if (!old || !snapshot) { render(); return; }
    var s = snapshot.settings || {};
    var fresh = name === "usage" ? usageSection(s) : contentSection(s);
    fresh.id = name + "-section";
    var searchFocus = window.VaultUI.captureSearch(scope);
    old.replaceWith(fresh);
    window.VaultUI.restoreSearch(scope, searchFocus);
    [].forEach.call(fresh.querySelectorAll(".strip-scroll, .totals-scroll, .map-scroll"), scrollToNewest);
  }

  function requestUsageHistory() {
    send({ kind: "history", section: "usage", pick: usageFocus, barDays: historyDays() });
  }
  function contentPick() {
    var set = contentFocusSet();
    return set ? "tag|" + Array.from(set).join(",") : "all";
  }
  function requestContentHistory() {
    send({ kind: "history", section: "content", pick: contentPick() });
  }

  window.activityHistory = function (request, data) {
    if (request.section === "content") {
      if (request.pick !== contentPick()) return;
      contentYear = data;
      if (!sceneVisible()) return;
      var box = scope.getElementById("content-year");
      if (box) fillYear(box, contentYear, contentFocus === "all" ? at("allContent", "All content") : (tagByID()[contentFocus.slice(4)] || { name: "Tag" }).name, "content");
      return;
    }
    if (request.pick !== usageFocus || request.barDays !== historyDays()) return;
    usageHistory = data;
    if (!sceneVisible()) return;
    var year = scope.getElementById("usage-year");
    if (year) fillYear(year, usageHistory.map, focusName(usageFocus), "usage");
    var totals = scope.getElementById("usage-totals");
    if (totals) { totals.textContent = ""; totals.appendChild(usageTotals()); [].forEach.call(totals.querySelectorAll(".totals-scroll"), scrollToNewest); }
  };

  // A section's range (owner 2026-09-30): Today / A week / A month (rolling)
  // or Custom date — from a day picked in the date picker (or on a year map)
  // up to now.
  var RANGES = [["today", "Today"], ["7d", "A week"], ["30d", "A month"]];
  function setRange(section, value) {
    closePicker();
    ranges[section] = value;
    freshScroll[section] = true;
    if (section === "usage") usageHistory = null;
    send({ kind: "range", section: section, range: value });
  }
  function rangeTabs(section) {
    var tabs = el("div", "vui-tabs range-tabs");
    infoField(tabs, "activity-range:" + section, at("dateRange", "Date range"), at("chooseARollingDateRangeOrACustomStartingDayCustomDateShowsHistoryFromThatDayUntilNow", "Choose a rolling date range or a custom starting day. Custom date shows history from that day until now."));
    var current = ranges[section];
    RANGES.forEach(function (r) {
      var b = textButton(at("label." + r[1], r[1]), function () { setRange(section, r[0]); }, "vui-tab");
      b.classList.toggle("is-active", current === r[0]);
      tabs.appendChild(b);
    });
    var since = current.indexOf("since:") === 0 ? +current.slice(6) : null;
    var custom = textButton(since ? at("since", "Since {date}", { date: shortDate(since) }) : at("customDate", "Custom date"), function () { openPicker(custom, section); }, "vui-tab");
    custom.classList.toggle("is-active", !!since);
    tabs.appendChild(custom);
    return tabs;
  }
  function shortDate(ms) {
    var d = new Date(ms);
    return MONTHS[d.getMonth()] + " " + d.getDate() + (d.getFullYear() !== new Date().getFullYear() ? ", " + d.getFullYear() : "");
  }

  // ── The date picker: a month of days (Monday first); any past day. ──
  var picker = null;           // { node, section, month (ms of its 1st) }
  function openPicker(anchor, section) {
    if (picker && picker.section === section) { closePicker(); return; }
    closePicker();
    var current = ranges[section].indexOf("since:") === 0 ? +ranges[section].slice(6) : Date.now();
    var first = new Date(current); first.setDate(1); first.setHours(0, 0, 0, 0);
    picker = { node: el("div", "date-picker"), section: section, month: first.getTime(), anchor: anchor };
    scope.getElementById("activity").appendChild(picker.node);
    drawPicker();
  }
  function closePicker() {
    if (picker) { picker.node.remove(); picker = null; }
  }
  function shiftMonth(by) {
    var d = new Date(picker.month); d.setMonth(d.getMonth() + by);
    var now = new Date(); now.setDate(1); now.setHours(0, 0, 0, 0);
    picker.month = Math.min(d.getTime(), now.getTime());
    drawPicker();
  }
  function positionPicker() {
    if (!picker) return;
    var box = picker.node, r = picker.anchor.getBoundingClientRect();
    var bounds = box.getBoundingClientRect(), gap = 6, inset = 8;
    var below = r.bottom + gap, above = r.top - bounds.height - gap;
    var top = below + bounds.height <= window.innerHeight - inset ? below
      : above >= inset ? above : Math.max(inset, window.innerHeight - bounds.height - inset);
    box.style.top = top + "px";
    box.style.left = Math.max(inset, Math.min(r.left, window.innerWidth - bounds.width - inset)) + "px";
  }
  function drawPicker() {
    var box = picker.node, month = new Date(picker.month), today = dayStart(Date.now());
    var chosen = ranges[picker.section].indexOf("since:") === 0 ? +ranges[picker.section].slice(6) : null;
    box.textContent = "";
    var head = el("div", "picker-head");
    head.appendChild(textButton("«", function () { shiftMonth(-12); }, "picker-nav"));
    head.appendChild(textButton("‹", function () { shiftMonth(-1); }, "picker-nav"));
    head.appendChild(el("span", "picker-title", MONTH_NAMES[month.getMonth()] + " " + month.getFullYear()));
    var thisMonth = new Date(); thisMonth.setDate(1); thisMonth.setHours(0, 0, 0, 0);
    var atNow = picker.month >= thisMonth.getTime();
    var next = textButton("›", function () { shiftMonth(1); }, "picker-nav"); next.disabled = atNow;
    var nextYear = textButton("»", function () { shiftMonth(12); }, "picker-nav"); nextYear.disabled = atNow;
    head.appendChild(next); head.appendChild(nextYear);
    box.appendChild(head);
    var grid = el("div", "picker-grid");
    [1, 2, 3, 4, 5, 6, 0].map(function (day) { return new Intl.DateTimeFormat(language(), { weekday: "narrow" }).format(new Date(2023, 0, day + 1, 12)); }).forEach(function (d) { grid.appendChild(el("span", "picker-weekday", d)); });
    var lead = (month.getDay() + 6) % 7;
    for (var i = 0; i < lead; i++) grid.appendChild(el("span"));
    var d = new Date(month);
    for (; d.getMonth() === month.getMonth(); d.setDate(d.getDate() + 1)) {
      (function (ms) {
        var b = textButton(String(new Date(ms).getDate()), function () { setRange(picker.section, "since:" + ms); }, "picker-day");
        if (ms > today) b.disabled = true;
        if (ms === today) b.classList.add("is-today");
        if (ms === chosen) b.classList.add("is-chosen");
        grid.appendChild(b);
      })(d.getTime());
    }
    box.appendChild(grid);
    box.appendChild(el("div", "picker-note", at("fromTheSelectedDayUntilNow", "From the selected day until now.")));
    positionPicker();
  }
  window.addEventListener("resize", positionPicker);
  scope.addEventListener("mousedown", function (e) {
    if (!picker) return;
    var path = e.composedPath();
    if (path.indexOf(picker.node) < 0 && path.indexOf(picker.anchor) < 0) closePicker();
  });
  scope.addEventListener("keydown", function (e) { if (e.key === "Escape") closePicker(); });
  scope.getElementById("page").parentNode.addEventListener("scroll", closePicker);

  // Older history and member lookups can discover a failure after the main
  // snapshot. Updating only the status must not request history again.
  window.activityStorageStatus = function (unavailable) {
    storageUnavailable = unavailable === true;
    renderStorageStatus();
  };

  window.activityApply = function (data, iconMap, facts, feeds, tags, content, unavailable) {
    closePicker();
    snapshot = data;
    storageUnavailable = unavailable === true;
    contentSnap = content || data;
    platformFeeds = feeds || {};
    tagNodes = tags || [];
    icons = iconMap || {};
    watchedFacts = facts || {};
    // A watched piece, and its author's row, show the author's icon.
    Object.keys(watchedFacts).forEach(function (key) {
      var fact = watchedFacts[key];
      if (!fact.creatorIcon) return;
      icons[key] = fact.creatorIcon;
      if (fact.creator) icons["author|" + fact.creator] = fact.creatorIcon;
    });
    if (render()) {
      requestUsageHistory();
      requestContentHistory();
    }
  };

  window.VaultUI.observe(scope);
  window.VaultInfo.watch(scope, { selector: ".feeds-hint,.chart-note,.picker-note" });
  window.addEventListener("vault-language-changed", function () {
    CLOCK = new Intl.DateTimeFormat(language(), { hour: "numeric", minute: "2-digit" });
    DAY = new Intl.DateTimeFormat(language(), { month: "short", day: "numeric" });
    refreshDateNames();
    CLICK_AGAIN = at("clickAgain", "Click again to delete");
    refreshHeaderLanguage();
    if (snapshot) render();
  });
  refreshHeaderLanguage();
  send({ kind: "ready" });
})();
