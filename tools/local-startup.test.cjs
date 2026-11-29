const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const os = require('node:os');
const zlib = require('node:zlib');
const { execFileSync } = require('node:child_process');
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/pages/NodeTest.ets'), 'utf8');
function method(name) {
  const start = source.search(new RegExp(`^  (?:private )?${name}\\(`, 'm'));
  const end = source.indexOf('\n  }', start);
  assert.notEqual(start, -1, `production method ${name} exists`);
  return source.slice(start, end + 4)
    .replace(/private /g, '')
    .replace(/AppStorage\.get<\w+>/g, 'AppStorage.get')
    .replace(/ as (?:common\.UIAbilityContext|Error)\b/g, '')
    .replace(/: (?:Array<string>|BusinessError|boolean|number|void|string)\b/g, '');
}
test('component replacement restarts the app while other prompts still close only their ability', async () => {
  const { stripTypeScriptTypes } = require('node:module');
  const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/common/RestartPrompt.ets'), 'utf8');
  let dialog;
  const calls = [];
  const prompt = vm.runInNewContext(stripTypeScriptTypes(source.slice(source.indexOf('export class')).replace('export class', '(class') + ')'), {
    AlertDialog: { show: options => { dialog = options; } },
    DialogAlignment: { Center: 'center' },
  });
  const context = {
    abilityInfo: { bundleName: 'com.vitreus.app', name: 'EntryAbility' },
    getApplicationContext: () => ({ restartApp: want => calls.push(['restart', want.bundleName, want.abilityName]) }),
    async terminateSelf() { calls.push(['terminate']); },
  };
  const prepare = () => calls.push(['prepare']);
  const failure = () => calls.push(['failure']);
  prompt.show(context, '资源导入成功', '重启后生效', prepare, failure, true);
  assert.equal(dialog.secondaryButton.value, '立即重启');
  dialog.primaryButton.action();
  assert.deepEqual(calls, []);
  dialog.secondaryButton.action();
  assert.deepEqual(calls, [['prepare'], ['restart', 'com.vitreus.app', 'EntryAbility']]);

  calls.length = 0;
  prompt.show(context, '连接设置待生效', '重启后生效', prepare, failure);
  assert.equal(dialog.secondaryButton.value, '退出应用');
  dialog.secondaryButton.action();
  assert.deepEqual(calls, [['prepare'], ['terminate']]);
});

