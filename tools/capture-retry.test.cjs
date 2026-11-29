// Production Service + Engine + DAV/native requesters; only SDK, settings and transport are fixtures.
// No network requests, user settings or disk writes are performed.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { createHash } = require('node:crypto');
const { stripTypeScriptTypes } = require('node:module');
const root = path.join(__dirname, '../entry/src/main/ets/common');

function fixture(native = false, disk = new Map(), remoteFiles = new Map()) {
  const files = remoteFiles, calls = [], diskWrites = [];
  const handles = new Map(); let nextHandle = 0;
  const intents = new Map();
  let config = { enabled: true, vaultName: 'PARA', credentialId: 'abc', url: 'https://dav.example/dav/PARA' };
  let templates = { version: 1, quickNotePath: '', quickNoteHeading: '', clipPath: '' };
  let server = 'https://ignis.example', member = true, version = 1, dropPath, beforeCredential;
  let clipFetches = 0, failDiskStage, deniedPath;
  const collection = '<d:multistatus xmlns:d="DAV:"><d:response><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>';
  const response = (statusCode, body = '', headers = {}) => ({ statusCode, headers, toString: () => body });
  const json = (status, data) => response(status, JSON.stringify(data), { 'content-type': 'application/json' });
  const fileKey = (base, name) => base + '/' + name;
  function put(key, content) {
    files.set(key, { body: content, etag: '"v' + version++ + '"' });
    if (dropPath && key.endsWith('/' + dropPath)) { dropPath = undefined; throw Error('response lost after commit'); }
  }
  const sandbox = {
    console, URL, TextEncoder,
    AppStorage: { get: key => key === 'serverUrl' ? (native ? server : '') : undefined },
    fs: {
      OpenMode: { READ_WRITE: 1, CREATE: 2, TRUNC: 4 },
      accessSync: p => disk.has(p), readTextSync: p => disk.get(p),
      openSync: p => { diskWrites.push(p); const fd = ++nextHandle; handles.set(fd, p); disk.set(p, ''); return { fd }; },
      writeSync: (fd, value) => { if (failDiskStage && JSON.parse(value).stage === failDiskStage) throw Error('disk full'); disk.set(handles.get(fd), value); }, closeSync: fd => handles.delete(fd),
      renameSync: (from, to) => { disk.set(to, disk.get(from)); disk.delete(from); }
    },
    hilog: {},
    cryptoFramework: { createMd: () => {
      const hash = createHash('sha256');
      return { updateSync: ({data}) => hash.update(data), digestSync: () => ({data: hash.digest()}) };
    } },
    url: { URL },
    util: { TextEncoder: class extends TextEncoder { encodeInto(value) { return this.encode(value); } },
      Base64Helper: class { encodeToStringSync(v) { return Buffer.from(v).toString('base64'); } } },
    webview: { WebCookieManager: { fetchCookie: async () => '' } },
    RemoteServerSettings: { restore() {} },
    RemoteCredentialStore: { load: async () => undefined },
    WebDavCredentialStore: { load: async () => { if (beforeCredential) { const fn = beforeCredential; beforeCredential = undefined; fn(); } return { user: 'fixture', pwd: 'secret' }; } },
    VipService: { isVip: () => member },
    CapturePathSettings: { load: () => ({ ...templates }) },
    WebClip: {
      pickUrl: text => text.startsWith('https://') ? text : '', skipped: () => ({ ok: false }),
      fetch: async () => { clipFetches++; return { ok: true, title: 'Fixture article', body: 'Captured body', metadata: { site: 'fixture', author: '', published: '', description: '', canonical: '' } }; }
    },
    rcp: {
      Request: class { constructor(target, method, headers) { Object.assign(this, { url: target, method, headers }); } },
      createSession: () => ({ close() {}, fetch: async req => {
        calls.push(req);
        const target = new URL(req.url);
        if (target.pathname.startsWith('/api/')) {
          if (target.pathname === '/api/version') return json(200, { version: 'fixture' });
          if (target.pathname === '/api/vault/list') return json(200, [{ id: 'remote', name: 'Remote' }]);
          if (req.method === 'GET') {
            const requestedPath = target.searchParams.get('path');
            if (requestedPath === deniedPath) return json(403, { code: 'EACCES' });
            const value = files.get(fileKey(target.origin, requestedPath));
            return value ? response(200, value.body, { 'content-type': 'text/plain' }) : json(404, { code: 'ENOENT' });
          }
          const value = JSON.parse(req.content);
          if (target.pathname.endsWith('/mkdir')) return json(200, { ok: true });
          const key = fileKey(target.origin, value.path);
          if (value.path === deniedPath) return json(403, { code: 'EACCES' });
          put(key, target.pathname.endsWith('/appendFile') ? files.get(key).body + value.content : value.content);
          return json(200, { ok: true });
        }
        if (req.method === 'PROPFIND') return response(207, collection, { 'content-type': 'application/xml' });
        if (req.method === 'MKCOL') return response(201);
        const key = decodeURIComponent(req.url), value = files.get(key);
        if (req.method === 'GET') {
          if (deniedPath && key.endsWith('/' + deniedPath)) return response(403);
          return value ? response(200, value.body, { etag: value.etag, 'content-type': 'text/markdown' }) : response(404);
        }
        if (req.headers['If-None-Match'] === '*' && value) return response(412);
        if (req.headers['If-Match'] && (!value || req.headers['If-Match'] !== value.etag)) return response(412);
        if (req.method === 'PUT') {
          if (deniedPath && key.endsWith('/' + deniedPath)) return response(403);
          put(key, req.content); return response(201);
        }
        throw Error('unexpected request ' + req.method);
      } })
    }
  };
  vm.createContext(sandbox);
  for (const [name, expose] of [
    ['CapturePathTemplate', 'CapturePathTemplate'], ['QuickCapture', 'QuickCapture'],
    ['WebDavSettings', 'WebDavSettings'], ['RemoteCapture', 'RemoteCapture,RemoteCaptureEngine'],
    ['WebDavProbe', 'WebDavProbe'], ['WebDavCaptureHttp', 'createWebDavCaptureRequester'],
    ['RemoteCaptureHttp', 'createNativeRemoteRequester'], ['RemoteCaptureService', 'RemoteCaptureService']
  ]) {
    const source = fs.readFileSync(path.join(root, name + '.ets'), 'utf8')
      .replace(/^import .*;\n/gm, '').replace(/export (class|function|interface|type)/g, '$1');
    vm.runInContext('(function(){' + stripTypeScriptTypes(source) + ';Object.assign(globalThis,{' + expose + '});})();', sandbox);
  }
  sandbox.WebDavSettings.listFromDir = () => [{ ...config }];
  const context = { filesDir: '/fixture' };
  const newIntent = () => sandbox.RemoteCapture.newIntent();
  const capture = (text, kind = 'quick', options = {}) => {
    // Caller fixture owns intent identity, just as the production pages do.
    const label = options.intent ?? text;
    if (!intents.has(label)) intents.set(label, newIntent());
    const vault = native ? { id: 'remote', name: 'stale page name' } : { id: 'webdav:abc', name: 'stale page name',
      webDavVault: config.vaultName, webDavFingerprint: sandbox.WebDavSettings.fingerprint(config) };
    return sandbox.RemoteCaptureService.capture(context, text,
      options.isTask ?? false, options.addTime ?? true, kind,
      options.vault ?? vault, intents.get(label), undefined, options.rules);
  };
  return {
    capture, files, calls, diskWrites, disk, intents, newIntent, sandbox,
    failDisk: stage => { failDiskStage = stage; },
    restart: () => { const next = fixture(native, disk, files); for (const [k, v] of intents) next.intents.set(k, v); return next; }, config: () => config, templates: () => templates,
    setConfig: c => { config = c; }, setTemplates: t => { templates = t; }, setServer: s => { server = s; },
    setMember: m => { member = m; }, onCredential: fn => { beforeCredential = fn; },
    drop: p => { dropPath = p; }, deny: p => { deniedPath = p; }, fetches: () => clipFetches,
    key: p => fileKey(native ? server : config.url, p),
    writes: () => calls.filter(c => c.method === 'PUT' || c.method === 'POST' && !c.url.endsWith('/mkdir')).length
  };
}

