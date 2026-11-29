const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { createHash } = require('node:crypto');
const { stripTypeScriptTypes } = require('node:module');
const root = path.join(__dirname, '../entry/src/main/ets');
const connectionKey = c => JSON.stringify([c.url, c.vaultName, c.credentialId]);
const fingerprint = c => createHash('sha256').update(connectionKey(c)).digest('hex');
const targetFor = c => ({ id: 'webdav:' + c.credentialId, name: c.vaultName + ' · WebDAV',
  webDavVault: c.vaultName, webDavFingerprint: fingerprint(c) });

function fixture(options = {}) {
  const state = new Map(); const calls = []; const operations = new Map(); let record;
  const checkIntentId = id => { if(typeof id !== 'string' || !/^[a-zA-Z0-9-]+$/.test(id)) throw Error('捕获操作身份无效'); };
  const persistOperation = (_,op) => {
    checkIntentId(op.id); record=JSON.parse(JSON.stringify(op));
    if(op.stage === 'done' || op.stage === 'undone') { record.text=''; record.before=''; record.after=''; record.clipBody=''; record.entry=''; }
    operations.set(op.id,record);
  };
  let config = { enabled: true, vaultName: 'PARA', credentialId: 'abc123', url: 'https://dav.example/dav/PARA' };
  let configs = [config];
  let member = true;
  const sandbox = {
    AppStorage: { get: k => state.get(k) },
    RemoteServerSettings: { restore() {}, load: () => options.server?.() },
    WebDavSettings: { list: () => configs, connectionKey, fingerprint,
      REBIND_MESSAGE: 'WebDAV 连接已变更，请重新选择笔记库',
      boundConfig: (_, vault, key) => configs.find(c => c.vaultName === vault && c.enabled && fingerprint(c) === key),
      matches: (_, vault, key) => configs.some(c => c.vaultName === vault && c.enabled && fingerprint(c) === key) },
    WebDavCredentialStore: { load: async () => { calls.push('credential'); if(options.onCredential) options.onCredential(); return {user:'fixture',pwd:'secret'}; } },
    RemoteCredentialStore: { load: async server => { await options.onNativeCredential?.(server); return undefined; } },
    OpenMarkdown: { decodeText: bytes => new TextDecoder().decode(bytes) },
    VipService: { isVip: () => member }, CapturePathSettings: { load: () => ({}) },
    RemoteCapture: {
      normalizeServer: x => { if(!x) throw Error('missing'); return x; },
      loadOperation: (_,id) => { checkIntentId(id); const op=operations.get(id); if(op && op.id !== id) throw Error('捕获操作身份不一致，停止保存'); return op === undefined ? undefined : JSON.parse(JSON.stringify(op)); },
      persistOperation,
    },
    createNativeRemoteRequester: server => async (method, route, body) => {
      calls.push([server, method, route, body]);
      await options.onNativeRequest?.(server, route);
      return { status: 200, body: 'ignis' };
    },
    createWebDavCaptureRequester: (c,u,p,id) => {
      calls.push(['dav',c.url,id]);
      return async (_, route) => {
        await options.onDavRequest?.(c, route);
        return { status:200, body:'dav', vault:{id, name:c.vaultName} };
      };
    },
    RemoteCaptureEngine: class {
      static asError(e) { return e instanceof Error ? e : new Error(String(e)); }
      static quickTitle(text) { return text; }
      static quickTarget(_, at, rules, premium, name) { return `${name}/Inbox.md`; }
      constructor(_,request) {this.request=request;}
      async listVaults() {
        const response=await this.request('GET','/api/vault/list','');
        return response.body === 'ignis' ? [{id:'shared-id',name:'Same vault'}] : [response.vault];
      }
      async fileExists(id, path) { await this.request('GET','/api/fs/readFile',path); return false; }
      async readText(id, path) {
        const response = await this.request('GET','/api/fs/readFile',path);
        return response.vault.name;
      }
      async uploadRootFile(id,name,content) {
        await this.request('POST','/api/fs/writeFile',JSON.stringify({id,name,content}));
        return name;
      }
      async prepare(op,target) { op.vault=target.id; op.stage='prepared'; persistOperation(undefined,op); }
      async save(op) { await this.request('POST','/api/fs/writeFile','{}'); op.stage='done'; persistOperation(undefined,op); calls.push('save'); }
      async undo() { calls.push('undo'); }
    },
  };
  const raw = fs.readFileSync(path.join(root,'common/RemoteCaptureService.ets'),'utf8').replace(/^import .*;\n/gm,'').replace('export class','class');
  vm.createContext(sandbox); vm.runInContext(stripTypeScriptTypes(raw)+';globalThis.service=RemoteCaptureService;',sandbox);
  return { service:sandbox.service, calls,state, setConfig:c=>{config=c; configs=[c];}, setConfigs:c=>{configs=c;}, config:()=>config, setMember:v=>{member=v;}, record:()=>record, setRecord:op=>{persistOperation(undefined,op);} };
}
test('cold share/quick capture can list enabled WebDAV without an Ignis URL or Node process',async()=>{
  const f=fixture(); const list=await f.service.list({});
  assert.equal(list.length,1); assert.equal(list[0].id,'webdav:abc123'); assert.match(list[0].name,/WebDAV/);
  assert.equal(f.calls.length,0, 'selection does not expose/load the credential');
});
test('share and quick saves use WebDAV identity and never select a same-name local vault',async()=>{
  for(const kind of ['quick','share']) { const f=fixture(); const op=await f.service.capture({},'fixture content',false,true,kind,targetFor(f.config()),'capture-intent');
    assert.equal(op.id,'capture-intent'); assert.equal(op.stage,'done'); assert.equal(op.vault,'webdav:abc123'); assert.equal(op.serverURL,'https://webdav-abc123.capture.invalid');
    assert.deepEqual(f.calls.filter(Array.isArray),[['dav','https://dav.example/dav/PARA','webdav:abc123']]);
    assert.equal(JSON.stringify(op).includes('secret'),false);
  }
});
test('expired membership or disabled configuration blocks WebDAV capture',async()=>{
  const expired=fixture(); expired.setMember(false); await assert.rejects(expired.service.list({}),/会员/);
  await assert.rejects(expired.service.capture({},'x',false,true,'quick',targetFor(expired.config()),'capture-intent'),/会员/);
  const disabled=fixture(); disabled.setConfig({...disabled.config(),enabled:false});
  await assert.rejects(disabled.service.capture({},'x',false,true,'share',targetFor(disabled.config()),'capture-intent'),/停用/);
});
test('configuration changed while loading credentials prevents any WebDAV request',async()=>{
  let f; f=fixture({onCredential:()=>f.setConfig({...f.config(),url:'https://changed.example/dav'})});
  await assert.rejects(f.service.capture({},'x',false,true,'quick',targetFor(f.config()),'capture-intent'),/变更/);
  assert.equal(f.calls.some(Array.isArray),false);
});
test('changed WebDAV URL cannot redirect undo to another server with the same credential alias',async()=>{
  const f=fixture();const op=await f.service.capture({},'x',false,true,'quick',targetFor(f.config()),'capture-intent');
  f.setConfig({...f.config(),url:'https://other.example/dav/PARA'});
  await assert.rejects(f.service.undo({},op),/变更/);assert.equal(f.calls.includes('undo'),false);
});
test('a failed old share or quick note never blocks the next capture',async()=>{
 for(const kind of ['share','quick']) {
  const f=fixture();const old=await f.service.capture({},'old content',false,true,kind,targetFor(f.config()),'capture-intent');
  old.stage='indexUnknown';f.setRecord(old);
  const next=await f.service.capture({},'new content',false,true,kind,targetFor(f.config()),'next-capture-intent');
  assert.notEqual(next.id,old.id);assert.equal(next.text,'new content');assert.equal(next.stage,'done');
 }
});
test('failed capture does not persist a blocking pending operation',async()=>{
 let f;f=fixture({onCredential:()=>f.setConfig({...f.config(),enabled:false})});
 await assert.rejects(f.service.capture({},'original',false,true,'quick',targetFor(f.config()),'capture-intent'));
 assert.equal(f.record(),undefined);
});
const ORIGINAL_SERVER = 'https://original.example';
const REPLACEMENT_SERVER = 'https://replacement.example';
const MARKDOWN = new TextEncoder().encode('private note');

