const assert = require('node:assert/strict');
const fs = require('node:fs');
const { stripTypeScriptTypes } = require('node:module');
const path = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');

const root = path.join(__dirname, '../entry/src/main/ets');
const ability = fs.readFileSync(path.join(root, 'entryability/ShareAbility.ets'), 'utf8');
const desktopBar = fs.readFileSync(path.join(root, 'components/DesktopWindowBar.ets'), 'utf8');
const desktopCheck = desktopBar.match(/export (function isDesktopWindowDevice[^]*?\n})/)[1];
const presentation = ability.match(/  private pageForMode[^]*?(?=  \/\/ 官方 API)/)[0];
const widget = 'pages/WidgetView';
const share = 'pages/ShareCapture';
const transparent = '#00000000';
const solid = '#171A33';

function harness(deviceType, { status = 4, beforeMaximize } = {}) {
  const calls = [];
  const sandbox = {
    deviceInfo: { deviceType },
    Theme: { CARD_SOLID: solid },
    window: {
      WindowStatusType: { FLOATING: 4 },
      MaximizePresentation: { ENTER_IMMERSIVE_DISABLE_TITLE_AND_DOCK_HOVER: 3 },
    },
    hilog: { warn: (...args) => calls.push(['warn', ...args]) },
    DOMAIN: 0,
    TAG: 'ShareAbility',
    AppStorage: { get: () => undefined },
  };
  const Harness = vm.runInNewContext(stripTypeScriptTypes(`
    ${desktopCheck}
    class Harness { ${presentation} }
    Harness
  `), sandbox);
  const app = Object.assign(new Harness(), {
    pageLoadSeq: 1,
    windowStage: {},
    tabletCardStage: null,
    tabletPresentation: Promise.resolve(),
  });
  function windowMock() {
    return {
      getWindowStatus: () => status,
      async maximize(mode) {
        calls.push(['maximize', mode]);
        await beforeMaximize?.();
      },
      setWindowBackgroundColor(color) { calls.push(['background', color]); },
      async recover() { calls.push(['recover']); },
    };
  }
  function present(page, seq = app.pageLoadSeq) {
    app.applyCardWindowPresentation(windowMock(), page, seq);
    return app.tabletPresentation;
  }
  function reopen() {
    app.windowStage.getMainWindowSync = windowMock;
    app.pendingMode = 'widgetView';
    app.loadedPage = widget;
    app.switchPageIfNeeded();
    return app.tabletPresentation;
  }
  return { app, calls, present, reopen };
}

for (const [type, color] of [['phone', transparent], ['2in1', solid], ['desktop', solid]]) {
  test(`${type} uses the card background without tablet window operations`, async () => {
    const { app, calls, present } = harness(type);
    assert.equal(app.contentBackground(widget), color);
    assert.equal(app.contentBackground(share), transparent);
    await present(widget);
    await present(share);
    assert.deepEqual(calls, []);
  });
}

test('a floating tablet card maximizes and restores the original window on share', async () => {
  const { app, calls, present } = harness('tablet');
  assert.equal(app.contentBackground(widget), transparent);
  await present(widget);
  await present(share, ++app.pageLoadSeq);
  assert.deepEqual(calls, [['maximize', 3], ['background', transparent], ['recover']]);
  assert.equal(app.tabletCardStage, null);
});

test('tablet card still applies a transparent background when maximize is unavailable', async () => {
  const { calls, present } = harness('tablet', { beforeMaximize: () => { throw new Error('unsupported'); } });
  await present(widget);
  assert.deepEqual(calls.map(call => call[0]), ['maximize', 'warn', 'background']);
  assert.deepEqual(calls[2], ['background', transparent]);
});

test('a fullscreen tablet card stays transparent without restoring an unrelated window', async () => {
  const { app, calls, present } = harness('tablet', { status: 1 });
  await present(widget);
  await present(share, ++app.pageLoadSeq);
  assert.deepEqual(calls, [['background', transparent]]);
});

test('reopening a tablet card reapplies presentation without reloading the page', async () => {
  const { calls, reopen } = harness('tablet');
  await reopen();
  assert.deepEqual(calls, [['maximize', 3], ['background', transparent]]);
});

test('reopening a phone or desktop card leaves the existing window alone', async () => {
  for (const type of ['phone', '2in1', 'desktop']) {
    const { calls, reopen } = harness(type);
    await reopen();
    assert.deepEqual(calls, []);
  }
});

