const {test}=require('node:test');const assert=require('node:assert/strict');const fs=require('node:fs');const path=require('node:path');
test('desktop tab strip overrides Obsidian window drag regions while toolbar buttons remain clickable', () => {
 const component = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/components/DesktopWindowBar.ets'), 'utf8');
 const script = component.match(/function desktopWebChrome\(reserve: number\): string \{\s*return (`[\s\S]*?`);/)[1];
 const chrome = (reserve) => new Function('reserve', 'EDGE_TRIGGER_HEIGHT', 'return '+script)(reserve, 8);
 const added = [];
 const document = {
   getElementById: id => added.find(element => element.id === id),
   createElement: () => ({}),
   head: { appendChild: element => added.push(element) }
 };
 new Function('document', chrome(164))(document);
 new Function('document', chrome(164))(document);
 assert.equal(added.length, 1);
 assert.match(added[0].textContent, /#vt-bar\{pointer-events:none\} #vt-bar > \*\{pointer-events:auto\}/);
 assert.match(added[0].textContent, /\.workspace-tab-header-container \*,[^{}]*::before,[^{}]*::after\{-webkit-app-region:no-drag!important;app-region:no-drag!important\}/);
 assert.match(added[0].textContent, /--vt-caption-reserve:164px/);
 assert.match(added[0].textContent, /--frame-right-space:var\(--vt-caption-reserve\)/);
 assert.match(added[0].textContent, /mod-top-right-space > \.workspace-tab-header-container\{padding-right:/);
 assert.doesNotMatch(added[0].textContent, /padding-top|margin-top/);
 new Function('document', chrome(0))(document);
 assert.doesNotMatch(added[0].textContent, /--vt-caption-reserve/);
});

test('desktop edge only reveals after a stationary unpressed hover and cancels on leave', () => {
 const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/components/DesktopWindowBar.ets'), 'utf8');
 const {stripTypeScriptTypes} = require('node:module');
 const vm = require('node:vm');
 const methods = source.slice(source.indexOf('  private hideEdge()'), source.indexOf('  @Builder\n  private edgeGrip()'));
 const pending = new Map();
 let serial = 0;
 let status = 'floating';
 let moves = 0;
 const bar = vm.runInNewContext(stripTypeScriptTypes('new (class {' + methods.replaceAll('private ', '') + '})()'), {
   MouseAction: {Move: 'move'}, window: {WindowStatusType: {FLOATING: 'floating'}}, EDGE_REVEAL_DELAY: 150, EDGE_AUTO_HIDE: 2500,
   setTimeout(fn, delay) { if (delay !== 150) { return -2; } pending.set(++serial, fn); return serial; },
   clearTimeout(id) { pending.delete(id); }
 });
 Object.assign(bar, {ready: true, active: true, edgeShown: false, edgeTimer: -1,
   mainWindow: {getWindowStatus: () => status, async startMoving() { moves++; }}});
 const motion = pressedButtons => bar.watchEdge({action: 'move', pressedButtons});
 const elapsed = () => { for (const [id, fn] of pending) { pending.delete(id); fn(); } };
 motion(['left']); motion(undefined);
 assert.equal(pending.size, 0);
 motion([]);
 assert.equal(bar.edgeShown, false);
 assert.equal(pending.size, 1);
 bar.hideEdge(); elapsed();
 assert.equal(bar.edgeShown, false);
 motion([]); motion(['left']); elapsed();
 assert.equal(bar.edgeShown, false);
 motion([]); status = 'maximized'; elapsed();
 assert.equal(bar.edgeShown, false);
 status = 'floating'; motion([]); elapsed();
 assert.equal(bar.edgeShown, true);
 assert.equal(moves, 0);
 const edge = source.slice(source.indexOf('  private edgeGrip()'), source.indexOf('  build()'));
 assert.match(edge, /edgeShown \? EDGE_DRAG_HEIGHT : EDGE_TRIGGER_HEIGHT/);
 assert.match(edge, /edgeShown \? HitTestMode.Block : HitTestMode.Transparent/);
 const down = new Function('event', 'TouchType', edge.split('.onTouch((event: TouchEvent) => {')[1].split('\n    })')[0]);
 down.call(bar, {type:'move'}, {Down:'down'});
 assert.equal(moves, 0);
 down.call(bar, {type:'down'}, {Down:'down'});
 assert.equal(moves, 1);
 bar.hideEdge();
 down.call(bar, {type:'down'}, {Down:'down'});
 assert.equal(moves, 1);
 assert.match(source, /padding\(\{ right: this.buttonSpace \}\)/);
});

test('desktop edge reveals from a resting pointer in a wider band, without the six-dot grip', () => {
 const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/components/DesktopWindowBar.ets'), 'utf8');
 const {stripTypeScriptTypes} = require('node:module');
 const vm = require('node:vm');
 const constants = Object.fromEntries(Array.from(source.matchAll(/^const (EDGE_\w+): number = (\d+);/gm), ([, name, value]) => [name, Number(value)]));
 assert.ok(constants.EDGE_TRIGGER_HEIGHT >= 14, 'trigger band is easy to hit');
 // Measured on a MateBook: the system resize zone lies outside the window and the first
 // row of window pixels reaches the app, so the band starts at the very top edge.
 assert.equal(constants.EDGE_RESIZE_INSET, undefined);
 assert.doesNotMatch(source, /margin\(\{ top: EDGE_/);
 assert.ok(constants.EDGE_DRAG_HEIGHT >= 16, 'revealed strip is easy to grab');
 assert.doesNotMatch(source, /⠿|moveGrip|MOVE_WIDTH/);
 assert.match(source, /this\.onReserveChange\(this\.buttonSpace\)/);
 const methods = source.slice(source.indexOf('  private hideEdge()'), source.indexOf('  @Builder\n  private edgeGrip()'));
 const pending = new Map();
 const bar = vm.runInNewContext(stripTypeScriptTypes('new (class {' + methods.replaceAll('private ', '') + '})()'), {
   MouseAction: {Move: 'move'}, window: {WindowStatusType: {FLOATING: 'floating'}}, EDGE_REVEAL_DELAY: 150, EDGE_AUTO_HIDE: 2500,
   setTimeout(fn, delay) { if (delay !== 150) { return -2; } pending.set(pending.size + 1, fn); return pending.size; }, clearTimeout(id) { pending.delete(id); }
 });
 Object.assign(bar, {ready: true, active: true, edgeShown: false, edgeTimer: -1, mainWindow: {getWindowStatus: () => 'floating'}});
 bar.enterEdge();
 assert.equal(pending.size, 1, 'entering the band starts the reveal without further movement');
 for (const [id, fn] of pending) { pending.delete(id); fn(); }
 assert.equal(bar.edgeShown, true);
 const edge = source.slice(source.indexOf('  private edgeGrip()'), source.indexOf('  build()'));
 assert.match(edge, /\.onHover\(\(inside: boolean\) => \{ this\.hoverEdge\(inside\); \}\)/);
});

for(const name of ['LocalWeb','Index']){
 const source=fs.readFileSync(path.join(__dirname,'../entry/src/main/ets/pages',name+'.ets'),'utf8');
 test(name+': desktop caption overlays a full-height WebView', () => {
  assert.match(source, /\.width\('100%'\)\.height\('100%'\)\s*\}\s*build\(\)\s*\{\s*Stack\(\{ alignContent: Alignment.TopEnd \}\)\s*\{\s*this\.webContent\(\)\s*if \(this\.desktopWindow\)\s*\{\s*DesktopWindowBar\(/);
  assert.match(source, /onReserveChange: \(width: number\).*?desktopWebChrome\(width\)/s);
 });
 assert.match(source, /floatingToolbarScript\(/);
}

test('desktop local mode keeps the new note window button (the caption bar no longer has one)', () => {
 const local=fs.readFileSync(path.join(__dirname,'../entry/src/main/ets/pages/LocalWeb.ets'),'utf8');
 const caption=fs.readFileSync(path.join(__dirname,'../entry/src/main/ets/components/DesktopWindowBar.ets'),'utf8');
 assert.doesNotMatch(caption, /openVaultWindow|startVaultWindow/);
 const label=local.match(/const windowLabel = ([^;]+);/)[1];
 assert.doesNotMatch(label, /desktopWindow/);
 assert.match(label, /this\.vaultWindowSupported/);
});

const toolbar = fs.readFileSync(path.join(__dirname,'../entry/src/main/ets/common/FloatingToolbar.ets'),'utf8');
const template = toolbar.match(/return (`[\s\S]*?`);/)[1];
const makeScript = new Function('showService','windowLabel','windowUri','windowOrigin','return '+template);

function mount(local, origin = 'http://127.0.0.1:6791', trustedOrigin = 'http://127.0.0.1:6791') {
 const calls = [];
 const resize = {};
 function element() {
  return {
   style: {}, attrs: {}, children: [], events: {},
   appendChild(child) { this.children.push(child); },
   addEventListener(type, fn) { this.events[type] = fn; },
   setAttribute(name, value) { this.attrs[name] = value; },
   setPointerCapture() {},
   removeAttribute(name) { delete this.attrs[name]; },
   toggleAttribute(name, value) { if (value) this.attrs[name] = ''; else delete this.attrs[name]; },
   querySelector(selector) { return this.children.find(child => '#' + child.id === selector); },
   get offsetWidth() { return 144; },
   get offsetHeight() { return this.children.length > 2 ? 94 : 44; },
   getBoundingClientRect() {
    const [, left, top] = this.style.transform.match(/translate3d\(([-\d.]+)px,([-\d.]+)px,0\)/);
    return {left:Number(left),top:Number(top)};
   },
  };
 }
 const document = {body:element(),head:element(),createElement:element};
 const location = {origin,reload:()=>calls.push('reload'),set href(value){ calls.push(value); }};
 const window = {innerWidth:360,innerHeight:800,location,__vtSrvPanel:()=>calls.push('panel'),
  addEventListener:(type,fn)=>{resize[type]=fn;}};
 const script = makeScript(local,'多个窗口','vitreus://new-vault-window',trustedOrigin);
 new Function('document','location','window','setTimeout','clearTimeout',script)(document,location,window,()=>1,()=>{});
 const [bar] = document.body.children;
 const event=(type,target,y=400,x=320)=>bar.events[type]({type,pointerId:1,button:0,clientX:x,clientY:y,
  target:{closest:()=>target},preventDefault(){}});
 return {bar,calls,window,event,resize:resize.resize,style:document.head.children[0].textContent};
}

test('return and refresh share the first row, with optional commands at the outer end of the second row', () => {
 const local = mount(true);
 const remote = mount(false);
 assert.match(local.style, /#vt-a\{grid-area:1\/1\/2\/3/);
 assert.match(local.style, /#vt-b\{grid-area:1\/3/);
 assert.match(local.style, /#vt-c\{grid-area:2\/3/);
 assert.match(local.style, /#vt-new-window\{grid-area:2\/3/);
 assert.match(local.style, /data-window\] > #vt-c\{grid-column:2/);
 assert.deepEqual(local.bar.children.map(button => button.id), ['vt-a','vt-b','vt-c','vt-new-window']);
 assert.deepEqual(remote.bar.children.map(button => button.id), ['vt-a','vt-b','vt-new-window']);
 const windows = local.bar.children[3];
 assert.match(windows.innerHTML, /^<svg/);
 assert.doesNotMatch(windows.innerHTML, /多个窗口/);
 assert.equal(windows.attrs['aria-label'], '多个窗口');
 assert.equal(mount(true,'https://remote.example').bar.children.length, 3);
});

test('the visible half first expands the toolbar, then each button invokes only its own action', () => {
 const h = mount(true);
 h.event('pointerdown', null);
 h.event('pointerup', null);
 assert.deepEqual(h.calls, []);
 const [back, refresh] = h.bar.children;
 h.event('pointerdown', refresh);
 h.event('pointerup', null);
 assert.ok('data-collapsed' in h.bar.attrs);
 h.event('pointerdown', back);
 h.event('pointerup', null);
 back.events.click({detail:0});
 assert.deepEqual(h.calls, []);
 assert.equal(back.attrs['aria-expanded'], 'true');
 for (const button of h.bar.children) {
  h.event('pointerdown', button);
  h.event('pointerup', null);
 }
 assert.deepEqual(h.calls, ['vitreus://switch','reload','panel','vitreus://new-vault-window']);
});

test('dragging snaps to the opposite edge and rotation keeps the return button in bounds', () => {
 const h = mount(true);
 const [back, refresh] = h.bar.children;
 h.event('pointerdown', back);
 h.event('pointerup', null);
 h.event('pointerdown', refresh);
 h.event('pointermove', null, 1000, 0);
 assert.equal(h.bar.getBoundingClientRect().top, 706);
 h.event('pointerup', null);
 assert.deepEqual(h.calls, []);
 assert.equal(h.bar.getBoundingClientRect().left, -116);
 assert.ok(!('data-right' in h.bar.attrs));
 h.window.innerHeight = 360;
 h.resize();
 assert.equal(h.bar.getBoundingClientRect().top, 266);
 h.event('pointerdown', back);
 h.event('pointerup', null);
 assert.deepEqual(h.bar.getBoundingClientRect(), {left:8,top:266});
});

test('collapsed controls retain their layout, fade, and remove other controls from tab order', () => {
 const h = mount(true);
 const [back, ...other] = h.bar.children;
 assert.match(h.style, /data-collapsed\]\{opacity:\.55\}/);
 assert.match(h.style, /transition:transform .*opacity/);
 // Only a slim 28px tab of the return button stays on screen.
 assert.equal(h.bar.getBoundingClientRect().left, 332);
 assert.match(h.style, /data-collapsed\] > #vt-a\{height:36px;margin-top:4px\}/);
 assert.match(h.style, /data-collapsed\] > #vt-a svg\{inset-inline-start:4px\}/);
 assert.equal(back.attrs['aria-expanded'], 'false');
 assert.ok(other.every(button => button.tabIndex === -1));
 back.events.click({detail:0});
 assert.equal(h.bar.getBoundingClientRect().left, 208);
 assert.ok(other.every(button => button.tabIndex === 0));
 assert.deepEqual(h.calls, []);
});

test('the page reports the pointer entering the top band, because Web keeps those mouse events', () => {
 const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/components/DesktopWindowBar.ets'), 'utf8');
 const script = source.match(/function desktopWebChrome\(reserve: number\): string \{\s*return (`[\s\S]*?`);/)[1];
 const chrome = new Function('reserve', 'EDGE_TRIGGER_HEIGHT', 'return ' + script);
 const window = { innerWidth: 1000, vtDesktopEdge: { edge: inside => reports.push(inside) } };
 const listeners = {};
 const reports = [];
 let clock = 1000;
 const document = {
   getElementById: () => null, createElement: () => ({}), head: { appendChild() {} },
   addEventListener: (type, fn) => { (listeners[type] = listeners[type] || []).push(fn); },
 };
 const run = () => new Function('document', 'window', 'Date', chrome(164, 14))(document, window, { now: () => clock });
 run(); run();
 assert.equal(listeners.mousemove.length, 1, 'installed once');
 const move = (clientY, buttons = 0) => listeners.mousemove[0]({ clientY, buttons });
 move(300); assert.deepEqual(reports, []);
 move(5); assert.deepEqual(reports, [true]);
 move(3); assert.deepEqual(reports, [true], 'no flood while resting in the band');
 clock += 200; move(2); assert.deepEqual(reports, [true, true], 'refreshes so a hidden strip can come back');
 move(40); assert.deepEqual(reports, [true, true, false]);
 move(4, 1); assert.deepEqual(reports, [true, true, false], 'dragging a tab through the top does not reveal');
 move(300); listeners.mouseout[0]({ relatedTarget: null, buttons: 0, clientX: 500, clientY: 300 });
 assert.deepEqual(reports, [true, true, false], 'leaving through a side does nothing new');
 move(60); listeners.mouseout[0]({ relatedTarget: null, buttons: 0, clientX: 500, clientY: -3 });
 assert.deepEqual(reports, [true, true, false, true], 'flinging out through the top reveals the strip');
 move(300); assert.deepEqual(reports, [true, true, false, true, false], 'coming back into the page hides it');
 listeners.mouseout[0]({ relatedTarget: null, buttons: 1, clientX: 500, clientY: -3 });
 assert.deepEqual(reports, [true, true, false, true, false], 'dragging out through the top does not reveal');
});

test('pages with a WebView forward the band signal to the desktop bar', () => {
 const bar = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/components/DesktopWindowBar.ets'), 'utf8');
 assert.match(bar, /@Prop @Watch\('onWebEdge'\) webEdge: number = 0;/);
 assert.match(bar, /export const DESKTOP_EDGE_PROXY: string = 'vtDesktopEdge';/);
 assert.equal((bar.match(/window\.vtDesktopEdge/g) || []).length, 2);
 for (const name of ['Index', 'LocalWeb', 'VaultWindowPage']) {
  const page = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/pages', name + '.ets'), 'utf8');
  assert.match(page, /registerJavaScriptProxy\(this\.edgeBridge, DESKTOP_EDGE_PROXY, \['edge'\]\)/, name);
  assert.match(page, /DesktopWindowBar\(\{[^}]*webEdge: this\.webEdge/s, name);
 }
});

test('a revealed strip that the pointer never reaches hides itself, and looks like a rounded translucent bar', () => {
 const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/components/DesktopWindowBar.ets'), 'utf8');
 const {stripTypeScriptTypes} = require('node:module');
 const vm = require('node:vm');
 const methods = source.slice(source.indexOf('  private hideEdge()'), source.indexOf('  @Builder\n  private edgeGrip()'));
 const timers = new Map();
 const bar = vm.runInNewContext(stripTypeScriptTypes('new (class {' + methods.replaceAll('private ', '') + '})()'), {
   MouseAction: {Move: 'move'}, window: {WindowStatusType: {FLOATING: 'floating'}}, EDGE_REVEAL_DELAY: 150, EDGE_AUTO_HIDE: 2500,
   setTimeout(fn, delay) { const id = timers.size + 10; timers.set(id, {fn, delay}); return id; }, clearTimeout(id) { timers.delete(id); }
 });
 Object.assign(bar, {ready: true, active: true, edgeShown: false, edgeTimer: -1, hideTimer: -1, edgeHovered: false,
   mainWindow: {getWindowStatus: () => 'floating'}});
 const fire = delay => { for (const [id, t] of timers) { if (t.delay === delay) { timers.delete(id); t.fn(); } } };
 bar.enterEdge(); fire(150);
 assert.equal(bar.edgeShown, true);
 fire(2500);
 assert.equal(bar.edgeShown, false, 'not reached within the grace period');
 bar.enterEdge(); fire(150); bar.hoverEdge(true); fire(2500);
 assert.equal(bar.edgeShown, true, 'stays while the pointer is on it');
 bar.hoverEdge(false);
 assert.equal(bar.edgeShown, false);
 const edge = source.slice(source.indexOf('  private edgeGrip()'), source.indexOf('  build()'));
 assert.match(edge, /\.borderRadius\(EDGE_STRIP_RADIUS\)/);
 assert.match(edge, /\.backdropBlur\(/);
 assert.match(edge, /\.opacity\(this\.edgeShown \? 1 : 0\)/);
 assert.doesNotMatch(edge, /#B03B4561/);
});
