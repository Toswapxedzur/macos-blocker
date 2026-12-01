// The actual shim in simultaneously alive contexts sharing one origin's keys.
// No browser, native app, filesystem storage, provider or third-party module.
const fs = require('node:fs'), path = require('node:path'), vm = require('node:vm');
const assert = require('node:assert/strict');
const script = fs.readFileSync(process.env.RULE_LOG_SHIM_PATH || path.join(__dirname, '../Sources/MacBlockerWebUI/WebAssets/chrome-shim.js'), 'utf8');
const LOG_KEY = '__cb_rule_logs_by_group__', STORE_KEY = '__cb_chrome_storage__';
const plain = value => JSON.parse(JSON.stringify(value));
const group = id => ({ id, enabled: false });
const savedEntry = (groupId, message) => ({ id: `saved-${groupId}`, ts: 1, source: 'v.log', level: 'log', groupId, eventType: '', message });
const nativeEntry = (groupId, message, extra = {}) => ({ source: 'v.log', groupId, message, ...extra });

function origin(groups = ['a', 'b'], feeds = { b: [savedEntry('b', 'original B')] }, { locksAvailable = true } = {}) {
  const storage = new Map([[STORE_KEY, JSON.stringify({ blockedGroups: groups.map(group) })],
    [LOG_KEY, JSON.stringify({ version: 1, groups: feeds })]]);
  let failWrites = false, logWrites = 0, beforeWrite, lockTail = Promise.resolve();
  const locks = { request: (name, work) => {
    assert.equal(name, LOG_KEY, 'every operation uses the same origin-wide lock');
    const pending = lockTail.then(work);
    lockTail = pending.catch(() => {});
    return pending;
  } };
  let nativeOwner, ownerDocumentID, nativeTail = Promise.resolve();
  const nativePages = new Map();
  function page({ delayClear = false, nativeBridge = false, deferRegistration = false, rejectRegistration = false } = {}) {
    const events = [], messages = [], timers = [];
    const context = vm.createContext({ console, URL, Date, Set, Math, Promise, TextEncoder, setTimeout, clearTimeout,
      navigator: { language: 'en', ...(locksAvailable ? { locks } : {}) },
      localStorage: { getItem: key => storage.get(key) ?? null,
        setItem: (key, value) => {
          if (key === LOG_KEY) {
            if (failWrites) throw Error('synthetic quota failure');
            if (beforeWrite) { const otherThread = beforeWrite; beforeWrite = null; otherThread(); }
            logWrites++;
          }
          storage.set(key, value);
        },
        removeItem: key => storage.delete(key) },
      location: { href: 'cbasset://app/popup.html', origin: 'cbasset://app' }, addEventListener() {} });
    context.window = context;
    if (delayClear || nativeBridge) {
      context.setTimeout = callback => { timers.push(callback); return timers.length; };
      context.clearTimeout = () => {};
      context.webkit = { messageHandlers: { cbBridge: { postMessage: message => {
        if (message.kind === 'rule-log-register') {
          nativePages.set(context, message.message.documentID);
          if (!nativeOwner) { nativeOwner = context; ownerDocumentID = message.message.documentID; }
          if (deferRegistration) messages.push(plain(message));
          else context.__cbNativeReply(message.requestId, { ok: !rejectRegistration, error: rejectRegistration ? 'registration-refused' : undefined });
        } else if (message.kind === 'rule-log-operation') {
          // Dataless bridge adapter only; actual Swift host/queue acceptance is
          // a separate real-WKWebView check. Execute the actual owner shim.
          const work = async () => {
            const ids = JSON.parse(storage.get(STORE_KEY)).blockedGroups.map(g => g.id);
            const reply = await nativeOwner.__cbPerformRuleLogOperation(message.message.operation, ids, ownerDocumentID);
            if (reply.ok && message.message.operation.type === 'append') {
              for (const [page, nonce] of nativePages) page.__cbDeliverRuleLogEntries(reply.entries, nonce);
            }
            context.__cbNativeReply(message.requestId, reply);
          };
          nativeTail = nativeTail.then(work);
        } else if (message.kind === 'clear-rule-log' && !delayClear) {
          context.__cbNativeReply(message.requestId, { ok: true });
        } else messages.push(plain(message));
      } } } };
    }
    vm.runInContext(script, context, { filename: 'chrome-shim.js' });
    context.chrome.runtime.onMessage.addListener(message => events.push(plain(message)));
    return {
      append: entries => context.__cbApplyNativeRuleLog(entries),
      config: ids => context.__cbApplyNativeStore({ blockedGroups: ids.map(group) }),
      get: async groupId => plain(await context.chrome.runtime.sendMessage({ type: 'get-log-feed', groupId })),
      clear: async groupId => plain(await context.chrome.runtime.sendMessage({ type: 'clear-log-feed', groupId })),
      events, messages, context,
      acknowledgeRegistration: () => context.__cbNativeReply(messages.find(m => m.kind === 'rule-log-register').requestId, { ok: true }),
      acknowledgeClear: () => context.__cbNativeReply(messages.find(m => m.kind === 'clear-rule-log').requestId, { ok: true })
    };
  }
  return { page, storage, raw: () => storage.get(LOG_KEY), doc: () => JSON.parse(storage.get(LOG_KEY)),
    beforeWrite: callback => { beforeWrite = callback; }, logWrites: () => logWrites, failWrites: () => { failWrites = true; } };
}