for (const switchAt of ['picker listing', 'before confirm', 'credential load', 'vault recheck', 'configuration cleared']) {
  test(`Markdown upload rejects a server switch during ${switchAt}`, async () => {
    let server = ORIGINAL_SERVER;
    let confirming = false;
    const f = fixture({
      server: () => ({ server }),
      onNativeCredential: () => {
        if (confirming && switchAt === 'credential load') { server = REPLACEMENT_SERVER; }
      },
      onNativeRequest: (_, route) => {
        if (route === '/api/vault/list' && ((!confirming && switchAt === 'picker listing') ||
          (confirming && switchAt === 'vault recheck'))) { server = REPLACEMENT_SERVER; }
      },
    });
    // A share process can still hold the original server in its own AppStorage.
    f.state.set('serverUrl', ORIGINAL_SERVER);
    const targets = await f.service.listMarkdownTargets({});
    const target = targets.find(vault => vault.id === 'shared-id');
    assert.equal(target.serverUrl, ORIGINAL_SERVER);
    if (switchAt === 'before confirm') { server = REPLACEMENT_SERVER; }
    if (switchAt === 'configuration cleared') { server = ''; }
    confirming = true;
    await assert.rejects(f.service.uploadMarkdown({}, target, 'note.md', MARKDOWN), /服务器连接已变更/);
    assert.equal(f.calls.some(([host, method]) => host !== ORIGINAL_SERVER || method !== 'GET'), false);
  });
}