test('a share request during tablet maximize recovers after the card stops being current', async () => {
  let beginMaximize;
  let finishMaximize;
  const started = new Promise(resolve => { beginMaximize = resolve; });
  const pending = new Promise(resolve => { finishMaximize = resolve; });
  const { app, calls, present } = harness('tablet', {
    beforeMaximize: () => { beginMaximize(); return pending; },
  });
  present(widget);
  await started;
  const switched = present(share, ++app.pageLoadSeq);
  finishMaximize();
  await switched;
  assert.deepEqual(calls, [['maximize', 3], ['recover']]);
});


test('the main app and card restore their own caption when they close independently', async () => {
  const constants = desktopBar.slice(desktopBar.indexOf('const BUTTON_SPACE_FALLBACK'), desktopBar.indexOf('// A WebView keeps'));
  const source = desktopBar.slice(desktopBar.indexOf('let nextDesktopBarOwner'), desktopBar.indexOf('  @Builder'))
    .replace(/@Component\nexport struct/, 'class')
    .replace(/@Prop @Watch\('\w+'\) |@Prop |@State /g, '');
  const Bar = vm.runInNewContext(stripTypeScriptTypes(constants + source + '\n}\nDesktopWindowBar'));
  const calls = [];
  const mount = id => {
    const win = {
      getWindowProperties: () => ({ id }), getWindowDecorHeight: () => 42,
      setWindowDecorVisible: visible => calls.push([id, visible]),
      setWindowDecorHeight: height => calls.push([id, height]),
      getTitleButtonRect: () => ({ width: 136, right: 0, top: 0, height: 0 }), on() {}, off() {},
    };
    const context = { windowStage: { getMainWindow: async () => win } };
    const bar = Object.assign(new Bar(), { active: true, getUIContext: () => ({ getHostContext: () => context }) });
    bar.aboutToAppear();
    return bar;
  };
  const main = mount(1);
  const card = mount(2);
  await new Promise(resolve => setImmediate(resolve));
  const reserves = [];
  main.onReserveChange = width => reserves.push(width);
  main.onButtonRect({ width: 120, right: 8, top: 8, height: 34 });
  assert.deepEqual(reserves, [128]);
  assert.equal(card.buttonSpace, 136);
  main.aboutToDisappear();
  card.aboutToDisappear();
  assert.deepEqual(calls, [[1, false], [1, 37], [2, false], [2, 37], [1, true], [1, 42], [2, true], [2, 42]]);
});

const widgetView = fs.readFileSync(path.join(root, 'pages/WidgetView.ets'), 'utf8');
const placeholderMethod = widgetView.match(/  private showPlaceholder[^]*?(?=\n  private evalJs)/)[0];

for (const [mode, theme, found] of [[0, 'dark', true], [0, 'dark', false], [1, 'light', true]]) {
  test(`card placeholder only requests ${theme} (matching screenshot exists: ${found})`, () => {
    const requests = [];
    const card = vm.runInNewContext(stripTypeScriptTypes(`new (class { ${placeholderMethod} })()`), {
      ConfigurationConstant: { ColorMode: { COLOR_MODE_DARK: 0 } },
      WidgetStore: { shotWidth: () => 324, cacheVault: config => config.vault },
      WidgetSnapshot: {
        shotDir: () => '/shots',
        shot: (dir, vault, file, width, requestedTheme) => {
          requests.push(requestedTheme);
          // A light image exists even when the dark one is missing.
          return requestedTheme === 'light' || found ? { files: [requestedTheme + '.png'] } : undefined;
        },
      },
      fileUri: { getUriFromPath: file => file },
    });
    card.placeholder = ['/shots/previous.png'];
    card.showPlaceholder({ filesDir: '/data', config: { colorMode: mode } }, { vault: 'Notes', file: 'Today.md' });
    assert.deepEqual(requests, [theme]);
    assert.deepEqual(Array.from(card.placeholder), found ? [`/shots/${theme}.png`] : []);
  });
}

test('tablet transparent pages clear the system window container after content loads', () => {
  const share = fs.readFileSync(path.join(root, 'entryability/ShareAbility.ets'), 'utf8');
  const manifest = fs.readFileSync(path.join(root, '../module.json5'), 'utf8');
  assert.match(manifest, /"ohos\.permission\.SET_WINDOW_TRANSPARENT"/);
  assert.match(share, /setWindowContainerColor\('#00000000', '#FF' \+ Theme\.CARD_SOLID\.substring\(1\)\)/);
  // Both content-loaded callbacks apply it; calling before loadContent fails with an empty UI content.
  assert.equal((share.match(/this\.applyTabletContainerColor\(mainWindow, (?:page|target)\);/g) || []).length, 2);
  for (const m of share.matchAll(/this\.applyTabletContainerColor\(mainWindow/g)) {
    const before = share.slice(0, m.index);
    assert.ok(before.lastIndexOf('loadContent(') > before.lastIndexOf('private '), 'called inside a loadContent callback');
  }
});
