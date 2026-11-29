const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const root = path.join(__dirname, '../entry/src/main/ets');
const source = fs.readFileSync(path.join(root, 'pages/WebDavSettingsPage.ets'), 'utf8');
const settings = fs.readFileSync(path.join(root, 'common/WebDavSettings.ets'), 'utf8');
const probe = fs.readFileSync(path.join(root, 'common/WebDavProbe.ets'), 'utf8');
function method(name, text = source) {
  const start = text.search(new RegExp(`^  (?:private )?(?:static )?(?:async )?${name}\\(`, 'm'));
  assert.notEqual(start, -1, name);
  return text.slice(start, text.indexOf('\n  }', start) + 4)
    .replace(/\b(private|static) /g, '')
    .replace(/: Promise<(?:void|WebDavProbeResult)>/g, '')
    .replace(/: (?:WebDavCredential|WebDavConfig) \| undefined/g, '')
    .replace(/: (?:void|boolean|string|number|WebDavProbeResult|WebDavConfig|http\.HttpRequestOptions|rcp\.RequestHeaders)/g, '')
    .replace(/ as (?:common\.UIAbilityContext|http\.RequestMethod|BusinessError|Error|string)/g, '')
    .replace(/ as Record<string, string>/g, '')
    .replace(/AppStorage\.get<(?:boolean|string)>/g, 'AppStorage.get');
}
const { stripTypeScriptTypes } = require('node:module');
const { createHash } = require('node:crypto');
const runtimeValues = new Map();
const settingsCtx = {
  AppStorage: { get: key => runtimeValues.get(key) },
  util: { TextEncoder: class { encodeInto(value) { return new TextEncoder().encode(value); } } },
  cryptoFramework: { createMd: () => {
    const hash = createHash('sha256');
    return { updateSync: ({ data }) => hash.update(data), digestSync: () => ({ data: hash.digest() }) };
  } }
};
const settingsClass = settings.slice(settings.indexOf('export interface')).replace('export class WebDavSettings', 'class WebDavSettings');
const WebDavSettings = vm.runInNewContext(stripTypeScriptTypes(settingsClass + '\nWebDavSettings'), settingsCtx);
const pageLogic = source.slice(source.indexOf('struct WebDavSettingsPage {'), source.indexOf('  @Styles'))
  .replace('struct', 'class').replaceAll('@State ', '');
