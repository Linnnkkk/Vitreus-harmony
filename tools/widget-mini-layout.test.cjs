const test = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const path = require('node:path');

// 用户反馈两件事：小窗（查看笔记卡片的玻璃小窗）内容利用率低；点 ↻ 刷新时屏幕上会出现全屏遮罩。
// 这里守住落点：默认框铺满可用区域、页头/留白收紧、正文按可用宽度排版、
// 刷新只浮一个「更新卡片中」的小提示且不接管触摸。
const source = readFileSync(path.join(__dirname, '../entry/src/main/ets/pages/WidgetView.ets'), 'utf8');
const start = source.slice(source.indexOf('private async start('), source.indexOf('private openScript('));

test('the mini window opens 15% in from every edge and keeps older saved frames out', () => {
  assert.match(source, /const FRAME_VERSION = 2;/);
  assert.match(source, /r = \[0\.15, 0\.15, 0\.70, 0\.70\];/);
  // 旧版存的框（没有版本号）不再沿用，否则按旧默认调的顶部留白会显得更空
  assert.match(source, /if \(Number\(m\['v'\]\) === FRAME_VERSION &&/);
  assert.match(source, /v: FRAME_VERSION, x: this\.frameX \/ this\.rootW/);
});

test('tablet uses the phone frame with a solid panel and no shadow', () => {
  assert.doesNotMatch(source, /widget-mini-tablet-frame/);
  assert.match(source, /if \(first\) \{[^]*?r = \[0\.15, 0\.15, 0\.70, 0\.70\];/);
  assert.match(source, /\.backgroundBlurStyle\(this\.desktop \|\| this\.tablet \? BlurStyle\.NONE/);
  assert.match(source, /\.backgroundColor\(Color\.Transparent\)\s*\.opacity\(this\.shown \? 1 : 0\)/);
  assert.match(source, /\.shadow\(\{ radius: this\.desktop \|\| this\.tablet \? 0 : 40/);
});

test('chrome around the note is thin so the note gets the room', () => {
  assert.match(source, /Column\(\{ space: 6 \}\)/);
  assert.match(source, /\.padding\(\{ top: this\.desktop \? 0 : 8, bottom: 8, left: 8, right: 8 \}\)/);
  assert.match(source, /\.height\(24\)\n          \.id\('widget-mini-drag-handle'\)/);
});

test('the note inside the mini window uses the available width', () => {
  assert.match(source, /--file-line-width:100%!important;/);
  assert.match(source, /\.markdown-preview-sizer\{max-width:100%!important;\}/);
  // 不动 .markdown-preview-view 的左右内边距：那是浮动控件的锚点，改了会压住标题
  assert.doesNotMatch(source, /\.markdown-preview-view\{padding-left/);
});

test('a card refresh shows a small hint instead of the whole window', () => {
  const quietBranch = start.slice(start.indexOf('const refreshOnly'), start.indexOf('const context = this.ctx()'));
  assert.match(quietBranch, /this\.updating = refreshOnly;/);
  assert.match(quietBranch, /setTouchable\(false, seq\)/);
  // 只有「直接点卡片打开」那一支才 reveal；刷新那一支不弹整窗
  const onlyQuietArm = quietBranch.slice(quietBranch.indexOf('if (this.quiet) {'), quietBranch.indexOf('} else {'));
  assert.doesNotMatch(onlyQuietArm, /this\.reveal\(\)/);
  assert.equal(start.match(/this\.reveal\(\)/g).length, 1);
  assert.match(source, /Text\('更新卡片中'\)/);
  assert.match(source, /\.id\('widget-mini-updating'\)/);
  assert.match(source, /\.hitTestBehavior\(HitTestMode\.None\)/);
  // 刷新失败：收起隐藏窗口，卡片自己说明「刷新失败 · 点击打开」
  assert.match(start, /if \(this\.quiet\) \{\s*ObsidianSession\.cardNote\(formId, '刷新失败 · 点击打开'\);/);
  assert.match(start, /this\.endQuiet\(\);/);
});

test('closing after an edit puts the same hint up while the card is updated', () => {
  const close = source.slice(source.indexOf('  private async close('), source.indexOf('  private framePath('));
  assert.match(close, /this\.updating = true;/);
  assert.match(close, /this\.updating = false;/);
  // 提示必须夹在「前台取卡片」那段里：先关掉触摸、再浮提示、取完才收起
  const start = close.indexOf('this.setTouchable(false, seq)');
  const foreground = close.slice(start, close.indexOf('this.setTouchable(true, seq)', start));
  assert.ok(foreground.length > 0, 'foreground update branch found');
  assert.match(foreground, /this\.updating = true;/);
  assert.match(foreground, /await this\.saveNative\(config\);/);
});

test('no hint while the user is editing inside the mini window', () => {
  // 提示只在「卡片 ↻」和「关窗后更新卡片」两处出现：编辑中（保存、停手自动取）不许打扰
  const raises = source.match(/this\.updating = true;/g) || [];
  assert.equal(raises.length, 1, 'only the close-time update raises the hint');
  const close = source.slice(source.indexOf('  private async close('), source.indexOf('  private framePath('));
  assert.match(close, /this\.updating = true;/);
  for (const name of ['saveNow', 'idleCheck', 'saveNative', 'tickFromCard']) {
    const at = source.indexOf(`  private async ${name}(`) >= 0 ? source.indexOf(`  private async ${name}(`) : source.indexOf(`  private ${name}(`);
    assert.notEqual(at, -1, name);
    const body = source.slice(at, source.indexOf('\n  }', at));
    assert.doesNotMatch(body, /this\.updating = true;/, name + ' must not raise the hint');
  }
});
