const test=require('node:test');const assert=require('node:assert/strict');const fs=require('node:fs');const vm=require('node:vm');const path=require('node:path');
const { stripTypeScriptTypes } = require('node:module');
const source=fs.readFileSync(path.join(__dirname,'../entry/src/main/ets/pages/AiConnectPage.ets'),'utf8');
function method(name){const start=source.indexOf('  private async '+name+'(');assert.ok(start>=0);const end=source.indexOf('\n  }',start)+4;return source.slice(start,end).replace('private async ','async ').replace(/: common.UIAbilityContext/g,'').replace(/ as common.UIAbilityContext/g,'').replace(/: Promise<(?:void|boolean)>/g,'').replace(/: boolean/g,'').replace(/AppStorage.get<boolean>/g,'AppStorage.get');}
test('diagnostic copy uses explicit whitelist, not status secrets',async()=>{let copied='';const ctx={AiLanApi:{diagnosticSummary:()=> '管理连接：OK'},LanShareApi:{getLanIp:()=> '192.168.0.29'},AppStorage:{get:()=>false}};vm.createContext(ctx);vm.runInContext('globalThis.page={'+method('copyDiagnostics')+'}',ctx);const p=ctx.page;p.status={running:true,discoveryAvailable:true,pairingCode:'CANARY_PAIR',deviceId:'CANARY_DEVICE',fingerprint:'CANARY_PIN',access:{vaultIds:['CANARY_VAULT']}};p.leaseReady=true;p.accessReady=()=>true;p.copyCommand=async text=>copied=text;await p.copyDiagnostics();for(const secret of ['CANARY','192.168.0.29'])assert.ok(!copied.includes(secret));assert.ok(copied.includes('管理连接：OK'));});
test('failed toggle clears busy in finally without persisting false success',async()=>{let writes=0;const ctx={AiLanApi:{disable:async()=>{throw Error('CANARY_SECRET')}},LanShareApi:{getLanIp:()=>''},VipService:{isVip:()=>true},router:{},AppStorage:{setOrCreate:()=>writes++}};vm.createContext(ctx);vm.runInContext('globalThis.page={'+method('changeRunning')+'}',ctx);const p=ctx.page;Object.assign(p,{busy:false,pageAlive:true,pageVisible:true,statusRevision:0,epoch:1,getUIContext:()=>({getHostContext:()=>({})})});await p.changeRunning(false);assert.equal(p.busy,false);assert.equal(writes,0);assert.ok(!p.message.includes('CANARY'));});

function runPageMethod(name, globals) {
  const start = source.indexOf('  private async ' + name + '(');
  assert.ok(start >= 0);
  const end = source.indexOf('\n  }', start) + 4;
  const page = vm.runInNewContext(stripTypeScriptTypes(`new (class {${source.slice(start, end)}})()`), globals);
  return Object.assign(page, { busy: false, pageAlive: true, pageVisible: true, epoch: 1,
    statusRevision: 0, refreshSequence: 0, getUIContext: () => ({ getHostContext: () => ({}) }),
    reconcileLease: async () => true, accessReady: () => true });
}

test('late AI status cannot replace the newer running or device state', async () => {
  const pending = [], writes = [];
  const page = runPageMethod('refresh', { AiLanApi: { status: () => new Promise(resolve => pending.push(resolve)) },
    AppStorage: { setOrCreate: (_, value) => writes.push(value) } });
  const first = page.refresh(), second = page.refresh();
  pending[1]({ running: true, pairedClients: 2 });
  await second;
  pending[0]({ running: false, pairedClients: 0 });
  await first;
  assert.deepEqual(writes, [true]);
  assert.equal(page.status.pairedClients, 2);
});

test('pairing does not overwrite the clipboard if the network drops or the code expires', async () => {
  const copied = [];
  let address = '', expiry = Date.now() + 120000;
  const page = runPageMethod('createPairing', {
    AiLanApi: { pair: async () => ({ running: true, pairingCode: 'fixture', pairingExpiresAt: expiry }),
      hasAccessPolicy: () => true, pairingInfo: (_, host) => host },
    LanShareApi: { getLanIp: () => address }, AppStorage: { setOrCreate() {} },
    VipService: { isVip: () => true },
    pasteboard: { createData: (_, value) => value, getSystemPasteboard: () => ({ setData: async value => copied.push(value) }) },
  });
  page.status = { running: true };
  await page.createPairing();
  assert.match(page.message, /连接已断开/);
  address = '192.0.2.1';
  expiry = Date.now() - 1;
  await page.createPairing();
  assert.match(page.message, /已过期/);
  assert.deepEqual(copied, []);
  expiry = Date.now() + 120000;
  await page.createPairing();
  assert.deepEqual(copied, [address]);
});

test('dedicated AI pairing requires VIP before requesting a code and again before copying it', async () => {
  let member = false;
  let requests = 0;
  let resolvePair;
  const copied = [];
  const page = runPageMethod('createPairing', {
    VipService: { isVip: () => member },
    AiLanApi: {
      pair: () => { requests++; return new Promise(resolve => { resolvePair = resolve; }); },
      hasAccessPolicy: () => true,
      pairingInfo: () => 'fixture',
    },
    LanShareApi: { getLanIp: () => '192.0.2.1' },
    AppStorage: { setOrCreate() {} },
    pasteboard: { createData: (_, value) => value, getSystemPasteboard: () => ({ setData: async value => copied.push(value) }) },
  });
  page.status = { running: true };
  await page.createPairing();
  assert.equal(requests, 0);
  assert.match(page.message, /会员功能/);

  member = true;
  const work = page.createPairing();
  assert.equal(requests, 1);
  member = false;
  resolvePair({ running: true, pairingCode: 'fixture', pairingExpiresAt: Date.now() + 120000 });
  await work;
  assert.deepEqual(copied, []);
  assert.match(page.message, /未复制/);
  assert.equal(page.busy, false);
});
