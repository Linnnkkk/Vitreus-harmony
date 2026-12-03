import { deviceInfo } from '@kit.BasicServicesKit';
import { getStatusbarHeightVp } from '../common/SafeArea';
import { getObsidianInsetScript } from '../common/ObsidianInset';
import { common } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { http } from '@kit.NetworkKit';
import { ServiceVault } from '../common/ServiceVaultApi';
import { Theme } from '../common/Theme';
import { DESKTOP_EDGE_PROXY, DesktopEdgeBridge, DesktopWindowBar, desktopWebChrome, isDesktopWindowDevice } from '../components/DesktopWindowBar';
import { openExternalLink } from '../common/OpenLink';
import { FileLocationBridge } from '../common/FileLocationBridge';
import { DISABLE_NOTE_VIBRATION, LOCAL_NOTE_METHODS, LocalNoteBridge, localClipboardScript } from '../common/LocalNoteBridge';
import { PdfExport } from '../common/PdfExport';
import { LocalNotePopup } from '../common/LocalNotePopup';
import { NOTE_BACK_SCRIPT, WebBackProbe } from '../common/WebBackProbe';
import { BusinessError } from '@kit.BasicServicesKit';
import { themeFolderScript } from '../common/ObsidianThemeFolder';
import { isObsidianUri, obsidianUriScript } from '../common/ObsidianUri';
import { isVaultWindowUrl, startVaultWindow, VAULT_WINDOW_ORIGIN, vaultWindowLabel, vaultWindowUrl } from '../common/VaultWindow';
import { WindowFrames } from '../common/WindowFrames';

@Entry
@Component
struct VaultWindowPage {
  @State private pickerOpen: boolean = true;
  @State private vaults: ServiceVault[] = [];
  @State private pickerError: string = '';
  @State private navigationError: string = '';
  @State private loading: boolean = false;
  @State private initialUrl: string = '';
  private readonly controller: webview.WebviewController = new webview.WebviewController();
  private listRequest: http.HttpRequest | undefined = undefined;
  private readonly phone: boolean = deviceInfo.deviceType === 'phone';
  private readonly desktopWindow: boolean = isDesktopWindowDevice();
  private readonly edgeBridge: DesktopEdgeBridge = new DesktopEdgeBridge();
  @State private webEdge: number = 0;
  private desktopWindowReserve: number = 0;
  private pageAlive: boolean = true;
  // 窗口位置/大小按库记忆：选库后才有库名，回到选库界面时暂停记录
  private frameVault: string = '';
  private stopFrameTracking: (() => void) | undefined = undefined;
  private readonly backProbe: WebBackProbe = new WebBackProbe();
  @State private popupShow: boolean = false;
  @State private popupEpoch: number = 0;
  private popupCtrl: webview.WebviewController = new webview.WebviewController();
  private readonly fileLocation: FileLocationBridge = new FileLocationBridge(
    () => this.hostContext(),
    (vault: string) => this.isFileLocationCurrent(vault),
    (message: string) => this.getUIContext().getPromptAction().showToast({ message, duration: 3000 }));
  private readonly clipBridge: LocalNoteBridge = new LocalNoteBridge(this.fileLocation, this.controller,
    () => this.hostContext(), () => this.pageAlive && !this.pickerOpen, (url: string) => isVaultWindowUrl(url));
  private readonly pdfExport: PdfExport = new PdfExport(this.controller, () => this.hostContext(),
    () => this.pageAlive && !this.pickerOpen && isVaultWindowUrl(this.controller.getUrl()),
    (url: string) => url === VAULT_WINDOW_ORIGIN ||
      url.startsWith(VAULT_WINDOW_ORIGIN + '/'));

  private isFileLocationCurrent(vault: string): boolean {
    try {
      return this.pageAlive && !this.pickerOpen && isVaultWindowUrl(this.controller.getUrl(), vault);
    } catch (_) {
      return false;
    }
  }

  private applyDesktopChrome(): void {
    if (this.desktopWindow) {
      try { this.controller.runJavaScript(desktopWebChrome(this.desktopWindowReserve)).catch(() => {}); } catch (_) {}
    }
  }

  onPageShow(): void {
    if (this.pickerOpen) { this.refreshVaults(); }
  }

  aboutToDisappear(): void {
    this.pageAlive = false;
    this.stopFrameTracking?.();
    this.stopFrameTracking = undefined;
    this.backProbe.cancel();
    this.popupShow = false;
    this.clipBridge.documentChanged();
    this.pdfExport.cancel('PDF page was closed');
    const request = this.listRequest;
    this.listRequest = undefined;
    request?.destroy();
  }

