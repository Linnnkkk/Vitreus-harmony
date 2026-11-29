const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { stripTypeScriptTypes } = require('node:module');

const root = path.join(__dirname, '../entry/src/main/ets');
const read = (name) => fs.readFileSync(path.join(root, name + '.ets'), 'utf8');
const stripTypes = (s) => s.replace(/\b(?:private|export) /g, '')
  .replace(/: \(done: \(handled: boolean\) => void\) => void/g, '')
  .replace(/: \(handled: boolean\) => void/g, '')
  .replace(/ as common\.UIAbilityContext/g, '')
  .replace(/: webview\.WebviewController/g, '')
  .replace(/AppStorage\.get<string>/g, 'AppStorage.get')
  .replace(/: (?:boolean|string|number|void|BusinessError)(?=[,); =\n])/g, '');
function method(source, name) {
  const start = source.search(new RegExp(`^  (?:private )?${name}\\(`, 'm'));
  assert.notEqual(start, -1, name);
  return stripTypes(source.slice(start, source.indexOf('\n  }', start) + 4));
}
function callback(source, label) {
  const start = source.indexOf(label);
  assert.notEqual(start, -1, label);
  const nl = source.indexOf('\n', start);
  const indent = source.slice(source.lastIndexOf('\n', start) + 1, start);
  const end = source.indexOf('\n' + indent + '})', nl);
  assert.ok(end > nl, label);
  return stripTypes(source.slice(nl + 1, end));
}
function harness(name, methods) {
  const source = read('pages/' + name);
  const timers = new Map();
  let seq = 0;
  let now = 10000;
  const add = (fn, delay, repeat) => {
    timers.set(++seq, { fn, at: now + delay, repeat });
    return seq;
  };
  const context = vm.createContext({ console: { info() {} }, Date: { now: () => now },
    setTimeout: (fn, delay) => add(fn, delay, 0), setInterval: (fn, delay) => add(fn, delay, delay),
    clearTimeout: (id) => timers.delete(id), clearInterval: (id) => timers.delete(id),
    Curve: { EaseOut: 0 } });
  vm.runInContext(stripTypes(read('common/WebBackProbe')) + `\nclass Page { ${methods.map(m => method(source, m)).join('\n')} }; globalThis.p = new Page(); globalThis.probe = new WebBackProbe();`, context);
  const p = context.p;
  const effects = { exit: 0, toast: 0 };
  Object.assign(p, { backProbe: context.probe, pageAlive: true, lastBackTime: 0, exitTime: 0,
    getUIContext: () => ({ animateTo: (_options, apply) => apply(),
      getHostContext: () => ({ terminateSelf: () => effects.exit++ }),
      getPromptAction: () => ({ showToast: () => effects.toast++ }) }) });
  return { p, context, effects, source, timers, advance(ms) {
    const target = now + ms;
    while (true) {
      const due = [...timers].filter(([, t]) => t.at <= target).sort((a, b) => a[1].at - b[1].at)[0];
      if (!due) { break; }
      const [id, t] = due;
      now = t.at;
      if (t.repeat) { t.at += t.repeat; } else { timers.delete(id); }
      t.fn();
    }
    now = target;
  }};
}

