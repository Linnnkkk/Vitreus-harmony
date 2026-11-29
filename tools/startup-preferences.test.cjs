// Execute production helper and page methods; only Harmony SDK I/O is replaced.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const root = path.join(__dirname, '../entry/src/main/ets');
const source = name => fs.readFileSync(path.join(root, name + '.ets'), 'utf8');
function js(code) {
  return code.replace(/^import .*;\n/gm, '')
    .replace(/export interface \w+ \{[^}]*\}\n/g, '')
    .replace(/export class /g, 'class ').replace(/private /g, '')
    .replace(/ as (?:Record<string, Object>|common\.UIAbilityContext|string)/g, '')
    .replace(/AppStorage.get<\w+>/g, 'AppStorage.get')
    .replace(/: (?:common\.UIAbilityContext|StartupPreference|string|boolean|number|void)(?=\s*[,;)=\{])/g, '');
}
function fixture(files = new Map()) {
  const storage = new Map(); let failure = '';
  const io = { OpenMode: { READ_WRITE: 1, CREATE: 2, TRUNC: 4 },
    accessSync: p => files.has(p),
    readTextSync(p) { if (failure === 'read' || !files.has(p)) throw Error('read'); return files.get(p); },
    openSync(p) { if (failure === 'open') throw Error('open'); return { fd: p }; },
    writeSync(p, s) { if (failure === 'write') throw Error('write'); files.set(p, s); }, closeSync() {},
    renameSync(a, b) { if (failure === 'rename') throw Error('rename'); files.set(b, files.get(a)); files.delete(a); } };
  const sandbox = { OpenMarkdown: { parseRequest: () => undefined }, fs: io, AppStorage: { get: k => storage.get(k), setOrCreate: (k, v) => storage.set(k, v) } };
  vm.createContext(sandbox);
  for (const name of ['StartupPreferences', 'CaptureModeSettings']) {
    vm.runInContext(js(source('common/' + name)) + ';globalThis.' + name + '=' + name, sandbox);
  }
  return { ...sandbox, files, storage, ctx: { filesDir: '/sandbox' }, fail: value => { failure = value; }, sandbox };
}
test('default remember is on and all four modes survive process restart with stale old memory', () => {
  for (const mode of ['local', 'remote', 'ai', 'srv']) {
    const f = fixture(); assert.equal(f.StartupPreferences.load(f.ctx).remember, true);
    assert.equal(f.StartupPreferences.enterMode(f.ctx, mode), true);
    const cold = fixture(new Map(f.files)); cold.storage.set('appMode', 'wrong');
    const config = cold.StartupPreferences.restore(cold.ctx);
    assert.equal(config.lastMode, mode); assert.equal(config.remember, true);
    assert.equal(cold.storage.get('appMode'), mode);
  }
});
test('turning remember off preserves last mode, and entering another mode preserves off', () => {
  const f = fixture(); const p = f.StartupPreferences;
  p.enterMode(f.ctx, 'ai'); assert.equal(p.setRemember(f.ctx, false), true);
  assert.equal(p.load(f.ctx).lastMode, 'ai'); assert.equal(p.load(f.ctx).remember, false);
  p.enterMode(f.ctx, 'srv'); const cold = fixture(new Map(f.files));
  assert.equal(cold.StartupPreferences.load(cold.ctx).lastMode, 'srv');
  assert.equal(cold.StartupPreferences.load(cold.ctx).remember, false);
  cold.StartupPreferences.setRemember(cold.ctx, true);
  assert.equal(cold.StartupPreferences.load(cold.ctx).lastMode, 'srv');
});
test('legacy appMode migrates only without file; missing remember defaults true; corrupt file never overwritten', () => {
  const f = fixture(); f.storage.set('appMode', 'remote'); const p = f.StartupPreferences;
  assert.equal(p.load(f.ctx).lastMode, 'remote'); f.storage.set('appMode', 'local');
  assert.equal(p.load(f.ctx).lastMode, 'remote');
  f.files.set(p.filePath(f.ctx), '{"lastMode":"ai"}'); assert.equal(p.load(f.ctx).remember, true);
  f.files.set(p.filePath(f.ctx), '{broken'); assert.equal(p.load(f.ctx).lastMode, '');
  assert.equal(f.files.get(p.filePath(f.ctx)), '{broken');
});
test('write/open/rename failures report false, keep disk preference and runtime main mode', () => {
  for (const failure of ['open', 'write', 'rename']) {
    const f = fixture(); const p = f.StartupPreferences; p.enterMode(f.ctx, 'remote'); f.fail(failure);
    assert.equal(p.enterMode(f.ctx, 'local'), false); assert.equal(p.setRemember(f.ctx, false), false);
    assert.equal(p.load(f.ctx).lastMode, 'remote'); assert.equal(p.load(f.ctx).remember, true);
    assert.equal(f.storage.get('appMode'), 'remote');
  }
});
test('real settings switch method rolls UI back and prompts on failure', () => {
  const f = fixture(); let prompts = 0;
  f.StartupPreferences.enterMode(f.ctx, 'local'); f.fail('rename');
  const raw = source('pages/CaptureSettings');
  const method = raw.slice(raw.indexOf('  private changeRememberMode('), raw.indexOf('  private load():'));
  vm.runInContext('class Page {' + js(method) + '}; globalThis.page = new Page()', f.sandbox);
  const page = f.sandbox.page; page.rememberMode = true;
  page.getUIContext = () => ({ getHostContext: () => f.ctx, getPromptAction: () => ({ showToast() { prompts++; } }) });
  page.changeRememberMode(false); assert.equal(page.rememberMode, true); assert.equal(prompts, 1);
});
test('real Splash dispatcher honors on/off and preserves existing service bootstrap routing', () => {
  const raw = source('pages/Splash');
  const method = raw.slice(raw.indexOf('  private scheduleDispatch()'), raw.indexOf('  aboutToDisappear()'));
  for (const mode of ['local', 'remote', 'ai', 'srv']) for (const remember of [true, false]) {
    const f = fixture(); f.StartupPreferences.enterMode(f.ctx, mode); f.StartupPreferences.setRemember(f.ctx, remember);
    f.storage.set('serverUrl', 'https://example.test'); f.storage.set('aiModeEnabled', true); f.storage.set('srvModeEnabled', true);
    let route; f.sandbox.router = { replaceUrl: v => { route = v.url; } }; f.sandbox.setTimeout = fn => { fn(); return 1; };
    vm.runInContext('class Page {' + js(method) + '};globalThis.page=new Page()', f.sandbox);
    f.sandbox.page.getUIContext = () => ({ getHostContext: () => f.ctx }); f.sandbox.page.scheduleDispatch();
    assert.equal(route, !remember ? 'pages/ModeSelect' : 'pages/NodeTest');
    assert.equal(f.storage.get('aiRunning'), undefined); assert.equal(f.storage.get('srvRunning'), undefined);
  }
});
test('cold card actions enter the library even when normal startup is set to Home', () => {
  const raw = source('pages/Splash');
  const method = raw.slice(raw.indexOf('  private scheduleDispatch()'), raw.indexOf('  aboutToDisappear()'));
  for (const lastMode of ['local', 'remote', 'ai', 'srv']) {
    const f = fixture();
    f.StartupPreferences.enterMode(f.ctx, lastMode);
    f.StartupPreferences.enterHome(f.ctx);
    f.StartupPreferences.setRemember(f.ctx, false);
    f.storage.set('serverUrl', 'https://example.test');
    let route;
    f.sandbox.router = { replaceUrl: value => { route = value.url; } };
    f.sandbox.setTimeout = run => { run(); return 1; };
    vm.runInContext('class Page {' + js(method) + '};globalThis.page=new Page()', f.sandbox);
    f.sandbox.page.getUIContext = () => ({ getHostContext: () => f.ctx });
    for (const act of ['daily', 'new', 'search']) {
      f.sandbox.OpenMarkdown.parseRequest = () => ({ kind: 'current', act });
      f.sandbox.page.scheduleDispatch();
      assert.equal(route, lastMode === 'remote' ? 'pages/Index' : 'pages/NodeTest');
    }
    f.sandbox.OpenMarkdown.parseRequest = () => ({ kind: 'local', act: 'command' });
    f.sandbox.page.scheduleDispatch();
    assert.equal(route, 'pages/NodeTest');
    assert.equal(f.StartupPreferences.load(f.ctx).home, true);
    assert.equal(f.StartupPreferences.load(f.ctx).remember, false);
  }
});