const scenarios = [];
const test = (name, run) => scenarios.push({ name, run });

test('stale config refresh and feed read preserve current entries, ordering and IDs', async () => {
  const o = origin(), first = o.page(), second = o.page();
  await first.append([nativeEntry('a', 'one'), nativeEntry('a', 'two'),
    nativeEntry('a', 'handler failed', { source: 'page-error', eventType: 'tick' })]);
  const afterRun = o.raw(), expected = o.doc().groups.a;
  const writes = o.logWrites();
  await second.config(['a', 'b']);
  assert.equal(o.raw(), afterRun, 'config refresh must not restore a stale map');
  assert.deepEqual((await second.get('a')).entries, expected, 'stale feed reader sees exact current entries');
  assert.equal(o.raw(), afterRun, 'feed read must not revert another view output');
  assert.equal(o.logWrites(), writes, 'no-op refresh and feed read must not write the log key');
  assert.deepEqual(first.events.map(m => m.entry), expected, 'explicit errors reach consumers with saved IDs/order');
  assert.equal(expected[2].source, 'page-error');
  assert.equal(expected[2].level, 'error');
  assert.equal(expected[2].eventType, 'tick');
  assert.deepEqual((await o.page().get('a')).entries, expected, 'fresh context sees the same saved IDs');
  assert.equal(o.logWrites(), writes, 'fresh feed read must not rewrite current data');
});

test('no-op reads and config refresh preserve formatted version1 bytes without a write', async () => {
  const o = origin();
  const formatted = JSON.stringify(o.doc(), null, 2);
  o.storage.set(LOG_KEY, formatted);
  const p = o.page();
  await p.config(['a', 'b']);
  assert.equal((await p.get('b')).entries[0].message, 'original B');
  assert.equal((await p.clear('a')).ok, true, 'clearing an absent feed is also a no-op');
  assert.equal(o.raw(), formatted);
  assert.equal(o.logWrites(), 0);
});

test('alternating stale appenders preserve both groups and earlier IDs', async () => {
  const o = origin(), first = o.page(), second = o.page();
  await first.append([nativeEntry('a', 'A1')]);
  const a1 = o.doc().groups.a[0];
  await second.append([nativeEntry('b', 'B2')]);
  const b = o.doc().groups.b;
  await first.append([nativeEntry('a', 'A2')]);
  assert.deepEqual(o.doc().groups.a[0], a1);
  assert.deepEqual(o.doc().groups.a.map(e => e.message), ['A1', 'A2']);
  assert.deepEqual(o.doc().groups.b, b, 'stale append must not discard another group new entry');
  assert.deepEqual(b.map(e => e.message), ['original B', 'B2']);
  const ids = Object.values(o.doc().groups).flat().map(e => e.id);
  assert.equal(new Set(ids).size, ids.length);
});