for (const name of ['Index', 'LocalWeb']) {
  test(`${name} counts one Back gesture even if ArkWeb replies after the fallback`, () => {
    const h = harness(name, ['onBackPress', 'exitFlow', 'cancelBackGesture']);
    let reply;
    h.p.webController = { runJavaScript: (_js, cb) => { reply = cb; } };
    assert.equal(h.p.onBackPress(), true);
    h.advance(400);
    reply(null, '"0"');
    assert.deepEqual(h.effects, { exit: 0, toast: 1 });
    h.advance(150);
    h.p.onBackPress();
    reply(null, '0');
    h.advance(400);
    assert.deepEqual(h.effects, { exit: 1, toast: 1 });
  });

  test(`${name} uses the Back fallback on bridge errors and leaves no pending exit after cancellation`, () => {
    const h = harness(name, ['onBackPress', 'exitFlow', 'cancelBackGesture']);
    let reply;
    h.p.webController = { runJavaScript: () => { throw new Error('controller detached'); } };
    assert.equal(h.p.onBackPress(), true);
    assert.equal(h.effects.toast, 1);
    h.advance(500);
    h.p.webController.runJavaScript = (_js, cb) => { reply = cb; };
    h.p.onBackPress();
    reply(new Error('bridge error'), '');
    assert.equal(h.effects.exit, 1);
    h.advance(500);
    h.p.onBackPress();
    h.p.cancelBackGesture();
    reply(null, '0');
    h.advance(401);
    assert.deepEqual(h.effects, { exit: 1, toast: 1 });
  });

  test(`${name} modal Back consumes the gesture and resets the double-Back window`, () => {
    const h = harness(name, ['onBackPress', 'exitFlow', 'cancelBackGesture']);
    let result = '0';
    h.p.webController = { runJavaScript: (_js, cb) => cb(null, result) };
    h.p.onBackPress();
    h.advance(500);
    result = '"1"';
    h.p.onBackPress();
    h.advance(500);
    result = '0';
    h.p.onBackPress();
    assert.deepEqual(h.effects, { exit: 0, toast: 2 });
  });

  test(`${name} ignores close, redirect and title events from a replaced popup`, () => {
    const popup = read(name === 'LocalWeb' ? 'common/LocalNotePopup' : 'pages/' + name)
      .split('ForEach([this.popupEpoch]')[1];
    const state = { popupShow: true, popupEpoch: 12, popupHost: 'current',
      popupCtrl: { getUrl: () => 'https://login.example/session' } };
    state.isCurrent = epoch => state.popupShow && epoch === state.popupEpoch;
    state.getController = () => state.popupCtrl;
    state.closePopup = () => { state.popupShow = false; };
    const exit = new Function('ep', callback(popup, '.onWindowExit(() => {'));
    const updateTitle = new Function('ep', callback(popup, '.onPageEnd(() => {'));
    const navigate = new Function('ep', 'event', 'isObsidianUri', callback(popup, '.onLoadIntercept((event) => {'));
    const openChild = new Function('ep', 'event', callback(popup, '.onWindowNew((event: OnWindowNewEvent) => {'));
    let nextController;
    openChild.call(state, 11, { targetUrl: 'https://login.example/', handler: { setWebController: (value) => { nextController = value; } } });
    assert.equal(nextController, null);
    assert.equal(navigate.call(state, 11), true);
    updateTitle.call(state, 11);
    exit.call(state, 11);
    assert.equal(state.popupShow, true);
    assert.equal(state.popupHost, 'current');
    assert.equal(navigate.call(state, 12, { data: { getRequestUrl: () => 'https://login.example/' } }, () => false), false);
    updateTitle.call(state, 12);
    assert.equal(state.popupHost, 'login.example');
    exit.call(state, 12);
    assert.equal(state.popupShow, false);
  });
}

test('secondary-window Back handles an open popup or note modal before closing the window', () => {
  const h = harness('VaultWindowPage', ['onBackPress']);
  let closed = 0;
  let arkwebReply;
  Object.assign(h.p, { popupShow: true, initialUrl: 'http://127.0.0.1:6791/?vtWindow=1&vault=work',
    popupCtrl: { accessBackward: () => false }, closeWindow: () => { closed++; },
    controller: { runJavaScript: (_script, reply) => { arkwebReply = reply; } } });
  h.p.onBackPress();
  assert.equal(h.p.popupShow, false);
  assert.equal(closed, 0);
  h.p.onBackPress();
  arkwebReply(null, '1');
  assert.equal(closed, 0);
  h.p.onBackPress();
  h.advance(400);
  arkwebReply(null, '0');
  assert.equal(closed, 1);
});

function remote() {
  const h = harness('Index', ['beginRemoteLoad', 'failRemoteLoad', 'finishRemoteLoad', 'resumeRemoteLoad',
    'armLoadWatchdog', 'clearLoadWatchdog']);
  Object.assign(h.p, { url: 'https://server.example/notes?vault=work', watchdogTimer: -1,
    pendingAuthHost: '', webController: { loadUrl: (url) => { h.reloaded = url; } } });
  return h;
}

test('remote failure survives its error-document end and a successful retry clears it', () => {
  const { p, ...h } = remote();
  p.beginRemoteLoad();
  p.failRemoteLoad();
  assert.equal(p.finishRemoteLoad(), false);
  assert.equal(p.showRescue, true);
  let target;
  p.webController.loadUrl = (url) => { target = url; };
  p.resumeRemoteLoad();
  assert.equal(target, p.url);
  assert.equal(p.mainFrameFailed, false);
  assert.equal(p.finishRemoteLoad(), true);
  assert.equal(p.showRescue, false);
  h.advance(15000);
  assert.equal(p.showRescue, false);
});

