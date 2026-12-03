const assert = require('node:assert/strict');
const path = require('node:path');
const vm = require('node:vm');
const { execFileSync } = require('node:child_process');
const { test } = require('node:test');

const archive = path.join(__dirname, '../entry/src/main/resources/rawfile/ignis-server.zip');
const shim = execFileSync('python3', ['-c',
  'import zipfile,sys;sys.stdout.buffer.write(zipfile.ZipFile(sys.argv[1]).read("packages/shim/dist/shim-loader.js"))', archive],
{ maxBuffer: 12 * 1024 * 1024 }).toString();
const between = (a, b) => shim.slice(shim.indexOf(a), shim.indexOf(b, shim.indexOf(a)));
const childProcess = between('var PANDOC_HINT', '// packages/shim/src/node/events.js');
const events = between('// packages/shim/src/node/events.js', '\n  // packages/');

function load() {
  const notices = [];
  const ctx = vm.createContext({ setTimeout, window: { __ignis: { obsidian: { Notice: function (text) { notices.push(text); } } } } });
  vm.runInContext(events + childProcess + '\nthis.cp = { exec, execFile, spawn, execSync, spawnSync };', ctx);
  return { cp: ctx.cp, notices };
}

test('a plugin calling pandoc gets a Node-style ENOENT and one readable notice', async () => {
  const { cp, notices } = load();
  const err = await new Promise((resolve) => cp.exec('"pandoc" "a.md" -o "a.docx"', {}, (e) => resolve(e)));
  assert.equal(err.code, 'ENOENT');
  assert.match(err.message, /导出为 PDF/);
  const child = cp.spawn('/usr/local/bin/pandoc', ['--version']);
  const seen = await new Promise((resolve) => child.on('error', (e) => resolve(e.code)));
  assert.equal(seen, 'ENOENT');
  assert.equal(cp.spawnSync('pandoc', []).error.code, 'ENOENT');
  assert.throws(() => cp.execSync('pandoc -v'), /Pandoc/);
  assert.equal(notices.length, 1);
});

test('other programs fail quietly with their own name in the error', async () => {
  const { cp, notices } = load();
  const err = await new Promise((resolve) => cp.execFile('git', ['status'], (e) => resolve(e)));
  assert.equal(err.code, 'ENOENT');
  assert.match(err.message, /“git”/);
  assert.equal(notices.length, 0);
});