test('selecting a freshly listed Ignis target uploads to that server with the shared vault ID', async () => {
  const f = fixture({ server: () => ({ server: REPLACEMENT_SERVER }) });
  f.state.set('serverUrl', ORIGINAL_SERVER);
  const target = (await f.service.listMarkdownTargets({})).find(vault => vault.id === 'shared-id');
  assert.equal(target.serverUrl, REPLACEMENT_SERVER);
  assert.equal(await f.service.uploadMarkdown({}, target, 'note.md', MARKDOWN), 'note.md');
  assert.deepEqual(f.calls.filter(([, method]) => method === 'POST'), [[REPLACEMENT_SERVER, 'POST', '/api/fs/writeFile',
    JSON.stringify({ id: 'shared-id', name: 'note.md', content: 'private note' })]]);
});

test('both UI loaders call shared target listing without requiring Ignis server first',()=>{
  for(const [name,start,end] of [['QuickNote','  private async loadRemoteVaults','  private remoteName'],['ShareCapture','  private async loadTargets','  private async saveSelected']]) {
    const src=fs.readFileSync(path.join(root,'pages/'+name+'.ets'),'utf8'); const body=src.slice(src.indexOf(start),src.indexOf(end));
    assert.match(body,/RemoteCaptureService.list/); assert.doesNotMatch(body,/RemoteCaptureService.server\(\) === ''/);
  }
});

const SECOND = { enabled: true, vaultName: '团队', credentialId: 'second', url: 'https://second.example/dav/team' };

test('two WebDAV targets keep their separate identities across capture, read, upload and undo', async () => {
  const f = fixture();
  const first = f.config();
  f.setConfigs([first, SECOND]);
  const targets = await f.service.list({});
  assert.deepEqual(Array.from(targets, t => [t.id, t.webDavVault, t.webDavFingerprint]), [
    ['webdav:abc123', first.vaultName, fingerprint(first)], ['webdav:second', SECOND.vaultName, fingerprint(SECOND)],
  ]);
  assert.equal(f.calls.length, 0);
  const selected = targets[1];
  const quickTarget = await f.service.webDavQuickTarget({}, 'note', selected, 42);
  assert.equal(quickTarget.path, '团队/Inbox.md');
  assert.equal(quickTarget.ignisVault, SECOND.vaultName);
  assert.equal(quickTarget.fingerprint, fingerprint(SECOND));
  assert.equal(await f.service.webDavReadText({}, SECOND.vaultName, fingerprint(SECOND), 'note.md'), SECOND.vaultName);
  assert.equal(await f.service.webDavReadText({}, first.vaultName, fingerprint(SECOND), 'note.md'), undefined);
  const op = await f.service.capture({}, 'content', false, true, 'share', selected, 'capture-second');
  assert.equal(op.webDavKey, connectionKey(SECOND));
  assert.equal(f.service.matchesSavedWebDavTarget({}, selected, 'capture-second'), true);
  assert.equal(f.service.matchesSavedWebDavTarget({}, targets[0], 'capture-second'), false);
  await assert.rejects(f.service.capture({}, 'content', false, true, 'share', targets[0], 'capture-second'), /操作快照已保留/);
  f.setConfigs([{...first, enabled: false}, SECOND]);
  await f.service.undo({}, op);
  const markdownTargets = await f.service.listMarkdownTargets({});
  assert.equal(markdownTargets.length, 1);
  assert.equal(await f.service.uploadMarkdown({}, markdownTargets[0], 'note.md', MARKDOWN), 'note.md');
  assert.equal(f.calls.filter(Array.isArray).length, 5);
  assert.ok(f.calls.filter(Array.isArray).every(([, url, id]) => url === SECOND.url && id === 'webdav:second'));
});

