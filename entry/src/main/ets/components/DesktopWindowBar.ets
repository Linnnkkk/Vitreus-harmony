import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';

export function isDesktopWindowDevice(type: string = deviceInfo.deviceType): boolean {
  return type === '2in1' || type === 'desktop';
}

const BUTTON_SPACE_FALLBACK: number = 136;
const CAPTION_HEIGHT: number = 37;
// A pointer pushed to the top of the window lands in this band; resting there reveals the strip.
// It starts at the very first row: the system's resize zone lies outside the window, and the
// rows a pointer stops on when flung upward are exactly the ones an inset would waste.
const EDGE_TRIGGER_HEIGHT: number = 14;
const EDGE_DRAG_HEIGHT: number = 16;
const EDGE_REVEAL_DELAY: number = 150;
// A strip revealed by a pointer that left through the top waits this long to be reached.
const EDGE_AUTO_HIDE: number = 2500;
const EDGE_STRIP_RADIUS: number = 8;

// A WebView keeps the mouse events of a pointer coming up from the page, so the bar above it
// cannot see the pointer arrive. The page reports the top band through this proxy instead.
export const DESKTOP_EDGE_PROXY: string = 'vtDesktopEdge';

export class DesktopEdgeBridge {
  onEdge: (inside: boolean) => void = () => {};

  edge(inside: boolean): void {
    this.onEdge(inside === true);
  }
}

// Preserve WebView hit targets for the floating toolbar and Obsidian tabs.
export function desktopWebChrome(reserve: number): string {
  return `(function () {
    if (typeof window !== 'undefined' && !window.__vtEdgeWatch && document.addEventListener) {
      window.__vtEdgeWatch = true;
      var inside = false;
      var last = 0;
      var report = function (value) {
        try { if (window.vtDesktopEdge) { window.vtDesktopEdge.edge(value); } } catch (e) {}
      };
      document.addEventListener('mousemove', function (event) {
        var now = event.buttons === 0 && event.clientY >= 0 && event.clientY < ${EDGE_TRIGGER_HEIGHT};
        var time = Date.now();
        if (now && (!inside || time - last > 120)) {
          inside = true;
          last = time;
          report(true);
        } else if (!now && inside) {
          inside = false;
          report(false);
        }
      }, true);
      // A pointer flung out through the top never rests in the band: treat that exit as the reveal.
      document.addEventListener('mouseout', function (event) {
        if (event.relatedTarget) { return; }
        if (event.buttons === 0 && event.clientY <= 2 && event.clientX >= 0 && event.clientX < window.innerWidth) {
          // Counted as inside so the pointer's return into the page hides the strip again.
          inside = true;
          last = Date.now();
          report(true);
        } else if (inside) {
          inside = false;
          report(false);
        }
      }, true);
    }
    var style = document.getElementById('vt-desktop-chrome');
    if (!style) {
      style = document.createElement('style');
      style.id = 'vt-desktop-chrome';
      document.head.appendChild(style);
    }
    style.textContent = '#vt-bar{pointer-events:none} #vt-bar > *{pointer-events:auto}' +
      ' .workspace-tab-header-container, .workspace-tab-header-container *,' +
      ' .workspace-tab-header-container::before, .workspace-tab-header-container::after' +
      '{-webkit-app-region:no-drag!important;app-region:no-drag!important}' +
      (${reserve} > 0 ? ' body {--vt-caption-reserve:${reserve}px}' +
        ' .workspace-tabs.mod-top-right-space > .workspace-tab-header-container' +
        '{padding-right:calc(var(--vt-caption-reserve) + var(--size-4-2, 8px))!important}' +
        ' .workspace-tabs.mod-top-right-space, .workspace > .mod-root, .workspace' +
        '{--frame-right-space:var(--vt-caption-reserve)!important}' : '');
  })()`;
}

let nextDesktopBarOwner: number = 1;
const desktopBarOwners: Map<number, number> = new Map<number, number>();

@Component
export struct DesktopWindowBar {
  @Prop @Watch('syncDecor') active: boolean = false;
  // Signed counter from the page: positive = pointer in the top band, negative = left it.
  @Prop @Watch('onWebEdge') webEdge: number = 0;
  onReserveChange: (width: number) => void = () => {};
  @State private ready: boolean = false;
  @State private buttonSpace: number = BUTTON_SPACE_FALLBACK;
  @State private edgeShown: boolean = false;
  private edgeTimer: number = -1;
  private hideTimer: number = -1;
  private edgeHovered: boolean = false;
  private mainWindow: window.Window | undefined = undefined;
  private windowId: number = -1;
  private previousDecorHeight: number = 0;
  private revision: number = 0;
  private readonly owner: number = nextDesktopBarOwner++;
  private readonly onButtonRect: (rect: window.TitleButtonRect) => void = (rect: window.TitleButtonRect) => {
    if (!this.ready || !this.active) { return; }
    const margin = Math.abs(rect.right);
    this.buttonSpace = rect.width > 0 ? Math.ceil(rect.width + (margin <= 40 ? margin : 20)) : BUTTON_SPACE_FALLBACK;
    this.onReserveChange(this.buttonSpace);
  };

  private readonly onWindowStatus: (status: window.WindowStatusType) => void = (status: window.WindowStatusType) => {
    if (status !== window.WindowStatusType.FLOATING) { this.hideEdge(); }
  };

  aboutToAppear(): void { this.syncDecor(); }
  aboutToDisappear(): void { this.restoreDecor(); }

