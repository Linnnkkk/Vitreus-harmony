// Execute extracted production methods with fake platform dependencies/timers.
// This is an isolated behavior regression suite, not a HarmonyOS/router integration test.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { stripTypeScriptTypes } = require('node:module');
const { createHash } = require('node:crypto');
const pages = path.join(__dirname, '../entry/src/main/ets/pages');
const runtimeSource = fs.readFileSync(path.join(pages, '../common/WebDavRuntime.ets'), 'utf8');
const settingsSource = fs.readFileSync(path.join(pages, '../common/WebDavSettings.ets'), 'utf8');
function method(source, name) {
  const start = source.search(new RegExp(`^  (?:private |static )?(?:async )?${name}\\(`, 'm'));
  assert.notEqual(start, -1, `production method ${name} exists`);
  const end = source.indexOf('\n  }', start);
  return source.slice(start, end + 4)
    .replace(/\bprivate /g, '')
    .replace(/AppStorage\.get<\w+>/g, 'AppStorage.get')
    .replace(/ as (?:common\.UIAbilityContext|Error)/g, '')
    .replace(/: WebDavConfig\[\]/g, '')
    .replace(/: (?:WebDavConfig|PlanCard)\b/g, '')
    .replace(/: (?:Promise<void>|boolean|string|number|void|ReadOptions)\b/g, '')
    .replace(/: Promise<void>/g, '');
}
function deferred() {
  let resolve, reject;
  const promise = new Promise((a, b) => { resolve = a; reject = b; });
  return { promise, resolve, reject };
}
function harness(page, names, overrides = {}) {
  const source = fs.readFileSync(path.join(pages, page + '.ets'), 'utf8');
  const timers = new Map(); const retired = []; const routes = []; const state = {}; let seq = 0;
  const ctx = {
    console, Date, ArrayBuffer, Uint8Array,
    setTimeout: f => { timers.set(++seq, f); return seq; },
    clearTimeout: id => { if (timers.has(id)) retired.push(timers.get(id)); timers.delete(id); },
    setInterval: f => { timers.set(++seq, f); return seq; },
    clearInterval: id => timers.delete(id),
    AppStorage: { get: k => state[k], setOrCreate: (k, v) => { state[k] = v; } },
    router: { replaceUrl: async x => { routes.push(x.url); }, pushUrl: x => { routes.push(x.url); } },
    ServiceRestore: { once: async () => {} },
    OpenMarkdown: { parseRequest: () => undefined },
    WebDavMount: { verify: async () => '' },
    // Persistence semantics are exercised by startup-preferences.test; this suite isolates routing.
    StartupPreferences: { enterMode: (_context, mode) => { state.appMode = mode; return true; } },
    getContext: () => ({ filesDir: '/sandbox' }),
    fs: { unlinkSync: () => {}, accessSync: () => false },
    VaultRootSettings: { load: () => ({ version: 1, uri: '' }), activate: async () => '', resetAiGrantsIfRootChanged: () => false },
    QuickCapture: { saveVaultRoot: () => {} }, startNodeServer: () => {}, hapticSelect: () => {},
    CaptureNode: { inFlight: () => null, adoptRunning: async () => false },
    WebDavSettings: { load: () => undefined },
    WebDavCredentialStore: { load: async () => undefined },
    VipService: { isVip: () => true },
    LanShareApi: { getLanIp: () => '192.0.2.1' },
    ...overrides
  };
  vm.createContext(ctx);
  const injectedSettings = ctx.WebDavSettings;
  ctx.util = { TextEncoder: class { encodeInto(value) { return Buffer.from(value); } } };
  ctx.cryptoFramework = { createMd: name => {
    const hash = createHash(name);
    return { updateSync: ({ data }) => hash.update(data), digestSync: () => ({ data: hash.digest() }) };
  } };
  const withoutImports = text => text.replace(/^import .*;\r?\n/gm, '');
  vm.runInContext(stripTypeScriptTypes(withoutImports(settingsSource).replace('export class', 'globalThis.WebDavSettings = class')), ctx);
  Object.assign(ctx.WebDavSettings, {
    list(context) { const config = injectedSettings.load?.(context); return config === undefined ? [] : [config]; },
    findFromDir(filesDir, vault) { return this.list({ filesDir }).find(config => config.vaultName === vault); },
    ...injectedSettings
  });
  vm.runInContext(stripTypeScriptTypes(withoutImports(runtimeSource).replace('export interface', 'interface')
    .replace('export class', 'globalThis.WebDavRuntime = class')), ctx);
  Object.assign(ctx, overrides.WebDavRuntime ? { WebDavRuntime: overrides.WebDavRuntime } : {});
  vm.runInContext(`class Page { ${names.map(n => method(source, n)).join('\n')} }; globalThis.instance = new Page();`, ctx);
  const p = ctx.instance;
  Object.assign(p, {
    pageAlive: true, bgVisible: true, generation: 0, starting: false, startupPending: false, navigationStarted: false,
    readyTimer: -1, importTimer: -1, pollTimer: -1, typeTimer: -1, routeTimer: -1,
    updateNoticeTimer: -1, selectedCard: '', webReady: false, statusPath: '',
    getUIContext: () => ({ getHostContext: () => ({}), getPromptAction: () => ({ showToast: () => {} }) }),
    bootLog: () => {}, typeStatus: () => {}, hasObsidianAssets: () => false,
    bundleStale: () => false, reimportPending: () => false,
    firstLocalVaultId: async () => '',
    deployIgnis: async () => '/entry.js', ensureVaultRootAsync: async () => '/vault', startPolling: () => {}
  });
  return { p, state, routes, timers, retired, ctx, fire() { const batch = [...timers.values()]; timers.clear(); for (const fn of batch) fn(); } };
}
const nodeMethods = ['showStartupManagement', 'isCurrent', 'clearReadyTimer', 'scheduleReadyPage', 'enterReadyPage', 'retry', 'resumePendingStartup', 'useReadyServer', 'startNode', 'serverAlive', 'onPageShow', 'onPageHide', 'aboutToDisappear'];
const flush = async () => { await new Promise(resolve => setImmediate(resolve)); };
test('ready timeout is canceled on hide/disappear and stale callback cannot route', async () => {
  for (const lifecycle of ['onPageHide', 'aboutToDisappear']) {
    const h = harness('NodeTest', nodeMethods);
    h.p.scheduleReadyPage(550); h.p.scheduleReadyPage(800);
    assert.equal(h.timers.size, 1);
    h.p[lifecycle](); assert.equal(h.timers.size, 0);
    h.p.pageAlive = true; // a later show must not revive a queued old generation
    for (const cb of h.retired) cb();
    await flush(); assert.deepEqual(h.routes, []);
  }
});
test('a ready timeout interrupted by hide resumes once on show', async () => {
  const h = harness('NodeTest', nodeMethods);
  h.p.scheduleReadyPage(800);
  h.p.onPageHide();
  h.p.onPageShow();
  h.p.onPageShow();
  const current = h.p.readyTimer;
  assert.notEqual(current, -1);
  for (const cb of h.retired) { cb(); }
  assert.equal(h.p.readyTimer, current);
  h.fire();
  await flush();
  assert.deepEqual(h.routes, ['pages/LocalWeb']);
});
test('hiding during service restoration resumes ready routing on show', async () => {
  const gate = deferred();
  const h = harness('NodeTest', nodeMethods, { ServiceRestore: { once: () => gate.promise } });
  const pending = h.p.enterReadyPage();
  h.p.onPageHide();
  h.p.onPageShow();
  gate.resolve();
  await pending;
  assert.deepEqual(h.routes, []);
  h.fire();
  await flush();
  assert.deepEqual(h.routes, ['pages/LocalWeb']);
});
test('an import received during service restoration selects its destination vault', async () => {
  const gate = deferred();
  const restoreStarted = deferred();
  const h = harness('NodeTest', nodeMethods, {
    OpenMarkdown: { parseRequest: value => value === 'import' ? { kind: 'local', vault: 'Imported Vault' } : undefined },
    ServiceRestore: { once: () => { restoreStarted.resolve(); return gate.promise; } }
  });
  h.state.bootMode = 'remote';
  const pending = h.p.enterReadyPage();
  await restoreStarted.promise;
  h.state.openRequest = 'import';
  h.state.bootMode = 'local';
  gate.resolve();
  await pending;
  assert.deepEqual(h.routes, ['pages/LocalWeb']);
  assert.equal(h.state.webDavLocalVault, 'Imported Vault');
});