test('upgrading an uncertain capture preserves the old prepared write and does not append again', async () => {
  for (const kind of ['quick', 'clip']) {
    const f = fixture(true);
    const old = { ...f.templates(), quickNotePath: 'Inbox.md', quickNoteHeading: '' };
    delete old.clipRecordPath;
    delete old.clipRecordHeading;
    f.setTemplates(old);
    const text = kind === 'quick' ? 'before upgrade' : 'https://example.test/article';
    f.drop('Inbox.md');
    await assert.rejects(f.capture(text, kind), /未知/);
    const writes = f.writes();
    const afterUpgrade = f.restart();
    afterUpgrade.setTemplates({ ...old, clipRecordPath: old.quickNotePath, clipRecordHeading: old.quickNoteHeading });
    const recovered = await afterUpgrade.capture(text, kind);
    assert.equal(recovered.stage, 'done');
    assert.equal(afterUpgrade.writes(), 0);
    assert.ok(writes > 0);
  }
});

for (const native of [false, true]) {
  test(`${native ? 'Ignis' : 'WebDAV'} Service retry confirms lost index response without another mutation; successful same input is a new submission`, async () => {
    const f = fixture(native);
    await f.capture('seed'); // exercise append to an existing note, not just initial create
    f.drop('Inbox.md');
    await assert.rejects(f.capture('once'), /未知/);
    const writes = f.writes();
    const recovered = await f.capture('once');
    assert.equal(recovered.stage, 'done'); assert.equal(f.writes(), writes);
    assert.equal(f.files.get(f.key('Inbox.md')).body.split('once').length - 1, 1);
    const next = await f.capture('once', 'quick', { intent: 'new once' });
    assert.notEqual(next.id, recovered.id);
    assert.equal(f.files.get(f.key('Inbox.md')).body.split('once').length - 1, 2);
    assert.ok(f.diskWrites.length > 0);
    assert.ok([...f.disk.keys()].every(p => !p.includes('remote-capture-pending')));
  });
}

