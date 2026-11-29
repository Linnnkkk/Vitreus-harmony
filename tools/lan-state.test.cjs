const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { stripTypeScriptTypes } = require('node:module');
const root = path.join(__dirname, '../entry/src/main/ets/pages');
const lan = fs.readFileSync(path.join(root, 'LanServerPage.ets'), 'utf8');
const local = fs.readFileSync(path.join(root, 'LocalWeb.ets'), 'utf8');
// Execute the actual ArkTS method bodies, erasing only their type annotations.
function method(source, name) {
  const match = source.match(new RegExp('^  (?:private )?(?:async )?' + name + '\\([^\\n]*', 'm'));
  assert.ok(match, name);
  const start = match.index;
  const end = source.indexOf('\n  }', start) + 4;
  return source.slice(start, end).replace(/\bprivate /g, '')
    .replace(/\?(?=: boolean)/g, '')
    .replace(/: (?:Promise<void>|(?:LanShareStatus|PublicShareStatus)(?: \| null)?|AiLanStatus \| null|common\.UIAbilityContext|boolean|string|number|void)/g, '')
    .replace(/ as common\.UIAbilityContext/g, '').replace(/AppStorage\.get<\w+>/g, 'AppStorage.get');
}
function deferred() { let resolve, reject; const promise = new Promise((a,b) => { resolve=a; reject=b; }); return {promise,resolve,reject}; }
const tick = () => new Promise(resolve => setImmediate(resolve));
function harness(source, names) {
  const state = { ignisReady: true, lanShareUser: 'u', lanSharePass: 'pass', lanSharePort: 1234, srvModeEnabled: false };
  const calls = []; let vip = true;
  const api = { status: async()=>null, enable: async()=>({running:true,port:1234}), disable:async()=>({running:false}), tlsPreferred:()=>state.lanShareTls === true, fullAddr:()=> 'http://lan:1234', getLanIp:()=> '192.168.1.1' };
  const timers = new Map(); let timerId = 0;
  const context = {AppStorage:{get:k=>state[k],setOrCreate:(k,v)=>{state[k]=v;}},LanShareApi:api,PublicShareApi:{status:async()=>null},AiLanApi:{status:async()=>null},VipService:{isVip:()=>vip},BackgroundLease:{reconcile:ctx=>calls.push(['lease',ctx])},router:{pushUrl:()=>calls.push(['route'])},hapticLight:()=>{},hapticSuccess:()=>{},JSON,
    setInterval: fn=>{timers.set(++timerId, fn);return timerId;}, clearInterval: id=>timers.delete(id)};
  vm.createContext(context);
  vm.runInContext('class Page {' + names.map(n=>method(source,n)).join('\n') + '} globalThis.Page = Page;',context);
  const page = new context.Page();
  Object.assign(page,{pageAlive:true,pageEpoch:0,statusSeq:0,operationRevision:0,operationBusy:false,busy:false,running:false,lanIp:'192.168.1.1',port:0,fingerprint:'',runTls:false,showCredForm:true,localVisible:true,srvBusy:false,srvEpoch:0,srvStatusSeq:0,aiEpoch:0,aiBusy:false,pendingCredUser:'new',pendingCredPass:'pass'});
  const host = {marker:'captured'};
  page.pollTimer = -1;
  page.getUIContext = ()=>({getHostContext:()=>host,getPromptAction:()=>({showToast:({message})=>calls.push(['toast',message])})});
  page.safeRun = js=>calls.push(['js',js]);page.pushAiState=()=>{};
  return {page,api,state,calls,host,timers,publicApi:context.PublicShareApi,setVip:v=>vip=v};
}
const lanMethods=['ensureServiceReady','refreshStatus','applyStatus','finishOperation','doEnable','doDisable','onTlsToggle','onPageShow','onPageHide','startPoll','stopPoll'];
const localMethods=['srvCurrent','srvAction','confirmSrvCred','pushSrvState'];