test('route destruction drops an interrupted ready route', async () => {
  const h = harness('NodeTest', nodeMethods);
  h.p.scheduleReadyPage(800);
  h.p.aboutToDisappear();
  h.p.onPageShow();
  h.fire();
  await flush();
  assert.deepEqual(h.routes, []);
});
test('retry wins pending auto timeout; restore and replace happen once', async () => {
  const gate = deferred(); let restores = 0;
  const h = harness('NodeTest', nodeMethods, { ServiceRestore: { once: () => { restores++; return gate.promise; } } });
  h.p.webReady = true; h.state.bootMode = 'ai';
  h.p.scheduleReadyPage(550); h.p.retry(); h.p.retry();
  h.fire(); gate.resolve(); await flush();
  assert.equal(restores, 1); assert.deepEqual(h.routes, ['pages/AiConnectPage']);
});
test('restore completion after leaving (even returning) never replaces old target', async () => {
  const gate = deferred(); const h = harness('NodeTest', nodeMethods, { ServiceRestore: { once: () => gate.promise } });
  const pending = h.p.enterReadyPage(); h.p.onPageHide(); h.p.pageAlive = true;
  gate.resolve(); await pending; assert.deepEqual(h.routes, []);
});
test('a failed warm route can retry without starting native Node again', async () => {
  let attempts = 0;
  let starts = 0;
  const h = harness('NodeTest', nodeMethods, {
    router: { replaceUrl: async () => { if (++attempts === 1) throw Error('router'); } },
    startNodeServer: () => { starts++; }
  });
  h.state.ignisReady = true;
  assert.equal(h.p.webReady, false, 'fresh page instance during warm entry');
  await h.p.enterReadyPage();
  assert.equal(h.p.navigationStarted, false);
  h.p.retry();
  await flush();
  assert.equal(attempts, 2);
  assert.equal(starts, 0);
});
test('startNode is single-flight while deployment is pending and clears lock on failure', async () => {
  const gate = deferred(); let deploys = 0, starts = 0;
  const h = harness('NodeTest', nodeMethods, { startNodeServer: () => { starts++; } });
  h.p.deployIgnis = () => { deploys++; return gate.promise; };
  const first = h.p.startNode(); await h.p.startNode(); h.p.retry();
  assert.equal(deploys, 1); gate.reject(Error('deploy')); await first;
  assert.equal(h.p.starting, false); assert.equal(starts, 0);
  h.p.deployIgnis = async () => '/entry.js'; await h.p.startNode(); assert.equal(starts, 1);
});
for (const phase of ['deploy', 'vault']) test(`leave during ${phase} await prevents native startup and polling`, async () => {
  const gate = deferred(); let starts = 0, polls = 0, vaults = 0;
  const h = harness('NodeTest', nodeMethods, { startNodeServer: () => { starts++; } });
  h.p.deployIgnis = () => phase === 'deploy' ? gate.promise : Promise.resolve('/entry.js');
  h.p.ensureVaultRootAsync = () => { vaults++; return phase === 'vault' ? gate.promise : Promise.resolve('/vault'); };
  h.p.startPolling = () => { polls++; };
  const pending = h.p.startNode(); await flush(); h.p.onPageHide(); h.p.pageAlive = true;
  gate.resolve('/done'); await pending;
  assert.equal(starts, 0); assert.equal(polls, 0); assert.equal(vaults, phase === 'deploy' ? 0 : 1);
});
for (const phase of ['deploy', 'vault']) {
  for (const showBeforeResolve of [true, false]) test(`${phase}: hide/show ${showBeforeResolve ? 'before' : 'after'} await settles resumes once`, async () => {
    const gate = deferred(); let deploys = 0, activeDeploys = 0, maxDeploys = 0, vaults = 0, starts = 0;
    const h = harness('NodeTest', nodeMethods, { startNodeServer: () => { starts++; } });
    h.p.deployIgnis = async () => {
      deploys++; activeDeploys++; maxDeploys = Math.max(maxDeploys, activeDeploys);
      try { return phase === 'deploy' && deploys === 1 ? await gate.promise : '/entry.js'; }
      finally { activeDeploys--; }
    };
    h.p.ensureVaultRootAsync = () => ++vaults === 1 && phase === 'vault' ? gate.promise : Promise.resolve('/vault');
    const pending = h.p.startNode(); await flush(); h.p.onPageHide();
    if (showBeforeResolve) { h.p.onPageShow(); h.p.onPageShow(); assert.equal(deploys, 1); }
    gate.resolve('/done'); await pending; await flush();
    if (!showBeforeResolve) { assert.equal(starts, 0); h.p.onPageShow(); await flush(); }
    await flush();
    assert.equal(starts, 1); assert.equal(maxDeploys, 1); assert.equal(h.p.starting, false);
    assert.equal(h.p.startupPending, false); assert.equal(h.p.generation, 1);
    h.p.onPageHide(); h.p.onPageShow(); await flush();
    assert.equal(starts, 1, 'ordinary management return must not start again');
  });
  test(`${phase}: actual departure never starts, interrupted failure can be retried`, async () => {
    for (const reject of [false, true]) {
      const gate = deferred(); let starts = 0;
      const h = harness('NodeTest', nodeMethods, { startNodeServer: () => { starts++; } });
      h.p.deployIgnis = () => phase === 'deploy' ? gate.promise : Promise.resolve('/entry.js');
      h.p.ensureVaultRootAsync = () => phase === 'vault' ? gate.promise : Promise.resolve('/vault');
      const pending = h.p.startNode(); await flush(); h.p.aboutToDisappear();
      if (reject) gate.reject(Error('interrupted')); else gate.resolve('/done');
      await pending; await flush(); assert.equal(starts, 0); assert.equal(h.p.starting, false);
      assert.equal(h.p.startupPending, false);
      h.p.onPageShow(); await flush(); assert.equal(starts, 0);
      h.p.deployIgnis = async () => '/entry.js'; h.p.ensureVaultRootAsync = async () => '/vault';
      h.p.retry(); await flush(); await flush(); assert.equal(starts, 1);
    }
  });
}
test('resumed deployment failure stops automatic attempts and permits explicit retry', async () => {
  const gate = deferred(); let deploys = 0, starts = 0;
  const h = harness('NodeTest', nodeMethods, { startNodeServer: () => { starts++; } });
  h.p.deployIgnis = () => ++deploys === 1 ? gate.promise : Promise.reject(Error('deploy'));
  const pending = h.p.startNode(); h.p.onPageHide(); h.p.onPageShow();
  gate.resolve('/entry.js'); await pending; await flush();
  assert.equal(deploys, 2); assert.equal(starts, 0); assert.equal(h.p.starting, false);
  h.p.onPageShow(); await flush(); assert.equal(deploys, 2);
  h.p.deployIgnis = async () => '/entry.js'; h.p.retry(); await flush(); await flush(); assert.equal(starts, 1);
});
test('picker-covered await never starts in background and resumes on show', async () => {
  const gate = deferred(); let starts = 0;
  const h = harness('NodeTest', nodeMethods, { startNodeServer: () => { starts++; } });
  h.p.ensureVaultRootAsync = () => gate.promise;
  const pending = h.p.startNode(); await flush(); h.p.pickerActive = true; h.p.onPageHide();
  h.p.pickerActive = false; gate.resolve('/vault'); await pending;
  assert.equal(starts, 0); assert.equal(h.p.generation, 0);
  h.p.ensureVaultRootAsync = async () => '/vault'; h.p.onPageShow(); await flush(); await flush();
  assert.equal(starts, 1);
});
test('picker return before await settles keeps the same generation and starts once', async () => {
  const gate = deferred(); let starts = 0, deploys = 0;
  const h = harness('NodeTest', nodeMethods, { startNodeServer: () => { starts++; } });
  h.p.deployIgnis = async () => { deploys++; return '/entry.js'; };
  h.p.ensureVaultRootAsync = () => gate.promise;
  const pending = h.p.startNode(); await flush(); h.p.pickerActive = true; h.p.onPageHide();
  h.p.onPageShow(); h.p.pickerActive = false; gate.resolve('/vault'); await pending;
  assert.equal(starts, 1); assert.equal(deploys, 1); assert.equal(h.p.generation, 0);
  h.p.onPageShow(); await flush(); assert.equal(starts, 1);
});
test('system picker hide preserves current request but route destruction invalidates it', () => {
  const h = harness('NodeTest', nodeMethods);
  h.p.pickerActive = true;
  h.p.onPageHide();
  assert.equal(h.p.pageAlive, true);
  assert.equal(h.p.generation, 0);
  h.p.aboutToDisappear();
  assert.equal(h.p.pageAlive, false);
  assert.equal(h.p.generation, 1);
});
const modeMethods = ['selectCard', 'clearRouteTimer', 'onPageHide', 'aboutToDisappear'];
function clickCard(h, card) {
  const source = fs.readFileSync(path.join(pages, 'ModeSelect.ets'), 'utf8');
  const callbacks = [...source.matchAll(/\.onClick\(\(\) => \{([^{}]*)\}\)/g)];
  const callback = callbacks.find(m => m[1].includes(`this.selectCard('${card}'`));
  assert.ok(callback, `actual ${card} click callback exists`);
  // Execute the actual UI callback too: pre-guard AppStorage writes must be observable.
  vm.runInContext(`(function () { ${callback[1]} }).call(instance)`, h.ctx);
}
test('actual UI callbacks: rejected AI click cannot overwrite accepted local destination', () => {
  const h = harness('ModeSelect', modeMethods);
  clickCard(h, 'local'); clickCard(h, 'ai');
  assert.equal(h.state.bootMode, 'local'); assert.equal(h.state.appMode, 'local');
  h.fire(); assert.deepEqual(h.routes, ['pages/NodeTest']);
});
test('actual UI callbacks persist each accepted mode after server mode', () => {
  for (const mode of ['local', 'ai', 'srv', 'remote']) {
    const h = harness('ModeSelect', modeMethods); h.state.bootMode = 'srv';
    clickCard(h, mode); assert.equal(h.state.bootMode, mode);
    h.fire(); assert.deepEqual(h.routes, [mode === 'remote' ? 'pages/IgnisSettingsPage' :
      mode === 'srv' ? 'pages/LanServerPage' : mode === 'ai' ? 'pages/AiConnectPage' : 'pages/NodeTest']);
  }
});
for (const [page, mode] of [['LanServerPage', 'srv'], ['AiConnectPage', 'ai']]) {
  test(`${page}: warm show refreshes in place; cold show stays in configuration without API calls`, () => {
    for (const ready of [false, true]) {
      const h = harness(page, ['ensureServiceReady', 'onPageShow']);
      let refreshes = 0, polls = 0;
      Object.assign(h.p, { epoch: 0, operationBusy: false, running: false,
        refresh: () => { refreshes++; }, refreshStatus: () => { refreshes++; },
        startPoll: () => { polls++; } });
      h.state.ignisReady = ready;
      h.state.bootMode = 'local';
      h.state.vipPendingEnable = false;
      h.p.onPageShow();
      assert.equal(refreshes, ready ? 1 : 0);
      assert.equal(polls, ready ? 1 : 0);
      assert.deepEqual(h.routes, []);
      assert.equal(h.state.bootMode, 'local');
      assert.equal(h.state.srvModeEnabled, undefined, 'opening settings does not enable sharing');
      assert.equal(h.state.aiModeEnabled, undefined, 'opening settings does not enable AI');
    }
  });
  test(`${page}: delegated cold startup restores services and returns to intended page`, async () => {
    const cold = harness(page, ['ensureServiceReady']);
    cold.state.bootMode = 'local';
    assert.equal(cold.p.ensureServiceReady(), false);
    let restores = 0;
    const boot = harness('NodeTest', nodeMethods, { ServiceRestore: { once: async () => { restores++; } } });
    boot.state.bootMode = cold.state.bootMode;
    await boot.p.enterReadyPage();
    assert.equal(restores, 1);
    assert.deepEqual(boot.routes, ['pages/' + page]);
    cold.state.ignisReady = true;
    assert.equal(cold.p.ensureServiceReady(), true);
    assert.deepEqual(cold.routes, ['pages/NodeTest'], 'ready return must not route back to startup');
  });
}