test('legacy clipping rules are preserved on save and explicit blanks stay independent', () => {
  const f = fixture();
  const ctx = { filesDir: '/fixture' };
  const filename = ctx.filesDir + '/capture-path-templates.json';
  const legacy = { version: 1, quickNotePath: 'Old.md', quickNoteHeading: '## Old', clipPath: 'Articles/Test.md' };
  f.disk.set(filename, JSON.stringify(legacy));
  const source = fs.readFileSync(path.join(root, 'CapturePathSettings.ets'), 'utf8')
    .replace(/^import .*;\n/gm, '').replace('export class ', 'class ');
  const settings = vm.runInContext(stripTypeScriptTypes(source) + ';CapturePathSettings;', f.sandbox);
  const loaded = settings.load(ctx);
  assert.equal(loaded.clipRecordPath, 'Old.md');
  assert.equal(loaded.clipRecordHeading, '## Old');
  assert.equal(settings.save(ctx, { ...legacy, quickNotePath: 'New.md' }), true);
  assert.equal(settings.load(ctx).clipRecordPath, 'Old.md');
  assert.equal(settings.save(ctx, { ...settings.load(ctx), clipRecordPath: '', clipRecordHeading: '' }), true);
  const reset = settings.load(ctx);
  assert.equal(reset.clipRecordPath, '');
  assert.equal(reset.clipRecordHeading, '');
  assert.equal(reset.quickNotePath, 'New.md');
});

test('local clipping and quick capture resolve independent destinations', () => {
  const f = fixture();
  const ctx = { filesDir: '/fixture' };
  f.setTemplates({ ...f.templates(), quickNotePath: 'Quick.md', quickNoteHeading: '## Quick',
    clipRecordPath: 'Records/{{今天}}.md', clipRecordHeading: '## Links', clipPath: 'Articles/{{站点}}.md' });
  const at = new Date(2026, 10, 19, 13).getTime();
  const clip = f.sandbox.QuickCapture.createClipCaptureContextAt(ctx, 'Test', 'https://example.com', {site:'example.com'}, at, '/vault/demo');
  assert.equal(clip.quickPath, 'Records/2026-11-19.md');
  assert.equal(clip.quickHeading, '## Links');
  assert.equal(clip.clipPath, 'Articles/example.com.md');
  const quick = f.sandbox.QuickCapture.createQuickCaptureContextAt(ctx, 'Test', at, undefined, '/vault/demo');
  assert.equal(quick.quickPath, 'Quick.md');
  assert.equal(quick.quickHeading, '## Quick');
});

test('local clipping skips a filename suffix reserved for the record', () => {
  const f = fixture();
  f.sandbox.hilog.info = () => {};
  f.sandbox.QuickCapture.ensureDir = () => true;
  f.disk.set('/vault/demo/Articles/Test.md', 'existing article');
  const capture = { vault: '/vault/demo', capturedAt: Date.now(), clipPath: 'Articles/Test.md',
    quickPath: 'Articles/Test (2).md' };
  const title = f.sandbox.QuickCapture.saveClipWithContext(capture, 'Test', 'https://example.com', 'body');
  assert.equal(title, 'Articles/Test (3)');
  assert.equal(f.disk.has('/vault/demo/Articles/Test (2).md'), false);
  assert.equal(f.disk.get('/vault/demo/Articles/Test.md'), 'existing article');
});

