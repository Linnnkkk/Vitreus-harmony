export function floatingToolbarScript(showService: boolean, windowLabel: string = '', windowUri: string = '',
  windowOrigin: string = ''): string {
  return `(function() {
    if (window.__vtInited || !document.body) return;
    window.__vtInited = true;
    const showService = ${showService};
    const windowLabel = ${JSON.stringify(windowLabel)};
    const windowUri = ${JSON.stringify(windowUri)};
    const margin = 8;
    let hidden = true;
    let atRight = true;
    let timer = 0;
    let drag = null;
    let lastPointerUp = -Infinity;
    const canOpenWindow = windowUri && location.origin.toLowerCase() === ${JSON.stringify(windowOrigin.toLowerCase())};
    const visibleWidth = 28; // A slim tab of the return button; wide enough to grab clear of the system edge swipe.
    const bar = document.createElement('div');
    bar.id = 'vt-bar';
    bar.toggleAttribute('data-window', !!canOpenWindow);
    bar.style.cssText = 'position:fixed;left:0;top:0;z-index:2147483647;touch-action:none;user-select:none';
    const style = document.createElement('style');
    style.textContent = '#vt-bar{display:grid;grid-template-columns:repeat(3,44px);grid-auto-rows:44px;gap:6px;' +
      'transition:transform .28s cubic-bezier(.22,.75,.25,1),opacity .24s ease;pointer-events:none}' +
      '#vt-bar:not([data-right]){direction:rtl}' +
      '#vt-bar > button{box-sizing:border-box;width:44px;height:44px;margin:0;padding:0;' +
      'display:grid;place-items:center;border-radius:14px;background:rgba(108,113,133,.65);' +
      'border:1px solid rgba(255,255,255,.22);color:#E8EAF4;box-shadow:0 2px 8px rgba(0,0,0,.22);' +
      '-webkit-backdrop-filter:blur(14px);backdrop-filter:blur(14px);font:600 18px system-ui;cursor:pointer;touch-action:none;pointer-events:auto}' +
      '#vt-bar > button:focus-visible{outline:2px solid #C4CAFF;outline-offset:1px}' +
      '#vt-bar svg{display:block;width:20px;height:20px}' +
      '#vt-bar > #vt-a{grid-area:1/1/2/3;display:flex;align-items:center;justify-content:center;gap:5px;width:100%;' +
      'font:600 12px system-ui;position:relative;padding-inline-start:22px}' +
      '#vt-bar > #vt-a svg{position:absolute;inset-inline-start:13px;transition:inset-inline-start .24s ease}' +
      '#vt-bar > #vt-a{transition:height .24s ease,margin .24s ease}' +
      '#vt-bar[data-collapsed] > #vt-a{height:36px;margin-top:4px}' +
      '#vt-bar[data-collapsed] > #vt-a svg{inset-inline-start:4px}' +
      '#vt-bar:not([data-right]) > #vt-a svg{transform:rotate(180deg)}' +
      '#vt-bar > #vt-b{grid-area:1/3}' +
      '#vt-bar > #vt-c{grid-area:2/3}' +
      '#vt-bar > #vt-new-window{grid-area:2/3}' +
      '#vt-bar[data-window] > #vt-c{grid-column:2}' +
      '#vt-bar[data-collapsed]{opacity:.55}' +
      '#vt-bar[data-collapsed] > button:not(#vt-a){pointer-events:none}' +
      '#vt-bar #vt-a span{transition:opacity .18s ease}' +
      '#vt-bar[data-collapsed] #vt-a span{opacity:0}' +
      '@media(prefers-reduced-motion:reduce){#vt-bar,#vt-bar > #vt-a,#vt-bar #vt-a svg,#vt-bar #vt-a span{transition:none}}';
    document.head.appendChild(style);

    function icon(content) {
      return '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" ' +
        'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' + content + '</svg>';
    }
    function button(id, label, content, action) {
      const node = document.createElement('button');
      node.id = id;
      node.type = 'button';
      node.title = label;
      node.setAttribute('aria-label', label);
      node.innerHTML = content;
      node.addEventListener('click', function(event) {
        // ArkWeb can synthesize a click on the control newly under a released touch.
        if (event.detail !== 0 || Date.now() - lastPointerUp < 500) return;
        activate(node);
      });
      node.runToolbarAction = action;
      bar.appendChild(node);
      return node;
    }
    button('vt-a', '返回 Vitreus', icon('<path d="m15 5-7 7 7 7"/>') + '<span>Vitreus</span>', function() {
      window.location.href = 'vitreus://switch';
    });
    button('vt-b', '刷新', icon('<path d="M20 11a8 8 0 1 0-2 7M20 4v7h-7"/>'), function() {
      location.reload();
    });
    if (showService) {
      const on = !!((window.__vtSrvState && window.__vtSrvState.running) ||
        (window.__vtAiState && window.__vtAiState.known && window.__vtAiState.running));
      const lamp = button('vt-c', '服务面板', on ? '◉' : '○', function() {
        if (window.__vtSrvPanel) window.__vtSrvPanel();
      });
      lamp.style.color = on ? '#9BE8B4' : '#E8EAF4';
    }
    if (canOpenWindow) {
      button('vt-new-window', windowLabel, icon('<rect x="3" y="8" width="14" height="12" rx="2"/>' +
        '<path d="M7 8V6a2 2 0 0 1 2-2h10a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2h-2M3 12h14"/>'), function() {
        location.href = windowUri;
      });
    }
    const back = bar.querySelector('#vt-a');
    document.body.appendChild(bar);
    let x = 0;
    let y = (window.innerHeight - bar.offsetHeight) / 2;

    function clampTop(top) {
      return Math.max(0, Math.min(window.innerHeight - bar.offsetHeight, top));
    }
    function place(left, top) {
      x = left;
      y = clampTop(top);
      bar.style.transform = 'translate3d(' + x + 'px,' + y + 'px,0)';
    }
    function positionAtEdge() {
      const width = bar.offsetWidth;
      const expandedInset = Math.max(0, Math.min(margin, (window.innerWidth - width) / 2));
      const inset = hidden ? visibleWidth - width : expandedInset;
      bar.toggleAttribute('data-right', atRight);
      place(atRight ? window.innerWidth - width - inset : inset, y);
    }
    function setCollapsed(value) {
      hidden = value;
      bar.toggleAttribute('data-collapsed', hidden);
      back.setAttribute('aria-expanded', String(!hidden));
      back.setAttribute('aria-label', hidden ? '展开 Vitreus 工具栏' : '返回 Vitreus');
      for (const item of bar.children) {
        if (item !== back) item.tabIndex = hidden ? -1 : 0;
      }
      positionAtEdge();
    }
    function activate(button) {
      if (hidden) {
        if (button === back) expand();
        return;
      }
      scheduleSnap(2600);
      button.runToolbarAction();
    }
    function snap() {
      clearTimeout(timer);
      setCollapsed(true);
    }
    function scheduleSnap(delay) {
      clearTimeout(timer);
      timer = setTimeout(snap, delay);
    }
    function expand() {
      setCollapsed(false);
      scheduleSnap(2600);
    }
    function down(event) {
      if (drag || event.button !== 0) return;
      clearTimeout(timer);
      const rect = bar.getBoundingClientRect();
      drag = { id: event.pointerId, x: event.clientX, y: event.clientY, left: rect.left, top: rect.top,
        target: event.target.closest('#vt-bar > button'), moved: false };
      bar.setPointerCapture(event.pointerId);
      event.preventDefault();
    }
    function move(event) {
      if (!drag || drag.id !== event.pointerId) return;
      const dx = event.clientX - drag.x;
      const dy = event.clientY - drag.y;
      if (!drag.moved && Math.abs(dx) <= 4 && Math.abs(dy) <= 4) return;
      drag.moved = true;
      bar.style.transition = 'none';
      const overhang = hidden ? bar.offsetWidth - visibleWidth : 0;
      const left = Math.max(-overhang, Math.min(window.innerWidth - bar.offsetWidth + overhang, drag.left + dx));
      place(left, drag.top + dy);
    }
    function up(event) {
      if (!drag || drag.id !== event.pointerId) return;
      const gesture = drag;
      drag = null;
      lastPointerUp = Date.now();
      bar.style.transition = '';
      if (gesture.moved || event.type === 'pointercancel') {
        if (gesture.moved) atRight = x + bar.offsetWidth / 2 >= window.innerWidth / 2;
        snap();
      } else if (gesture.target) {
        activate(gesture.target);
      } else if (!hidden) {
        scheduleSnap(2600);
      }
    }
    bar.addEventListener('pointerdown', down);
    bar.addEventListener('pointermove', move);
    bar.addEventListener('pointerup', up);
    bar.addEventListener('pointercancel', up);
    window.addEventListener('resize', positionAtEdge);
    setCollapsed(true);
  })();`;
}