function homeServiceHarness() {
  const h = harness('ModeSelect', [...modeMethods, 'changeService'], {
    LanShareApi: { getLanIp: () => '192.0.2.1' },
    AiLanApi: { status: async () => ({}), hasAccessPolicy: () => false }
  });
  const source = fs.readFileSync(path.join(pages, '../common/HomeServiceControl.ets'), 'utf8');
  const change = method(source, 'change').replace(': common.UIAbilityContext', '').replace(': Promise<string>', '');
  vm.runInContext(`globalThis.HomeServiceControl = class { ${change} };`, h.ctx);
  Object.assign(h.p, { serviceBusy: false, serviceRevision: 0 });
  h.p.getUIContext = () => ({ getHostContext: () => ({}), getPromptAction: () => ({ showToast() {} }) });
  return h;
}
for (const [kind, page] of [['srv', 'LanServerPage'], ['ai', 'AiConnectPage']]) {
  test(`home ${kind} cold switch prepares NodeTest then restores and returns to configuration`, async () => {
    const home = homeServiceHarness();
    home.state.ignisReady = false;
    await home.p.changeService(kind, true);
    home.fire();
    assert.deepEqual(home.routes, ['pages/NodeTest']);
    assert.equal(home.state.bootMode, kind);
    assert.equal(home.state.appMode, kind);
    assert.equal(home.state[kind + 'ModeEnabled'], true);
    assert.equal(home.p.serviceBusy, false);

    let starts = 0, restores = 0;
    const boot = harness('NodeTest', [...nodeMethods, 'aboutToAppear'], {
      startNodeServer: () => { starts++; },
      ServiceRestore: { once: async () => {
        restores++;
        assert.equal(boot.state.ignisReady, true);
        assert.equal(boot.state[kind + 'ModeEnabled'], true);
      } }
    });
    Object.assign(boot.state, home.state);
    boot.p.aboutToAppear();
    await flush();
    assert.equal(starts, 1, 'actual cold entry starts Node preparation');
    assert.deepEqual(boot.routes, [], 'configuration waits for readiness');
    // Simulate the native readiness signal; execute the production ready route.
    boot.state.ignisReady = true;
    boot.p.webReady = true;
    await boot.p.enterReadyPage();
    assert.equal(restores, 1);
    assert.deepEqual(boot.routes, ['pages/' + page]);
  });
  test(`home ${kind} warm setup goes directly to configuration without enabling intent`, async () => {
    const h = homeServiceHarness();
    h.state.ignisReady = true;
    await h.p.changeService(kind, true);
    h.fire();
    assert.deepEqual(h.routes, ['pages/' + page]);
    assert.equal(h.state[kind + 'ModeEnabled'], undefined);
  });
  test(`home ${kind} cold card still opens configuration without startup or enabling intent`, () => {
    const h = homeServiceHarness();
    h.state.ignisReady = false;
    clickCard(h, kind);
    h.fire();
    assert.deepEqual(h.routes, ['pages/' + page]);
    assert.equal(h.state[kind + 'ModeEnabled'], undefined);
  });
}