for (const native of [false, true]) {
  test(`${native ? 'Ignis' : 'WebDAV'} clipping skips a filename suffix reserved for the record`, async () => {
    const f = fixture(native);
    f.setTemplates({ ...f.templates(), clipRecordPath: 'Articles/Test (2).md', clipPath: 'Articles/Test.md' });
    f.files.set(f.key('Articles/Test.md'), { body: 'existing article', etag: '"original"' });
    const clip = await f.capture('https://example.com/post', 'share');
    assert.equal(clip.clipPath, 'Articles/Test (3).md');
    assert.equal(clip.quickPath, 'Articles/Test (2).md');
    assert.match(f.files.get(f.key(clip.quickPath)).body, /\[\[Articles\/Test \(3\)\]\]/);
    assert.equal(f.files.get(f.key('Articles/Test.md')).body, 'existing article');
  });

  test(`${native ? 'Ignis' : 'WebDAV'} clipping writes a link independently of quick notes`, async () => {
    const f = fixture(native);
    f.setTemplates({ ...f.templates(), quickNotePath: 'Quick.md', quickNoteHeading: '## Quick',
      clipRecordPath: 'Records.md', clipRecordHeading: '## Links', clipPath: 'Articles/Test.md' });
    const clip = await f.capture('https://example.com/post', 'share');
    assert.equal(clip.quickPath, 'Records.md');
    assert.match(f.files.get(f.key('Records.md')).body, /## Links[\s\S]*\[\[Articles\/Test\]\]/);
    assert.match(f.files.get(f.key('Articles/Test.md')).body, /Captured body/);
    const text = await f.capture('shared plain text', 'share');
    assert.equal(text.quickPath, 'Quick.md');
    assert.match(f.files.get(f.key('Quick.md')).body, /## Quick[\s\S]*shared plain text/);
  });

  test(`${native ? 'Ignis' : 'WebDAV'} quick card keeps the configured target when writes fail`, async () => {
    const f = fixture(native);
    const rules = { ...f.templates(), quickNotePath: 'Cards/Target.md' };
    f.deny('Cards/Target.md');
    await assert.rejects(f.capture('written to target', 'quick', { rules }));
    assert.equal(f.files.has(f.key('Inbox.md')), false);
    f.deny(undefined);
    const op = await f.capture('written to target', 'quick', { rules });
    assert.equal(op.quickPath, 'Cards/Target.md');
    assert.match(f.files.get(f.key(op.quickPath)).body, /written to target/);
  });

  test(`${native ? 'Ignis' : 'WebDAV'} quick card rejects invalid expansion before any content write`, async () => {
    const f = fixture(native);
    const rules = { ...f.templates(), quickNotePath: 'Cards/{{标题}}.md' };
    await assert.rejects(f.capture('###', 'quick', { rules }), /保存路径无法展开/);
    assert.equal(f.writes(), 0);
  });
}

test('clip PUT response lost: retry reuses original body/path/time, one clip and one index entry', async () => {
  const f = fixture(); f.setTemplates({ ...f.templates(), clipPath: 'Clips/article.md' });
  f.drop('Clips/article.md'); await assert.rejects(f.capture('https://article.example/a', 'share'), /未知/);
  const op = await f.capture('https://article.example/a', 'share');
  assert.equal(op.clipPath, 'Clips/article.md'); assert.equal(f.fetches(), 1);
  assert.equal(f.calls.filter(c => c.method === 'PUT' && c.url.endsWith('/Clips/article.md')).length, 1);
  assert.equal([...f.files.keys()].filter(k => k.includes('/Clips/')).length, 1);
  assert.equal(f.files.get(f.key('Inbox.md')).body.split('[[Clips/article]]').length - 1, 1);
});

test('confirmed clipping permits another deliberate submission of the same URL', async () => {
  const f = fixture(); f.setTemplates({ ...f.templates(), clipPath: 'Clips/article.md' });
  const first = await f.capture('https://article.example/a', 'share');
  const second = await f.capture('https://article.example/a', 'share', { intent: 'second share' });
  assert.notEqual(first.id, second.id); assert.equal(second.clipPath, 'Clips/article (2).md');
  assert.equal(f.fetches(), 2); assert.equal([...f.files.keys()].filter(k => k.includes('/Clips/')).length, 2);
});

test('clip index response lost: retry neither creates suffix clip nor appends another link', async () => {
  const f = fixture(); f.setTemplates({ ...f.templates(), clipPath: 'Clips/article.md' });
  f.drop('Inbox.md'); await assert.rejects(f.capture('https://article.example/a', 'share'), /未知/);
  const writes = f.writes(); await f.capture('https://article.example/a', 'share');
  assert.equal(f.writes(), writes); assert.equal(f.fetches(), 1);
  assert.equal([...f.files.keys()].filter(k => k.includes('/Clips/')).length, 1);
});

test('old unknown result does not block new input; changed remote content is never overwritten by old retry', async () => {
  const f = fixture(); f.drop('Inbox.md'); await assert.rejects(f.capture('old'), /未知/);
  await f.capture('different new');
  const before = f.files.get(f.key('Inbox.md')).body, writes = f.writes();
  await assert.rejects(f.capture('old'), /快照不一致/);
  assert.equal(f.writes(), writes); assert.equal(f.files.get(f.key('Inbox.md')).body, before);
});

test('same DAV credential alias with changed URL or vault name cannot reuse a failed target snapshot', async () => {
  const f = fixture(), original = { ...f.config() };
  f.drop('Inbox.md'); await assert.rejects(f.capture('same'), /未知/);
  const originalBody = f.files.get(f.key('Inbox.md')).body;
  f.setConfig({ ...original, url: 'https://dav.example/dav/OTHER', vaultName: 'OTHER' });
  await assert.rejects(f.capture('same'), /变更/);
  const other = await f.capture('same', 'quick', { intent: 'other config' }); assert.equal(other.stage, 'done');
  assert.equal(other.webDavKey.includes('OTHER'), true);
  f.setConfig(original); const writes = f.writes(); await f.capture('same');
  assert.equal(f.writes(), writes); assert.equal(f.files.get(f.key('Inbox.md')).body, originalBody);
});

test('path rule changes save to new rule; restoring old rule recovers old unknown operation', async () => {
  const f = fixture(), original = { ...f.templates() };
  f.drop('Inbox.md'); await assert.rejects(f.capture('same'), /未知/);
  f.setTemplates({ ...original, quickNotePath: 'New.md', quickNoteHeading: '## Notes' });
  await assert.rejects(f.capture('same'), /变更/);
  const next = await f.capture('same', 'quick', { intent: 'new rules' }); assert.equal(next.quickPath, 'New.md');
  assert.match(f.files.get(f.key('New.md')).body, /## Notes/);
  f.setTemplates(original); const writes = f.writes(); await f.capture('same'); assert.equal(f.writes(), writes);
});

test('DAV settings switched during credential await send no requests to either target', async () => {
  const f = fixture(); f.onCredential(() => f.setConfig({ ...f.config(), url: 'https://other.example/dav/PARA' }));
  await assert.rejects(f.capture('same'), /变更/); assert.equal(f.calls.length, 0);
});

test('Ignis server changes isolate failed captures and restoring server recovers original snapshot', async () => {
  const f = fixture(true); f.drop('Inbox.md'); await assert.rejects(f.capture('same'), /未知/);
  f.setServer('https://other.example'); await assert.rejects(f.capture('same'), /变更/);
  await f.capture('same', 'quick', { intent: 'other server' });
  f.setServer('https://ignis.example'); const writes = f.writes(); await f.capture('same'); assert.equal(f.writes(), writes);
});

for (const native of [false, true]) {
  test(`${native ? 'Ignis' : 'DAV'} cold module restart restores same intent and preserves A after B`, async () => {
    const f = fixture(native);
    f.drop('Inbox.md'); await assert.rejects(f.capture('A'), /未知/);
    const aPath = '/fixture/capture-retry-' + f.intents.get('A') + '.json';
    const aSnapshot = f.disk.get(aPath);
    const restarted = f.restart();
    const writes = restarted.writes();
    const a = await restarted.capture('A');
    assert.equal(a.id, f.intents.get('A')); assert.equal(restarted.writes(), writes);
    assert.equal(JSON.parse(restarted.disk.get(aPath)).after, '');
    // A second uncertain operation stays independent while a new submission proceeds.
    restarted.drop('Inbox.md'); await assert.rejects(restarted.capture('unconfirmed'), /未知/);
    const pendingPath = '/fixture/capture-retry-' + restarted.intents.get('unconfirmed') + '.json';
    const pending = restarted.disk.get(pendingPath);
    await restarted.capture('B');
    assert.equal(restarted.disk.get(pendingPath), pending);
    const again = restarted.restart(), before = again.files.get(again.key('Inbox.md')).body;
    await assert.rejects(again.capture('unconfirmed'), /快照不一致/);
    assert.equal(again.files.get(again.key('Inbox.md')).body, before);
    assert.equal(again.writes(), 0);
    assert.ok(aSnapshot.includes('indexUnknown'));
  });

  test(`${native ? 'Ignis' : 'DAV'} explicit fresh identity accepts same text after unknown result`, async () => {
    const f = fixture(native);
    f.drop('Inbox.md'); await assert.rejects(f.capture('identical'), /未知/);
    const oldId = f.intents.get('identical');
    const next = await f.capture('identical', 'quick', { intent: 'fresh event' });
    assert.notEqual(next.id, oldId);
    assert.equal(f.files.get(f.key('Inbox.md')).body.split('identical').length - 1, 2);
    assert.equal(JSON.parse(f.disk.get('/fixture/capture-retry-' + oldId + '.json')).stage, 'indexUnknown');
  });
}

test('operation snapshot write failure prevents all content writes', async () => {
  const f = fixture();
  f.failDisk('indexWriting');
  await assert.rejects(f.capture('bad'), /disk full/);
  const record = JSON.parse(f.disk.get('/fixture/capture-retry-' + f.intents.get('bad') + '.json'));
  assert.equal(record.stage, 'prepared');
  assert.equal(f.writes(), 0);
});

function pageMethods(pageName, names, sandbox) {
  const source = fs.readFileSync(path.join(root, '../pages/' + pageName + '.ets'), 'utf8');
  const methods = names.map(name => {
    let start = source.indexOf('  private ' + name + '(');
    if (start < 0) start = source.indexOf('  private async ' + name + '(');
    if (start < 0) start = source.indexOf('\n  ' + name + '(') + 1;
    assert.ok(start > 0, name);
    const end = source.indexOf('\n  }', start) + 4;
    return source.slice(start, end).replace('private ', '');
  }).join('\n');
  vm.createContext(sandbox);
  vm.runInContext(stripTypeScriptTypes('class Page {' + methods + '} globalThis.Page = Page;'), sandbox);
  return new sandbox.Page();
}

test('production QuickNote draft methods restore explicit identity/options/target across fresh page instance', () => {
  const disk = new Map(), handles = new Map(); let serial = 0;
  const sandbox = { fs: {
    OpenMode: { READ_WRITE: 1, CREATE: 2, TRUNC: 4 },
    accessSync: p => disk.has(p), readTextSync: p => disk.get(p),
    openSync: p => { const fd = ++serial; handles.set(fd, p); return { fd }; },
    writeSync: (fd, content) => disk.set(handles.get(fd), content), closeSync: fd => handles.delete(fd),
    renameSync: (a, b) => { disk.set(b, disk.get(a)); disk.delete(a); }
  } };
  const names = ['draftFile', 'saveDraft', 'loadDraft'];
  const page = pageMethods('QuickNote', names, sandbox), ctx = { filesDir: '/fixture' };
  Object.assign(page, { cardForm: '123', intentId: 'draft-A', isTask: true, addTime: false, remoteVaultId: 'webdav:abc', remoteMode: true, vaultPath: '/local/A' });
  page.saveDraft(ctx, 'same draft', true);
  const restored = new sandbox.Page();
  restored.cardForm = '456';
  assert.equal(restored.loadDraft(ctx), '');
  restored.cardForm = '123';
  assert.equal(restored.loadDraft(ctx), 'same draft');
  assert.equal(restored.intentId, 'draft-A'); assert.equal(restored.remoteVaultId, 'webdav:abc');
  assert.equal(restored.isTask, true); assert.equal(restored.addTime, false);
  assert.equal(restored.draftRemoteMode, true); assert.equal(restored.draftLocalPath, '/local/A');
  sandbox.fs.writeSync = () => { throw Error('disk full'); };
  assert.throws(() => restored.saveDraft(ctx, 'new', true), /尚未写入远程库/);
  assert.equal(JSON.parse(disk.get('/fixture/quick_note_draft-123.txt')).text, 'same draft');
});

test('legacy QuickNote draft moves to one card and failed migration leaves it available', () => {
  const ctx = { filesDir: '/fixture' };
  const legacy = '/fixture/quick_note_draft.txt';
  const existing = '/fixture/quick_note_draft-456.txt';
  const migrated = '/fixture/quick_note_draft-123.txt';
  const body = JSON.stringify({ version: 1, text: 'before upgrade', isTask: true, addTime: false,
    intentId: 'pending-draft', remoteVaultId: 'webdav:A' });
  const disk = new Map([[legacy, body], [existing, 'another draft']]);
  let failRename = true;
  const sandbox = { fs: {
    accessSync: p => disk.has(p), readTextSync: p => disk.get(p),
    renameSync: (from, to) => {
      if (failRename) { throw Error('disk error'); }
      assert.equal(from, legacy);
      assert.equal(to, migrated);
      assert.equal(disk.has(to), false);
      disk.set(to, disk.get(from));
      disk.delete(from);
    }
  } };
  const page = pageMethods('QuickNote', ['draftFile', 'loadDraft'], sandbox);
  const openAnother = form => Object.assign(new sandbox.Page(), { cardForm: form });
  assert.equal(openAnother('456').loadDraft(ctx), 'another draft');
  assert.equal(disk.get(legacy), body);
  page.cardForm = '123';
  assert.equal(page.loadDraft(ctx), '');
  assert.equal(disk.get(legacy), body);
  assert.equal(disk.has(migrated), false);
  failRename = false;
  assert.equal(page.loadDraft(ctx), 'before upgrade');
  assert.equal(page.intentId, 'pending-draft');
  assert.equal(page.remoteVaultId, 'webdav:A');
  assert.equal(page.isTask, true);
  assert.equal(page.addTime, false);
  assert.equal(disk.get(migrated), body);
  assert.equal(disk.has(legacy), false);
  assert.equal(openAnother('123').loadDraft(ctx), 'before upgrade');
  assert.equal(openAnother('789').loadDraft(ctx), '');
});

test('each quick card resolves its own path and template and falls back after membership expires', () => {
  let premium = true;
  const sandbox = {
    QuickCapture: { isPremiumFeature: () => premium },
    TemplaterCapture: { load: () => ({ template: 'Defaults/Quick.md' }) }
  };
  const a = pageMethods('QuickNote', ['cardRules', 'templateFor'], sandbox);
  const b = new sandbox.Page();
  a.cardConfig = { quickCustom: true, quickPath: 'Work/{{今天}}.md', quickHeading: '## Inbox', template: 'Work.md' };
  b.cardConfig = { quickCustom: true, quickPath: 'Home.md', quickHeading: '', template: '' };
  assert.equal(a.cardRules().quickNotePath, 'Work/{{今天}}.md');
  assert.equal(a.templateFor({}), 'Work.md');
  assert.equal(b.cardRules().quickNotePath, 'Home.md');
  assert.equal(b.templateFor({}), '');
  b.cardConfig.quickCustom = false;
  assert.equal(b.cardRules(), undefined);
  assert.equal(b.templateFor({}), 'Defaults/Quick.md');
  premium = false;
  assert.equal(a.cardRules(), undefined);
  assert.equal(a.templateFor({}), '');
  assert.equal(b.templateFor({}), '');
});

test('production ShareCapture retry preserves identity and consuming a new same-text share rotates identity', () => {
  let serial = 0;
  let receiving = 1;
  const sandbox = {
    RemoteCapture: { newIntent: () => 'intent-' + ++serial },
    AppStorage: { setOrCreate() {}, get: k => k === 'shareReceiving' ? receiving : { text: 'identical share' } }
  };
  const page = pageMethods('ShareCapture', ['consume', 'retry'], sandbox);
  Object.assign(page, { readyTick: 1, consumedTick: 0, clearTimers() {}, run() {}, payloadText: 'identical share' });
  page.consume(); const first = page.intentId;
  page.retry(); assert.equal(page.intentId, first);
  receiving = 2; page.readyTick = 2; page.consume(); assert.notEqual(page.intentId, first);
});

test('production QuickNote doSave retries with its draft identity and persists before requesting', async () => {
  const ids = [], events = [];
  const sandbox = { getContext: () => ({ filesDir: '/fixture' }), RemoteCapture: { loadOperation: () => undefined },
    QuickCapture: { isPremiumFeature: () => false }, RemoteCaptureService: {
    capture: async (...args) => { events.push('request'); ids.push(args[6]); throw Error('lost response'); }
  } };
  const page = pageMethods('QuickNote', ['doSave', 'selectedRemoteVault'], sandbox);
  Object.assign(page, { text: 'draft', intentId: 'draft-operation', remoteMode: true,
    remoteVaults: [{ id: 'v', name: 'vault' }], remoteVaultId: 'v',
    cardRules: () => undefined, saveDraft: () => events.push('draft') });
  await page.doSave(); await page.doSave();
  assert.deepEqual(ids, ['draft-operation', 'draft-operation']);
  assert.deepEqual(events, ['draft', 'request', 'draft', 'request']);
});


test('superseded QuickNote remote success preserves the replacement draft and window', async () => {
  let complete;
  const pending = new Promise(resolve => { complete = resolve; });
  const timers = new Map();
  let timerId = 0, leaves = 0, requests = 0, draft = '';
  const sandbox = {
    getContext: () => ({}), RemoteCapture: { loadOperation: () => undefined },
    QuickCapture: { isPremiumFeature: () => false },
    RemoteCaptureService: { capture: () => { requests++; return pending; } },
    Theme: { MS_SWAP: 200, MS_LEAVE: 200 }, Curve: {},
    setTimeout: fn => { timers.set(++timerId, fn); return timerId; }, clearTimeout: id => timers.delete(id),
    MiniWeb: { leaveAbility: () => leaves++ }, hapticLight() {}
  };
  const methods = ['doSave', 'selectedRemoteVault', 'showSaved', 'requestDismiss', 'leave', 'aboutToDisappear'];
  const page = pageMethods('QuickNote', methods, sandbox);
  const init = (instance, text) => Object.assign(instance, { text, remoteMode: true, remoteSeq: 0,
    tplGeneration: 0, pageGeneration: 0, closeTimer: -1, leaveTimer: -1, destinationRefreshTimer: -1,
    remoteVaults: [{ id: 'v', name: 'Vault' }], remoteVaultId: 'v', intentId: 'pending-draft',
    cardRules: () => undefined, saveDraft: (_, value) => { draft = value; },
    getUIContext: () => ({ animateTo: (_, fn) => fn() }) });
  init(page, 'old text');
  const save = page.doSave();
  page.aboutToDisappear();
  const replacement = init(new sandbox.Page(), 'new text');
  replacement.saveDraft({}, replacement.text);
  complete({ quickPath: 'Inbox.md' });
  await save;
  assert.equal(requests, 1);
  assert.equal(draft, 'new text');
  assert.equal(page.saved, undefined);
  assert.equal(timers.size, 0);

  replacement.requestDismiss();
  assert.equal(timers.size, 1);
  replacement.aboutToDisappear();
  for (const timer of timers.values()) { timer(); }
  assert.equal(leaves, 0);
});

test('local quick note shares one pinned save target between template and append', async () => {
  const capture = { vault: '/vault/A', quickPath: 'Cards/A.md' };
  const events = [];
  const sandbox = { getContext: () => ({}), QuickCapture: {
    prepareRoot: async () => true,
    listVaults: () => [{ path: '/vault/A' }],
    resolveVaultAsync: () => { throw Error('must not prompt for another vault'); },
    createQuickCaptureContextAt: (_, text, time, rules, vault) => {
      assert.equal(vault, '/vault/A'); return capture;
    },
    isPremiumFeature: () => true,
    appendInboxWithContext: (target, text, source, options, allowFallback) => {
      assert.equal(target, capture); assert.equal(allowFallback, false); events.push('append'); return '';
    }
  } };
  const page = pageMethods('QuickNote', ['doSave', 'selectedRemoteVault'], sandbox);
  Object.assign(page, { text: 'draft', remoteMode: false, vaultPath: '/vault/A',
    cardRules: () => ({}), formatOptions: () => ({}),
    templatePlan: (_, text, time, target) => { assert.equal(target, capture); return { path: target.quickPath }; },
    applyTemplate: async () => { page.vaultPath = '/vault/B'; events.push('template'); return ''; },
    showSaved: () => { throw Error('must not claim success'); } });
  await page.doSave();
  assert.deepEqual(events, ['template', 'append']);
  assert.equal(page.saving, false); assert.equal(page.text, 'draft');
  assert.match(page.saveError, /无法写入 Cards\/A\.md/);
});


test('restored local draft keeps its exact vault despite changes elsewhere', () => {
  const a = { path: '/first/A', name: 'A' }, b = { path: '/second/A', name: 'A' };
  let entries = [b, a];
  const sandbox = { QuickCapture: { listVaults: () => entries },
    AppStorage: { get: key => key === 'activeVaultPath' ? b.path : b.name } };
  const page = pageMethods('QuickNote', ['refreshVaults'], sandbox);
  page.draftLocalPath = a.path;
  page.refreshVaults({});
  assert.equal(page.vaultPath, a.path);
  entries = [b];
  page.refreshVaults({});
  assert.equal(page.vaultPath, '');
  assert.equal(page.draftLocalPath, a.path);
  assert.match(page.saveError, /请重新选择/);
});

test('restored remote draft requires explicit reselection when its vault disappears', async () => {
  const sandbox = { getContext: () => ({}), RemoteCaptureService: { restore() {}, list: async () => [{ id: 'B' }] } };
  const page = pageMethods('QuickNote', ['loadRemoteVaults', 'selectedRemoteVault'], sandbox);
  Object.assign(page, { remoteMode: true, remoteSeq: 0, remoteVaultId: 'A', prewarmRemoteTemplate() {} });
  await page.loadRemoteVaults();
  assert.equal(page.remoteVaultId, 'A');
  assert.match(page.saveError, /请重新选择/);
});

test('Templater ignores ready from the preceding document until its selected vault commits', async () => {
  const headlessUrl = vault => 'http://127.0.0.1:6791/?vault=' + vault + '&vtHeadless=templater-obsidian';
  const sandbox = { CaptureNode: { ensureRunning: async () => true },
    TemplaterCapture: { headlessUrl, readyProbe: () => 'window.ready()' }, TEMPLATE_READY_TIMEOUT_MS: 1000 };
  const page = pageMethods('QuickNote', ['templateScriptForVault', 'warmTemplater'], sandbox);
  let documentUrl = headlessUrl('A'), readyCalls = 0, polls = 0;
  Object.assign(page, { tplWarm: null, tplGeneration: 0, tplCtrl: { loadUrl: () => {} },
    evalJs: async script => { polls++; return vm.runInNewContext(script, { window: { location: { href: documentUrl },
      __vaultConfig: { id: documentUrl === headlessUrl('B') ? 'B' : 'A', remote: false },
      ready: () => { readyCalls++; return '1'; } } }); },
    sleep: async () => { documentUrl = headlessUrl('B'); } });
  assert.equal(await page.warmTemplater({}, 'B'), true);
  assert.equal(polls, 2);
  assert.equal(readyCalls, 1);
});

test('Templater refuses a same-name local vault for a WebDAV template', () => {
  const url = 'http://127.0.0.1:6791/?vault=PARA';
  const page = pageMethods('QuickNote', ['templateScriptForVault'], { TemplaterCapture: { headlessUrl: () => url } });
  const window = { location: { href: url }, __vaultConfig: { id: 'PARA', remote: false } };
  const script = page.templateScriptForVault('PARA', "'started'", true);
  assert.equal(vm.runInNewContext(script, { window }), '');
  window.__vaultConfig.remote = true;
  assert.equal(vm.runInNewContext(script, { window }), 'started');
});

test('Templater supersedes old asynchronous startup before it can navigate over current vault', async () => {
  const headlessUrl = vault => 'http://127.0.0.1:6791/?vault=' + vault;
  const startups = [], loads = [];
  const sandbox = { CaptureNode: { ensureRunning: () => new Promise(resolve => startups.push(resolve)) },
    TemplaterCapture: { headlessUrl, readyProbe: () => "'1'" }, TEMPLATE_READY_TIMEOUT_MS: 1000 };
  const page = pageMethods('QuickNote', ['templateScriptForVault', 'warmTemplater'], sandbox);
  Object.assign(page, { tplWarm: null, tplGeneration: 0, tplCtrl: { loadUrl: url => loads.push(url) },
    evalJs: async () => '1' });
  const earlier = page.warmTemplater({}, 'A');
  const selected = page.warmTemplater({}, 'B');
  startups[1](true);
  assert.equal(await selected, true);
  startups[0](true);
  assert.equal(await earlier, false);
  assert.deepEqual(loads, [headlessUrl('B')]);
});


test('ShareCapture holds the selected local vault through an asynchronous clip fetch', async () => {
  const first = { path: '/first/Same', name: 'Same' };
  const selected = { path: '/second/Same', name: 'Same' };
  let active = first.path, finishFetch;
  const clip = new Promise(resolve => { finishFetch = resolve; });
  const writes = [];
  const sandbox = {
    getContext: () => ({}), setTimeout: () => 1, WORK_TIMEOUT_MS: 30000,
    WebClip: { pickUrl: text => text, fetch: () => clip },
    QuickCapture: {
      listVaults: () => [first, selected], setActiveVaultPath: value => { active = value; },
      createClipCaptureContextAt: (_, title, url, metadata, at, pinned) => ({ vault: pinned ?? active }),
      saveClipWithContext: context => { writes.push(context.vault); return 'Clippings/Note.md'; },
      appendClipIndexWithContext: context => { writes.push(context.vault); return 'index'; }
    }
  };
  const page = pageMethods('ShareCapture', ['selectLocalVault', 'saveSelected', 'saveTo'], sandbox);
  let complete;
  const done = new Promise(resolve => { complete = resolve; });
  Object.assign(page, { localVaults: [first, selected], vaultOptions: [first.path, selected.path], pendingText: 'https://example.test/',
    phase: 'choosing', runSeq: 1, workTimer: -1, setPhase(phase) { this.phase = phase; }, succeed: complete });
  page.selectLocalVault(1);
  assert.equal(page.selectedVault, selected.path);
  await page.saveSelected();
  assert.equal(active, selected.path);
  active = first.path;
  finishFetch({ ok: true, title: 'Note', body: 'body' });
  assert.equal(await done, 'index');
  assert.deepEqual(writes, [selected.path, selected.path]);
});

for (const rejected of [false, true]) {
  test('ShareCapture ignores a stale undo ' + (rejected ? 'failure' : 'success') + ' after the next share', async () => {
    let settle;
    const oldUndo = new Promise((resolve, reject) => { settle = rejected ? () => reject(Error('lost response')) : resolve; });
    const sandbox = { getContext: () => ({}), RemoteCaptureService: { undo: () => oldUndo },
      RemoteCapture: { newIntent: () => 'new' },
      AppStorage: { setOrCreate() {}, get: k => k === 'shareReceiving' ? 2 : { text: 'next content' } } };
    const page = pageMethods('ShareCapture', ['undo', 'consume'], sandbox);
    Object.assign(page, { runSeq: 1, lastRemote: { id: 'old' }, holdOpen() {}, clearTimers() {},
      readyTick: 2, consumedTick: 1, run() { this.runSeq++; } });
    const pending = page.undo();
    assert.equal(page.undoing, true);
    page.consume();
    assert.equal(page.undoing, false);
    page.lastRemote = { id: 'new' };
    page.undoing = true;
    settle();
    await pending;
    assert.equal(page.undoing, true);
    assert.equal(page.undone, false);
    assert.equal(page.undoFailed, false);
  });
}


test('QuickNote and ShareCapture keep the selected WebDAV fingerprint when reloading the picker', async () => {
  const updated = { id: 'webdav:abc', name: 'Vault', webDavFingerprint: 'replacement' };
  const sandbox = { getContext: () => ({}), RemoteCaptureService: {
    restore() {}, list: async () => [updated], matchesSavedWebDavTarget: () => false
  } };
  const quick = pageMethods('QuickNote', ['loadRemoteVaults', 'selectedRemoteVault'], sandbox);
  Object.assign(quick, { remoteMode: true, remoteSeq: 0, remoteVaultId: updated.id,
    remoteVaultFingerprint: 'original', prewarmRemoteTemplate() {} });
  await quick.loadRemoteVaults();
  assert.equal(quick.remoteVaultFingerprint, 'original');
  assert.equal(quick.selectedRemoteVault(), undefined);
  assert.match(quick.saveError, /重新选择/);

  const share = pageMethods('ShareCapture', ['loadTargets', 'selectedRemoteName'], { ...sandbox });
  Object.assign(share, { remoteMode: true, targetSeq: 0, remoteVaultId: updated.id, remoteVaultFingerprint: 'original' });
  await share.loadTargets();
  assert.equal(share.remoteVaultFingerprint, 'original');
  assert.equal(share.selectedRemoteName(), '');
  assert.match(share.targetError, /重新选择/);
});