test('remote Web callbacks keep a synthetic error document from clearing the rescue state', () => {
  const h = remote();
  h.p.cancelBackGesture = () => {};
  h.p.pdfExport = { cancel() {} };
  const begin = new Function('event', callback(h.source, '.onPageBegin((event) => {'));
  const endGuard = callback(h.source, '.onPageEnd((event) => {').split("          console.info('[remote-load]")[0];
  const end = new Function('event', endGuard + '\nreturn true;');
  begin.call(h.p, { url: h.p.url });
  h.p.failRemoteLoad();
  begin.call(h.p, { url: 'chrome-error://chromewebdata/' });
  assert.equal(end.call(h.p, { url: 'chrome-error://chromewebdata/' }), undefined);
  assert.equal(h.p.showRescue, true);
  begin.call(h.p, { url: h.p.url });
  assert.equal(end.call(h.p, { url: h.p.url }), true);
  assert.equal(h.p.showRescue, false);
});

test('remote later loads get their own deadline and continue-waiting preserves the load', () => {
  const h = remote();
  h.p.beginRemoteLoad();
  h.p.finishRemoteLoad();
  h.p.beginRemoteLoad();
  h.advance(15000);
  assert.equal(h.p.showRescue, true);
  h.p.resumeRemoteLoad();
  assert.equal(h.p.showRescue, false);
  assert.equal(h.reloaded, undefined);
  h.advance(15000);
  assert.equal(h.p.showRescue, true);
});

function local() {
  const h = harness('LocalWeb', ['startCoverWatch', 'stopCoverWatch', 'startCoverPoll', 'failCover', 'retryCover', 'hideCover']);
  let calls = 0;
  const storage = new Map();
  h.context.AppStorage = { get: key => storage.get(key), setOrCreate: (key, value) => storage.set(key, value) };
  h.storage = storage;
  Object.assign(h.p, { loadingCover: true, coverEpoch: 0, coverDeadline: -1, coverPollTimer: -1,
    url: 'http://127.0.0.1:6791/?vault=work', webController: {
      runJavaScript: () => { calls++; return new Promise(() => {}); },
      loadUrl: url => { h.reloaded = url; }
    } });
  h.calls = () => calls;
  return h;
}

for (const stalledAt of ['missing onPageEnd', 'pending JavaScript promise']) {
  test(`local loading attempts the picker before showing recovery with ${stalledAt}`, () => {
    const h = local();
    h.p.startCoverWatch();
    if (stalledAt === 'pending JavaScript promise') { h.p.startCoverPoll(); }
    h.advance(19999);
    assert.equal(h.p.coverFailed, false);
    h.advance(1);
    assert.equal(h.p.coverFailed, false);
    assert.equal(h.calls(), stalledAt === 'missing onPageEnd' ? 1 : 2);
    h.advance(5000);
    assert.equal(h.p.coverFailed, true);
    assert.equal(h.p.loadingCover, true);
    assert.equal(h.timers.size, 0);
  });
}

test('local retry preserves the selected URL and discards an old deferred readiness result', async () => {
  const h = local();
  let stale;
  h.p.webController.runJavaScript = () => new Promise(resolve => { stale = resolve; });
  h.p.startCoverWatch();
  h.p.startCoverPoll();
  h.p.failCover();
  let current;
  h.p.webController.runJavaScript = () => new Promise(resolve => { current = resolve; });
  h.p.retryCover();
  h.p.startCoverPoll();
  assert.equal(h.reloaded, h.p.url);
  assert.equal(h.p.coverFailed, false);
  stale('"workspace"');
  await Promise.resolve();
  assert.equal(h.p.loadingCover, true);
  current('workspace');
  await Promise.resolve();
  assert.equal(h.p.loadingCover, false);
  assert.equal(h.timers.size, 0);
});