test('home refreshes service details after a switch and renders the actual URL scheme and port', async () => {
  const h = harness('ModeSelect', [...modeMethods, 'changeService', 'refreshServices'], {
    HomeServiceControl: { change: async () => '' },
    LanShareApi: {
      status: async () => ({ running: true, port: 12345, tls: true }),
      getLanIp: () => '192.0.2.1',
      scheme: tls => tls ? 'https://' : 'http://'
    },
    AiLanApi: { status: async () => ({ running: true, pairedClients: 2 }) }
  });
  h.state.ignisReady = true;
  h.state.lanSharePort = 54321;
  h.p.serviceRevision = 0;
  h.p.lanAddr = 'http://old:54321';
  await h.p.changeService('srv', true);
  await flush();
  assert.equal(h.p.lanAddr, 'https://192.0.2.1:12345');
  assert.equal(h.p.pairedClients, 2);
  h.ctx.LanShareApi.status = async () => ({ running: false, port: 0 });
  h.ctx.AiLanApi.status = async () => ({ running: false });
  await h.p.changeService('ai', false);
  await flush();
  assert.equal(h.p.lanAddr, '');
  assert.equal(h.p.pairedClients, -1);
});

test('configured server entry opens notes directly while first-time entry opens configuration', () => {
  const h = harness('ModeSelect', modeMethods); h.state.serverUrl = 'https://example.test';
  clickCard(h, 'remote'); h.fire(); assert.deepEqual(h.routes, ['pages/Index']);
  const first = harness('ModeSelect', modeMethods); clickCard(first, 'remote'); first.fire();
  assert.deepEqual(first.routes, ['pages/IgnisSettingsPage']);
});
for (const first of ['local', 'srv', 'ai', 'remote']) test(`accepted ${first} click owns bootMode despite rapid second click`, () => {
  const h = harness('ModeSelect', modeMethods);
  h.p.selectCard(first, first, first === 'remote' ? 'pages/Login' : 'pages/NodeTest');
  h.p.selectCard(first === 'ai' ? 'local' : 'ai', 'ai', 'pages/NodeTest');
  assert.equal(h.state.bootMode, first); assert.equal(h.state.appMode, first);
  assert.equal(h.timers.size, 1); h.fire(); assert.equal(h.routes.length, 1);
});
test('NodeTest preserves a competing launch and restores services before entering the selected mode', async () => {
  const root = deferred();
  const capture = deferred();
  const calls = [];
  let capturePending = null;
  const h = harness('NodeTest', nodeMethods, {
    CaptureNode: { inFlight: () => capturePending },
    fs: { unlinkSync: () => calls.push('unlink') },
    QuickCapture: { saveVaultRoot: () => calls.push('publish') },
    startNodeServer: () => calls.push('start'),
    ServiceRestore: { once: async () => calls.push('restore') }
  });
  h.state.bootMode = 'ai';
  h.p.hasObsidianAssets = () => true;
  h.p.ensureVaultRootAsync = () => root.promise;
  const start = h.p.startNode();
  await flush();
  capturePending = capture.promise;
  h.state.webDavRuntimeStarted = true;
  h.state.nodeVaultConfigUri = 'file://winning-root';
  root.resolve('/losing-root');
  await flush();
  assert.deepEqual(calls, []);
  assert.deepEqual(h.routes, []);
  h.state.ignisReady = true;
  capture.resolve(true);
  await start;
  assert.equal(h.state.nodeVaultConfigUri, 'file://winning-root');
  h.fire();
  await flush();
  assert.deepEqual(calls, ['restore']);
  assert.deepEqual(h.routes, ['pages/AiConnectPage']);
});