test('public sharing opens on the first click and can be reopened without configuration', async () => {
  const h = harness(lan, ['setPublicSharing', 'applyPublicStatus', 'finishOperation']);
  const url = 'https://relay.example.test';
  const attempts = [];
  h.page.running = true;
  h.publicApi.enable = async (...args) => {
    attempts.push(args);
    return { enabled: true, running: true, url };
  };
  h.publicApi.disable = async () => ({ enabled: false, running: false, url: '' });
  await h.page.setPublicSharing(true);
  assert.equal(h.page.publicUrl, url);
  await h.page.setPublicSharing(false);
  assert.equal(h.page.publicUrl, '');
  await h.page.setPublicSharing(true);
  assert.equal(h.page.publicUrl, url);
  assert.deepEqual(attempts, [[], []]);
});
test('LAN newest refresh wins even when earlier request resolves last',async()=>{
 const h=harness(lan,lanMethods),a=deferred(),b=deferred();let n=0;h.api.status=()=>++n===1?a.promise:b.promise;
 h.page.refreshStatus();h.page.refreshStatus();b.resolve({running:true,port:9});await tick();a.resolve({running:false,port:0});await tick();
 assert.equal(h.page.running,true);assert.equal(h.state.srvRunning,true);assert.equal(h.page.port,9);
});
test('LAN status arriving after hide cannot mutate runtime or UI',async()=>{
 const h=harness(lan,lanMethods),a=deferred();h.api.status=()=>a.promise;h.page.refreshStatus();h.page.pageAlive=false;h.page.pageEpoch++;a.resolve({running:true,port:9});await tick();assert.equal(h.page.running,false);assert.equal(h.state.srvRunning,undefined);
});
test('LAN refresh cannot overwrite completed user operation',async()=>{
 const h=harness(lan,lanMethods),a=deferred();h.api.status=()=>a.promise;h.page.refreshStatus();await h.page.doEnable('u','pass');a.resolve({running:false,port:0});await tick();assert.equal(h.page.running,true);assert.equal(h.state.srvRunning,true);
});
for (const name of ['doEnable','doDisable']) test(`LAN ${name} after leaving updates outcome/lease but not UI`,async()=>{
 const h=harness(lan,lanMethods),a=deferred();h.api[name==='doEnable'?'enable':'disable']=()=>a.promise;
 const work=h.page[name]('u','pass');h.page.pageAlive=false;h.page.pageEpoch++;h.page.getUIContext=()=>{throw Error('old context');};const before={running:h.page.running,busy:h.page.busy,port:h.page.port};
 a.resolve({running:name==='doEnable',port:99});await work;
 assert.deepEqual({running:h.page.running,busy:h.page.busy,port:h.page.port},before);assert.equal(h.state.srvRunning,name==='doEnable');assert.equal(h.state.srvModeEnabled,name==='doEnable');assert.equal(h.calls.filter(c=>c[0]==='lease').length,1);assert.equal(h.calls.find(c=>c[0]==='lease')[1],h.host);
});
test('LAN failed disable does not change saved enable intent',async()=>{
 const h=harness(lan,lanMethods);h.state.srvModeEnabled=true;h.api.disable=async()=>({running:true});await h.page.doDisable();assert.equal(h.state.srvModeEnabled,true);
});
test('LAN TLS restart does not promote temporary runtime into saved enable intent',async()=>{
 const h=harness(lan,lanMethods);await h.page.doEnable('u','pass',false);assert.equal(h.state.srvModeEnabled,false);assert.equal(h.state.srvRunning,true);
});
test('LAN enable reads the current network even before the next poll', async () => {
  const h = harness(lan, lanMethods);
  h.page.lanIp = '';
  h.api.getLanIp = () => '192.0.2.24';
  await h.page.doEnable('u', 'pass');
  assert.equal(h.page.lanIp, '192.0.2.24');
  assert.equal(h.page.running, true);
});
test('LAN purchase return starts polling and a resumed page recovers as soon as the operation settles', async () => {
  const h = harness(lan, lanMethods);
  const enable = deferred();
  let statusCalls = 0;
  h.state.vipPendingEnable = true;
  h.api.enable = () => enable.promise;
  h.api.status = async () => { statusCalls++; return { running: true, port: 99 }; };
  h.page.onPageShow();
  assert.equal(h.timers.size, 1);
  assert.equal(h.state.vipPendingEnable, false);
  h.page.onPageHide();
  assert.equal(h.timers.size, 0);
  h.page.onPageShow();
  assert.equal(h.page.busy, true);
  enable.resolve({ running: true, port: 99 });
  await tick();
  assert.equal(statusCalls, 1);
  assert.equal(h.page.running, true);
  assert.equal(h.page.busy, false);
  assert.equal(h.timers.size, 1);
});
test('LAN HTTPS toggle only persists and announces a verified runtime switch', async () => {
  const h = harness(lan, lanMethods);
  const first = deferred();
  h.page.running = true;
  h.page.tlsOn = false;
  h.state.lanShareTls = false;
  h.api.enable = (_user, _pass, _port, tls) => {
    assert.equal(tls, true);
    return first.promise;
  };
  h.page.onTlsToggle(true);
  assert.equal(h.state.lanShareTls, false);
  assert.equal(h.page.tlsOn, false);
  assert.equal(h.calls.some(([type]) => type === 'toast'), false);
  first.resolve({ running: true, port: 1234, tls: false });
  await tick();
  assert.equal(h.state.lanShareTls, false);
  assert.match(h.calls.find(([type]) => type === 'toast')[1], /未确认/);
  h.calls.length = 0;
  h.api.enable = async () => ({ running: true, port: 1234, tls: true, fingerprint: 'AB:CD' });
  h.page.onTlsToggle(true);
  await tick();
  assert.equal(h.state.lanShareTls, true);
  assert.equal(h.page.tlsOn, true);
  assert.equal(h.page.fingerprint, 'AB:CD');
  assert.equal(h.state.srvModeEnabled, false);
  assert.match(h.calls.find(([type]) => type === 'toast')[1], /已切换.*HTTPS/);
});
test('LAN rejected operation releases lock',async()=>{
 const h=harness(lan,lanMethods);h.api.enable=async()=>{throw Error('network');};await h.page.doEnable('u','pass');assert.equal(h.page.busy,false);assert.equal(h.page.operationBusy,false);
});
test('LocalWeb non-VIP credential save cannot create global purchase-enable intent',async()=>{
 const h=harness(local,localMethods);h.setVip(false);let enables=0;h.api.enable=async()=>{enables++;};await h.page.srvAction('credentials');assert.equal(h.state.lanShareUser,'new');assert.equal(h.state.vipPendingEnable,undefined);assert.equal(enables,0);assert.equal(h.page.srvBusy,false);assert.equal(h.state.srvModeEnabled,false);
});
test('LocalWeb unknown toggle status does not enable',async()=>{
 const h=harness(local,localMethods);let enables=0;h.api.enable=async()=>{enables++;};await h.page.srvAction('toggle');assert.equal(enables,0);assert.equal(h.page.srvBusy,false);
});
test('LocalWeb double click and credentials/TLS share one lock',async()=>{
 const h=harness(local,localMethods),a=deferred();let statuses=0,enables=0;h.api.status=()=>{statuses++;return a.promise;};h.api.enable=async()=>{enables++;return {running:true,port:9};};const work=h.page.srvAction('toggle');await h.page.srvAction('toggle');await h.page.srvAction('credentials');await h.page.srvAction('tls');assert.equal(statuses,1);a.resolve({running:false});await work;assert.equal(enables,1);assert.equal(h.page.srvBusy,false);assert.equal(h.state.srvModeEnabled,false);
});
test('LocalWeb leaving before status resolves prevents issuing mutation',async()=>{
 const h=harness(local,localMethods),a=deferred();let enables=0;h.api.status=()=>a.promise;h.api.enable=async()=>{enables++;};const work=h.page.srvAction('toggle');h.page.localVisible=false;h.page.srvEpoch++;a.resolve({running:false});await work;assert.equal(enables,0);assert.equal(h.page.srvBusy,false);
});
test('LocalWeb issued result after leaving updates runtime and captured lease only',async()=>{
 const h=harness(local,localMethods),a=deferred();h.api.enable=()=>a.promise;let pushes=0;h.page.pushSrvState=()=>pushes++;const work=h.page.srvAction('credentials');h.page.pageAlive=false;h.page.srvEpoch++;h.page.getUIContext=()=>{throw Error('old page');};a.resolve({running:true,port:90});await work;assert.equal(h.state.srvRunning,true);assert.equal(h.state.srvModeEnabled,false);assert.equal(pushes,0);assert.equal(h.calls.find(c=>c[0]==='lease')[1],h.host);
});
test('LocalWeb old status response cannot overwrite action outcome',async()=>{
 const h=harness(local,localMethods),a=deferred();h.api.status=()=>a.promise;h.page.pushSrvState();h.page.pushSrvState=()=>{};await h.page.srvAction('credentials');a.resolve({running:false});await tick();assert.equal(h.state.srvRunning,true);const notifications=h.calls.filter(c=>c[0]==='js');assert.equal(notifications.length,1);assert.match(notifications[0][1],/\.busy=true/);
});
test('LocalWeb rejection releases shared lock',async()=>{
 const h=harness(local,localMethods);h.api.status=async()=>{throw Error('network');};await h.page.srvAction('toggle');assert.equal(h.page.srvBusy,false);
});