test('a stale target with a reused credential alias cannot preflight, capture or upload to the replacement', async () => {
  const f = fixture();
  const old = f.config();
  f.setConfigs([old, SECOND]);
  const [target] = await f.service.listMarkdownTargets({});
  f.setConfigs([{ ...old, url: 'https://replacement.example/dav/PARA' }, SECOND]);
  await assert.rejects(f.service.webDavQuickTarget({}, 'note', target, 42), /连接已变更/);
  await assert.rejects(f.service.capture({}, 'note', false, true, 'quick', target, 'capture-quick'), /连接已变更/);
  await assert.rejects(f.service.uploadMarkdown({}, target, 'note.md', MARKDOWN), /连接已变更/);
  assert.deepEqual(f.calls, []);
});

test('WebDAV connection is rechecked between validation and write for the selected vault only', async () => {
  let f;
  let changed = false;
  f = fixture({ onDavRequest: (config, route) => {
    assert.equal(config.vaultName, SECOND.vaultName);
    if (route === '/api/vault/list' && !changed) {
      changed = true;
      f.setConfigs([f.config(), { ...SECOND, enabled: false }]);
    }
    assert.notEqual(route, '/api/fs/writeFile');
  } });
  f.setConfigs([f.config(), SECOND]);
  const [, target] = await f.service.listMarkdownTargets({});
  await assert.rejects(f.service.uploadMarkdown({}, target, 'note.md', MARKDOWN), /连接已变更/);
});


test('card picker keeps the other mounted WebDAV vault when one connection becomes stale', async () => {
  const source = fs.readFileSync(path.join(root, 'pages/WidgetConfig.ets'), 'utf8');
  const vaultItem = source.slice(source.indexOf('class VaultItem'), source.indexOf('// 选项行'));
  const method = source.slice(source.indexOf('  private async remoteVaults('), source.indexOf('  private async localGet('));
  const first = fixture().config();
  const third = { ...SECOND, vaultName: '未挂载', credentialId: 'third' };
  const configs = [first, SECOND, third];
  let stale = false;
  const context = vm.createContext({
    WebDavSettings: { list: () => configs, fingerprint,
      runtimeMatches: (_, vault, key) => configs.some(c => c.vaultName === vault && fingerprint(c) === key) &&
        !(stale && vault === first.vaultName) },
    CaptureNode: { ready: () => true }, VipService: { isVip: () => true },
  });
  const page = vm.runInContext(stripTypeScriptTypes(`${vaultItem} new (class {${method}})()`), context);
  page.localGet = async route => {
    assert.equal(route, '/api/vault/list');
    stale = true;
    return JSON.stringify([{ id: first.vaultName, remote: true }, { id: SECOND.vaultName, remote: true },
      { id: third.vaultName, remote: false }]);
  };
  const targets = await page.remoteVaults({ filesDir: '/fixture' });
  assert.deepEqual(Array.from(targets, item => [item.name, item.webDavFingerprint]), [[SECOND.vaultName, fingerprint(SECOND)]]);
});

test('Markdown picker carries the selected WebDAV vault and fingerprint through the open request', async () => {
  const f = fixture();
  f.setConfigs([f.config(), SECOND]);
  const source = fs.readFileSync(path.join(root, 'pages/OpenMarkdownPage.ets'), 'utf8');
  const vaultTarget = source.slice(source.indexOf('class VaultTarget'), source.indexOf('@Entry'));
  const methods = source.slice(source.indexOf('  private async start('), source.indexOf('  private openMainApp('));
  const matches = (_, vault, key) => [f.config(), SECOND].some(c => c.vaultName === vault && key === fingerprint(c));
  const opened = [];
  const pageContext = { filesDir: '/fixture', startAbility: async want => opened.push(JSON.parse(want.parameters.openRequest)) };
  const context = vm.createContext({
    getContext: () => pageContext, MiniWeb: { leaveAbility() {} },
    OpenMarkdown: { readIncoming: () => ({ name: 'note.md', bytes: MARKDOWN, pdf: false }), encodeRequest: JSON.stringify },
    QuickCapture: { resolveVaultAsync: async () => '', currentRoot: () => '', listVaults: () => [] },
    WebDavSettings: { matches }, RemoteCaptureService: f.service,
  });
  const page = vm.runInContext(stripTypeScriptTypes(`${vaultTarget} new (class {${methods}})()`), context);
  page.runSeq = 0;
  await page.start('fixture');
  assert.equal(page.targets.length, 2);
  page.selectedKey = page.targets[1].key;
  await page.confirm();
  assert.equal(opened.length, 1);
  assert.equal(opened[0].vault, SECOND.vaultName);
  assert.equal(opened[0].webDavFingerprint, fingerprint(SECOND));
  assert.deepEqual(f.calls.filter(Array.isArray), [['dav', SECOND.url, 'webdav:second']]);
});