test('forced import stays on the import page after adopting an in-flight startup', async () => {
  const capture = deferred();
  const h = harness('NodeTest', nodeMethods, { CaptureNode: { inFlight: () => capture.promise } });
  h.p.forcedImport = true;
  h.p.hasObsidianAssets = () => true;
  let status = '';
  h.p.typeStatus = text => { status = text; };
  const start = h.p.startNode();
  h.state.ignisReady = true;
  capture.resolve(true);
  await start;
  assert.equal(h.p.webReady, true);
  assert.equal(status, '选择新的 Obsidian 安装包导入');
  assert.equal(h.timers.size, 0);
  h.p.retry();
  await flush();
  assert.deepEqual(h.routes, []);
});

test('revoked custom vault authorization stops before selecting a fallback or starting Node', async () => {
  let fallbackCalls = 0;
  let starts = 0;
  const h = harness('NodeTest', nodeMethods, {
    VaultRootSettings: { load: () => ({ version: 1, uri: 'file://selected' }), activate: async () => '' },
    startNodeServer: () => { starts++; }
  });
  h.p.ensureVaultRootAsync = async () => { fallbackCalls++; return '/wrong'; };
  await h.p.startNode();
  assert.equal(starts, 0);
  assert.equal(fallbackCalls, 0);
});