test('Clear from a stale context preserves other feeds and is never resurrected', async () => {
  const o = origin(['a', 'b'], { a: [savedEntry('a', 'old A')], b: [savedEntry('b', 'old B')] });
  const first = o.page(), second = o.page();
  await first.append([nativeEntry('b', 'new B')]);
  const protectedB = o.doc().groups.b;
  assert.equal((await second.clear('a')).ok, true);
  assert.deepEqual(o.doc().groups.b, protectedB, 'Clear must start from the newest other feeds');
  assert.deepEqual((await first.get('a')).entries, []);
  await first.append([nativeEntry('b', 'later B')]);
  await second.config(['a', 'b']);
  assert.equal(o.doc().groups.a, undefined, 'stale append/config must not restore cleared entries');
  assert.deepEqual((await o.page().get('a')).entries, []);
});

test('deleted groups and their late native batches stay deleted in a stale view', async () => {
  const o = origin(), first = o.page(), second = o.page();
  await first.append([nativeEntry('a', 'keep A')]);
  await second.config(['a']);
  assert.equal(o.doc().groups.b, undefined);
  const afterDelete = o.raw();
  assert.deepEqual((await first.get('b')).entries, []);
  await first.append([nativeEntry('b', 'late deleted-group batch')]);
  assert.equal(o.raw(), afterDelete, 'stale roster must not admit a deleted group batch');
  assert.equal(first.events.filter(m => m.entry.groupId === 'b').length, 0, 'deleted entries are not broadcast');
  await first.append([nativeEntry('a', 'later A')]);
  assert.equal(o.doc().groups.b, undefined);
  await second.config(['a', 'c']);
  await second.append([nativeEntry('c', 'new C')]);
  const c = o.doc().groups.c;
  assert.deepEqual((await first.get('c')).entries, c, 'old roster must not prune a newly created group');
});

test('already-open contexts refuse externally replaced unknown/malformed bytes on every route', async () => {
  const invalid = ['{broken', JSON.stringify({ version: 99, groups: {} }),
    JSON.stringify({ version: 1, groups: {}, extra: true }),
    JSON.stringify({ version: 1, groups: { a: [{ ...savedEntry('a', 'bad source'), source: 'telemetry' }] } })];
  for (const raw of invalid) {
    for (const action of ['get', 'clear', 'config', 'append']) {
      const o = origin(), p = o.page();
      o.storage.set(LOG_KEY, raw);
      if (action === 'config') await p.config(['a', 'b']);
      else if (action === 'append') await p.append([nativeEntry('a', 'must not overwrite')]);
      else assert.equal((await p[action]('a')).ok, false, `${action} must refuse new invalid bytes`);
      assert.equal(o.raw(), raw, `${action} must preserve exact replaced bytes`);
      assert.equal(p.events.length, 0, 'refused append must not publish an unsaved entry');
    }
  }
});

test('two stale appenders retain the most recent 200 per group', async () => {
  const o = origin(), first = o.page(), second = o.page();
  await first.append(Array.from({ length: 120 }, (_, i) => nativeEntry('a', String(i))));
  await second.append(Array.from({ length: 120 }, (_, i) => nativeEntry('a', String(i + 120))));
  assert.deepEqual(o.doc().groups.a.map(e => e.message), Array.from({ length: 200 }, (_, i) => String(i + 40)));
  assert.equal(o.doc().groups.b[0].message, 'original B');
});

