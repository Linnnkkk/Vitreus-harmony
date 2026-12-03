const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { test } = require('node:test');

const archive = path.join(__dirname, '../entry/src/main/resources/rawfile/ignis-server.zip');
const read = (member) => execFileSync('python3', ['-c',
  'import zipfile,sys;sys.stdout.buffer.write(zipfile.ZipFile(sys.argv[1]).read(sys.argv[2]))', archive, member],
{ maxBuffer: 12 * 1024 * 1024 }).toString();

test('quick capture skips the same bin folder the bundled server moves deleted notes to', () => {
  const server = read('apps/ignis-server/server/index.js');
  const bundled = /var TRASH_BIN_NAME = "([^"]+)";/.exec(server)?.[1];
  assert.ok(bundled, 'the bundled server names its bin');
  const capture = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/common/QuickCapture.ets'), 'utf8');
  assert.equal(/const TRASH_BIN_NAME = '([^']+)';/.exec(capture)?.[1], bundled);
  assert.match(capture, /n\.startsWith\('\.'\) \|\| n === TRASH_BIN_NAME/);
  assert.match(server, /entry\.name\.startsWith\("\."\) \|\| entry\.name === TRASH_BIN_NAME/, 'the server does not list it as a vault');
});

test('the bundled shim answers Obsidian\'s trash channel through the visible bin', () => {
  const shim = read('packages/shim/dist/shim-loader.js');
  assert.match(shim, /trash: \(fullPath\) => \{[\s\S]{0,400}fsShim\._trashToBin\(path\)/);
  assert.match(shim, /_trashToBin: fsSync\.trashSync/);
  assert.match(shim, /requestSync\("POST", "\/trash"/);
});