test('WebDAV credentials are passed only in startup runtime configuration', async () => {
  let args;
  const h = harness('NodeTest', nodeMethods, {
    WebDavSettings: { load: () => ({ enabled: true, vaultName: '远程库', url: 'https://dav.example/dav', credentialId: 'test1' }) },
    WebDavCredentialStore: { load: async id => { assert.equal(id, 'test1'); return { user: 'fixture-user', pwd: 'fixture-password' }; } },
    startNodeServer: (...values) => { args = values; }
  });
  await h.p.startNode();
  assert.equal(args.length, 5);
  assert.equal(args[4], false);
  assert.deepEqual(JSON.parse(args[3]), { vaults: [{ id: '远程库', url: 'https://dav.example/dav', username: 'fixture-user', password: 'fixture-password' }] });
});

test('invalid WebDAV settings leave both local startup and navigation available', async () => {
  let args;
  let checks = 0;
  const h = harness('NodeTest', nodeMethods, {
    WebDavSettings: { load: () => { throw Error('invalid configuration'); } },
    WebDavMount: { verify: async () => { checks++; throw Error('invalid configuration'); } },
    startNodeServer: (...values) => { args = values; }
  });
  h.p.firstLocalVaultId = async () => 'Local';
  await h.p.startNode();
  assert.deepEqual(JSON.parse(args[3]), { vaults: [] });
  await h.p.enterReadyPage();
  assert.equal(checks, 0);
  assert.equal(h.state.webDavLocalVault, 'Local');
  assert.equal(h.state.webDavOpenVault, '');
  assert.deepEqual(h.routes, ['pages/LocalWeb']);
});

test('purchase panel requires an available SKU and subscription consent only for subscriptions', {
  skip: !fs.existsSync(path.join(pages, 'VipPanelPage.ets'))
}, () => {
  const products = { MONTHLY: 'month', YEARLY: 'year', PERMANENT: 'permanent' };
  const h = harness('VipPanelPage', ['canBuy', 'planDisabled', 'activeSubOf'], { VipProduct: products });
  Object.assign(h.p, { plans: [{ productId: products.MONTHLY }], selected: products.PERMANENT, agreed: true });
  assert.equal(h.p.canBuy(), false);
  h.p.selected = products.MONTHLY;
  h.p.agreed = false;
  assert.equal(h.p.canBuy(), false);
  h.p.agreed = true;
  assert.equal(h.p.canBuy(), true);
  h.p.plans.push({ productId: products.PERMANENT });
  h.p.selected = products.PERMANENT;
  h.p.agreed = false;
  assert.equal(h.p.canBuy(), true);
  h.p.permWatch = true;
  assert.equal(h.p.canBuy(), false);
});

test('vault-root settings gate the picker and recheck membership after authorization', async () => {
  let vip = false;
  const authorization = deferred();
  const saved = [];
  let selected = 0;
  const h = harness('CaptureSettings', ['selectVaultRoot', 'resetVaultRoot'], {
    VipService: { isVip: () => vip },
    picker: { DocumentSelectOptions: class {}, DocumentSelectMode: { FOLDER: 1 },
      DocumentViewPicker: class { async select() { selected++; return ['file://test']; } } },
    fileShare: { persistPermission: async () => {} },
    fs: { accessSync: () => false },
    VaultRootSettings: { policy: () => [], activate: () => authorization.promise, save: (_, value) => saved.push(value.uri) }
  });
  h.p.promptVaultRootRestart = () => {};
  await h.p.selectVaultRoot();
  assert.deepEqual(h.routes, ['pages/VipPanelPage']);
  assert.equal(selected, 0);
  vip = true;
  const choosing = h.p.selectVaultRoot();
  vip = false;
  authorization.resolve('/test');
  await choosing;
  assert.equal(selected, 1);
  assert.deepEqual(saved, []);
  h.ctx.DEFAULT_ROOT_LABEL = 'default';
  h.p.resetVaultRoot();
  assert.deepEqual(saved, ['']);
});

test('non-members start the local server without mounting WebDAV or reading its credentials', async () => {
  let args, reads = 0;
  const h = harness('NodeTest', nodeMethods, {
    VipService: { isVip: () => false, restore: async () => ({ ok: true }) },
    WebDavSettings: { load: () => ({ enabled: true, vaultName: 'v', url: 'https://dav.example', credentialId: 'test1' }) },
    WebDavCredentialStore: { load: async () => { reads++; } },
    startNodeServer: (...values) => { args = values; }
  });
  await h.p.startNode();
  assert.equal(reads, 0);
  assert.deepEqual(JSON.parse(args[3]), { vaults: [] });
});