test('global 2 MiB cap evicts oldest timestamps across both current feeds', async () => {
  const o = origin(), first = o.page(), second = o.page();
  const batch = (groupId, offset) => Array.from({ length: 15 }, (_, i) => nativeEntry(groupId,
    `${i + offset}:` + 'x'.repeat(100000), { timestamp: new Date(1700000000000 + (i + offset) * 1000).toISOString() }));
  await first.append(batch('a', 0));
  await second.append(batch('b', 15));
  assert(Buffer.byteLength(o.raw(), 'utf8') <= 2 * 1024 * 1024);
  const indices = Object.values(o.doc().groups).flat().map(e => Number(e.message.split(':', 1)[0])).sort((a, b) => a - b);
  assert.deepEqual(indices, Array.from({ length: 20 }, (_, i) => i + 10));
});

test('failed storage write preserves bytes and emits no false saved entry', async () => {
  const o = origin(), p = o.page(), before = o.raw();
  o.failWrites();
  await p.append([nativeEntry('a', 'unsaved')]);
  assert.equal(o.raw(), before);
  assert.equal(p.events.length, 0);
  assert.equal((await p.get('a')).ok, false, 'write failure remains an explicit refusal');
  assert.equal((await p.clear('b')).ok, false);
  assert.equal(o.raw(), before);
});

test('another group append cannot interleave inside a real Clear write', async () => {
  const o = origin(['a', 'b'], { a: [savedEntry('a', 'old A')], b: [savedEntry('b', 'old B')] });
  const first = o.page(), second = o.page();
  let concurrentAppend;
  o.beforeWrite(() => { concurrentAppend = second.append([nativeEntry('b', 'new B')]); });
  assert.equal((await first.clear('a')).ok, true);
  await concurrentAppend;
  assert.equal(o.doc().groups.a, undefined);
  assert.deepEqual(o.doc().groups.b.map(e => e.message), ['old B', 'new B']);
});

test('Clear cannot interleave inside an append and resurrect cleared entries', async () => {
  const o = origin(['a', 'b'], { a: [savedEntry('a', 'old A')], b: [savedEntry('b', 'old B')] });
  const first = o.page(), second = o.page();
  let concurrentClear;
  o.beforeWrite(() => { concurrentClear = second.clear('a'); });
  await first.append([nativeEntry('a', 'new A')]);
  assert.equal((await concurrentClear).ok, true);
  assert.equal(o.doc().groups.a, undefined);
  assert.deepEqual(o.doc().groups.b.map(e => e.message), ['old B']);
});

test('unavailable origin-wide locking refuses every route without an unlocked fallback', async () => {
  const o = origin(['a', 'b'], { b: [savedEntry('b', 'old B')] }, { locksAvailable: false });
  const p = o.page(), before = o.raw();
  assert.equal((await p.get('b')).ok, false);
  assert.equal((await p.clear('b')).ok, false);
  assert.equal((await p.config(['a'])).ok, false);
  assert.equal((await p.append([nativeEntry('a', 'unsynchronized')])).ok, false);
  assert.equal(o.raw(), before);
  assert.equal(o.logWrites(), 0);
  assert.equal(p.events.length, 0);
});

test('Clear keeps its promise and origin lock until native pending-buffer acknowledgement', async () => {
  const o = origin(['a', 'b'], { a: [savedEntry('a', 'old A')], b: [savedEntry('b', 'old B')] });
  const first = o.page({ delayClear: true }), second = o.page();
  const clearing = first.clear('a');
  for (let i = 0; i < 5; i++) await Promise.resolve();
  assert.equal(first.messages[0].kind, 'clear-rule-log');
  let appendFinished = false;
  const append = second.append([nativeEntry('b', 'new B')]).then(() => { appendFinished = true; });
  for (let i = 0; i < 5; i++) await Promise.resolve();
  assert.equal(appendFinished, false, 'other writer must wait for native Clear result');
  assert.deepEqual(o.doc().groups.b.map(e => e.message), ['old B']);
  first.acknowledgeClear();
  assert.equal((await clearing).ok, true);
  await append;
  assert.equal(o.doc().groups.a, undefined);
  assert.deepEqual(o.doc().groups.b.map(e => e.message), ['old B', 'new B']);
});