  onBackPress(): boolean {
    if (this.popupShow) {
      try {
        if (this.popupCtrl.accessBackward()) { this.popupCtrl.backward(); }
        else { this.popupShow = false; }
      } catch (_) { this.popupShow = false; }
      return true;
    }
    if (this.pickerOpen || this.initialUrl === '') {
      if (this.initialUrl !== '' && this.navigationError === '') { this.pickerOpen = false; }
      else { this.closeWindow(); }
      return true;
    }
    this.backProbe.run((done: (handled: boolean) => void): void => {
      this.controller.runJavaScript(NOTE_BACK_SCRIPT, (error: BusinessError, result: string): void => {
        done(!error && String(result ?? '').replace(/["']/g, '').trim() === '1');
      });
    }, (handled: boolean): void => {
      if (!handled && this.pageAlive && !this.pickerOpen && !this.popupShow) { this.closeWindow(); }
    });
    return true;
  }

  private rememberFrame(vault: string): void {
    try {
      const ctx = this.hostContext();
      const win = ctx.windowStage.getMainWindowSync();
      this.frameVault = '';
      WindowFrames.restore(ctx.filesDir, win, 'vault:' + vault).finally(() => {
        if (this.pageAlive && !this.pickerOpen) { this.frameVault = vault; }
      });
      if (this.stopFrameTracking === undefined) {
        this.stopFrameTracking = WindowFrames.track(ctx.filesDir, win,
          () => this.frameVault === '' ? '' : 'vault:' + this.frameVault);
      }
    } catch (_) {
      // 拿不到窗口就不记，不影响打开笔记库
    }
  }

  private hostContext(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private closeWindow(): void {
    this.hostContext().terminateSelf().catch(() => {
      this.getUIContext().getPromptAction().showToast({ message: '无法关闭窗口' });
    });
  }

  private showPicker(): void {
    this.pickerOpen = true;
    this.frameVault = '';
    this.backProbe.cancel();
    this.popupShow = false;
    this.clipBridge.documentChanged();
    this.pdfExport.cancel('PDF page was hidden');
    this.refreshVaults();
  }

  private async refreshVaults(): Promise<void> {
    if (this.listRequest !== undefined) { return; }
    const request = http.createHttp();
    this.listRequest = request;
    this.loading = true;
    this.pickerError = '';
    this.vaults = [];
    try {
      const response = await request.request(VAULT_WINDOW_ORIGIN + '/api/vault/list', {
        method: http.RequestMethod.GET,
        header: { 'Cache-Control': 'no-cache' },
        connectTimeout: 3000,
        readTimeout: 5000,
        expectDataType: http.HttpDataType.STRING
      });
      if (this.listRequest !== request) { return; }
      if (response.responseCode !== 200) { throw new Error('Could not list vaults'); }
      // Older Ignis bundles use the same origin but treat every page as the main window.
      const headers = response.header as Record<string, string>;
      const feature = Object.keys(headers).find((name: string): boolean => name.toLowerCase() === 'x-vitreus-vault-windows');
      if (feature === undefined || headers[feature] !== '1') {
        this.pickerError = '当前本机服务版本暂不支持多窗口';
        return;
      }
      const list = JSON.parse(response.result as string) as ServiceVault[];
      if (!Array.isArray(list) || !list.every((vault: ServiceVault): boolean =>
        vault !== null && typeof vault === 'object' && typeof vault.id === 'string' &&
        vault.id !== '' && typeof vault.remote === 'boolean')) {
        throw new Error('Invalid vault list');
      }
      this.vaults = list;
    } catch (_) {
      if (this.listRequest === request) { this.pickerError = '无法读取库列表，请确认主窗口的本机笔记服务已启动'; }
    } finally {
      if (this.listRequest === request) {
        this.listRequest = undefined;
        request.destroy();
        this.loading = false;
      }
    }
  }

  private openVault(vault: ServiceVault): void {
    const target = vaultWindowUrl(vault.id);
    this.navigationError = '';
    try {
      if (this.initialUrl === '') {
        this.initialUrl = target;
      } else {
        this.controller.loadUrl(target);
      }
      this.pickerOpen = false;
      this.rememberFrame(vault.id);
    } catch (_) {
      this.onNavigationError();
    }
  }

  private deliverObsidianUri(uri: string): void {
    this.popupShow = false;
    if (!this.pageAlive || this.pickerOpen) { return; }
    try {
      if (isVaultWindowUrl(this.controller.getUrl())) {
        this.controller.runJavaScript(obsidianUriScript(uri)).catch(() => {});
      }
    } catch (_) {}
  }

  private onNavigationError(): void {
    this.navigationError = '无法打开这座库，请重新选择';
    this.showPicker();
  }

  @Builder
  private vaultPicker() {
    Column({ space: 16 }) {
      Text('选择笔记库').fontSize(Theme.FS_TITLE).fontWeight(FontWeight.Medium).fontColor(Theme.TEXT_PRIMARY)
      if (this.navigationError !== '') {
        Text(this.navigationError).fontSize(Theme.FS_CAPTION).fontColor(Theme.WARN)
      }
      if (this.loading) {
        LoadingProgress().width(32).height(32).color(Theme.ACCENT)
        Text('正在读取库列表').fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY)
      } else if (this.pickerError !== '') {
        Text(this.pickerError).fontSize(Theme.FS_CAPTION).fontColor(Theme.WARN)
        Button('重试').backgroundColor(Theme.ACCENT_DEEP).onClick(() => { this.refreshVaults(); })
      } else if (this.vaults.length === 0) {
        Text('当前没有可打开的本地或 WebDAV 库').fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY)
        Button('刷新').backgroundColor(Theme.ACCENT_DEEP).onClick(() => { this.refreshVaults(); })
      } else {
        List({ space: 8 }) {
          ForEach(this.vaults, (vault: ServiceVault) => {
            ListItem() {
              Button({ type: ButtonType.Normal }) {
                Row({ space: 12 }) {
                  Text(vault.id).fontSize(Theme.FS_BODY).fontWeight(FontWeight.Medium).fontColor(Theme.TEXT_PRIMARY)
                    .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
                  Text(vault.remote ? 'WebDAV' : '本地').fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY)
                }.width('100%').padding({ left: 16, right: 16 })
              }
              .width('100%').height(48).borderRadius(Theme.R_CONTROL).backgroundColor(Theme.CARD)
              .border({ width: 1, color: Theme.HAIRLINE })
              .accessibilityText(vault.id + (vault.remote ? ' · WebDAV' : ' · 本地'))
              .onClick(() => { this.openVault(vault); })
            }
          }, (vault: ServiceVault): string => vault.id)
        }
        .width('100%')
        .constraintSize({ maxWidth: 520 })
        .layoutWeight(1)
      }
    }
    .width('100%')
    .height('100%')
    .padding(20)
    .backgroundColor(Theme.PAGE_BG_START)
  }

  build() {
    Column() {
      if (!this.desktopWindow && (!this.phone || this.pickerOpen)) {
        this.windowActions()
      }
      this.windowContent()
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.PAGE_BG_START)
    .expandSafeArea(this.phone && !this.pickerOpen ? [SafeAreaType.SYSTEM] : [], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  @Builder
  private windowActions() {
    Row({ space: 8 }) {
      if (this.initialUrl !== '') {
        Button(this.pickerOpen && this.navigationError === '' ? '返回笔记' : '切换库', { type: ButtonType.Capsule })
          .backgroundColor(Theme.CHIP).fontColor(Theme.TEXT_PRIMARY)
          .onClick(() => {
            if (this.pickerOpen && this.navigationError === '') { this.pickerOpen = false; } else { this.showPicker(); }
          })
        Button(vaultWindowLabel()).backgroundColor(Theme.CHIP).fontColor(Theme.TEXT_PRIMARY).onClick(() => {
          startVaultWindow(this.hostContext()).catch(() => {
            this.getUIContext().getPromptAction().showToast({ message: '无法打开新窗口' });
          });
        })
      }
      Blank()
      Button('关闭窗口').backgroundColor(Theme.CHIP).fontColor(Theme.TEXT_PRIMARY)
        .onClick(() => { this.closeWindow(); })
    }
    .width('100%')
    .padding(8)
  }

  @Builder
  private windowContent() {
    Stack({ alignContent: Alignment.TopEnd }) {
      if (this.initialUrl !== '') {
        Web({ src: 'about:blank', controller: this.pdfExport.controller })
          .javaScriptAccess(true)
          .imageAccess(true)
          .domStorageAccess(true)
          .fileAccess(false)
          .darkMode(WebDarkMode.Off)
          .onPageEnd(() => { this.pdfExport.onPageEnd(); })
          .width('100%')
          .height('100%')
          .hitTestBehavior(HitTestMode.None)
        Web({ src: this.initialUrl, controller: this.controller })
          .onControllerAttached(() => {
            this.controller.registerJavaScriptProxy(this.pdfExport, 'vtPdf', ['export']);
            if (this.desktopWindow) {
              this.edgeBridge.onEdge = (inside: boolean): void => {
                const next = Math.abs(this.webEdge) + 1;
                this.webEdge = inside ? next : -next;
              };
              this.controller.registerJavaScriptProxy(this.edgeBridge, DESKTOP_EDGE_PROXY, ['edge']);
            }
          })
          .javaScriptAccess(true)
          .javaScriptProxy({ object: this.clipBridge, name: 'vtClip', methodList: LOCAL_NOTE_METHODS, controller: this.controller })
          .domStorageAccess(true)
          .imageAccess(true)
          .mediaPlayGestureAccess(true)
          .fileAccess(false)
          .geolocationAccess(true)
          .onGeolocationShow((event: OnGeolocationShowEvent) => {
            if (event && event.geolocation) { this.clipBridge.requestLocation(event); }
          })
          .onPermissionRequest((event: OnPermissionRequestEvent) => {
            if (event) { this.clipBridge.requestMedia(event); }
          })
          .multiWindowAccess(true)
          .allowWindowOpenMethod(true)
          .onWindowNew((event: OnWindowNewEvent) => {
            if (!this.pageAlive || this.pickerOpen || event.targetUrl.toLowerCase().startsWith('vitreus:')) {
              event.handler.setWebController(null);
              return;
            }
            if (isObsidianUri(event.targetUrl)) {
              event.handler.setWebController(null);
              this.deliverObsidianUri(event.targetUrl);
              return;
            }
            const controller = new webview.WebviewController();
            event.handler.setWebController(controller);
            this.backProbe.cancel();
            this.popupCtrl = controller;
            this.popupEpoch += 1;
            this.popupShow = true;
          })
          .darkMode(WebDarkMode.Auto)
          .zoomAccess(false)
          .backgroundColor('#141736')
          .onPageBegin(() => {
            this.backProbe.cancel();
            this.popupShow = false;
            this.clipBridge.documentChanged();
            this.pdfExport.cancel('PDF document navigated');
          })
          .onPageEnd((event) => {
            if (isVaultWindowUrl(event.url)) {
              this.controller.runJavaScript(themeFolderScript(VAULT_WINDOW_ORIGIN, true) +
                localClipboardScript(VAULT_WINDOW_ORIGIN) + DISABLE_NOTE_VIBRATION).catch(() => {});
            }
            this.applyDesktopChrome();
            if (this.phone) {
              getStatusbarHeightVp(this.hostContext()).then((height: number) => {
                return this.controller.runJavaScript(getObsidianInsetScript(height));
              }).catch(() => {});
            }
          })
          .onLoadIntercept((event) => {
            if (!event.data.isMainFrame()) { return false; }
            const url = event.data.getRequestUrl();
            if (url.startsWith(VAULT_WINDOW_ORIGIN + '/')) {
              // A navigation that drops the scope must not boot as the main window.
              return !isVaultWindowUrl(url);
            }
            if (isObsidianUri(url)) {
              this.deliverObsidianUri(url);
            } else if (/^https?:\/\//i.test(url)) {
              openExternalLink(this.hostContext(), url);
            }
            return true;
          })
          .onErrorReceive((event) => {
            if (event.request.isMainFrame()) { this.onNavigationError(); }
          })
          .onHttpErrorReceive((event) => {
            if (event.request.isMainFrame()) { this.onNavigationError(); }
          })
          .width('100%')
          .height('100%')
          .expandSafeArea(this.phone ? [SafeAreaType.SYSTEM] : [], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
          .visibility(this.pickerOpen ? Visibility.Hidden : Visibility.Visible)
      }
      LocalNotePopup({
        popupShow: this.popupShow,
        popupEpoch: this.popupEpoch,
        getController: () => this.popupCtrl,
        isCurrent: (epoch: number) => this.popupShow && epoch === this.popupEpoch,
        replaceController: (ctrl: webview.WebviewController) => {
          this.popupCtrl = ctrl;
          this.popupEpoch += 1;
        },
        closePopup: () => { this.popupShow = false; },
        deliverObsidianUri: (uri: string) => { this.deliverObsidianUri(uri); }
      })
      if (this.pickerOpen) {
        this.vaultPicker()
      }
      if (this.desktopWindow) {
        DesktopWindowBar({
          active: !this.pickerOpen,
          webEdge: this.webEdge,
          onReserveChange: (width: number): void => {
            this.desktopWindowReserve = width;
            this.applyDesktopChrome();
          }
        })
      }
    }
    .layoutWeight(1)
    .width('100%')
  }
}