test('restored membership is awaited before passing the remote vault', async () => {
  const gate = deferred(); let member = false, args;
  const h = harness('NodeTest', nodeMethods, {
    VipService: { isVip: () => member, restore: async () => { await gate.promise; member = true; } },
    WebDavSettings: { load: () => ({ enabled: true, vaultName: 'v', url: 'https://dav.example/v', credentialId: 'test1' }) },
    WebDavCredentialStore: { load: async () => ({ user: 'u', pwd: 'p' }) },
    startNodeServer: (...values) => { args = values; }
  });
  const pending = h.p.startNode(); await flush();
  assert.equal(args, undefined); gate.resolve(); await pending;
  assert.equal(JSON.parse(args[3]).vaults[0].id, 'v');
});
test('an unavailable remote mount leaves local navigation available and a verified mount auto-opens', async () => {
  const config = { enabled: true, autoOpenPending: true, vaultName: '云端笔记', url: 'https://example.test/notes', credentialId: 'remote' };
  const failed = harness('NodeTest', nodeMethods, {
    WebDavSettings: { list: () => [config] }, WebDavMount: { verify: async () => { throw Error('not mounted'); } }
  });
  await failed.p.enterReadyPage();
  assert.equal(failed.state.webDavOpenVault, '');
  assert.deepEqual(failed.routes, ['pages/LocalWeb']);
  const valid = harness('NodeTest', nodeMethods, {
    WebDavSettings: { list: () => [config] }, WebDavMount: { verify: async () => config.vaultName }
  });
  valid.state.webDavRuntimeStarted = true;
  valid.state.webDavRuntimeKey = valid.ctx.WebDavSettings.connectionKey(config);
  await valid.p.enterReadyPage();
  assert.equal(valid.state.webDavOpenVault, config.vaultName);
  assert.deepEqual(valid.routes, ['pages/LocalWeb']);
});

test('a changed WebDAV connection waits for restart without blocking other mounts', async () => {
  const saved = { enabled: true, autoOpenPending: true, vaultName: 'PARA', url: 'https://new.example/dav/PARA', credentialId: 'new' };
  const old = { ...saved, url: 'https://old.example/dav/PARA', credentialId: 'old' };
  const work = { ...saved, vaultName: 'Work', url: 'https://work.example/dav/Work', credentialId: 'work' };
  const credentialReads = [];
  const starts = [];
  const verified = [];
  const createProcess = () => harness('NodeTest', nodeMethods, {
    WebDavSettings: { list: () => [saved, work] },
    WebDavCredentialStore: { load: async id => { credentialReads.push(id); return { user: id, pwd: 'password' }; } },
    startNodeServer: (_entry, _status, _root, runtime) => starts.push(JSON.parse(runtime)),
    WebDavMount: { verify: async config => { verified.push(config.vaultName); return config.vaultName; } }
  });
  const warm = createProcess();
  warm.state.ignisReady = true;
  warm.state.webDavRuntimeStarted = true;
  const settings = warm.ctx.WebDavSettings;
  warm.state.webDavRuntimeKey = settings.encodeRuntimeKeys([settings.connectionKey(old), settings.connectionKey(work)]);
  assert.equal(settings.needsRestart({ ...saved, credentialId: old.credentialId }), true, 'address change alone invalidates a same-name mount');
  await warm.p.enterReadyPage();
  assert.deepEqual(warm.routes, ['pages/LocalWeb']);
  assert.deepEqual(verified, ['Work']);
  assert.equal(warm.state.webDavOpenVault, 'Work');
  assert.deepEqual(starts, []);

  const cold = createProcess();
  await cold.p.startNode();
  assert.deepEqual(credentialReads, ['new', 'work']);
  assert.deepEqual(starts, [{ vaults: [
    { id: 'PARA', url: saved.url, username: 'new', password: 'password' },
    { id: 'Work', url: work.url, username: 'work', password: 'password' }
  ] }]);
  assert.equal(cold.ctx.WebDavSettings.runtimeFingerprint('PARA'), settings.fingerprint(saved));
  assert.equal(cold.ctx.WebDavSettings.runtimeFingerprint('Work'), settings.fingerprint(work));
  cold.state.ignisReady = true;
  await cold.p.enterReadyPage();
  assert.deepEqual(verified, ['Work', 'PARA']);
  assert.deepEqual(cold.routes, ['pages/LocalWeb']);
});

test('disabled WebDAV skips remote verification entirely and enters local immediately', async () => {
  let checks=0;
  const h=harness('NodeTest',nodeMethods,{
    WebDavSettings:{load:()=>({enabled:false}),needsRestart:()=>false},
    WebDavMount:{verify:async()=>{checks++;throw Error('must not reach remote');}}
  });
  h.p.firstLocalVaultId = async () => 'Local';
  await h.p.enterReadyPage();
  assert.equal(checks,0,'remote mount must not be consulted when the switch is off');
  assert.equal(h.state.webDavOpenVault,'');
  assert.equal(h.state.webDavPreferLocal,true);
  assert.equal(h.state.webDavLocalVault,'Local','stale remembered remote vault must be replaced by the local one');
  assert.deepEqual(h.routes,['pages/LocalWeb']);
});
test('missing WebDAV credentials skip only the affected mount', async () => {
  let args;
  const h = harness('NodeTest', nodeMethods, {
    WebDavSettings: { list: () => [
      { enabled: true, vaultName: 'Missing', url: 'https://dav.example/Missing', credentialId: 'test1' },
      { enabled: true, vaultName: 'Available', url: 'https://dav.example/Available', credentialId: 'test2' }
    ] },
    WebDavCredentialStore: { load: async id => id === 'test2' ? { user: 'u', pwd: 'p' } : undefined },
    startNodeServer: (...values) => { args = values; }
  });
  await h.p.startNode();
  assert.deepEqual(JSON.parse(args[3]).vaults.map(vault => vault.id), ['Available']);
  assert.equal(h.ctx.WebDavSettings.runtimeFingerprint('Missing'), '');
});