test('native routing uses one owner and readonly broadcasts reach every editor', async () => {
  const o = origin(), first = o.page({ nativeBridge: true }), second = o.page({ nativeBridge: true });
  await second.append([nativeEntry('a', 'from second'), nativeEntry('a', 'explicit error', { source: 'page-error' })]);
  const expected = (await second.get('a')).entries;
  assert.deepEqual(first.events.map(m => m.entry), expected);
  assert.deepEqual(second.events.map(m => m.entry), expected);
  const writes = o.logWrites();
  assert.deepEqual((await first.get('a')).entries, expected);
  assert.equal(o.logWrites(), writes, 'broadcast and feed reads must not introduce recipient storage writes');
  assert.equal((await second.clear('a')).ok, true);
  await first.append([nativeEntry('b', 'after Clear')]);
  assert.deepEqual((await second.get('a')).entries, []);
});

test('readonly view epochs reject delayed notifications and snapshots without storage writes', async () => {
  const o = origin(), page = o.page({ nativeBridge: true });
  await page.get('a');
  const c = page.context, nonce = c.__cbRuleLogDocumentID();
  let refreshes = 0, renders = 0;
  c.__cbRefreshRuleLogView = () => { refreshes++; return Promise.resolve(); };
  c.__cbRenderRuleLogSnapshot = () => { renders++; return { applied: true }; };
  const writes = o.logWrites(), events = page.events.length;
  assert.equal(c.__cbActivateRuleLogView(nonce, 2), true);
  assert.equal(refreshes, 1);
  assert.equal(c.__cbDeliverRuleLogEntries([savedEntry('a', 'old')], nonce, 1), false);
  assert.equal(c.__cbDeliverRuleLogClear('a', nonce, 1), false);
  assert.equal(c.__cbApplyRuleLogViewSnapshot({ ok: true, entries: [] }, {}, nonce, 1).reason, 'document-changed');
  assert.equal(renders, 0); assert.equal(page.events.length, events);
  assert.equal(c.__cbActivateRuleLogView(nonce, 1), false);
  assert.equal(c.__cbApplyRuleLogViewSnapshot({ ok: true, entries: [] }, {}, nonce, 2).applied, true);
  assert.equal(c.__cbDeliverRuleLogEntries([savedEntry('a', 'fresh')], nonce, 2), true);
  assert.equal(renders, 1); assert.equal(page.events.at(-1).entry.message, 'fresh');
  assert.equal(o.logWrites(), writes);
});

test('native operations wait for verified registration and never fall back after refusal', async () => {
  const o = origin(), p = o.page({ nativeBridge: true, deferRegistration: true });
  let finished = false;
  const append = p.append([nativeEntry('a', 'after verified registration')]).then(reply => { finished = true; return reply; });
  for (let i = 0; i < 5; i++) await Promise.resolve();
  assert.equal(finished, false);
  assert.equal(o.logWrites(), 0);
  p.acknowledgeRegistration();
  assert.equal((await append).ok, true);
  assert.equal(o.doc().groups.a[0].message, 'after verified registration');

  const refused = origin(), q = refused.page({ nativeBridge: true, rejectRegistration: true });
  const before = refused.raw();
  assert.equal((await q.append([nativeEntry('a', 'must not write unlocked')])).ok, false);
  assert.equal((await q.get('b')).ok, false);
  assert.equal((await q.clear('b')).ok, false);
  assert.equal(refused.logWrites(), 0);
  assert.equal(refused.raw(), before);
});

(async () => {
  let failures = 0;
  for (const { name, run } of scenarios) {
    try { await run(); console.log(`PASS ${name}`); }
    catch (error) { failures++; console.error(`FAIL ${name}\n${error.stack}`); }
  }
  console.log(`${scenarios.length - failures}/${scenarios.length} actual-shim multi-context scenarios passed; native WebKit acceptance separate`);
  if (failures) process.exitCode = 1;
})().catch(error => { console.error(error); process.exitCode = 1; });