function vipHarness({ state = {}, disable, owned = {}, query = async () => ({}) } = {}) {
  const source = fs.readFileSync(path.join(root, '../common/VipService.ets'), 'utf8');
  const body = source.replace(/^import .*;\r?\n/gm, '').replace(/^export /gm, '');
  const ProductType = { NONCONSUMABLE: 'permanent', AUTORENEWABLE: 'subscription' };
  const PurchaseQueryType = { ALL: 1, CURRENT_ENTITLEMENT: 2, UNFINISHED: 3 };
  return vm.runInNewContext(stripTypeScriptTypes(body + '\nVipService;'), {
    AppStorage: { get: key => state[key], setOrCreate: (key, value) => { state[key] = value; } },
    iap: { ProductType, PurchaseQueryType, queryOwnedPurchases: async () => owned,
      queryPurchases: (_context, params) => query(params) },
    LanShareApi: { disable }, hilog: { info() {}, warn() {}, error() {} },
  });
}

test('expired VIP retries LAN shutdown while IAP is throttled until stop is confirmed', async () => {
  const state = { srvRunning: true, srvModeEnabled: true, aiRunning: true };
  const response = deferred();
  let attempts = 0;
  const vip = vipHarness({ state, disable: () => {
    attempts++;
    if (attempts === 1) return response.promise;
    if (attempts === 2) return Promise.reject(Error('socket error'));
    if (attempts === 3) return Promise.resolve({ running: true });
    return Promise.resolve({ running: false });
  } });
  await vip.restore({});
  const first = vip.enforceFull({});
  assert.equal(attempts, 1);
  assert.equal(state.srvModeEnabled, false);
  assert.equal(state.srvRunning, true);
  response.resolve(null);
  await first;
  assert.equal(state.srvRunning, true);

  // The pending stop must survive a poll replacing the cached running flag.
  state.srvRunning = false;
  await vip.enforceFull({});
  assert.equal(attempts, 2);
  await vip.enforceFull({});
  assert.equal(attempts, 3);
  assert.equal(state.srvRunning, true);
  await vip.enforceFull({});
  assert.equal(attempts, 4);
  assert.equal(state.srvRunning, false);
  assert.equal(state.aiRunning, true);
  await vip.enforceFull({});
  assert.equal(attempts, 4);
});