function launch({ assets = true, ready = false, forced = false } = {}) {
  const state = { ignisReady: ready, forceImportPage: forced };
  const timers = []; const calls = [];
  const context = vm.createContext({ AppStorage: { get: k => state[k], setOrCreate: (k, v) => state[k] = v },
    setTimeout: (fn, delay) => { timers.push({ fn, delay }); return timers.length; }, clearTimeout: () => {} });
  vm.runInContext(`class Page { ${['aboutToAppear', 'isCurrent', 'showStartupManagement'].map(method).join('\n')} }; globalThis.page = new Page();`, context);
  const p = context.page;
  Object.assign(p, { generation: 0, compactStartup: false, forcedImport: false, recoveryTimer: -1,
    hasObsidianAssets: () => assets, serverAlive: () => ready,
    scheduleReadyPage: delay => calls.push(['route', delay]), startNode: () => calls.push(['start']), typeStatus: () => {} });
  p.aboutToAppear(); return { p, calls, timers };
}
test('imported cold launch uses compact UI but still runs real startup/deployment', () => {
  const h = launch(); assert.equal(h.p.compactStartup, true); assert.deepEqual(h.calls, [['start']]);
  h.timers[0].fn(); assert.equal(h.p.compactStartup, false);
});
test('warm imported launch preserves existing ready route instead of depending on old log file', () => {
  const h = launch({ ready: true }); assert.equal(h.p.compactStartup, true); assert.deepEqual(h.calls, [['route', 800]]);
});
test('missing assets and forced import keep management UI', () => {
  for (const opts of [{ assets: false }, { forced: true, ready: true }]) {
    assert.equal(launch(opts).p.compactStartup, false);
  }
});
test('stale recovery callback cannot change returned page', () => {
  const h = launch(); h.p.generation++; h.timers[0].fn(); assert.equal(h.p.compactStartup, true);
});
const assetsDir = '/app/obsidian-assets';
const sourceUri = 'file://media/obsidian.asar';
function importHarness({ previous = true, uri = sourceUri, data = 'new archive' } = {}) {
  const nodes = new Map([[uri, Buffer.from(data)]]);
  if (previous) {
    nodes.set(assetsDir, null);
    nodes.set(`${assetsDir}/index.html`, Buffer.from('old component'));
    nodes.set(`${assetsDir}/app.js`, Buffer.from('old script'));
  }
  const opened = new Set();
  const io = {
    OpenMode: { READ_ONLY: 1, READ_WRITE: 2, CREATE: 4, TRUNC: 8 },
    accessSync: name => nodes.has(name),
    statSync(file) {
      const data = nodes.get(typeof file === 'string' ? file : file.name);
      return { size: data?.length ?? 0, isFile: () => Buffer.isBuffer(data) };
    },
    mkdirSync(name) { assert.equal(nodes.has(name), false); nodes.set(name, null); },
    listFileSync(name) {
      if (!nodes.has(name)) { throw Error('missing directory'); }
      const prefix = `${name}/`;
      return [...nodes.keys()].filter(key => key.startsWith(prefix) && !key.slice(prefix.length).includes('/'))
        .map(key => key.slice(prefix.length));
    },
    lstatSync: name => ({ isDirectory: () => nodes.get(name) === null }),
    unlinkSync: name => nodes.delete(name),
    rmdirSync(name) { assert.equal(io.listFileSync(name).length, 0); nodes.delete(name); },
    openSync(name, mode) {
      if (mode !== io.OpenMode.READ_ONLY) { nodes.set(name, Buffer.alloc(0)); }
      if (!nodes.has(name)) { throw Error('open failed'); }
      const fd = { name, offset: 0 };
      opened.add(fd);
      return { fd };
    },
    readSync(file, buf, opts) {
      const bytes = nodes.get(file.name).subarray(file.offset, file.offset + Math.min(opts.length, 3));
      Buffer.from(buf).set(bytes);
      file.offset += bytes.length;
      return bytes.length;
    },
    writeSync(file, buf, opts) {
      nodes.set(file.name, Buffer.concat([nodes.get(file.name), Buffer.from(buf).subarray(0, opts.length)]));
      return opts.length;
    },
    fsyncSync() {},
    closeSync: file => opened.delete(file.fd),
    renameSync(from, to) {
      assert.equal(nodes.has(to), false);
      assert.equal(nodes.has(from), true);
      for (const [name, contents] of [...nodes.entries()]) {
        if (name === from || name.startsWith(`${from}/`)) {
          nodes.delete(name);
          nodes.set(to + name.slice(from.length), contents);
        }
      }
    }
  };
  const statuses = []; const timers = [];
  const state = { ignisReady: true };
  const ctx = vm.createContext({ fs: io, getContext: () => ({ filesDir: '/app' }),
    AppStorage: { setOrCreate: (key, value) => { state[key] = value; } },
    picker: { DocumentViewPicker: class { async select() { return [uri]; } } },
    setTimeout: callback => timers.push(callback) });
  const methods = ['importObsidianAssets', 'copyObsidianArchive', 'replaceObsidianAssets', 'restoreObsidianAssets',
    'rmDirRecursive', 'isCurrent', 'hasObsidianAssets', 'installedObsidianAssets'];
  const { stripTypeScriptTypes } = require('node:module');
  vm.runInContext(stripTypeScriptTypes(`class Page { ${methods.map(method).join('\n')} }; globalThis.page = new Page();`), ctx);
  const page = Object.assign(ctx.page, { importTimer: -1, pageAlive: true, generation: 0,
    typeStatus: status => statuses.push(status), showImportDialog: () => { state.restartPrompt = true; } });
  return { io, nodes, opened, page, statuses, timers, state, async run() {
    page.importObsidianAssets();
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(opened.size, 0, 'all opened handles must close');
    assert.equal(nodes.has(`${assetsDir}.staging`), false, 'staging directory must be cleaned');
    assert.equal(state.nodeComponentPickerActive, false);
  } };
}