test('capture selection and main mode are independent including share cold start', () => {
  const f = fixture(); f.StartupPreferences.enterMode(f.ctx, 'remote');
  const cold = fixture(new Map(f.files)); cold.storage.set('appMode', 'local');
  assert.equal(cold.CaptureModeSettings.isRemote(cold.ctx), true);
  cold.CaptureModeSettings.save(cold.ctx, false);
  assert.equal(cold.StartupPreferences.load(cold.ctx).lastMode, 'remote');
  assert.equal(cold.CaptureModeSettings.isRemote(cold.ctx), false);
  for (const name of ['pages/QuickNote', 'pages/ShareCapture']) {
    assert.doesNotMatch(source(name), /(?:setOrCreate\('appMode'|StartupPreferences\.(?:enterMode|setRemember))/);
  }
});
test('returning home survives restart without changing capture target, and choosing a mode clears home', () => {
  const f = fixture(); const p = f.StartupPreferences;
  p.enterMode(f.ctx, 'remote');
  assert.equal(p.enterHome(f.ctx), true);
  assert.equal(f.CaptureModeSettings.isRemote(f.ctx), true);
  p.setRemember(f.ctx, false); p.setRemember(f.ctx, true);
  const cold = fixture(new Map(f.files));
  assert.equal(cold.StartupPreferences.restore(cold.ctx).home, true);
  assert.equal(cold.CaptureModeSettings.isRemote(cold.ctx), true);
  const raw = source('pages/Splash');
  const method = raw.slice(raw.indexOf('  private scheduleDispatch()'), raw.indexOf('  aboutToDisappear()'));
  let route; cold.sandbox.router = { replaceUrl: v => { route = v.url; } };
  cold.sandbox.setTimeout = fn => { fn(); return 1; };
  vm.runInContext('class Page {' + js(method) + '};globalThis.page=new Page()', cold.sandbox);
  cold.sandbox.page.getUIContext = () => ({ getHostContext: () => cold.ctx });
  cold.sandbox.page.scheduleDispatch(); assert.equal(route, 'pages/ModeSelect');
  cold.StartupPreferences.enterMode(cold.ctx, 'local');
  assert.notEqual(cold.StartupPreferences.load(cold.ctx).home, true);
});
test('failed home save preserves prior entry and capture target', () => {
  const f = fixture(); f.StartupPreferences.enterMode(f.ctx, 'remote'); f.fail('rename');
  assert.equal(f.StartupPreferences.enterHome(f.ctx), false);
  assert.notEqual(f.StartupPreferences.load(f.ctx).home, true);
  assert.equal(f.CaptureModeSettings.isRemote(f.ctx), true);
});
test('mini-window handoff waits for a successful write before opening the main window', async () => {
  const { stripTypeScriptTypes } = require('node:module');
  const raw = source('pages/WidgetView');
  const method = raw.slice(raw.indexOf('  private openingInApp:'), raw.indexOf('  private showPlaceholder'));
  const actions = [];
  const context = {
    abilityInfo: { bundleName: 'test' }, startAbility: async () => actions.push('open'),
    moveAbilityToBackground: async () => actions.push('hide')
  };
  const page = vm.runInNewContext(stripTypeScriptTypes('new (class {' + method + '})()'), {
    WidgetStore: { requestFor: () => ({ file: 'note.md' }) }, VipService: { isVip: () => true },
    OpenMarkdown: { PARAM: 'request', encodeRequest: JSON.stringify }, hapticLight() {}
  });
  let entitled = true;
  Object.assign(page, { config: {}, ready: true, startSeq: 1, ctx: () => context, requireVip: () => entitled,
    ownsRequest: () => true, requireCardAccess: () => entitled,
    getUIContext: () => ({ getPromptAction: () => ({ showToast: () => actions.push('toast') }) }) });
  page.flushSave = async () => { actions.push('flush'); return false; };
  await page.openInApp();
  assert.deepEqual(actions.splice(0), ['flush', 'toast']);
  page.flushSave = async () => { actions.push('flush'); return true; };
  await page.openInApp();
  assert.deepEqual(actions.splice(0), ['flush', 'open', 'hide']);
  page.flushSave = async () => { actions.push('flush'); entitled = false; return true; };
  await page.openInApp();
  assert.deepEqual(actions, ['flush']);
});

test('mini-window startup recovery stops after the reader follows a link', async () => {
  const { stripTypeScriptTypes } = require('node:module');
  const raw = source('pages/WidgetView');
  const method = raw.slice(raw.indexOf('  private openScript('), raw.indexOf('  // 这张卡片以及'));
  const page = vm.runInNewContext(stripTypeScriptTypes('new (class {' + method + '})()'), { MINI_CSS: '' });
  const scheduled = [];
  const listeners = {};
  const leaf = { openFile: async file => { leaf.view = { file }; } };
  const window = { addEventListener() {} };
  const sandbox = { window, app: {
    vault: { getAbstractFileByPath: path => ({ path }), on() {} },
    workspace: { activeLeaf: leaf, getLeaf: () => leaf, iterateAllLeaves() {}, setActiveLeaf() {}, revealLeaf() {} },
    plugins: { enabledPlugins: new Set(), manifests: {}, plugins: {} }
  }, document: {
    createElement: () => ({}), head: { appendChild() {} }, body: { classList: { add() {} } },
    addEventListener: (name, callback) => { (listeners[name] ??= []).push(callback); }
  }, setTimeout: callback => scheduled.push(callback) };
  await vm.runInNewContext(page.openScript('origin.md', [], false), sandbox);
  assert.equal(leaf.view.file.path, 'origin.md');
  listeners.pointerdown.forEach(listener => listener({ isTrusted: true }));
  leaf.view = { file: { path: 'linked.md' } };
  scheduled.splice(0).forEach(callback => callback());
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(leaf.view.file.path, 'linked.md');
  assert.equal(scheduled.length, 0);
});

test('mode selection and connect persist before navigation; save-only does not change main mode', () => {
  const select = source('pages/ModeSelect');
  assert.ok(select.indexOf('StartupPreferences.enterMode(context, mode)') < select.indexOf('this.selectedCard = card;'));
  const login = source('pages/IgnisSettingsPage');
  assert.ok(login.indexOf("RemoteServerSettings.save(context, server)") < login.indexOf("StartupPreferences.enterMode(context, 'remote')"));
  assert.ok(login.indexOf("StartupPreferences.enterMode(context, 'remote')") < login.indexOf("await router.pushUrl({ url: 'pages/Index'"));
});