test('owned IAP product-list responses work without a purchase-data array', async () => {
  const state = {};
  const vip = vipHarness({ state, owned: { productList: ['premium_permanent'] } });
  assert.equal((await vip.restore({})).ok, true);
  assert.equal(vip.isVip(), true);
});

test('unknown IAP records report inconclusive restore and preserve current entitlement', async () => {
  const state = { vipUntil: Date.now() + 120000 };
  const vip = vipHarness({ state, query: async ({ productType }) => productType === 'subscription'
    ? { purchaseDataList: ['{}'] } : {} });
  assert.equal((await vip.restore({})).ok, false);
  assert.equal(vip.isVip(), true);
});

test('floating panel public access follows the server page rules', async () => {
  const h = harness(local, ['srvCurrent', 'pubAction', 'pushSrvState']);
  const requests = [];
  h.page.pushSrvState = () => requests.push('push');
  h.publicApi.enable = async () => { requests.push('enable'); return { enabled: true, running: true, url: 'https://x.trycloudflare.com' }; };
  h.publicApi.disable = async () => { requests.push('disable'); return { enabled: false, running: false, url: '' }; };

  h.api.status = async () => ({ running: false });
  await h.page.pubAction(true);
  assert.deepEqual(requests, ['push'], 'no enable while the server is stopped');

  h.api.status = async () => ({ running: true, port: 1234 });
  h.setVip(false);
  requests.length = 0;
  await h.page.pubAction(true);
  assert.deepEqual(requests, ['push'], 'non-members cannot enable');
  await h.page.pubAction(false);
  assert.deepEqual(requests, ['push', 'disable', 'push'], 'anyone can disable');

  h.setVip(true);
  requests.length = 0;
  const gate = deferred();
  h.api.status = () => gate.promise;
  const first = h.page.pubAction(true);
  await h.page.pubAction(true);
  gate.resolve({ running: true, port: 1234 });
  await first;
  assert.deepEqual(requests, ['enable', 'push'], 'a second tap while busy is ignored');

  h.api.status = async () => ({ running: true, port: 1234 });
  h.publicApi.enable = async () => ({ enabled: false, running: false, url: '', error: 'relay-unavailable' });
  await h.page.pubAction(true);
  h.publicApi.enable = async () => null;
  await h.page.pubAction(true);
  assert.deepEqual(h.calls.filter(([kind]) => kind === 'toast').map(([, message]) => message),
    ['暂时无法建立公网连接，请稍后重试', '公网操作失败，请稍后重试']);
  assert.equal(h.page.srvBusy, false);
});