for (const [previous, file] of [[false, 'obsidian.asar'], [true, 'obsidian.asar.gz']]) {
  test(`NodeTest imports ${file} using short reads and promotes only the verified copy`, async () => {
    const h = importHarness({ previous, uri: `file://media/${file}` });
    await h.run();
    assert.equal(h.nodes.get(`${assetsDir}/${file}`).toString(), 'new archive');
    assert.equal(h.nodes.has(`${assetsDir}/index.html`), false);
    assert.equal(h.nodes.has(`${assetsDir}.backup`), previous);
    if (previous) {
      assert.equal(h.nodes.get(`${assetsDir}.backup/index.html`).toString(), 'old component');
    }
    assert.equal(h.statuses.at(-1), '导入完成');
    assert.equal(h.page.showCheck, true);
    assert.equal(h.timers.length, 1);
    h.timers[0]();
    assert.equal(h.state.restartPrompt, true);
  });
}

const importFailures = {
  'unreadable source': h => h.nodes.delete(sourceUri),
  'empty source': h => h.nodes.set(sourceUri, Buffer.alloc(0)),
  'premature EOF': h => {
    const read = h.io.readSync;
    h.io.readSync = (fd, ...args) => fd.offset === 0 ? read(fd, ...args) : 0;
  },
  'short write': h => {
    const write = h.io.writeSync;
    h.io.writeSync = (fd, buf, { length }) => write(fd, buf, { length: length - 1 });
  },
  'size mismatch': h => {
    const stat = h.io.statSync;
    h.io.statSync = fd => fd.name === sourceUri ? stat(fd) : { size: 1 };
  },
  'flush failure': h => { h.io.fsyncSync = () => { throw Error('flush failed'); }; },
  'promotion failure': h => {
    const rename = h.io.renameSync;
    h.io.renameSync = (from, to) => {
      if (from.endsWith('.staging')) { throw Error('promotion failed'); }
      rename(from, to);
    };
  }
};
for (const [failure, inject] of Object.entries(importFailures)) {
  test(`NodeTest preserves the prior import after ${failure}`, async () => {
    const h = importHarness();
    inject(h);
    await h.run();
    assert.equal(h.nodes.get(`${assetsDir}/index.html`).toString(), 'old component');
    assert.equal(h.nodes.get(`${assetsDir}/app.js`).toString(), 'old script');
    assert.equal(h.nodes.has(`${assetsDir}.backup`), false);
    assert.match(h.statuses.at(-1), /^拷贝失败/);
    assert.equal(h.page.showCheck, undefined);
    assert.equal(h.timers.length, 0);
    assert.equal(h.state.ignisReady, true);
  });
}

const bundlePath = path.join(__dirname, '../entry/src/main/resources/rawfile/ignis-server.zip');
const bundledServer = execFileSync('python3', ['-c',
  'import sys, zipfile; sys.stdout.buffer.write(zipfile.ZipFile(sys.argv[1]).read("apps/ignis-server/server/index.js"))',
  bundlePath], { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 });
const unpackStart = bundledServer.indexOf('(function unpackAsarIfPresent() {');
const unpackEnd = bundledServer.indexOf('\napp.get("/i18n/:file",', unpackStart);
assert.ok(unpackStart >= 0 && unpackEnd > unpackStart, 'locate the actual bundled startup extractor');
const unpack = new vm.Script(bundledServer.slice(unpackStart, unpackEnd));

