const assert = require('node:assert/strict');
const path = require('node:path');
const vm = require('node:vm');
const { execFileSync } = require('node:child_process');
const { test } = require('node:test');

const archive = path.join(__dirname, '../entry/src/main/resources/rawfile/ignis-server.zip');
const shim = execFileSync('python3', ['-c',
  'import zipfile,sys;sys.stdout.buffer.write(zipfile.ZipFile(sys.argv[1]).read("packages/shim/dist/shim-loader.js"))', archive],
{ maxBuffer: 12 * 1024 * 1024 }).toString();
const section = shim.slice(shim.indexOf('// packages/shim/src/globals/file-drop.js'), shim.indexOf('// packages/shim/src/globals/index.js'));

function load() {
  const listeners = {};
  class File { constructor(parts, name, opts = {}) { this.parts = parts; this.name = name; this.type = opts.type || ''; this.lastModified = opts.lastModified; } }
  const proto = {};
  const window = { DataTransferItem: { prototype: proto }, addEventListener: (t, fn, capture) => { listeners[t] = { fn, capture }; } };
  proto.getAsFile = function () { return this.file; };
  const ctx = vm.createContext({ window, File });
  vm.runInContext(section + '\ninstallDropFileNames(); installFileDropGuard();', ctx);
  return { window, File, proto, listeners };
}

test('the bundled shim installs both file-drop fixes at startup', () => {
  assert.ok(section.length > 0, 'file-drop module is bundled');
  assert.match(shim, /installDropFileNames\(\);\n\s*installFileDropGuard\(\);\n\s*\}/);
});

test('an image dropped from another app keeps its own name; a pasted one does not', () => {
  const { window, File, proto } = load();
  const item = { file: new File([1], 'IMG_0001.jpg', { type: 'image/jpeg', lastModified: 5 }) };
  window.event = { type: 'drop' };
  const dropped = proto.getAsFile.call(item);
  assert.equal(dropped.name, 'IMG_0001.jpg');
  assert.equal(dropped.type, '');
  window.event = { type: 'paste' };
  assert.equal(proto.getAsFile.call(item), item.file);
});

test('a file dropped outside any drop zone cannot navigate the app away', () => {
  const { listeners } = load();
  for (const type of ['dragover', 'drop']) {
    assert.ok(listeners[type] && !listeners[type].capture, `${type} listened in the bubble phase`);
    let prevented = false;
    listeners[type].fn({ type, dataTransfer: { types: ['Files'] }, preventDefault: () => { prevented = true; } });
    assert.equal(prevented, true);
    prevented = false;
    listeners[type].fn({ type, dataTransfer: { types: ['text/plain'] }, preventDefault: () => { prevented = true; } });
    assert.equal(prevented, false);
  }
});