for (const scenario of ['missing', 'stalled', 'root changed']) {
  test(`local startup opens the Ignis manager when the vault state is ${scenario}`, async () => {
    const h = local();
    let opened = 0;
    if (scenario === 'root changed') {
      h.storage.set('lastPresentedVaultRootUri', 'file://old');
      h.storage.set('nodeVaultConfigUri', '');
    }
    h.p.webController.runJavaScript = script => Promise.resolve(JSON.stringify(vm.runInNewContext(script, {
      location: { origin: 'http://127.0.0.1:6791' },
      document: { querySelector: selector =>
        (selector === '.modal-overlay .vault-list' && opened) ||
        (selector === '.workspace' && scenario === 'root changed') ? {} : null },
      window: {
        __vaultConfig: scenario === 'missing' ? undefined : { id: 'work' },
        IgnisUI: { VaultManager: function () {} },
        require: name => {
          assert.equal(name, 'electron');
          return { ipcRenderer: { sendSync: event => { assert.equal(event, 'starter'); opened++; } } };
        },
      },
    })));
    h.p.startCoverWatch();
    h.p.startCoverPoll();
    await Promise.resolve();
    if (scenario !== 'root changed') {
      assert.equal(opened, 0);
      h.advance(20000);
      await Promise.resolve();
    }
    assert.equal(opened, 1);
    assert.equal(h.p.loadingCover, false);
    assert.equal(h.timers.size, 0);
  });
}

test('the first launch after upgrading with a healthy custom vault keeps the workspace', async () => {
  const h = local();
  h.storage.set('nodeVaultConfigUri', 'file://custom-root');
  let pickerOpens = 0;
  h.p.webController.runJavaScript = script => Promise.resolve(vm.runInNewContext(script, {
    location: { origin: 'http://127.0.0.1:6791' },
    document: { querySelector: selector => selector === '.workspace' ? {} : null },
    window: { __vaultConfig: { id: 'work' }, IgnisUI: { VaultManager: function () {} },
      require: () => ({ ipcRenderer: { sendSync: () => { pickerOpens++; } } }) }
  }));
  h.p.startCoverWatch();
  h.p.startCoverPoll();
  await Promise.resolve();
  assert.equal(pickerOpens, 0);
  assert.equal(h.p.loadingCover, false);
  assert.equal(h.storage.get('lastPresentedVaultRootUri'), 'file://custom-root');
});

test('opening an imported vault reads and saves credentials under the configured server address', async () => {
  const source = read('pages/Index');
  const methods = ['aboutToAppear', 'submitAuth'].map(name => {
    const start = source.search(new RegExp(`^  (?:private async )?${name}\\(`, 'm'));
    assert.ok(start >= 0);
    return source.slice(start, source.indexOf('\n  }', start) + 4).replace(/\bprivate /g, '');
  });
  const server = 'https://notes.example.test';
  const calls = [];
  const page = vm.runInNewContext(stripTypeScriptTypes(`new (class {${methods.join('\n')}})()`), {
    AppStorage: { get: key => key === 'serverUrl' ? server : '{}', setOrCreate() {} },
    OpenMarkdown: { parseRequest: () => ({ kind: 'server', vault: 'work notes', serverUrl: server }) },
    RemoteServerSettings: { load: () => ({ server }) },
    RemoteCredentialStore: { load: async key => { calls.push(key); return { user: 'saved' }; },
      save: async key => { calls.push(key); return true; } },
    webview: { WebCookieManager: { putAcceptThirdPartyCookieEnabled() {} } }, console: { info() {} },
  });
  Object.assign(page, { credentialEpoch: 0, authEpoch: 0, remoteClipBridge: {}, refreshSafeArea() {},
    beginRemoteLoad() {}, getUIContext: () => ({ getHostContext: () => ({ abilityInfo: { name: 'EntryAbility' } }) }),
    trustedAuthHost: () => false, authCancel() {},
    authInputUser: 'updated', authInputPwd: 'password' });
  page.aboutToAppear();
  await page.credentialLoad;
  assert.equal(page.url, server + '?vault=work%20notes');
  assert.equal(page.credential.user, 'saved');
  await page.submitAuth();
  assert.deepEqual(calls, [server, server]);
});

test('local native loading cover exposes both recovery and navigation actions', () => {
  const source = read('pages/LocalWeb');
  assert.match(source, /\.onControllerAttached\(\(\) => \{[\s\S]*?this\.startCoverWatch\(\)/);
  assert.match(source, /Button\('重试'\)\.onClick\(\(\) => \{ this\.retryCover\(\); \}\)/);
  assert.match(source, /Button\('返回模式选择'\)\.onClick\(\(\) => \{ this\.returnToModeSelect\(\); \}\)/);
});