function sandbox(t, h) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vitreus-assets-test-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const assets = path.join(root, 'obsidian-assets');
  for (const [name, data] of h.nodes) {
    if (!name.startsWith(assetsDir)) continue;
    const real = assets + name.slice(assetsDir.length);
    if (data === null) fs.mkdirSync(real, { recursive: true });
    else fs.writeFileSync(real, data);
  }
  const messages = [];
  return {
    assets, messages,
    boot(io = fs) {
      const log = (...args) => messages.push(args.join(' '));
      unpack.runInNewContext({ fs: io, path, zlib, config: { obsidianAssetsPath: assets },
        console: { log, warn: log, error: log } });
    }
  };
}

function assertOld(s) {
  assert.equal(fs.readFileSync(path.join(s.assets, 'index.html'), 'utf8'), 'old component');
  assert.equal(fs.readFileSync(path.join(s.assets, 'app.js'), 'utf8'), 'old script');
  assert.equal(fs.existsSync(`${s.assets}.backup`), false);
}

const indexHtml = '<html><script src="app.js"></script></html>';
function makeAsar(files) {
  const table = {};
  const payload = [];
  let offset = 0;
  for (const [name, content] of Object.entries(files)) {
    const bytes = Buffer.from(content);
    table[name] = { offset: `${offset}`, size: bytes.length };
    payload.push(bytes);
    offset += bytes.length;
  }
  const json = Buffer.from(JSON.stringify({ files: table }));
  const header = Buffer.alloc(Math.ceil((16 + json.length) / 4) * 4);
  header.writeUInt32LE(4, 0);
  header.writeUInt32LE(header.length - 8, 4);
  header.writeUInt32LE(header.length - 12, 8);
  header.writeUInt32LE(json.length, 12);
  json.copy(header, 16);
  return Buffer.concat([header, ...payload]);
}
const validAsar = makeAsar({ 'index.html': indexHtml, 'app.js': 'new script' });
const truncatedAsar = validAsar.subarray(0, -1);

for (const [file, data, error] of [
  ['obsidian.asar', truncatedAsar, /Invalid ASAR file range/],
  ['obsidian.asar.gz', Buffer.from('damaged nonempty gzip'), /incorrect header check/],
  ['obsidian.asar.gz', zlib.gzipSync(makeAsar({ 'app.js': 'partial new script' })), /Missing or invalid Obsidian index/],
  ['obsidian.asar', makeAsar({ 'index.html': 'not HTML', 'app.js': 'new script' }), /Missing or invalid Obsidian index/]
]) {
  test(`bundled Ignis restores old assets after verified copy of ${file} fails with ${error}`, async t => {
    const h = importHarness({ uri: `file://media/${file}`, data });
    await h.run();
    assert.deepEqual(h.nodes.get(`${assetsDir}/${file}`), data);
    assert.equal(h.nodes.get(`${assetsDir}.backup/index.html`).toString(), 'old component');
    const s = sandbox(t, h);
    s.boot();
    assert.match(s.messages.join('\n'), error);
    assertOld(s);
    assert.equal(fs.existsSync(path.join(s.assets, file)), false);
    assert.equal(fs.existsSync(`${s.assets}.unpacking`), false);
  });
}

for (const previous of [true, false]) {
  for (const compressed of [true, false]) {
    const file = `obsidian.asar${compressed ? '.gz' : ''}`;
    test(`bundled Ignis publishes a valid ${file} for ${previous ? 'replacement' : 'first installation'}`, async t => {
      const h = importHarness({ previous, uri: `file://media/${file}`, data: compressed ? zlib.gzipSync(validAsar) : validAsar });
      await h.run();
      const s = sandbox(t, h);
      s.boot();
      assert.equal(fs.readFileSync(path.join(s.assets, 'index.html'), 'utf8'), indexHtml);
      assert.equal(fs.readFileSync(path.join(s.assets, 'app.js'), 'utf8'), 'new script');
      for (const suffix of ['.backup', '.unpacking', '.retired', '.discarded', `/${file}`]) {
        assert.equal(fs.existsSync(s.assets + suffix), false, suffix);
      }
    });
  }
}

