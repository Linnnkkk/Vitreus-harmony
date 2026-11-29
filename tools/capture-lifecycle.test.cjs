const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { stripTypeScriptTypes } = require('node:module');

const root = path.join(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
function methods(source, first, end) {
  const start = source.indexOf(first);
  const stop = source.indexOf(end, start);
  assert.ok(start >= 0 && stop > start, `test fixture: ${first} to ${end}`);
  return source.slice(start, stop);
}
function makePage(source, globals, state) {
  const ctx = vm.createContext(globals);
  const page = vm.runInContext(stripTypeScriptTypes(`new (class {${source}})()`), ctx);
  return Object.assign(page, state);
}

function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}

test('new share invalidates old remote work and cancels a pending exit while ShareKit resolves', async () => {
  const src = read('pages/ShareCapture.ets');
  const ability = read('entryability/ShareAbility.ets');
  assert.match(ability, /setOrCreate\('shareReceiving', requestSeq\);\s*this\.extractShared/);
  assert.equal([...ability.matchAll(/setOrCreate\('shareReady', requestSeq\)/g)].length, 2);
  const pending = deferred();
  const timers = new Map();
  const storage = new Map([['shareReceiving', 1]]);
  let timerId = 0;
  let left = 0;
  const runs = [];
  const page = makePage(
    methods(src, '  private consume()', '  // 先在当前卡片') +
    methods(src, '  private async saveSelected()', '  // 落盘') +
    methods(src, '  onShareReceiving(', '  private consume()') +
    methods(src, '  private clearTimers()', '  // 失败后重试'),
    {
      RECEIVE_TIMEOUT_MS: 4000, Theme: { MS_LEAVE: 200 }, Curve: {},
      getContext: () => ({}), MiniWeb: { leaveAbility: () => left++ },
      AppStorage: { get: k => storage.get(k), setOrCreate: (k, v) => storage.set(k, v) },
      setTimeout: fn => { timers.set(++timerId, fn); return timerId; }, clearTimeout: id => timers.delete(id),
      RemoteCaptureService: { capture: () => pending.promise }, RemoteCapture: { newIntent: () => 'second' }
    },
    {
      phase: 'choosing', receiveTick: 1, readyTick: 1, consumedTick: 1, finished: false,
      remoteMode: true, remoteVaults: [{ id: 'vault', name: 'Vault' }], remoteVaultId: 'vault', pendingText: 'old',
      runSeq: 1, targetSeq: 1, receiveTimer: -1, leaveTimer: -1, autoCloseTimer: -1, workTimer: -1, choiceTimer: -1,
      getUIContext: () => ({ animateTo: (_, fn) => fn() }),
      succeed: () => assert.fail('old operation must not update a new share'),
      fail: () => assert.fail('old operation must not update a new share'),
      run: text => runs.push(text)
    });
  const oldSave = page.saveSelected();
  page.exit();
  const oldClose = page.leaveTimer;
  assert.ok(timers.has(oldClose));
  storage.set('shareReceiving', 2);
  page.receiveTick = 2;
  page.onShareReceiving('shareReceiving');
  assert.equal(page.phase, 'receiving');
  assert.equal(page.leaving, false);
  assert.equal(timers.has(oldClose), false);
  pending.resolve({ clipPath: '', quickPath: 'Inbox.md', entry: 'old' });
  await oldSave;
  assert.equal(page.phase, 'receiving');
  page.readyTick = 3;
  page.onReadyChanged('shareReady');
  assert.deepEqual(runs, []);
  storage.set('sharePayload', { text: 'new' });
  page.readyTick = 2;
  page.onReadyChanged('shareReady');
  assert.deepEqual(runs, ['new']);
  assert.equal(timers.size, 0);
  assert.equal(left, 0);
});

test('clearing a restored draft during a pending save preserves input for retry', () => {
  const src = read('pages/QuickNote.ets');
  const writes = [];
  const page = makePage(methods(src, '  private discardDraft()', '  private async chooseVault('),
    { RemoteCapture: { newIntent: () => 'fresh' }, getContext: () => ({}), hapticLight() {} },
    { saving: true, text: 'restored draft', intentId: 'retry', restored: true, saveDraft: (_, text) => writes.push(text) });
  page.discardDraft();
  assert.equal(page.text, 'restored draft');
  assert.equal(page.intentId, 'retry');
  assert.equal(page.restored, true);
  assert.deepEqual(writes, []);
  page.saving = false;
  page.discardDraft();
  assert.equal(page.text, '');
  assert.deepEqual(writes, ['']);
});

test('a remote import superseded by another page finishes uploading without launching obsolete file', async () => {
  const src = read('pages/OpenMarkdownPage.ets');
  const upload = deferred();
  const opened = [];
  const ctx = { startAbility: async want => opened.push(want) };
  const page = makePage(
    methods(src, '  aboutToAppear()', '  onIncoming(') + methods(src, '  private async confirm()', '  private openMainApp()'),
    { getContext: () => ctx, RemoteCaptureService: { uploadMarkdown: () => upload.promise },
      OpenMarkdown: { encodeRequest: JSON.stringify }, MiniWeb: { leaveAbility() {} } },
    { phase: 'choosing', runSeq: 1, incoming: { name: 'a.md' }, selected: () => ({ kind: 'server', remote: {}, vault: 'A' }) });
  const save = page.confirm();
  page.aboutToDisappear();
  upload.resolve('a.md');
  await save;
  assert.deepEqual(opened, []);
  assert.equal(page.savedRequest, undefined);
});