test('floating panel HTTPS switch reflects and toggles the running server, never a silent preference', async () => {
  const h = harness(local, localMethods);
  let enables = [];
  h.api.enable = async (...args) => { enables.push(args); return { running: true, port: 1234, tls: true }; };
  h.api.status = async () => ({ running: true, port: 1234, tls: false });

  h.state.lanShareUser = '';
  await h.page.srvAction('tls');
  assert.equal(enables.length, 0);
  assert.equal(h.state.lanShareTls, undefined, 'preference untouched when the server cannot restart');
  assert.ok(h.calls.some(([kind, message]) => kind === 'toast' && /访问凭证和会员资格/.test(message)));

  h.state.lanShareUser = 'u';
  h.state.lanShareTls = true; // stale preference that does not match the running server
  await h.page.srvAction('tls');
  assert.equal(enables.length, 1);
  assert.equal(h.state.lanShareTls, true, 'turns on HTTPS because the server is actually on HTTP');

  h.page.srvBusy = false;
  h.api.status = async () => ({ running: true, port: 1234, tls: false, user: 'u' });
  await h.page.pushSrvState();
  await tick(); await tick();
  const pushed = h.calls.filter(([kind, js]) => kind === 'js' && js.startsWith('window.__vtSrvState=')).pop()[1];
  assert.match(pushed, /"tls":false/);
});
