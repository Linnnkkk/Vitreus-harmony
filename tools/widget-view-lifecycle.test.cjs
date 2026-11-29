const test = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { stripTypeScriptTypes } = require('node:module');
const path = require('node:path');
const vm = require('node:vm');

// Exercise production lifecycle methods with deferred platform and editor operations.
const source = readFileSync(path.join(__dirname, '../entry/src/main/ets/pages/WidgetView.ets'), 'utf8');
const methods = ['aboutToDisappear', 'onPageHide', 'onPageShow', 'onTick', 'ownsPage', 'ownsRequest', 'requireVip', 'requireCardAccess', 'clearCover',
  'flushSave', 'flushEditor', 'idleCheck', 'close', 'hide', 'setTouchable', 'endQuiet'];
const implementation = stripTypeScriptTypes(`new (class { ${methods.map(name => {
  const start = source.search(new RegExp(`^  (?:private )?(?:async )?${name}\\(`, 'm'));
  assert.notEqual(start, -1, name);
  return source.slice(start, source.indexOf('\n  }', start) + 4).replace(/\bprivate /g, '');
}).join('\n')} })()`);

function deferred() {
  let resolve, reject;
  const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}
const turn = () => new Promise(resolve => setImmediate(resolve));

function fixture({ desktop = false, vip = true, text = true, showEditor = true } = {}) {
  const state = { launchMode: 'widgetView', widgetViewTick: 30, miniPageAlive: true };
  const actions = [];
  const context = {
    filesDir: '/data',
    async moveAbilityToBackground() { actions.push('background'); },
    async terminateSelf() { actions.push('terminate'); },
  };
  const win = { async minimize() { actions.push('minimize'); }, async setWindowTouchable(on) { actions.push(on); } };
  const platform = {
    AppStorage: { get: key => state[key], setOrCreate: (key, value) => { state[key] = value; } },
    MiniWeb: { attachTo: {} },
    WidgetStore: {
      vipActive: () => vip, connectionMatches: () => true, runtimeMatches: () => true,
      isTextCard: () => text, async update() { actions.push('publish-lock'); },
    },
    ObsidianSession: { async updateCards() { actions.push('update'); }, log() {} },
    NoteStruct: { needsForeground: () => true },
    WebDavSettings: { REBIND_MESSAGE: 'rebind', RESTART_MESSAGE: 'restart' },
    window: { getLastWindow: async () => win },
    Curve: { EaseOut: 1 }, hapticLight() {},
  };
  const view = vm.runInNewContext(implementation, platform);
  const config = { vault: 'notes', file: 'pending.md', webDavFingerprint: 'fp' };
  Object.assign(view, {
    nodeCtrl: platform.MiniWeb.attachTo, desktop, startSeq: 1, consumedTick: 30,
    ready: showEditor, editorSeq: showEditor ? 1 : -1, failed: false, leaving: false,
    revoked: false, config, ctx: () => context, title: 'pending', placeholder: ['preview'],
    startIdleWatch() {}, stopIdleWatch() {}, reveal() {}, sleep: turn,
    isNative: () => !text, updateOnClose: true, dirtySince: 0, shotAt: 0, unsavedCloseAt: 0,
    getUIContext: () => ({ animateTo: (_opts, fn) => fn(), getPromptAction: () => ({ showToast: () => actions.push('toast') }) }),
  });
  const editor = vm.createContext({
    window: {},
    app: { workspace: { rootSplit: {}, iterateAllLeaves(fn) {
      fn({ view: { file: config.file, save: () => fixtureState.saveEditor() }, getRoot: () => this.rootSplit });
    } } },
  });
  view.evalJs = async js => String(vm.runInContext(js, editor));
  const fixtureState = {
    state, actions, context, view, config, platform, win,
    expire() { vip = false; },
    async saveEditor() { actions.push('flush'); },
  };
  return fixtureState;
}

for (const replacement of ['ShareAbility intent', 'new WidgetView request', 'new WidgetView instance', 'page disappearance']) {
  test(`old text-card close does not hide after ${replacement}`, async () => {
    const h = fixture();
    const updating = deferred();
    const pendingUpdate = deferred();
    h.platform.ObsidianSession.updateCards = async (_dir, vault, fp) => {
      assert.deepEqual([vault, fp], ['notes', 'fp']);
      h.actions.push('update');
      updating.resolve();
      return pendingUpdate.promise;
    };
    const close = h.view.close();
    await updating.promise;
    assert.deepEqual(h.actions, ['flush', 'update']);
    if (replacement === 'ShareAbility intent') { h.state.launchMode = 'quicknote'; }
    if (replacement === 'new WidgetView request') { h.state.widgetViewTick++; }
    if (replacement === 'new WidgetView instance') { h.platform.MiniWeb.attachTo = {}; }
    if (replacement === 'page disappearance') { h.view.aboutToDisappear(); }
    pendingUpdate.resolve();
    await close;
    assert.deepEqual(h.actions, ['flush', 'update']);
  });
}

test('the owning WidgetView closes once after an ordinary text-card update', async () => {
  const h = fixture();
  await Promise.all([h.view.close(), h.view.close()]);
  assert.deepEqual(h.actions, ['flush', 'update', 'background']);
});

for (const text of [true, false]) {
  test(`a failed ${text ? 'text' : 'rendered'} card save keeps the editor open and allows retry`, async () => {
    const h = fixture({ text });
    h.saveEditor = async () => { h.actions.push('write failed'); throw new Error('disk'); };
    await h.view.close();
    assert.deepEqual(h.actions, ['write failed', 'toast']);
    assert.equal(h.view.leaving, false);
    assert.equal(h.view.ready, true);
  });
}

test('disappearing previous instance leaves the new attachment registered', () => {
  const h = fixture();
  const replacement = {};
  h.platform.MiniWeb.attachTo = replacement;
  h.view.aboutToDisappear();
  assert.equal(h.platform.MiniWeb.attachTo, replacement);
  assert.equal(h.state.miniPageAlive, true);
});

test('a tick delivered before attachment remains available for aboutToAppear', () => {
  const h = fixture();
  const original = h.platform.MiniWeb.attachTo;
  h.view.tick = ++h.state.widgetViewTick;
  h.platform.MiniWeb.attachTo = null;
  h.state.widgetViewForm = 'form-1';
  h.view.start = id => h.actions.push(id);
  h.view.onTick('');
  assert.equal(h.view.consumedTick, 30);
  h.platform.MiniWeb.attachTo = original;
  h.view.onTick('');
  h.view.onTick('');
  assert.deepEqual(h.actions, ['form-1']);
});

test('desktop close rechecks ownership after resolving the window', async () => {
  const h = fixture({ desktop: true });
  const lookup = deferred();
  h.platform.window.getLastWindow = () => lookup.promise;
  const hide = h.view.hide(1);
  h.state.launchMode = 'share';
  lookup.resolve(h.win);
  assert.equal(await hide, false);
  assert.deepEqual(h.actions, []);
});

test('an asynchronous background error cannot terminate a replacement page', async () => {
  const h = fixture();
  const background = deferred();
  h.context.moveAbilityToBackground = () => { h.actions.push('background'); return background.promise; };
  const hide = h.view.hide(1);
  h.state.launchMode = 'open';
  background.reject(Error('window already replaced'));
  assert.equal(await hide, false);
  assert.deepEqual(h.actions, ['background']);
});

test('native foreground close cannot apply a delayed touch change or hide a replacement', async () => {
  const h = fixture({ text: false });
  const lookup = deferred();
  const refreshing = deferred();
  const refresh = deferred();
  h.platform.window.getLastWindow = () => lookup.promise;
  h.view.saveNative = () => { refreshing.resolve(); return refresh.promise; };
  const close = h.view.close();
  await refreshing.promise;
  h.state.launchMode = 'share';
  lookup.resolve(h.win);
  refresh.resolve(true);
  await close;
  assert.deepEqual(h.actions, ['flush']);
});

for (const how of ['idle check', 'close', 'in-flight flush']) {
  test(`VIP expiry during ${how} hides paid content and preserves editor edits`, async () => {
    const h = fixture();
    const write = deferred();
    h.saveEditor = () => { h.actions.push('flush'); return write.promise; };
    const first = how === 'in-flight flush' ? h.view.flushSave() : undefined;
    h.expire();
    if (how === 'idle check') { await h.view.idleCheck(); }
    if (how === 'in-flight flush') { assert.equal(h.view.requireVip(h.config), false); }
    const close = h.view.close();
    assert.equal(h.view.ready, false);
    assert.equal(h.view.failed, true);
    assert.equal(h.view.title, '');
    assert.equal(h.view.placeholder.length, 0);
    assert.deepEqual(h.actions, ['flush', 'publish-lock']);
    write.resolve();
    if (first !== undefined) { assert.equal(await first, true); }
    await close;
    assert.deepEqual(h.actions, ['flush', 'publish-lock', 'background']);
  });
}

for (const text of [true, false]) {
  test(`a ${text ? 'text' : 'rendered'} card whose save keeps failing closes on the second attempt`, async () => {
    const h = fixture({ text });
    h.saveEditor = async () => { h.actions.push('write failed'); throw new Error('offline'); };
    h.view.saveNative = async () => { h.actions.push('card'); return true; };
    await h.view.close();
    assert.deepEqual(h.actions, ['write failed', 'toast']);
    await h.view.close();
    assert.equal(h.actions.filter(a => a === 'toast').length, 1);
    assert.ok(h.actions.includes('background'));
    assert.equal(h.view.unsavedCloseAt, 0);
  });
}

test('a never-opened expired card cannot trigger saves on the shared editor', async () => {
  const h = fixture({ showEditor: false, vip: false });
  assert.equal(h.view.requireVip(h.config), false);
  await h.view.close();
  assert.deepEqual(h.actions, ['publish-lock', 'background']);
});

test('VIP expiry during a normal text-card close prevents paid refresh', async () => {
  const h = fixture();
  const write = deferred();
  h.saveEditor = () => { h.actions.push('flush'); return write.promise; };
  const close = h.view.close();
  h.expire();
  write.resolve();
  await close;
  assert.equal(h.view.ready, false);
  assert.equal(h.actions.includes('update'), false);
  assert.equal(h.actions.at(-1), 'background');
});

test('restoring a minimized desktop card keeps the open editor ready', () => {
  const { view } = fixture({ desktop: true });
  view.onPageHide();
  assert.equal(view.desktopWindowActive, false);
  view.onPageShow();
  assert.equal(view.desktopWindowActive, true);
  assert.equal(view.ready, true);
});

test('a failed snapshot index commit keeps the previous card image', () => {
  const snapshot = readFileSync(path.join(__dirname, '../entry/src/main/ets/common/WidgetSnapshot.ets'), 'utf8');
  const start = snapshot.indexOf('  static record(');
  const code = snapshot.slice(start, snapshot.indexOf('\n  }', start) + 4);
  const obsolete = [];
  const context = {
    NoteSnapshot: class { shots = {}; },
    WidgetSnapshot: {
      shotDir: () => '/shots', loadAll: () => ({ vault: { note: { shots: { light: { files: ['old.jpg'] } } } } }),
      writeAll() { throw new Error('index rename failed'); },
      removeFiles: (_dir, files) => obsolete.push(...files),
    },
  };
  const Snapshot = vm.runInNewContext(stripTypeScriptTypes(`(class {${code}})`), context);
  assert.equal(Snapshot.record('/files', 'vault', 'note', 'light', { at: 2, files: ['new.jpg'] }, []), false);
  assert.deepEqual(obsolete, ['new.jpg']);
});

test('a failed quiet refresh closes the hidden window without revealing the panel', async () => {
  const h = fixture({ text: false });
  let revealed = 0;
  h.view.reveal = () => { revealed++; };
  h.view.quiet = true;
  h.view.updating = true;
  h.view.endQuiet();
  await turn();
  await turn();
  assert.equal(h.view.updating, false);
  assert.equal(revealed, 0);
  assert.ok(h.actions.includes(true), 'window becomes touchable again');
  assert.ok(h.actions.includes('background'), 'hidden window is dismissed');
});

test('endQuiet leaves an ordinary open window alone', async () => {
  const h = fixture({ text: false });
  h.view.quiet = false;
  h.view.updating = true;
  h.view.endQuiet();
  await turn();
  assert.deepEqual(h.actions, []);
  assert.equal(h.view.updating, true);
});

test('closing after an edit shows the card-update hint until the update finishes', async () => {
  const h = fixture({ text: false });
  h.view.updateOnClose = false;
  const evalJs = h.view.evalJs;
  h.view.evalJs = async js => js === 'String(window.__vtChanged||0)' ? '1000' : evalJs(js);
  let hintAtUpdate = null;
  h.view.saveNative = async () => { hintAtUpdate = h.view.updating; await turn(); return true; };
  await h.view.close();
  assert.equal(hintAtUpdate, true);
  assert.equal(h.view.updating, false);
  assert.ok(h.actions.includes('background'));
});