  private syncDecor(): void {
    if (!this.active) { this.restoreDecor(); return; }
    const seq = ++this.revision;
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    context.windowStage.getMainWindow().then((win: window.Window) => {
      if (seq !== this.revision || !this.active) { return; }
      const windowId = win.getWindowProperties().id;
      this.previousDecorHeight = win.getWindowDecorHeight();
      win.setWindowDecorVisible(false);
      this.mainWindow = win;
      this.windowId = windowId;
      desktopBarOwners.set(windowId, this.owner);
      // In hidden-title mode the height configures the native three-button area.
      win.setWindowDecorHeight(CAPTION_HEIGHT);
      this.ready = true;
      this.onButtonRect(win.getTitleButtonRect());
      win.on('windowTitleButtonRectChange', this.onButtonRect);
      try { win.on('windowStatusChange', this.onWindowStatus); } catch (_) {}
    }).catch(() => { if (seq === this.revision) { this.restoreDecor(); } });
  }

  private restoreDecor(): void {
    this.revision++;
    this.hideEdge();
    const win = this.mainWindow;
    try { win?.off('windowTitleButtonRectChange', this.onButtonRect); } catch (_) {}
    try { win?.off('windowStatusChange', this.onWindowStatus); } catch (_) {}
    if (desktopBarOwners.get(this.windowId) === this.owner) {
      desktopBarOwners.delete(this.windowId);
      try { win?.setWindowDecorVisible(true); } catch (_) {}
      if (this.previousDecorHeight >= 37) {
        try { win?.setWindowDecorHeight(this.previousDecorHeight); } catch (_) {}
      }
    }
    this.mainWindow = undefined;
    this.ready = false;
    this.onReserveChange(0);
  }

  private hideEdge(): void {
    if (this.edgeTimer !== -1) {
      clearTimeout(this.edgeTimer);
      this.edgeTimer = -1;
    }
    if (this.hideTimer !== -1) {
      clearTimeout(this.hideTimer);
      this.hideTimer = -1;
    }
    this.edgeHovered = false;
    this.edgeShown = false;
  }

  private hoverEdge(inside: boolean): void {
    if (!inside) {
      this.hideEdge();
      return;
    }
    this.edgeHovered = true;
    this.enterEdge();
  }

  private onWebEdge(): void {
    if (this.webEdge > 0) {
      this.enterEdge();
    } else if (this.webEdge < 0) {
      this.hideEdge();
    }
  }

  private watchEdge(event: MouseEvent): void {
    if (event.action !== MouseAction.Move || event.pressedButtons === undefined || event.pressedButtons.length > 0) {
      if (!this.edgeShown) { this.hideEdge(); }
      return;
    }
    this.enterEdge();
  }

  // Start the reveal as soon as an unpressed pointer is in the band, even if it then rests.
  private enterEdge(): void {
    if (this.edgeShown || this.edgeTimer !== -1 ||
      this.mainWindow?.getWindowStatus() !== window.WindowStatusType.FLOATING) { return; }
    this.edgeTimer = setTimeout(() => {
      this.edgeTimer = -1;
      if (this.ready && this.active && this.mainWindow?.getWindowStatus() === window.WindowStatusType.FLOATING) {
        this.edgeShown = true;
        this.hideTimer = setTimeout(() => {
          this.hideTimer = -1;
          if (!this.edgeHovered) { this.hideEdge(); }
        }, EDGE_AUTO_HIDE);
      }
    }, EDGE_REVEAL_DELAY);
  }

  private startMoving(): void {
    try { this.mainWindow?.startMoving().catch(() => {}); } catch (_) {}
  }

  @Builder
  private edgeGrip() {
    Stack() {
      Row() {
        Blank()
          .width(36).height(4).borderRadius(2).backgroundColor('rgba(255,255,255,0.78)')
      }
      .justifyContent(FlexAlign.Center)
      .width('100%').height(EDGE_DRAG_HEIGHT - 4)
      .borderRadius(EDGE_STRIP_RADIUS)
      .backgroundColor('rgba(44,50,78,0.36)')
      .backdropBlur(18)
      .border({ width: 1, color: 'rgba(255,255,255,0.20)' })
      .shadow({ radius: 8, color: 'rgba(0,0,0,0.12)', offsetY: 2 })
      .opacity(this.edgeShown ? 1 : 0)
      .animation({ duration: 160, curve: Curve.EaseOut })
      .hitTestBehavior(HitTestMode.None)
    }
    .alignContent(Alignment.Top)
    .padding({ left: 6, right: 6, top: 2 })
    .width('100%').height(this.edgeShown ? EDGE_DRAG_HEIGHT : EDGE_TRIGGER_HEIGHT)
    .accessibilityText(this.edgeShown ? '拖动窗口顶部' : '')
    .hitTestBehavior(this.edgeShown ? HitTestMode.Block : HitTestMode.Transparent)
    .onHover((inside: boolean) => { this.hoverEdge(inside); })
    .onMouse((event: MouseEvent) => { this.watchEdge(event); })
    .onTouch((event: TouchEvent) => {
      if (event.type !== TouchType.Down) { return; }
      if (this.edgeShown) { this.startMoving(); }
      else { this.hideEdge(); }
    })
  }

  build() {
    if (this.ready) {
      Stack({ alignContent: Alignment.TopEnd }) {
        Row() {
          this.edgeGrip()
        }
        .width('100%')
        .padding({ right: this.buttonSpace })
        .hitTestBehavior(HitTestMode.Transparent)
      }
      .width('100%')
      .hitTestBehavior(HitTestMode.Transparent)
    }
  }
}
