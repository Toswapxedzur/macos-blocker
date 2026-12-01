// Actual generated popup consumers + actual Mac-only scenes adapter. The tiny
// DOM/transport adapters below isolate visible rows, status and click ordering.
const fs = require('node:fs'), path = require('node:path'), vm = require('node:vm');
const assert = require('node:assert/strict');
const assets = path.join(__dirname, '../Sources/MacBlockerWebUI/WebAssets');
const popup = fs.readFileSync(path.join(assets, 'popup.js'), 'utf8');
const scenes = fs.readFileSync(path.join(assets, 'scenes.js'), 'utf8');
const start = popup.indexOf('const LOG_FEED_MAX_RENDER = 200;');
const end = popup.indexOf('if (logFeedDownload) {', start);
const listenerStart = popup.indexOf('if (chrome.runtime && chrome.runtime.onMessage) {', end);
const listenerEnd = popup.indexOf('    if (message.type === "connection-status-push") {', listenerStart);
const adapterStart = scenes.indexOf('  // Native saved-log consumer adapter.');
const adapterEnd = scenes.indexOf('  // End native saved-log consumer adapter.', adapterStart);
assert(start >= 0 && end > start && listenerStart > end && listenerEnd > listenerStart && adapterStart >= 0 && adapterEnd > adapterStart);
const consumers = popup.slice(start, end) + popup.slice(listenerStart, listenerEnd) + '\n  });\n}\n';
const adapter = '(function(){"use strict";\n' + scenes.slice(adapterStart, adapterEnd) + '\n})();';
const copy = value => JSON.parse(JSON.stringify(value));
const entry = (groupId, id) => ({ groupId, id, ts: 1, source: 'v.log', level: 'log', eventType: '', message: id });
class Element {
  constructor() { this.children = []; this.style = {}; this.listeners = new Map(); this.attrs = {}; this.disabled = false; this.classList = { contains: () => false }; }
  addEventListener(type, listener) { if (!this.listeners.has(type)) this.listeners.set(type, new Set()); this.listeners.get(type).add(listener); }
  removeEventListener(type, listener) { this.listeners.get(type)?.delete(listener); }
  appendChild(node) { this.children.push(node); }
  removeChild(node) { this.children.splice(this.children.indexOf(node), 1); }
  replaceChildren(...nodes) { this.children = nodes; }
  setAttribute(key, value) { this.attrs[key] = value; }
  get firstChild() { return this.children[0]; }
  get scrollHeight() { return this.children.length; }
  async click() { if (!this.disabled) await Promise.all([...(this.listeners.get('click') || [])].map(fn => fn())); }
}
function harness() {
  const feeds = { a: [entry('a', 'A1'), entry('a', 'A2')], b: [entry('b', 'B1')] };
  const pages = [], pendingReads = [];
  let clearReply, readReply, deferRead = false, deferredClear, clearCalls = 0;
  const broadcast = message => pages.forEach(page => page.listeners.forEach(fn => fn(copy(message))));
  const send = async message => {
    if (message.type === 'get-log-feed') {
      if (readReply) return readReply;
      const response = { ok: true, entries: copy(feeds[message.groupId] || []) };
      if (deferRead) { deferRead = false; return new Promise(resolve => pendingReads.push(() => resolve(response))); }
      return response;
    }
    assert.equal(message.type, 'clear-log-feed'); clearCalls++;
    if (clearReply) {
      if (clearReply.error.includes('unknown')) delete feeds[message.groupId]; // Outcome can have changed saved rows.
      return clearReply;
    }
    return new Promise(resolve => {
      deferredClear = () => {
        delete feeds[message.groupId];
        broadcast({ type: 'log-feed-cleared', groupId: message.groupId });
        // An actual later entry can arrive before the caller's Clear promise.
        const fresh = entry(message.groupId, 'fresh-after-Clear'); feeds[message.groupId] = [fresh];
        broadcast({ type: 'log-feed-entry', entry: fresh });
        resolve({ ok: true });
      };
    });
  };
  function page() {
    const nodes = new Map(['logFeedList', 'logFeedCount', 'logFeedClear', 'logFeedDownload'].map(id => [id, new Element()]));
    const listeners = [], status = [];
    const context = vm.createContext({ console, Date, Set, Promise,
      document: { getElementById: id => nodes.get(id), createElement: () => new Element() },
      state: { selectedGroupId: null }, t: key => key,
      setStatus: (message, error) => status.push({ message, error }),
      chrome: { __cbShim: true, runtime: { sendMessage: send, onMessage: { addListener: fn => listeners.push(fn) } } }
    });
    context.window = context;
    vm.runInContext(consumers, context, { filename: 'actual-popup-log-consumers.js' });
    vm.runInContext(adapter, context, { filename: 'actual-native-scenes-log-adapter.js' });
    const p = { context, listeners, status,
      rows: () => nodes.get('logFeedList').children.map(row => row.children[1].textContent),
      button: nodes.get('logFeedClear'),
      select: async groupId => { context.state.selectedGroupId = groupId; vm.runInContext('filterLogFeedByGroup()', context); await vm.runInContext('loadLogFeedSnapshot()', context); },
      snapshot: () => vm.runInContext('loadLogFeedSnapshot()', context)
    };
    pages.push(p); return p;
  }
  return { page, feeds, broadcast, failClear: reply => { clearReply = reply; }, failRead: reply => { readReply = reply; },
    deferRead: () => { deferRead = true; }, finishOldRead: () => pendingReads.shift()(),
    finishClear: () => deferredClear(), clearCalls: () => clearCalls };
}
(async () => {
  const failed = harness(), p = failed.page(); await p.select('a');
  assert.deepEqual(p.rows(), ['A1', 'A2']);
  failed.failClear({ ok: false, error: 'Unsupported rule-log storage. Saved logs are preserved.' });
  await p.button.click();
  assert.deepEqual(p.rows(), ['A1', 'A2'], 'failed Clear must retain visible saved rows');
  assert.match(p.status.at(-1).message, /Unsupported/);
  assert.equal(p.button.disabled, false);
  assert.equal(failed.clearCalls(), 1, 'original optimistic click listener was removed');

  failed.failRead({ ok: false, error: 'rule-log-queue-full' });
  await p.snapshot();
  assert.deepEqual(p.rows(), ['A1', 'A2']);
  assert.match(p.status.at(-1).message, /log is busy/);
  assert.doesNotMatch(p.status.at(-1).message, /queue-full/);

  const unknown = harness(), q = unknown.page(); await q.select('a');
  unknown.failClear({ ok: false, error: 'rule-log-native-clear-result-unknown' });
  await q.button.click();
  assert.deepEqual(q.rows(), ['A1', 'A2'], 'unknown Clear retains last confirmed visible state');
  assert.equal(unknown.feeds.a, undefined, 'unknown outcome need not mean saved bytes unchanged');
  assert.match(q.status.at(-1).message, /may have changed/);

  const success = harness(), first = success.page(), second = success.page(), otherGroup = success.page();
  await first.select('a'); await second.select('a'); await otherGroup.select('b');
  success.deferRead(); const oldRead = first.snapshot();
  const clearing = second.button.click();
  for (let i = 0; i < 3; i++) await Promise.resolve();
  assert.equal(second.button.disabled, true);
  assert.deepEqual(first.rows(), ['A1', 'A2']); assert.deepEqual(second.rows(), ['A1', 'A2']);
  await second.button.click(); assert.equal(success.clearCalls(), 1, 'pending Clear cannot double-submit');
  success.finishClear(); await clearing;
  success.finishOldRead(); await oldRead;
  assert.deepEqual(first.rows(), ['fresh-after-Clear'], 'known Clear resets all matching editors and rejects stale snapshots');
  assert.deepEqual(second.rows(), ['fresh-after-Clear'], 'late Clear promise must not erase a fresh later entry');
  assert.deepEqual(otherGroup.rows(), ['B1'], 'another selected rule stays visible');
  assert.equal(second.button.disabled, false);
  const reopened = harness(), retained = reopened.page(); await retained.select('a');
  let selected;
  retained.context.__cbRequestRuleLogViewSnapshot = selection => { selected = copy(selection); return Promise.resolve({ ok: true }); };
  await retained.context.__cbRefreshRuleLogView();
  assert.equal(retained.context.__cbRenderRuleLogSnapshot({ ok: true, entries: [entry('a', 'saved-while-closed')] }, selected).applied, true);
  assert.deepEqual(retained.rows(), ['saved-while-closed'], 'reattachment replaces stale visible rows from owner snapshot');
  await retained.context.__cbRefreshRuleLogView(); const beforeReset = selected;
  reopened.broadcast({ type: 'log-feed-cleared', groupId: 'a' });
  reopened.broadcast({ type: 'log-feed-entry', entry: entry('a', 'fresh-after-reset') });
  assert.equal(retained.context.__cbRenderRuleLogSnapshot({ ok: true, entries: [entry('a', 'obsolete')] }, beforeReset).reason, 'selection-changed');
  assert.deepEqual(retained.rows(), ['fresh-after-reset'], 'late snapshot cannot undo acknowledged Clear and fresh append');
  await retained.context.__cbRefreshRuleLogView(); const beforeSelection = selected;
  await retained.select('b');
  assert.equal(retained.context.__cbRenderRuleLogSnapshot({ ok: true, entries: [entry('a', 'wrong-selection')] }, beforeSelection).reason, 'selection-changed');
  assert.deepEqual(retained.rows(), ['B1']);
  await retained.context.__cbRefreshRuleLogView();
  retained.context.__cbRenderRuleLogSnapshot({ ok: false, error: 'rule-log-queue-full' }, selected);
  assert.deepEqual(retained.rows(), ['B1'], 'reattachment failure preserves visible rows and surfaces error');
  assert.match(retained.status.at(-1).message, /log is busy/);
  console.log('PASS actual popup + native adapter: failed/unknown Clear, human read errors, all-editor reset, busy control, stale snapshot, fresh post-Clear entry and reopen resnapshot');
})().catch(error => { console.error(error); process.exitCode = 1; });
