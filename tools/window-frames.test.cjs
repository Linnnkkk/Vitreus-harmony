const assert = require('node:assert/strict');
const fs = require('node:fs');
const { stripTypeScriptTypes } = require('node:module');
const path = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');

const ets = path.join(__dirname, '../entry/src/main/ets');
const source = fs.readFileSync(path.join(ets, 'common/WindowFrames.ets'), 'utf8');
const start = source.indexOf('export function clampFrame');
const body = source.slice(start, source.indexOf('\n}\n', start) + 2).replace(/^export /, '');
const clampFrame = vm.runInNewContext('const MIN_SIZE = 320;\n' + stripTypeScriptTypes(body) + '\nclampFrame');
const area = { left: 0, top: 40, width: 2560, height: 1560 };
const clamp = (frame) => ({ ...clampFrame({ max: false, ...frame }, area) });

test('a remembered frame inside the screen is restored unchanged', () => {
  assert.deepEqual(clamp({ x: 300, y: 200, w: 1400, h: 900 }), { x: 300, y: 200, w: 1400, h: 900, max: false });
});

test('a frame from a larger or shifted display is pulled back onto this screen', () => {
  assert.deepEqual(clamp({ x: 3000, y: 1500, w: 1400, h: 900 }), { x: 1160, y: 700, w: 1400, h: 900, max: false });
  assert.deepEqual(clamp({ x: -500, y: 0, w: 4000, h: 3000 }), { x: 0, y: 40, w: 2560, h: 1560, max: false });
});

test('a tiny frame is grown to a usable size', () => {
  assert.deepEqual(clamp({ x: 10, y: 50, w: 100, h: 80 }), { x: 10, y: 50, w: 320, h: 320, max: false });
});

test('main and vault windows restore and track their own frames', () => {
  const entry = fs.readFileSync(path.join(ets, 'entryability/EntryAbility.ets'), 'utf8');
  assert.match(entry, /WindowFrames\.restoreMain\(this\.context\.filesDir, windowStage, mainWindow\)/);
  assert.ok(entry.indexOf("WindowFrames.restoreMain(") < entry.indexOf("windowStage.loadContent(this.desktopCompanion"),
    'restore before content loads, so the window does not jump after it is shown');
  const frames = fs.readFileSync(path.join(ets, 'common/WindowFrames.ets'), 'utf8');
  const main = frames.slice(frames.indexOf('static async restoreMain('), frames.indexOf('static track('));
  assert.match(main, /stage\.setWindowRectAutoSave\(true\)/, 'the system places the main window at launch');
  assert.match(main, /if \(enabled && systemHasIt\) \{ return; \}/, 'no second move once the system has a saved rect');
  assert.match(main, /await WindowFrames\.restore\(filesDir, win, 'main'\)/, 'first launch and unsupported devices still move it');
  const page = fs.readFileSync(path.join(ets, 'pages/VaultWindowPage.ets'), 'utf8');
  assert.match(page, /WindowFrames\.restore\(ctx\.filesDir, win, 'vault:' \+ vault\)/);
  assert.match(page, /this\.pickerOpen = true;\n\s*this\.frameVault = '';/, 'stop recording while back at the vault picker');
});