test('hiding during credential load prevents native startup', async () => {
  const gate = deferred(); let starts = 0;
  const h = harness('NodeTest', nodeMethods, {
    WebDavSettings: { load: () => ({ enabled: true, vaultName: 'v', url: 'https://dav.example', credentialId: 'test1' }) },
    WebDavCredentialStore: { load: () => gate.promise },
    startNodeServer: () => { starts++; }
  });
  const pending = h.p.startNode(); await flush(); await flush();
  h.p.onPageHide(); gate.resolve({ user: 'u', pwd: 'p' }); await pending;
  assert.equal(starts, 0);
});

test('home start label dispatches the same guarded local route as the main card', () => {
  const source = fs.readFileSync(path.join(pages, 'ModeSelect.ets'), 'utf8');
  const region = source.slice(source.indexOf("Text('开始使用')"), source.indexOf("Row({ space: 8 }) {", source.indexOf("Text('开始使用')")));
  const handler = region.match(/\.onClick\(\(\) => \{ ([^\n]+) \}\)/);
  assert.ok(handler, 'the start label must retain an explicit click action');
  const h = harness('ModeSelect', modeMethods);
  vm.runInContext(`(function () { ${handler[1]} }).call(instance)`, h.ctx);
  h.fire(); assert.deepEqual(h.routes, ['pages/NodeTest']);
  assert.match(source, /\.height\(184\)/, 'the main Button needs real height, not just child padding');
});

test('remote library button has its own configuration action without invoking local startup', () => {
  const source = fs.readFileSync(path.join(pages, 'ModeSelect.ets'), 'utf8');
  const region = source.slice(source.indexOf("'配置远程库'"), source.indexOf("Text('开始使用')"));
  const handler = region.match(/\.onClick\(\(\) => \{([\s\S]*?)\n\s*\}\)/);
  assert.ok(handler);
  const actions = [];
  const ctx = { hapticLight() {}, router: { pushUrl: x => actions.push(x.url) } };
  vm.runInNewContext(handler[1], ctx);
  assert.deepEqual(actions, ['pages/WebDavSettingsPage']);
});

test('home configuration and membership routes never fade the whole page through white', () => {
  for (const name of ['ModeSelect', 'CaptureSettings', 'VipPanelPage', 'IgnisSettingsPage', 'WebDavSettingsPage', 'AiConnectPage', 'LanServerPage']) {
    const source = fs.readFileSync(path.join(pages, name + '.ets'), 'utf8');
    const transition = method(source, 'pageTransition');
    assert.equal((transition.match(/PageTransition(?:Enter|Exit)\(/g) || []).length, 4, name);
    assert.doesNotMatch(transition, /\.opacity\(/, name + ': keep page opaque in push and pop');
  }
});

test('ModeSelect clears route timer on both exit hooks; stale callback cannot push', () => {
  for (const lifecycle of ['onPageHide', 'aboutToDisappear']) {
    const h = harness('ModeSelect', modeMethods);
    h.p.selectCard('local', 'local', 'pages/NodeTest'); h.p[lifecycle]();
    assert.equal(h.timers.size, 0); h.p.pageAlive = true;
    for (const cb of h.retired) cb();
    assert.deepEqual(h.routes, []);
  }
});

// 「用 Vitreus 打开」：启动流程按请求选库，而不是进入上次的库/模式选择。
function openHarness(request, extra = {}) {
  const h = harness('NodeTest', nodeMethods, { OpenMarkdown: { parseRequest: () => request }, ...extra });
  h.state.bootMode = 'local';
  return h;
}
test('open request for a local vault pins that vault and enters the local page', async () => {
  const h = openHarness({ kind: 'local', vault: 'PARA', file: 'a.md', at: Date.now() });
  await h.p.enterReadyPage();
  assert.deepEqual(h.routes, ['pages/LocalWeb']);
  assert.equal(h.state.webDavPreferLocal, true);
  assert.equal(h.state.webDavLocalVault, 'PARA');
  assert.equal(h.state.webDavOpenVault, '');
});
test('open request for the WebDAV vault opens the mounted remote vault', async () => {
  const h = openHarness({ kind: 'webdav', vault: 'webdav-remote-id', webDavFingerprint: 'bound', file: 'a.md', at: Date.now() }, {
    WebDavMount: { verify: async () => 'webdav-remote-id' },
    WebDavSettings: { list: () => [{ enabled: true, vaultName: 'webdav-remote-id' }], fingerprint: () => 'bound',
      runtimeMatches: (_, vault, fingerprint) => vault === 'webdav-remote-id' && fingerprint === 'bound' }
  });
  await h.p.enterReadyPage();
  assert.deepEqual(h.routes, ['pages/LocalWeb']);
  assert.equal(h.state.webDavOpenVault, 'webdav-remote-id');
});
test('open request for WebDAV is dropped (not redirected to another vault) when WebDAV is unavailable', async () => {
  const h = openHarness({ kind: 'webdav', vault: '', file: 'a.md', at: Date.now() });
  h.state.openRequest = 'pending';
  await h.p.enterReadyPage();
  assert.equal(h.state.openRequest, '');
  assert.notEqual(h.state.webDavLocalVault, 'a');
  assert.equal(h.state.webDavOpenVault, '');
});
test('without an open request the normal mode routing is unchanged', async () => {
  const h = openHarness(undefined);
  await h.p.enterReadyPage();
  assert.deepEqual(h.routes, ['pages/LocalWeb']);
  assert.equal(h.state.webDavPreferLocal, undefined);
});