const pageScript = new vm.Script(stripTypeScriptTypes(pageLogic + '}\nnew WebDavSettingsPage()'));
const config = (vaultName = 'PARA', enabled = false, credentialId = 'id') => ({
  enabled, url: 'https://dav.test/root/PARA', vaultName, credentialId
});
function makePage({ configs = [config()], editing = true, ...overrides } = {}) {
  let values = configs;
  const storage = {
    normalizeUrl: WebDavSettings.normalizeUrl, vaultNameFromUrl: WebDavSettings.vaultNameFromUrl,
    validateVaultName: WebDavSettings.validateVaultName, connectionKey: WebDavSettings.connectionKey,
    runtimeFingerprint: () => '', needsRestart: () => false,
    list: () => values.map(value => ({ ...value })),
    findFromDir: (_, name) => storage.list().find(value => value.vaultName === name),
    save: (_, value, previousName = value.vaultName) => {
      const i = values.findIndex(item => item.vaultName === previousName);
      assert.equal(values.some((item, index) => item.vaultName === value.vaultName && index !== i), false, 'must not overwrite another config');
      if (i < 0) values.push({ ...value }); else values[i] = { ...value };
      return true;
    },
    saveList: (_, next) => { values = Array.from(next); return true; }
  };
  const ctx = {
    WebDavCredentialStore: { load: async () => ({ user: 'user', pwd: 'secret' }), save: async () => true },
    WebDavSettings: storage, VipService: { isVip: () => true },
    WidgetStore: { refreshWebDavCards() {} }, QuickCapture: { listVaults: () => [] },
    AppStorage: { setOrCreate() {} }, WebDavRuntime: { disable: async () => '' },
    RestartPrompt: { show: (...args) => { ctx.restartArgs = args; } },
    AlertDialog: { show: options => { ctx.dialog = options; } }, DialogAlignment: { Center: 'center' },
    WebDavProbe: { test: async () => ({ ok: true, message: 'success' }) }, ...overrides
  };
  const page = pageScript.runInNewContext(ctx);
  page.getUIContext = () => ({ getHostContext: () => ({ filesDir: 'files' }) });
  page.aboutToAppear();
  if (editing) {
    Object.assign(page, { editorOpen: true, originalConfig: configs[0], user: 'user', pwd: 'secret', url: 'https://example.com/dav/notes' });
  }
  return { page, ctx, storage, values: () => values, replace: next => { values = next; } };
}
function gate() { let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve }; }
function tick() { return new Promise(resolve => setImmediate(resolve)); }
test('nonmembers can disable a saved vault but enabling routes to purchase', async () => {
  const routes = [];
  const saved = config('PARA', true);
  const { page, values } = makePage({ editing: false, configs: [saved], VipService: { isVip: () => false },
    router: { pushUrl: route => routes.push(route.url) } });
  await page.changeEnabled(saved, false);
  assert.equal(values()[0].enabled, false);
  await page.changeEnabled(values()[0], true);
  assert.deepEqual(routes, ['pages/VipPanelPage']); assert.equal(values()[0].enabled, false);
});
test('member enable persists before offering a restart', async () => {
  const { page, ctx, storage, values } = makePage({ editing: false });
  const save = storage.save;
  storage.save = (context, value) => {
    assert.equal(ctx.restartArgs, undefined);
    return save(context, value);
  };
  await page.changeEnabled(values()[0], true);
  assert.equal(values()[0].enabled, true); assert.equal(values()[0].autoOpenPending, true);
  assert.equal(page.configs[0].enabled, true); assert.equal(ctx.restartArgs[5], true);
});
test('repair requires confirmation, probes first, and saves a disabled replacement', async () => {
  const events = [];
  const { page, ctx, storage, values } = makePage({ editing: false, configs: [],
    WebDavProbe: { test: async () => { events.push('probe'); return { ok: true, message: 'ok' }; } },
    WebDavCredentialStore: { save: async () => { events.push('credentials'); return true; } } });
  const list = storage.list;
  storage.list = () => { if (values().length === 0) throw Error('invalid JSON'); return list(); };
  const saveList = storage.saveList;
  storage.saveList = (context, next) => { events.push('config'); return saveList(context, next); };
  page.aboutToAppear(); assert.equal(page.settingsUnreadable, true);
  page.confirmRepair(); assert.equal(page.editorOpen, false); ctx.dialog.secondaryButton.action();
  Object.assign(page, { url: 'https://example.com/dav/notes', user: 'user', pwd: 'secret' });
  await page.save();
  assert.deepEqual(events, ['probe', 'credentials', 'config']);
  assert.equal(values()[0].enabled, false); assert.equal(values()[0].autoOpenPending, false);
  assert.equal(page.settingsUnreadable, false); assert.equal(page.saving, false);
});
test('enable interrupted by hiding cannot save or prompt after the page returns', async () => {
  const g = gate();
  const { page, ctx, values } = makePage({ editing: false, WebDavCredentialStore: { load: () => g.promise } });
  const pending = page.changeEnabled(values()[0], true);
  page.onPageHide(); page.onPageShow(); assert.equal(page.saving, true);
  g.resolve({ user: 'user', pwd: 'secret' }); await pending;
  assert.equal(values()[0].enabled, false); assert.equal(ctx.restartArgs, undefined); assert.equal(page.saving, false);
  await page.changeEnabled(values()[0], true);
  assert.equal(values()[0].enabled, true, 'a fresh explicit enable remains available');
});
test('disable remains single-flight and affects only its target while hidden', async () => {
  const g = gate(); const saved = config('PARA', true); const disables = [];
  const { page, ctx, values } = makePage({ editing: false, configs: [saved, config('other', true)],
    VipService: { isVip: () => false }, WebDavRuntime: { disable: name => { disables.push(name); return g.promise; } },
    WebDavCredentialStore: { load: () => assert.fail('disable must not read credentials') } });
  const pending = page.changeEnabled(saved, false);
  page.onPageHide(); page.onPageShow();
  const duplicate = page.changeEnabled(saved, false);
  assert.deepEqual(disables, ['PARA']);
  page.onPageHide(); g.resolve('Local'); await Promise.all([pending, duplicate]); page.onPageShow();
  assert.deepEqual(values().map(value => value.enabled), [false, true]);
  assert.equal(ctx.restartArgs, undefined); assert.equal(page.configs[0].enabled, false); assert.equal(page.saving, false);
});
test('removal requires confirmation, unloads only the selected vault, and preserves other configurations', async () => {
  const removed = []; const saved = config('PARA', true);
  const { page, ctx, values } = makePage({ editing: false, configs: [saved, config('other', true)],
    WebDavRuntime: { disable: async name => { removed.push(name); return ''; } } });
  page.confirmRemoval(saved); assert.equal(values().length, 2); assert.match(ctx.dialog.message, /文件会保留/);
  ctx.dialog.primaryButton.action(); await tick(); assert.deepEqual(removed, []);
  page.confirmRemoval(saved); ctx.dialog.secondaryButton.action(); await tick();
  assert.deepEqual(removed, ['PARA']); assert.deepEqual(values().map(value => value.vaultName), ['other']);
});
test('restoring bindings during credential loading does not lock the page', async () => {
  const g = gate(); const { page } = makePage({ WebDavCredentialStore: { load: () => g.promise } });
  const pending = page.loadCredential(); page.edited();
  g.resolve({ user: 'loaded', pwd: 'loaded-secret' }); await pending;
  assert.equal(page.user, 'loaded'); assert.equal(page.pwd, 'loaded-secret');
  assert.equal(page.credentialLoading, false); assert.equal(page.loadFailed, false);
});
test('a real intervening edit is preserved and page remains usable', async () => {
  const g = gate(); const { page } = makePage({ WebDavCredentialStore: { load: () => g.promise } });
  const pending = page.loadCredential(); page.editEpoch++; page.user = 'typed';
  g.resolve({ user: 'old', pwd: 'old' }); await pending;
  assert.equal(page.user, 'typed'); assert.equal(page.pwd, 'secret');
  assert.equal(page.credentialLoading, false); assert.equal(page.loadFailed, false);
});
test('return from hidden page cannot apply stale credentials and can reload', async () => {
  const g = gate(); let loads = 0;
  const { page } = makePage({ WebDavCredentialStore: { load: () => ++loads === 1 ? g.promise : Promise.resolve({ user: 'fresh', pwd: 'fresh' }) } });
  const pending = page.loadCredential(); page.onPageHide(); g.resolve({ user: 'old', pwd: 'old' }); await pending;
  assert.equal(page.user, 'user'); page.onPageShow(); await tick();
  assert.equal(page.user, 'fresh'); assert.equal(page.credentialLoading, false);
});
test('credential errors have a working retry', async () => {
  let loads = 0;
  const { page } = makePage({ WebDavCredentialStore: { load: async () => { if (++loads === 1) throw Error('private'); return { user: 'retry', pwd: 'ok' }; } } });
  await page.loadCredential(); assert.equal(page.loadFailed, true); assert.equal(page.credentialLoading, false);
  await page.loadCredential(); assert.equal(page.loadFailed, false); assert.equal(page.user, 'retry');
});
test('URL final directory decodes automatically, including legacy saved URLs', () => {
  assert.equal(WebDavSettings.vaultNameFromUrl('https://example.com/dav/%E7%AC%94%E8%AE%B0///'), '笔记');
  assert.equal(WebDavSettings.vaultNameFromUrl('https://example.com/old-library'), 'old-library');
  for (const url of ['https://example.com/', 'https://user:pass@example.com/dav', 'https://example.com/dav?secret=1', 'https://example.com/%2Fbad', 'https://example.com/%00', 'https://example.com/.hidden', 'https://example.com/%ZZ']) {
    assert.throws(() => WebDavSettings.vaultNameFromUrl(url), undefined, url);
  }
});
test('nonmembers cannot test or save, even if UI state was stale', async () => {
  let requests = 0; let writes = 0;
  const { page } = makePage({ VipService: { isVip: () => false },
    WebDavProbe: { test: async () => { requests++; }, checkUsage: async () => { requests++; } },
    WebDavCredentialStore: { save: async () => { writes++; } } });
  page.vip = true; await page.testConnection(); await page.save();
  assert.equal(requests, 0); assert.equal(writes, 0); assert.match(page.message, /会员/);
});
test('saving always tests current credentials; failed test writes nothing', async () => {
  let captured;
  const { page, ctx, values } = makePage({ WebDavProbe: { test: async (...args) => { captured = args; return { ok: false, message: 'denied' }; } },
    WebDavCredentialStore: { save: async () => assert.fail('failed probes must not write credentials') } });
  page.testPassed = true; page.pwd = 'new-password'; await page.save();
  assert.deepEqual(captured, ['https://example.com/dav/notes', 'user', 'new-password']);
  assert.equal(values()[0].url, config().url); assert.equal(page.saving, false); assert.equal(page.message, 'denied');
  assert.equal(ctx.dialog, undefined);
});
test('successful save derives name and needs no restart before local service starts', async () => {
  let probes = 0;
  const { page, ctx, values } = makePage({ configs: [], WebDavProbe: { test: async () => { probes++; return { ok: true, message: 'ok' }; } } });
  page.url = 'https://example.com/dav/%E7%AC%94%E8%AE%B0/'; await page.save();
  assert.equal(probes, 1); assert.equal(values()[0].vaultName, '笔记'); assert.equal(values()[0].url.endsWith('/'), false);
  assert.equal(ctx.restartArgs, undefined); assert.match(page.listMessage, /已保存/); assert.equal(page.saving, false);
});
test('restart is based on the running connection rather than merely saving settings', () => {
  const value = config('notes', true);
  runtimeValues.clear();
  assert.equal(WebDavSettings.needsRestart(value), false);
  runtimeValues.set('webDavRuntimeStarted', true);
  runtimeValues.set('webDavRuntimeKey', '');
  assert.equal(WebDavSettings.needsRestart({ ...value, enabled: false }), false);
  assert.equal(WebDavSettings.needsRestart(value), true);
  runtimeValues.set('webDavRuntimeKey', WebDavSettings.connectionKey(value));
  assert.equal(WebDavSettings.needsRestart(value), false);
  for (const changed of [{ credentialId: 'new' }, { url: 'https://example.com/dav/other' }]) {
    assert.equal(WebDavSettings.needsRestart({ ...value, ...changed }), true);
  }
  runtimeValues.clear();
});
test('editing preserves latest enabled and auto-open state, unloads the previous mount, and prompts rebind', async () => {
  const actions = [];
  const { page, ctx, storage, values, replace } = makePage({ configs: [{ ...config('PARA', true), autoOpenPending: true }, config('other', true)],
    WebDavRuntime: { disable: async name => { actions.push(['disable', name]); return ''; } } });
  storage.runtimeFingerprint = () => 'mounted';
  storage.needsRestart = () => true;
  const save = storage.save;
  storage.save = (context, value, previousName) => {
    actions.push(['save', previousName]); return save(context, value, previousName);
  };
  replace([{ ...values()[0], autoOpenPending: false }, values()[1]]);
  page.customName = 'renamed'; await page.save();
  assert.deepEqual(actions, [['disable', 'PARA'], ['save', 'PARA']]);
  assert.deepEqual(values().map(value => value.vaultName), ['renamed', 'other']);
  assert.equal(values()[0].enabled, true); assert.equal(values()[0].autoOpenPending, false);
  assert.equal(ctx.restartArgs, undefined); assert.match(page.listMessage, /重启/);
  assert.match(ctx.dialog.message, /重新选择笔记库/);
});
test('a credential-only change keeps the old identity until unloading has been confirmed', async () => {
  const saved = config('PARA', true);
  const disables = [];
  const { page, ctx, storage, values } = makePage({ editing: false, configs: [saved] });
  page.openEditor(saved); await tick();
  page.pwd = 'new password'; storage.runtimeFingerprint = () => 'mounted';
  ctx.WebDavRuntime.disable = async name => { disables.push(name); throw Error('unconfirmed'); };
  await page.save();
  assert.deepEqual(disables, ['PARA']); assert.deepEqual(values(), [saved]);
  assert.match(page.message, /旧连接卸载未确认/); assert.equal(ctx.dialog, undefined);
  ctx.WebDavRuntime.disable = async () => '';
  await page.save();
  assert.equal(values()[0].url, saved.url); assert.equal(values()[0].vaultName, saved.vaultName);
  assert.notEqual(values()[0].credentialId, saved.credentialId); assert.match(ctx.dialog.message, /重新选择笔记库/);
});
test('a custom name permits the same URL directory suffix and rejects duplicates and unsafe names', async () => {
  const saved = config('PARA', true);
  const { page, values } = makePage({ editing: false, configs: [saved] });
  page.openEditor(); Object.assign(page, { url: 'https://another.test/dav/PARA', user: 'user', pwd: 'secret' });
  await page.save(); assert.match(page.message, /已有名为/);
  for (const name of ['.hidden', 'a/b', 'a\\b', ' trailing ', 'a\x00b', 'x'.repeat(256)]) {
    page.customName = name; await page.save(); assert.match(page.message, /库名不能/);
  }
  assert.equal(values().length, 1);
  page.customName = '异地库'; await page.save();
  assert.deepEqual(values().map(value => value.vaultName), ['PARA', '异地库']); assert.equal(values()[0].credentialId, 'id');
});
test('a competing configuration saved during a probe is preserved and no credentials are written', async () => {
  const g = gate();
  const { page, values, replace } = makePage({ configs: [], WebDavProbe: { test: () => g.promise },
    WebDavCredentialStore: { save: async () => assert.fail('stale addition must not write credentials') } });
  const pending = page.save(); replace([config('notes', true, 'newer')]);
  g.resolve({ ok: true, message: 'ok' }); await pending;
  assert.equal(values()[0].credentialId, 'newer'); assert.match(page.message, /已有名为/);
});
test('editing cannot replace a target changed while its old mount is unloading', async () => {
  const g = gate(); const begun = gate();
  const { page, values, replace, storage } = makePage({ WebDavRuntime: { disable: () => { begun.resolve(); return g.promise; } } });
  storage.runtimeFingerprint = () => 'mounted';
  const pending = page.save(); await begun.promise;
  replace([config('PARA', true, 'replacement')]); g.resolve(''); await pending;
  assert.equal(values()[0].credentialId, 'replacement'); assert.match(page.message, /连接已变更/);
});
test('hide or edit during validation prevents saving and stale results', async () => {
  for (const action of ['hide', 'edit']) {
    const g = gate(); let writes = 0;
    const { page, values } = makePage({ WebDavProbe: { test: () => g.promise },
      WebDavCredentialStore: { save: async () => { writes++; return true; } } });
    const pending = page.save(); if (action === 'hide') page.onPageHide(); else page.edited();
    g.resolve({ ok: true, message: 'ok' }); await pending;
    assert.equal(writes, 0); assert.equal(values()[0].url, config().url); page.onPageShow(); assert.equal(page.saving, false);
  }
});
test('membership expiry while request runs prevents writes', async () => {
  const g = gate(); let vip = true; let writes = 0;
  const { page, values } = makePage({ VipService: { isVip: () => vip }, WebDavProbe: { test: () => g.promise },
    WebDavCredentialStore: { save: async () => { writes++; return true; } } });
  const pending = page.save(); vip = false; g.resolve({ ok: true, message: 'ok' }); await pending;
  assert.equal(writes, 0); assert.equal(values()[0].url, config().url); assert.equal(page.saving, false);
});
test('hidden test cannot overwrite a fresh test after returning', async () => {
  const g = gate(); let count = 0;
  const { page } = makePage({ WebDavProbe: { checkUsage: () => ++count === 1 ? g.promise : Promise.resolve({ ok: true, message: 'fresh' }) } });
  const pending = page.testConnection(); page.onPageHide(); page.onPageShow(); await page.testConnection();
  g.resolve({ ok: false, message: 'stale' }); await pending;
  assert.equal(page.message, 'fresh'); assert.equal(page.testing, false); assert.equal(page.testPassed, true);
});
const probeCtx = {};
vm.createContext(probeCtx);
vm.runInContext(`class Probe { ${method('inspect', probe)} }; globalThis.inspect = Probe.prototype.inspect;`, probeCtx);
const collection = '<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/notes/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>';
test('only 207 with successful directory properties passes, never OPTIONS 200', () => {
  assert.equal(probeCtx.inspect(207, collection).ok, true);
  assert.equal(probeCtx.inspect(200, collection).ok, false);
  assert.equal(probeCtx.inspect(207, collection.replace('200 OK', '403 Forbidden')).ok, false);
  assert.equal(probeCtx.inspect(207, collection.replace('<d:collection/>', '')).ok, false);
  assert.equal(probeCtx.inspect(207, '<html>login password</html>').ok, false);
  assert.equal(probeCtx.inspect(207, '<!DOCTYPE foo>' + collection).ok, false);
  for (const code of [401, 403, 404, 405, 500]) { assert.equal(probeCtx.inspect(code, 'password-private').message.includes('password-private'), false); }
});
test('probe distinguishes rate limiting from ordinary service unavailability', () => {
  const blocked = probeCtx.inspect(503, '<error><code>BlockedTemporarily</code><message>Too many requests are received recently</message><detail>private response</detail></error>');
  assert.equal(blocked.ok, false);
  assert.match(blocked.message, /请求频率/);
  assert.doesNotMatch(blocked.message, /BlockedTemporarily|private response/);
  assert.match(probeCtx.inspect(429, '').message, /请求频率/);
  assert.match(probeCtx.inspect(503, '').message, /暂不可用/);
});
test('probe uses native HTTP with Basic auth, actual PROPFIND, Depth:0 and bounded lifetime', async () => {
  let options; let endpoint; let destroyed = 0; let sessionOptions;
  const ctx = { rcp: { Request: class { constructor(url, method, headers, content) { this.url = url; this.method = method; this.headers = headers; this.content = content; } }, createSession: configuration => { sessionOptions = configuration; return { fetch: async request => { endpoint = request.url; options = request; return { statusCode: 207, toString: () => collection }; }, close: () => { destroyed++; } }; } }, util: { Base64Helper: class { encodeToStringSync(value) { return Buffer.from(value).toString('base64'); } }, TextEncoder } };
  ctx.WebDavSettings = WebDavSettings;
  vm.createContext(ctx);
  vm.runInContext(`class Probe { ${method('inspect', probe)} ${method('test', probe)} }; globalThis.WebDavProbe = { inspect: Probe.prototype.inspect }; globalThis.run = Probe.prototype.test;`, ctx);
  const result = await ctx.run('https://example.com/dav/notes', '名字', 'secret');
  assert.equal(result.ok, true); assert.equal(options.method, 'PROPFIND'); assert.equal(options.headers.Depth, '0');
  assert.equal(options.headers.Authorization, 'Basic ' + Buffer.from('名字:secret').toString('base64'));
  assert.equal(endpoint, 'https://example.com/dav/notes/'); assert.equal(destroyed, 1);
  assert.ok(sessionOptions.requestConfiguration.transfer.timeout.connectMs > 0);
  assert.ok(sessionOptions.requestConfiguration.transfer.timeout.transferMs > 0);
});
test('probe timeout is clear and transport errors never expose secrets', async () => {
  for (const code of [2300028, 2300006]) {
    let destroyed = 0;
    const ctx = { rcp: { Request: class {}, createSession: () => ({ fetch: async () => { throw { code, message: 'https://user:secret@example.com private' }; }, close: () => { destroyed++; } }) }, util: { Base64Helper: class { encodeToStringSync() { return 'auth'; } }, TextEncoder } };
    ctx.WebDavSettings = WebDavSettings;
    vm.createContext(ctx);
    vm.runInContext(`class Probe { ${method('test', probe)} }; globalThis.run = Probe.prototype.test;`, ctx);
    const result = await ctx.run('https://example.com/dav', 'user', 'secret');
    assert.equal(result.ok, false); assert.doesNotMatch(result.message, /secret|private|example/);
    if (code === 2300028) { assert.match(result.message, /超时/); } assert.equal(destroyed, 1);
  }
});
test('page uses theme cards, an optional custom name, and common attributes only in Styles', () => {
  assert.match(source, /text: \$\$this\.customName/);
  assert.match(source, /RestartPrompt\.show/); assert.match(source, /系统最近任务/); assert.match(source, /pages\/VipPanelPage/);
  for (const style of source.matchAll(/@Styles\s+\w+\(\)\s*\{([\s\S]*?)\n  \}/g)) { assert.doesNotMatch(style[1], /\.fontColor|\.placeholderColor|\.type\(/); }
  assert.doesNotMatch(probe, /console\.|hilog\.|OPTIONS|X-HTTP-Method/);
});

test('settings page warns about a same-name local vault and carries the notes block', () => {
  assert.match(source, /private refreshClash\(\): void/);
  assert.match(source, /QuickCapture\.listVaults\(context\)/);
  assert.match(source, /本地已有同名笔记库「' \+ this\.clashName/);
  assert.match(source, /Text\('使用说明与风险提示'\)/);
  assert.match(source, /免费版每半小时最多 600 次请求/);
  assert.match(source, /测试会创建并清理一个临时文件/);
});
test('startup shows a dedicated dialog for a name clash', () => {
  const node = fs.readFileSync(path.join(root, 'pages/NodeTest.ets'), 'utf8');
  assert.match(node, /private showNameClashDialog\(reason: string\): void/);
  assert.match(node, /indexOf\('本地已有同名笔记库'\) >= 0/);
});

test('only the dedicated test button runs the write check', () => {
  assert.match(method('testConnection'), /WebDavProbe\.checkUsage/);
  assert.match(method('save'), /WebDavProbe\.test/);
  assert.doesNotMatch(method('save'), /checkUsage/);
});

test('saved settings show the confirmation dialog only after a successful save', async () => {
  const saved = makePage();
  await saved.page.save();
  assert.equal(saved.ctx.dialog.title, '设置已保存');
  assert.match(saved.ctx.dialog.message, /测试连接/);
  assert.equal(saved.ctx.dialog.confirm.value, '知道了');

  const failed = makePage({ WebDavProbe: { test: async () => ({ ok: false, message: 'denied' }) } });
  await failed.page.save();
  assert.equal(failed.ctx.dialog, undefined);
});

function usageProbe(reply) {
  const calls = [];
  const ctx = {
    WebDavSettings,
    cryptoFramework: { createRandom: () => ({ generateRandomSync: () => ({ data: Buffer.alloc(16, 7) }) }) },
    util: { Base64Helper: class { encodeToStringSync(v) { return Buffer.from(v).toString('base64'); } }, TextEncoder },
    rcp: { Request: class { constructor(url, method, headers) { Object.assign(this, { url, method, headers }); } },
      createSession: () => ({ close() {}, fetch: async req => {
        calls.push(req);
        const [statusCode, body = ''] = await reply(req);
        return { statusCode, headers: { ETag: '"test"' }, toString: () => body };
      } }) }
  };
  const code = probe.slice(probe.indexOf('export interface')).replace('export class WebDavProbe', 'class WebDavProbe');
  const run = vm.runInNewContext(stripTypeScriptTypes(code + '\nWebDavProbe.checkUsage'), ctx);
  return { calls, run: () => run('https://example.com/dav/notes', 'u', 'p') };
}

test('usage check verifies creation, modification and cleanup using a single generated path', async () => {
  let body;
  const f = usageProbe(req => {
    if (req.method === 'PROPFIND') return [207, collection];
    assert.match(req.url, /\/Vitreus-test-0707[0-9a-f]+\.md$/);
    assert.equal(req.configuration.transfer.autoRedirect, false);
    if (req.method === 'PUT') {
      assert.equal(req.headers[body === undefined ? 'If-None-Match' : 'If-Match'], body === undefined ? '*' : '"test"');
      body = req.content; return [201];
    }
    if (req.method === 'DELETE') { assert.equal(req.headers['If-Match'], '"test"'); body = undefined; return [204]; }
    return body === undefined ? [404] : [200, body];
  });
  const result = await f.run();
  assert.equal(result.ok, true);
  assert.match(result.message, /能读取和保存.*读取目录/);
  assert.match(result.message, /测试文件已清理/);
  assert.equal(body, undefined);
});

test('usage check reports read-only, stops on rate limit, and protects existing files', async () => {
  for (const [code, message] of [[403, /网盘拒绝保存/], [429, /请稍后再试/], [412, /未能确认/]]) {
    const f = usageProbe(req => req.method === 'PROPFIND' ? [207, collection] : [code]);
    const result = await f.run();
    assert.equal(result.ok, false);
    assert.match(result.message, message);
    assert.deepEqual(f.calls.map(req => req.method), ['PROPFIND', 'PUT']);
  }
});

test('usage check names the test file if cleanup fails and never deletes mismatched content', async () => {
  const f = usageProbe(req => req.method === 'PROPFIND' ? [207, collection] : req.method === 'PUT' ? [201] : [200, 'unrelated']);
  const result = await f.run();
  assert.equal(result.ok, false);
  assert.match(result.message, /未确认清理，请检查：Vitreus-test-[0-9a-f]+\.md/);
  assert.equal(f.calls.some(req => req.method === 'DELETE'), false);
});

test('WebDAV request URLs encode Chinese directories once and keep encoded ones as they are', () => {
  const u = WebDavSettings.requestUrl;
  assert.equal(u('https://dav.example.com/dav/我的笔记'), 'https://dav.example.com/dav/%E6%88%91%E7%9A%84%E7%AC%94%E8%AE%B0');
  assert.equal(u('https://dav.example.com/dav/%E6%88%91%E7%9A%84%E7%AC%94%E8%AE%B0'), 'https://dav.example.com/dav/%E6%88%91%E7%9A%84%E7%AC%94%E8%AE%B0');
  assert.equal(u('https://dav.example.com/dav/%e6%88%91 笔记'), 'https://dav.example.com/dav/%E6%88%91%20%E7%AC%94%E8%AE%B0');
  assert.equal(u('https://dav.example.com/dav/100%'), 'https://dav.example.com/dav/100%25');
  assert.equal(u('http://192.168.0.24:5005/PARA'), 'http://192.168.0.24:5005/PARA');
  assert.equal(u('https://dav.example.com'), 'https://dav.example.com');
  // Both spellings of the same directory resolve to the same vault name.
  assert.equal(WebDavSettings.vaultNameFromUrl('https://d.example/dav/我的笔记'), WebDavSettings.vaultNameFromUrl(u('https://d.example/dav/我的笔记')));
});

test('probe sends a Chinese WebDAV address encoded', async () => {
  let endpoint;
  const ctx = { WebDavSettings, rcp: { Request: class { constructor(url) { this.url = url; } }, createSession: () => ({ fetch: async r => { endpoint = r.url; return { statusCode: 207, toString: () => '' }; }, close() {} }) },
    util: { Base64Helper: class { encodeToStringSync(v) { return Buffer.from(v).toString('base64'); } }, TextEncoder } };
  vm.createContext(ctx);
  vm.runInContext(`class Probe { ${method('inspect', probe)} ${method('test', probe)} }; globalThis.WebDavProbe = { inspect: Probe.prototype.inspect }; globalThis.run = Probe.prototype.test;`, ctx);
  await ctx.run('https://dav.example.com/dav/我的笔记', 'u', 'p');
  assert.equal(endpoint, 'https://dav.example.com/dav/%E6%88%91%E7%9A%84%E7%AC%94%E8%AE%B0/');
});