test('fresh damaged import does not publish a partial index', async t => {
  const h = importHarness({ previous: false, data: truncatedAsar });
  await h.run();
  const s = sandbox(t, h);
  s.boot();
  assert.match(s.messages.join('\n'), /Invalid ASAR file range/);
  assert.equal(fs.existsSync(s.assets), false);
  assert.equal(fs.existsSync(`${s.assets}.unpacking`), false);
});

test('a repeated replacement preserves the original backup and rejects a partial index as ready', async t => {
  const h = importHarness({ data: truncatedAsar });
  await h.run();
  h.nodes.set(`${assetsDir}/index.html`, Buffer.from(indexHtml));
  assert.equal(h.page.hasObsidianAssets(), false);
  h.timers[0]();
  await h.run();
  assert.equal(h.nodes.get(`${assetsDir}.backup/index.html`).toString(), 'old component');
  const s = sandbox(t, h);
  s.boot();
  assertOld(s);
});

test('Ignis recovers the backup on startup after both import renames failed', async t => {
  const h = importHarness();
  const rename = h.io.renameSync;
  h.io.renameSync = (from, to) => {
    if (to === assetsDir) throw Error('destination unavailable');
    rename(from, to);
  };
  await h.run();
  assert.equal(h.nodes.has(assetsDir), false);
  assert.equal(h.nodes.get(`${assetsDir}.backup/index.html`).toString(), 'old component');
  assert.equal(h.timers.length, 0);
  const s = sandbox(t, h);
  s.boot();
  assertOld(s);
});

test('failed Ignis rollback rename leaves an intact backup for the next restart', async t => {
  const h = importHarness({ data: truncatedAsar });
  await h.run();
  const s = sandbox(t, h);
  s.boot({ ...fs, renameSync(from, to) {
    if (from === `${s.assets}.backup`) throw Error('destination unavailable');
    fs.renameSync(from, to);
  } });
  assert.match(s.messages.join('\n'), /rollback failed/);
  assert.equal(fs.existsSync(s.assets), false);
  assert.equal(fs.readFileSync(`${s.assets}.backup/index.html`, 'utf8'), 'old component');
  s.boot();
  assertOld(s);
});

test('a copy failure during a repeated replacement leaves the pending candidate and original backup intact', async () => {
  const h = importHarness({ data: truncatedAsar });
  await h.run();
  h.timers[0]();
  h.nodes.set(sourceUri, Buffer.alloc(0));
  await h.run();
  assert.match(h.statuses.at(-1), /^拷贝失败/);
  assert.deepEqual(h.nodes.get(`${assetsDir}/obsidian.asar`), truncatedAsar);
  assert.equal(h.nodes.get(`${assetsDir}.backup/index.html`).toString(), 'old component');
  assert.equal(h.nodes.get(`${assetsDir}.backup/app.js`).toString(), 'old script');
});

test('restart retires an intact backup when the validated replacement was already published', async t => {
  const h = importHarness({ data: validAsar });
  await h.run();
  const s = sandbox(t, h);
  s.boot({ ...fs, renameSync(from, to) {
    if (to === `${s.assets}.retired`) throw Error('could not retire backup');
    fs.renameSync(from, to);
  } });
  assert.match(s.messages.join('\n'), /backup cleanup failed/);
  assert.equal(fs.readFileSync(path.join(s.assets, 'index.html'), 'utf8'), indexHtml);
  assert.equal(fs.readFileSync(`${s.assets}.backup/index.html`, 'utf8'), 'old component');
  s.boot();
  assert.equal(fs.readFileSync(path.join(s.assets, 'app.js'), 'utf8'), 'new script');
  assert.equal(fs.existsSync(`${s.assets}.backup`), false);
});

