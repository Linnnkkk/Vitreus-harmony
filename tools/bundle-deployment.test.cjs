const test=require('node:test');const assert=require('node:assert/strict');const fs=require('node:fs');const path=require('node:path');const vm=require('node:vm');
function actual(){let s=fs.readFileSync(path.join(__dirname,'../entry/src/main/ets/common/BundleDeployment.ets'),'utf8').replace('export class','class').replace('private static pending: Promise<string> | null','static pending').replace('deploy: () => Promise<string>','deploy').replace('): Promise<string>',')');const c=vm.createContext({});vm.runInContext(s+';globalThis.subject=BundleDeployment;',c);return c.subject;}
test('separate route callers share one pending deployment but later calls recheck disk',async()=>{const b=actual();let calls=0,release;const gate=new Promise(r=>release=r);const first=b.run(()=>{calls++;return gate});const second=b.run(()=>{calls++;return Promise.resolve('wrong')});assert.equal(first,second);await Promise.resolve();assert.equal(calls,1);release('entry');assert.equal(await second,'entry');assert.equal(await b.run(async()=>{calls++;return 'rechecked'}),'rechecked');assert.equal(calls,2);});
test('failed deployment unlocks the next route retry and synchronous throw rejects safely',async()=>{const b=actual();await assert.rejects(b.run(()=>{throw Error('deploy')}),/deploy/);assert.equal(await b.run(async()=> 'retry'),'retry');});

const { stripTypeScriptTypes } = require('node:module');

function bundleFixture({ failInvalidation = false } = {}) {
  const filesDir = '/test-files';
  const ignisDir = filesDir + '/ignis';
  const entry = ignisDir + '/apps/ignis-server/server/index.js';
  const shim = ignisDir + '/packages/shim/dist/shim-loader.js';
  const stamp = filesDir + '/ignis-bundle-ver.txt';
  const files = new Map([[stamp, '']]);
  let attempts = 0;
  let removals = 0;
  const sandbox = vm.createContext({
    console: { info() {} },
    fs: {
      OpenMode: { READ_WRITE: 1, CREATE: 2, TRUNC: 4 },
      accessSync: file => files.has(file),
      readTextSync: file => files.get(file),
      listFileSync: () => [],
      rmdirSync: () => { removals++; },
      mkdirSync() {},
      openSync(file, mode) {
        if (file === stamp && failInvalidation) { throw new Error('stamp unavailable'); }
        if (mode & 4) { files.set(file, ''); }
        return { fd: file };
      },
      closeSync() {},
      fsyncSync() {},
      writeSync: (file, content) => files.set(file, content),
    },
    zlib: {
      decompressFile(_zip, _dir, callback) {
        attempts++;
        files.set(entry, 'entry');
        if (attempts === 1) {
          callback(new Error('decompression stopped after writing the entry'));
        } else {
          files.set(shim, 'shim');
          callback(null);
        }
      },
    },
  });
  const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/common/IgnisBundle.ets'), 'utf8')
    .replace(/^import .*;\n/gm, '').replace(/^export /gm, '');
  vm.runInContext(stripTypeScriptTypes(source) + '\nthis.bundle = IgnisBundle; this.version = IGNIS_BUNDLE_VER;', sandbox);
  files.set(stamp, sandbox.version);
  const context = { filesDir, resourceManager: { getRawFileContent: async () => new Uint8Array([1]) } };
  return { ...sandbox, files, filesDir, entry, shim, stamp, deploy: () => sandbox.bundle.deployFiles(context, () => {}),
    attempts: () => attempts, removals: () => removals };
}

test('same-version repair retries when decompression leaves the entry but misses a required file', async () => {
  const fixture = bundleFixture();
  assert.equal(fixture.bundle.needDeploy(fixture.filesDir), true);
  await assert.rejects(fixture.deploy(), /decompression stopped/);
  assert.equal(fixture.files.has(fixture.entry), true);
  assert.equal(fixture.files.has(fixture.shim), false);
  assert.equal(fixture.bundle.needDeploy(fixture.filesDir), true);
  await fixture.deploy();
  assert.equal(fixture.files.has(fixture.shim), true);
  assert.equal(fixture.files.get(fixture.stamp), fixture.version);
  assert.equal(fixture.bundle.needDeploy(fixture.filesDir), false);
  assert.equal(fixture.attempts(), 2);
});

test('deployment leaves the old bundle alone if the version stamp cannot be invalidated', async () => {
  const fixture = bundleFixture({ failInvalidation: true });
  await assert.rejects(fixture.deploy(), /stamp unavailable/);
  assert.equal(fixture.removals(), 0);
  assert.equal(fixture.attempts(), 0);
});
