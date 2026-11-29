// Renders the floating service panel script from LocalWeb.ets in a tiny DOM and
// checks the server tab against the server page: public access lives here too.
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');

const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/pages/LocalWeb.ets'), 'utf8');
const script = source.match(/runJavaScript\(`(\(function\(\)\{if\(window\.__vtSrvP\)[\s\S]*?\}\)\(\);)`\)/)[1];

function render(state) {
  const sent = [];
  const byId = {};
  function element(tag) {
    const node = {
      tagName: tag, style: { cssText: '' }, children: [], attrs: {}, parentNode: null, _text: '',
      appendChild(child) { child.parentNode = this; this.children.push(child); if (child.id) byId[child.id] = child; return child; },
      insertBefore(child) { child.parentNode = this; this.children.unshift(child); return child; },
      remove() {},
      setAttribute(name, value) { this.attrs[name] = String(value); },
      getAttribute(name) { return name in this.attrs ? this.attrs[name] : null; },
      removeAttribute(name) { delete this.attrs[name]; },
      addEventListener() {},
      click() { if (this.href) sent.push(this.href.replace('vitreus://', '')); },
      set textContent(value) { this._text = String(value); this.children = []; },
      get textContent() { return this._text + this.children.map((child) => child.textContent).join(''); },
      set innerHTML(value) { this._text = ''; this.children = []; },
    };
    return node;
  }
  const body = element('body');
  const document = {
    body, head: element('head'), createElement: element, addEventListener() {},
    getElementById: (id) => byId[id] || null,
  };
  const window = { __vtSrvState: state };
  global.__panelWindow = window;
  new Function('window', 'document', 'setTimeout', script)(window, document, () => 0);
  window.__vtSrvPanel();
  const panel = body.children.find((child) => child.id === 'vt-srv-panel');
  const all = [];
  (function walk(node) { all.push(node); node.children.forEach(walk); })(panel);
  const switchNamed = (label) => all.find((node) => node.className === 'vtswitch' && node.attrs['aria-label'] === label);
  return { text: panel.textContent, sent, all, switchNamed };
}

const running = { known: true, busy: false, running: true, addr: 'http://192.168.0.2:5000', user: 'u', tls: false, vip: true };

test('a running server offers public access, off by default', () => {
  const view = render({ ...running, pubKnown: true, pubEnabled: false, pubUrl: '' });
  const toggle = view.switchNamed('公网访问');
  assert.ok(toggle, view.text);
  assert.equal(toggle.attrs['aria-checked'], 'false');
  assert.equal(toggle.disabled, false);
  view.sent.length = 0;
  toggle.onclick();
  assert.deepEqual(view.sent, ['pub-on']);
  assert.doesNotMatch(view.text, /复制公网地址/);
});

test('enabled public access shows its address, a copy action, and turns off', () => {
  const view = render({ ...running, pubKnown: true, pubEnabled: true, pubUrl: 'https://a-b.trycloudflare.com' });
  assert.match(view.text, /https:\/\/a-b\.trycloudflare\.com/);
  assert.ok(view.all.some((node) => node.href === 'vitreus://pub-copy' && /复制公网地址/.test(node.textContent)));
  const toggle = view.switchNamed('公网访问');
  assert.equal(toggle.attrs['aria-checked'], 'true');
  view.sent.length = 0;
  toggle.onclick();
  assert.deepEqual(view.sent, ['pub-off']);
});

test('reconnecting public access has no address to copy yet', () => {
  const view = render({ ...running, pubKnown: true, pubEnabled: true, pubUrl: '' });
  assert.match(view.text, /正在连接公网…/);
  assert.ok(!view.all.some((node) => node.href === 'vitreus://pub-copy'));
});

test('non-members cannot turn public access on but can still turn it off', () => {
  assert.equal(render({ ...running, vip: false, pubKnown: true, pubEnabled: false }).switchNamed('公网访问').disabled, true);
  assert.equal(render({ ...running, vip: false, pubKnown: true, pubEnabled: true, pubUrl: 'https://x.trycloudflare.com' })
    .switchNamed('公网访问').disabled, false);
});

test('public access stays visible and disabled while busy, unknown, or with the server stopped', () => {
  for (const state of [
    { ...running, busy: true, pubKnown: true, pubEnabled: false },
    { ...running, pubKnown: false },
    { ...running, known: false, pubKnown: true, pubEnabled: true },
    { ...running, running: false, addr: '' },
    { ...running, running: false, addr: '', vip: false, user: '' },
  ]) {
    const view = render(state);
    const toggle = view.switchNamed('公网访问');
    assert.equal(toggle.disabled, true);
    assert.equal(toggle.attrs['aria-checked'], 'false');
    view.sent.length = 0;
    toggle.onclick();
    assert.deepEqual(view.sent, []);
  }
});

test('public access follows server start and stop in an open panel and hides the old address', () => {
  const stopped = { ...running, running: false, addr: '' };
  const view = render(stopped);
  const panel = view.all[0];
  const toggle = () => panel.children.find((node) => node.attrs['aria-label'] === '公网访问');
  const sync = (state) => {
    global.__panelWindow.__vtSrvState = state;
    global.__panelWindow.__vtSrvSync();
  };
  assert.equal(toggle().disabled, true);
  sync({ ...running, pubKnown: true, pubEnabled: false });
  assert.equal(toggle().disabled, false);
  sync({ ...running, pubKnown: true, pubEnabled: true, pubUrl: 'https://a-b.trycloudflare.com' });
  assert.match(panel.textContent, /a-b\.trycloudflare\.com/);
  sync(stopped);
  assert.equal(toggle().disabled, true);
  assert.equal(toggle().attrs['aria-checked'], 'false');
  assert.doesNotMatch(panel.textContent, /a-b\.trycloudflare\.com|复制公网地址/);
});

test('the native side handles every public action the panel sends', () => {
  assert.match(source, /url === 'vitreus:\/\/pub-on'[\s\S]*?this\.pubAction\(url\.includes\('pub-on'\)\)/);
  assert.match(source, /url === 'vitreus:\/\/pub-copy'[\s\S]*?this\.lastPubUrl/);
  assert.match(source, /pubKnown: pub !== null, pubEnabled: pub !== null && pub\.enabled, pubUrl: this\.lastPubUrl/);
  // Opening the panel refreshes server and public state.
  assert.match(source, /vitreus:\/\/vault-refresh'\)\) \{[\s\S]{0,200}this\.pushSrvState\(\);/);
  const action = source.match(/private async pubAction\(enable: boolean\)[\s\S]*?\n  \}\n/)[0];
  assert.match(action, /enable && \(lan === null \|\| !lan\.running \|\| !VipService\.isVip\(\)\)/);
});

test('a running server is labelled, and state refreshes keep the scroll position', () => {
  const view = render({ ...running, pubKnown: true, pubEnabled: false });
  assert.match(view.text, /运行中/);
  const panel = view.all[0];
  panel.scrollTop = 420;
  global.__panelWindow.__vtSrvState = { ...running, busy: true, pubKnown: true, pubEnabled: false };
  global.__panelWindow.__vtSrvSync();
  assert.equal(panel.scrollTop, 420);
  global.__panelWindow.__vtSrvPanel();
  assert.equal(panel.scrollTop, 0, 'reopening starts at the top');
});