test('restart after interrupted first publication retries the original archive', async t => {
  const h = importHarness({ previous: false, data: validAsar });
  await h.run();
  const s = sandbox(t, h);
  fs.renameSync(s.assets, `${s.assets}.discarded`);
  s.boot();
  assert.equal(fs.readFileSync(path.join(s.assets, 'index.html'), 'utf8'), indexHtml);
  assert.equal(fs.existsSync(`${s.assets}.discarded`), false);
});

const captureSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/common/CaptureNode.ets'), 'utf8');
function captureMethod(name) {
  const start = captureSource.search(new RegExp(`^  (?:private )?static (?:async )?${name}\\(`, 'm'));
  assert.notEqual(start, -1, `production method ${name} exists`);
  return captureSource.slice(start, captureSource.indexOf('\n  }', start) + 4)
    .replace(/\bprivate /g, '')
    .replace(/AppStorage\.get<\w+>/g, 'AppStorage.get')
    .replace(/new Promise<void>/g, 'new Promise')
    .replace(/: WebDavConfig \| undefined/g, '')
    .replace(/: (?:common\.UIAbilityContext|Promise<boolean>|RuntimeVault|RuntimeConfig|boolean|number|string|void)\b/g, '')
    .replace(/: Promise<boolean>/g, '');
}

for (const readiness of ['status log', 'HTTP adoption']) {
  test(`CaptureNode publishes the actual sandbox root before readiness via ${readiness}`, async () => {
    const filesDir = '/app';
    const candidate = '/storage/Download/vitreus';
    const state = { vaultRootPath: candidate };
    const effects = [];
    const raw = `[cpp] vault root -> sandbox (native probe FAILED on ${candidate})\n[ignis] Server running`;
    const context = vm.createContext({
      AppStorage: { get: key => state[key], setOrCreate(key, value) { state[key] = value; if (key === 'ignisReady') { effects.push(['ready', state.vaultRootPath]); } } },
      VaultRootSettings: { load: () => ({ uri: '' }), resetAiGrantsIfRootChanged: () => {} },
      QuickCapture: { readVaultRootFile: () => candidate, saveVaultRoot(_context, root) { state.vaultRootPath = root; effects.push(['save', root]); } },
      WebDavRuntime: { prepare: async () => ({ json: '{"vaults":[]}', key: '' }) },
      fs: { accessSync: () => true, unlinkSync: () => {} },
      util: { TextDecoder: class { decodeToString(bytes) { return Buffer.from(bytes).toString(); } } },
      startNodeServer: (_entry, _status, root, _runtime, strict) => {
        assert.equal(root, candidate);
        assert.equal(strict, false);
      }
    });
    const methods = ['start', 'ready', 'adoptRunning', 'publishSandboxFallback'];
    vm.runInContext(`class CaptureNode { ${methods.map(captureMethod).join('\n')} }; globalThis.capture = CaptureNode;`, context);
    Object.assign(context.capture, { bundleReady: () => true, waitReady: async () => readiness === 'status log', alive: async () => true,
      readTail: statusPath => { assert.equal(statusPath, '/app/node-status.txt'); return Buffer.from(raw); } });
    assert.equal(await context.capture.start({ filesDir }), true);
    assert.equal(state.vaultRootPath, '/app/vaults');
    assert.deepEqual(effects[0], ['save', '/app/vaults']);
    assert.ok(effects.slice(1).every(effect => effect[0] === 'ready' && effect[1] === '/app/vaults'));
  });
}

test('failures expose management; native deployment and readiness checks remain', () => {
  assert.match(source, /this\.showStartupManagement\(\);\s*this\.typeStatus\('启动失败/);
  assert.match(source, /await this\.deployIgnis\(\)/);
  assert.match(source, /raw\.includes\('Server running'\)/);
  assert.match(source, /this\.scheduleReadyPage\(this\.compactStartup \? 180 : 550\)/);
  assert.match(source, /Button\('打开运行管理'\)/);
});
