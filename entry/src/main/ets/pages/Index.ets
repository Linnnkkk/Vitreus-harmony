import { NEW_VAULT_WINDOW_URI, startVaultWindow, supportsVaultWindow, vaultWindowLabel } from '../common/VaultWindow';
import urlParser from '@ohos.url';
import { floatingToolbarScript } from '../common/FloatingToolbar';
import { VipService } from '../common/VipService';
import { PdfExport } from '../common/PdfExport';
import { webview } from '@kit.ArkWeb';
import { picker, fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { router } from '@kit.ArkUI';
import { ensurePermissions, LOCATION_PERMISSIONS } from '../common/AppPermissions';
import { getStatusbarHeightVp } from '../common/SafeArea';
import { WebPopupSheet } from '../common/WebPopupSheet';
import { WebBackProbe } from '../common/WebBackProbe';
import { isObsidianUri, obsidianUriScript, obsidianUriWhenReadyScript, takePendingObsidianUri } from '../common/ObsidianUri';
import { getObsidianInsetScript } from '../common/ObsidianInset';
import { themeFolderScript } from '../common/ObsidianThemeFolder';
import { DESKTOP_EDGE_PROXY, DesktopEdgeBridge, DesktopWindowBar, desktopWebChrome, isDesktopWindowDevice } from '../components/DesktopWindowBar';
import { RemoteCredentialStore, RemoteCredential } from '../common/RemoteCredentialStore';
import { RemoteServerSettings } from '../common/RemoteServerSettings';
import { OpenMarkdown } from '../common/OpenMarkdown';

class RemoteClipBridge {
  handler: (id: number) => void = (_id: number): void => {};
  read(id: number): void { this.handler(id); }
}

@Entry
@Component
struct WebShell {
  private remoteCompanion: boolean = false;
  private openingRemoteWindow: boolean = false;
  private webController: webview.WebviewController = new webview.WebviewController();
  private pdfExport: PdfExport = new PdfExport(this.webController,
    () => this.getUIContext().getHostContext() as common.UIAbilityContext,
    () => this.pageAlive && this.pdfVisible && !this.leaving,
    (url: string): boolean => this.authOrigin(url) !== '' && this.authOrigin(url) === this.authOrigin(this.url));
  private remoteClipBridge: RemoteClipBridge = new RemoteClipBridge();
  // ★ 改成你的网址 ★
  private url: string = '';
  @State private lastBackTime: number = 0;
  @State private exitTime: number = 0;
  private backProbe: WebBackProbe = new WebBackProbe();
  @State private authPrompt: boolean = false;
  @State private authInputUser: string = '';
  @State private authInputPwd: string = '';
  @State private pageLoading: boolean = true;
  // 页面上的自检结果（截图即可核实，不依赖日志工具）
  private authAttempted: boolean = false;
  private leaving: boolean = false;
  private authConfirm: (user: string, pwd: string) => void = (_user: string, _pwd: string): void => {};
  private authCancel: () => void = (): void => {};

  private credential: RemoteCredential | undefined = undefined;
  private credentialLoad: Promise<void> = Promise.resolve();
  private credentialEpoch: number = 0;
  private credentialServerUrl: string = '';
  // 缓存分区：服务器 + 非明文账号标签。账号未知时为空 → 注入脚本直接不启用缓存，
  // 宁可慢，也不让同一服务器上的两个账号共用一份插件缓存。
  private authEpoch: number = 0;
  private authDocumentUrl: string = '';
  private pendingAuthHost: string = '';
  @State private authSaving: boolean = false;

  private authOrigin(value: string): string {
    const match = value.match(/^(https?):\/\/(\[[^\]]+\]|[^/:?#@]+)(?::(\d+))?(?:[/?#]|$)/i);
    if (!match) { return ''; }
    const scheme = match[1].toLowerCase();
    const port = match[3] || (scheme === 'https' ? '443' : '80');
    return scheme + '://' + match[2].toLowerCase() + ':' + port;
  }

  private trustedAuthHost(host: string): boolean {
    const trusted = this.authOrigin(this.url);
    let current = this.authDocumentUrl;
    try {
      const controllerUrl = this.webController.getUrl();
      if (controllerUrl !== '' && controllerUrl !== 'about:blank') { current = controllerUrl; }
    } catch (e) { /* 初始挑战时控制器可能尚无 URL，使用主文档请求地址 */ }
    if (trusted === '' || this.authOrigin(current) !== trusted || this.authOrigin(this.authDocumentUrl) !== trusted) { return false; }
    const authority = trusted.substring(trusted.indexOf('://') + 3);
    const hostname = authority.replace(/:\d+$/, '');
    // ArkWeb 有时只给 hostname；此时用主文档当前 origin 补齐 scheme/port。
    // 若挑战给了端口，则必须与服务器有效端口严格一致。
    const challenge = host.toLowerCase();
    return challenge === hostname || challenge === authority;
  }

  private async resolveAuth(epoch: number, host: string): Promise<void> {
    await this.credentialLoad;
    if (!this.pageAlive || this.leaving || epoch !== this.authEpoch) { return; }
    if (!this.trustedAuthHost(host)) { this.authCancel(); this.pendingAuthHost = ''; return; }
    const user = this.credential?.user ?? '';
    const pwd = this.credential?.pwd ?? '';
    if (!this.authAttempted && (user !== '' || pwd !== '')) {
      this.authAttempted = true;
      this.pendingAuthHost = '';
      this.authConfirm(user, pwd);
      this.authCancel = (): void => {};
      this.authConfirm = (_user: string, _pwd: string): void => {};
      this.armLoadWatchdog();
      return;
    }
    this.authInputUser = user;
    this.authInputPwd = '';
    this.authPrompt = true;
  }

  private async submitAuth(): Promise<void> {
    if (this.authInputUser.trim() === '' || this.authInputPwd === '') {
      this.getUIContext().getPromptAction().showToast({ message: '请输入账号和密码' });
      return;
    }
    if (this.authSaving) { return; }
    const epoch = this.authEpoch;
    const server = this.credentialServerUrl;
    const user = this.authInputUser.trim();
    const pwd = this.authInputPwd;
    this.authSaving = true;
    let saved: boolean = false;
    try { saved = await RemoteCredentialStore.save(server, user, pwd); } catch (e) { saved = false; }
    this.authSaving = false;
    if (!this.pageAlive || this.leaving || epoch !== this.authEpoch) { return; }
    if (!saved) {
      this.getUIContext().getPromptAction().showToast({ message: '凭据保存失败，尚未连接，请重试' });
      return;
    }
    if (!this.trustedAuthHost(this.pendingAuthHost)) {
      this.authCancel();
      this.pendingAuthHost = '';
      this.authPrompt = false;
      return;
    }
    this.pendingAuthHost = '';
    this.credential = { server: server, user: user, pwd: pwd };
    this.authAttempted = true;
    this.authConfirm(user, pwd);
    this.authCancel = (): void => {};
    this.authConfirm = (_user: string, _pwd: string): void => {};
    this.authInputPwd = '';
    this.authPrompt = false;
    this.showRescue = false;
    this.armLoadWatchdog();
  }

  private returnToLogin(): void {
    if (this.remoteCompanion) {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      context.terminateSelf().catch(() => {});
      return;
    }
    if (this.leaving || !this.pageAlive) { return; }
    this.leaving = true;
    this.cancelBackGesture();
    this.clearLoadWatchdog();
    this.authCancel();
    this.authCancel = (): void => {};
    this.authConfirm = (_user: string, _pwd: string): void => {};
    this.authPrompt = false;
    // Login push Index：必须 pop 到原地址页，不能 replace 出第二个 Login。
    if (router.getStateByUrl('pages/Login').length > 0) {
      router.back({ url: 'pages/Login' });
    } else {
      router.replaceUrl({ url: 'pages/Login' });
    }
  }
  // 状态栏高度(vp)：横屏平板时钟会压住 Obsidian 顶部UI(issue#1)，Web 从状态栏下开始布局
  @State private sbH: number = 0;
  private refreshSafeArea(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    getStatusbarHeightVp(ctx).then((h: number) => {
      this.sbH = h;
      this.safeRun(getObsidianInsetScript(h));
    });
  }

  // 页面已销毁标志：延迟任务/异步回调落到已销毁的 Web 上，runJavaScript 会抛
  // "WebviewController must be associated with a Web component"，在定时器里是未捕获异常，直接闪退
  private pdfVisible: boolean = true;
  private pageAlive: boolean = true;
  private safeRun(js: string): void {
    if (!this.pageAlive) {
      return;
    }
    try {
      this.webController.runJavaScript(js);
    } catch (e) {
      // Web 组件已解绑，忽略
    }
  }

  private async readRemoteClipboard(id: number): Promise<void> {
    const origin = (value: string): string => {
      const match = value.match(/^https?:\/\/[^/]+/i);
      return match ? match[0].toLowerCase() : '';
    };
    const trusted = origin(this.url);
    if (!this.pageAlive || trusted === '' || origin(this.webController.getUrl()) !== trusted) {
      return;
    }
    let text: string = '';
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (await ensurePermissions(ctx, ['ohos.permission.READ_PASTEBOARD'])) {
        text = (await pasteboard.getSystemPasteboard().getData()).getPrimaryText() ?? '';
      }
    } catch (err) {
      console.error('[VtClipRemote] read failed: ' + JSON.stringify(err));
    }
    if (this.pageAlive && origin(this.webController.getUrl()) === trusted) {
      this.safeRun('window.__vtRemoteClipDone&&window.__vtRemoteClipDone(' + id.toString() + ',' + JSON.stringify(text) + ')');
    }
  }

  private injectObsidianInset(): void {
    // 立即注入 + 延迟补注：Obsidian 启动期可能重建 head，样式被冲掉时再补一次
    const run = () => { this.safeRun(getObsidianInsetScript(this.sbH)); };
    run();
    setTimeout(run, 1500);
    setTimeout(run, 4000);
  }

  // 连接看门狗：非 ignis 地址（如误填 openlist）会白屏且 onPageEnd 不来、
  // 悬浮球注入不进——超时后浮出"重新配置"入口，把用户捞出来
  @State private showRescue: boolean = false;
  // 主文档加载失败标记：错误页也会触发 onPageEnd，用它防止误清救援
  @State private mainFrameFailed: boolean = false;
  private watchdogTimer: number = -1;
  private loadStartedAt: number = 0;

  private clearLoadWatchdog(): void {
    if (this.watchdogTimer !== -1) {
      clearTimeout(this.watchdogTimer);
      this.watchdogTimer = -1;
    }
  }

  private armLoadWatchdog(): void {
    this.clearLoadWatchdog();
    this.watchdogTimer = setTimeout(() => {
      this.watchdogTimer = -1;
      if (this.pageAlive && !this.leaving && !this.authPrompt && this.pageLoading) {
        this.showRescue = true;
      }
    }, 15000);
  }

  private beginRemoteLoad(): void {
    this.loadStartedAt = Date.now();
    this.mainFrameFailed = false;
    this.pageLoading = true;
    this.showRescue = false;
    if (!this.authPrompt && this.pendingAuthHost === '') { this.armLoadWatchdog(); }
  }

  private failRemoteLoad(): void {
    this.clearLoadWatchdog();
    this.mainFrameFailed = true;
    this.showRescue = true;
  }

  private finishRemoteLoad(): boolean {
    if (this.mainFrameFailed || !this.pageAlive || this.leaving) { return false; }
    this.clearLoadWatchdog();
    this.showRescue = false;
    this.pageLoading = false;
    return true;
  }

  private resumeRemoteLoad(): void {
    if (!this.mainFrameFailed) {
      this.showRescue = false;
      this.armLoadWatchdog();
      return;
    }
    this.beginRemoteLoad();
    try {
      this.webController.loadUrl(this.url);
    } catch (err) {
      this.failRemoteLoad();
    }
  }
  // 网页弹窗（window.open / OAuth）：Custom Frames 等插件会在 iframe 里弹登录窗，
  // ArkWeb 宿主必须接住（不接=渲染进程阻塞、点击无响应）。issue#3
  // 桌面卡片在 App 已打开时的请求：EntryAbility.onNewWant 递增，本页直接执行
  @StorageLink('openRequestTick') @Watch('onOpenRequestTick') private openRequestTick: number = 0;
  // 外部深链（vitreus:// / obsidian://）里交给 Obsidian 自己处理的动作
  @StorageLink('obsidianUriTick') @Watch('onObsidianUriTick') private obsidianUriTick: number = 0;
  @StorageProp('miniEntering') private miniEntering: boolean = false;
  @State private popupShow: boolean = false;
  @State private popupHost: string = '';
  @State private popupEpoch: number = 0;
  private popupCtrl: webview.WebviewController = new webview.WebviewController();

  aboutToAppear() {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.remoteCompanion = context.abilityInfo.name === 'VaultWindowAbility';
    this.remoteClipBridge.handler = (id: number): void => { this.readRemoteClipboard(id); };
    // 放行 iframe 第三方 cookie：Custom Frames 等插件嵌的站点（百度/Google）登录依赖
    // 3P cookie，内核默认不发不收导致"请开启cookie"无法登录（issue#3）
    webview.WebCookieManager.putAcceptThirdPartyCookieEnabled(true);
    this.refreshSafeArea();
    this.pageAlive = true;
    if (!this.remoteCompanion) { AppStorage.setOrCreate('obsidianPageAlive', true); }
    this.leaving = false;
    this.authAttempted = false;
    this.authPrompt = false;
    this.pageLoading = true;
    this.showRescue = false;
    this.mainFrameFailed = false;
    const serverUrl = RemoteServerSettings.load(context)?.server ??
      (!this.remoteCompanion ? AppStorage.get<string>('serverUrl') ?? '' : '');
    if (serverUrl === '') {
      // 没有地址，回登录页填地址
      this.returnToLogin();
      return;
    }
    this.credentialServerUrl = serverUrl;
    this.url = serverUrl;
    // 「用 Vitreus 打开」服务器上的库：用 ?vault= 直接进该库（同本地库的做法）
    const open = !this.remoteCompanion ? OpenMarkdown.parseRequest(AppStorage.get<string>('openRequest')) : undefined;
    if (open !== undefined && open.kind === 'server' && open.serverUrl === serverUrl) {
      this.url = serverUrl + (serverUrl.indexOf('?') >= 0 ? '&' : '?') + 'vault=' + encodeURIComponent(open.vault);
    }
    this.authDocumentUrl = serverUrl;
    this.credential = undefined;
    const credentialEpoch = ++this.credentialEpoch;
    this.credentialLoad = RemoteCredentialStore.load(serverUrl).then((credential: RemoteCredential | undefined): void => {
      if (this.pageAlive && credentialEpoch === this.credentialEpoch && this.credentialServerUrl === serverUrl) {
        this.credential = credential;
      }
    }).catch((): void => {});
    this.pendingAuthHost = '';
    this.beginRemoteLoad();
    console.info('[remote-load] Web mounted');
    // 权限申请已前移到 EntryAbility（app 启动即弹，本地/远程模式统一）
  }

  onPageShow() {
    this.desktopWindowActive = true;
    this.pdfVisible = true;
  }

  onPageHide() {
    this.cancelBackGesture();
    this.desktopWindowActive = false;
    this.pdfExport.cancel('PDF page was hidden');
    this.pdfVisible = false;
  }

  aboutToDisappear() {
    this.cancelBackGesture();
    this.pdfExport.cancel('PDF page was closed');
    this.pageAlive = false;
    if (!this.remoteCompanion) { AppStorage.setOrCreate('obsidianPageAlive', false); }
    this.credentialEpoch += 1;
    this.authEpoch += 1;
    this.credential = undefined;
    this.authCancel();
    this.authConfirm = (_user: string, _pwd: string): void => {};
    this.authCancel = (): void => {};
    this.authInputPwd = '';
    this.clearLoadWatchdog();
  }

  // ★ 上传修复：media URI（file://media/Photo_xxx）→ 沙箱缓存真实文件
  //   网页 fetch 上传时 media URI 常拿不到内容/文件名（线上服务端校验失败），
  //   拷出来给网页一个可直读的 file:// 真实路径
  private copyToCacheWithRealName(uri: string): string {
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const cacheDir = context.cacheDir;
      // 从 URI 提取显示名（Photo_20260817_123456.jpg → 用时间戳保唯一）
      const namePart = uri.split('/').pop() ?? 'upload.jpg';
      const ext = namePart.includes('.') ? namePart.substring(namePart.lastIndexOf('.')) : '.jpg';
      const dst = cacheDir + '/upload_' + Date.now() + ext;
      const src = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      const out = fs.openSync(dst, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      const buf = new ArrayBuffer(1024 * 512);
      while (true) {
        const rd = fs.readSync(src.fd, buf);
        if (rd <= 0) { break; }
        fs.writeSync(out.fd, buf, { length: rd });
      }
      fs.closeSync(src);
      fs.closeSync(out);
      console.info('[upload] copied to ' + dst);
      return 'file://' + dst;
    } catch (e) {
      console.error('[upload] copy failed: ' + JSON.stringify(e));
      return '';
    }
  }

  // 重定向回调：把 obsidian://… 投递给主页面的 Obsidian（window.OBS_ACT），并收起弹窗
  // 「用 Vitreus 打开」服务器上的库：页面加载后等 Obsidian 就绪再打开那篇笔记；请求只消费一次。
  // 桌面卡片（kind=current）也走这里：App 已在本页时由 openRequestTick 直接触发，不重载页面。
  private openDocumentReady: boolean = false;

  private deliverPendingOpen(): void {
    if (this.remoteCompanion) { return; }
    if (!this.openDocumentReady) { return; }
    const request = OpenMarkdown.parseRequest(AppStorage.get<string>('openRequest'));
    if (request === undefined || (request.kind !== 'server' && request.kind !== 'current')) { return; }
    AppStorage.setOrCreate('openRequest', '');
    if (request.kind === 'server') {
      const configured = RemoteServerSettings.load(this.getUIContext().getHostContext() as common.UIAbilityContext)?.server ??
        AppStorage.get<string>('serverUrl') ?? '';
      if (request.serverUrl !== configured || configured !== this.credentialServerUrl) {
        this.getUIContext().getPromptAction().showToast({ message: '远程服务器已变更，请重新选择笔记库' });
        return;
      }
    }
    const script = OpenMarkdown.requestScript(request, VipService.isVip());
    if (script !== '') { this.webController.runJavaScript(script); }
  }

  onOpenRequestTick(propName: string): void {
    if (this.pageAlive) { this.deliverPendingOpen(); }
  }

  onObsidianUriTick(propName: string): void {
    if (this.pageAlive) { this.deliverPendingObsidianUri(); }
  }

  private deliverPendingObsidianUri(): void {
    if (this.remoteCompanion) { return; }
    if (!this.openDocumentReady) { return; }
    const uri = takePendingObsidianUri();
    if (uri !== '') { this.webController.runJavaScript(obsidianUriWhenReadyScript(uri)); }
  }

  private async openRemoteWindow(): Promise<void> {
    const origin = this.authOrigin(this.credentialServerUrl);
    if (!supportsVaultWindow() || !this.pageAlive || !this.openDocumentReady || this.openingRemoteWindow ||
      origin === '' || this.authOrigin(this.authDocumentUrl) !== origin) { return; }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.openingRemoteWindow = true;
    try {
      await startVaultWindow(ctx, this.credentialServerUrl);
    } catch (_) {
      if (this.pageAlive) { this.getUIContext().getPromptAction().showToast({ message: '无法打开新窗口' }); }
    } finally {
      this.openingRemoteWindow = false;
    }
  }

  private deliverObsidianUri(url: string): void {
    console.info('[popup] deliver obsidian uri: ' + url.substring(0, 80));
    this.webController.runJavaScript(obsidianUriScript(url));
    this.popupShow = false;
  }

  private cancelBackGesture(): void {
    this.backProbe.cancel();
    this.exitTime = 0;
  }

  onBackPress(): boolean {
    console.info('[Index] onBackPress fired');
    const now = Date.now();
    // 防抖：一次左滑手势过程会触发多次 onBackPress，500ms 内只处理一次（否则会连退好几级）
    if (now - this.lastBackTime < 500) {
      return true;
    }
    this.lastBackTime = now;
    // 网页弹窗在场：返回键先让弹窗内部后退，没有历史可退就收起弹窗（不能误触发下面的退出流程）
    if (this.popupShow) {
      this.cancelBackGesture();
      try {
        if (this.popupCtrl.accessBackward()) {
          this.popupCtrl.backward();
        } else {
          this.popupShow = false;
        }
      } catch (e) {
        this.popupShow = false;
      }
      return true;
    }
    if (this.authPrompt || this.pageLoading) {
      this.returnToLogin();
      return true;
    }
    // ★ 白屏死锁兜底：runJavaScript 依赖网页响应，坏地址下回调可能永不来
    //   （且 toast 双击退出也走不进去）——救援浮层在场时，返回键直接回登录页
    if (this.showRescue) {
      this.returnToLogin();
      return true;
    }
    this.backProbe.run((done: (handled: boolean) => void): void => {
      this.webController.runJavaScript(
        "(function(){var h=document.querySelector('.modal-container,.modal-bg,.modal,.suggestion-container,.suggestion,.menu,.prompt,.dropdown-menu,.notice');if(h){var o={key:'Escape',code:'Escape',keyCode:27,which:27,bubbles:true,cancelable:true};document.dispatchEvent(new KeyboardEvent('keydown',o));document.dispatchEvent(new KeyboardEvent('keyup',o));return '1';}return '0';})()",
        (err: BusinessError, result: string): void => {
          const answer = String(result ?? '').replace(/["']/g, '').trim();
          done(!err && answer === '1');
        });
    }, (handled: boolean): void => {
      if (!this.pageAlive) { return; }
      if (handled) { this.exitTime = 0; }
      else { this.exitFlow(); }
    });
    return true;
  }

  // 双击退出流程（JS 探测无弹窗 / 探测超时兜底 共用）
  private exitFlow(): void {
    const t = Date.now();
    if (t - this.exitTime < 2000) {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      ctx.terminateSelf();
    } else {
      this.exitTime = t;
      this.getUIContext().getPromptAction().showToast({ message: '再按一次退出', duration: 2000 });
    }
  }

  @State private desktopWindowActive: boolean = true;
  private desktopWindowReserve: number = 0;
  private readonly desktopWindow: boolean = isDesktopWindowDevice();
  private readonly edgeBridge: DesktopEdgeBridge = new DesktopEdgeBridge();
  @State private webEdge: number = 0;

  @Builder
  webContent() {
    Stack({ alignContent: Alignment.Center }) {
      // Keep the renderer laid out; the opaque main Web covers it.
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
      Column() {
        // issue#1 终态：Web 顶进状态栏+毛玻璃条替代死板底块（同 LocalWeb）
        Web({ src: this.url, controller: this.webController })
        .onControllerAttached(() => {
          this.webController.registerJavaScriptProxy(this.pdfExport, 'vtPdf', ['export']);
          if (this.desktopWindow) {
            this.edgeBridge.onEdge = (inside: boolean): void => {
              const next = Math.abs(this.webEdge) + 1;
              this.webEdge = inside ? next : -next;
            };
            this.webController.registerJavaScriptProxy(this.edgeBridge, DESKTOP_EDGE_PROXY, ['edge']);
          }
        })
        .javaScriptProxy({ object: this.remoteClipBridge, name: 'vtRemoteClip', methodList: ['read'], controller: this.webController })
        .javaScriptAccess(true)
        .darkMode(WebDarkMode.Auto)
        .domStorageAccess(true)
        // 遵循服务端 Cache-Control/ETag；不能为提速使用 CacheOnly 或忽略鉴权的强制缓存。
        .cacheMode(CacheMode.Default)
        .imageAccess(true)
        .mediaPlayGestureAccess(true)
        .geolocationAccess(true)
        .multiWindowAccess(true)
        .allowWindowOpenMethod(true)
        .zoomAccess(false) // issue#4-②：屏蔽双指/触摸板 viewport 缩放（与 PDF 插件内缩放冲突；桌面 UI 被 viewport 缩放还会点击错位）
        .onWindowNew((event: OnWindowNewEvent) => {
          console.info('[popup] onWindowNew main: ' + event.targetUrl);
          if (event.targetUrl.toLowerCase().startsWith('vitreus:')) {
            event.handler.setWebController(null);
            return;
          }
          if (isObsidianUri(event.targetUrl)) {
            // 插件直接 window.open('obsidian://…')：不开弹窗，直接投递
            event.handler.setWebController(null);
            this.deliverObsidianUri(event.targetUrl);
            return;
          }
          // 官方契约：必须回传新 WebviewController，否则渲染进程阻塞；
          // 不建新窗口时须传 null。这里统一走应用内弹窗层（OAuth 需要 cookie 共享）
          const pc: webview.WebviewController = new webview.WebviewController();
          event.handler.setWebController(pc);
          this.popupCtrl = pc;
          this.popupHost = '';
          this.popupEpoch += 1;
          this.popupShow = true;
        })
        .onConsole((e: OnConsoleEvent): boolean => {
          // 诊断桥：页面（含 iframe）console 输出转 hilog，排查 Custom Frames 白屏（issue#3）
          console.info('[web:' + e.message.getMessageLevel() + '] ' + e.message.getMessage());
          return false;
        })
        .onErrorReceive((e: OnErrorReceiveEvent) => {
          // 主文档加载失败（地址不可达/DNS 解析失败/连接拒绝）→ 立即浮出救援。
          // 不等 15s 看门狗：错误信号已经到了，白屏等待没有意义
          const req: WebResourceRequest = e.request;
          if (req !== null && req !== undefined) {
            try {
              if (req.isMainFrame()) {
                this.failRemoteLoad();
                console.info('[web:main-err] ' + req.getRequestUrl() + ' → ' + e.error.getErrorInfo());
              }
            } catch (err) {
              console.error('[web:err-check] ' + JSON.stringify(err));
            }
          }
        })
        .onGeolocationShow((event: OnGeolocationShowEvent) => {
          // 网页请求定位 → 此刻才向用户索要系统位置权限，授权后再放行
          if (event && event.geolocation) {
            const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
            ensurePermissions(ctx, LOCATION_PERMISSIONS).then((ok: boolean) => {
              event.geolocation.invoke(event.origin, ok, false);
            });
          }
        })

        .onHttpAuthRequest((event: OnHttpAuthRequestEvent) => {
          // 在原 Web 上完成挑战，不再 Index → AuthPage → Index 销毁重建、重复启动整页。
          // 插件跨域站点的挑战不可拿到配置服务器的密码。
          if (!this.trustedAuthHost(event.host)) { return false; }
          this.authCancel();
          const epoch = ++this.authEpoch;
          this.pendingAuthHost = event.host;
          this.authConfirm = (user: string, pwd: string): void => { event.handler.confirm(user, pwd); };
          this.authCancel = (): void => { event.handler.cancel(); };
          // 保留挑战 handler，等待冷启动保险箱读取；首个挑战不因 load 尚未完成强制重输。
          this.resolveAuth(epoch, event.host);
          // 等待用户输入期间不是连接超时，不让看门狗盖住认证面板。
          this.clearLoadWatchdog();
          this.showRescue = false;
          return true;
        })
        .onHttpErrorReceive((event) => {
          // 认证流程由 onHttpAuthRequest 统一驱动，这里不再拦截 401（避免死板判断/重复跳转）
        })

        .onShowFileSelector((event: OnShowFileSelectorEvent) => {
          const fileSelectorResult: FileSelectorResult = event.result;

          try {
            // 相册选图（Obsidian 上传主场景；本 SDK 的 event 无 accept 字段可分流，
            // 非图片附件后续有需求再走 DocumentViewPicker 方案）
            const photoSelectOptions = new picker.PhotoSelectOptions();
            photoSelectOptions.MIMEType = picker.PhotoViewMIMETypes.IMAGE_TYPE;
            photoSelectOptions.maxSelectNumber = 1;
            const photoPicker = new picker.PhotoViewPicker();
            photoPicker.select(photoSelectOptions).then((result: picker.PhotoSelectResult) => {
              if (result && result.photoUris && result.photoUris.length > 0) {
                // ★ 关键修复：photoUri 是 file://media/Photo_*.jpg 形态，网页 fetch 上传
                //   常拿不到真实内容/文件名（线上服务端校验失败）。拷到沙箱缓存
                //   改成真实文件名，网页拿到的是可直接读的文件
                const copied = this.copyToCacheWithRealName(result.photoUris[0]);
                fileSelectorResult.handleFileList(copied !== '' ? [copied] : result.photoUris);
              } else {
                fileSelectorResult.handleFileList([]);
              }
            }).catch((err: BusinessError) => {
              console.error('图片选择失败:', JSON.stringify(err));
              fileSelectorResult.handleFileList([]);
            });
          } catch (err) {
            console.error('Picker异常:', JSON.stringify(err));
            fileSelectorResult.handleFileList([]);
          }

          return true;
        })

        .onPermissionRequest((event: OnPermissionRequestEvent) => {
          if (event) {
            // 网页要用相机时才向用户索要系统相机权限；其余资源沿用原行为直接放行
            const res: string[] = event.request.getAccessibleResource();
            if (res.indexOf('TYPE_VIDEO_CAPTURE') >= 0) {
              const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
              ensurePermissions(ctx, ['ohos.permission.CAMERA']).then((ok: boolean) => {
                if (ok) {
                  event.request.grant(res);
                } else {
                  event.request.deny();
                }
              });
            } else {
              event.request.grant(res);
            }
          }
        })
        .onLoadIntercept((event) => {
          // 拦截悬浮球触发的 vitreus://switch → 回 Login 换服务器地址
          const url = event.data.getRequestUrl();
          if (event.data.isMainFrame() && /^https?:\/\//i.test(url)) {
            this.authDocumentUrl = url;
            if (this.authOrigin(url) !== this.authOrigin(this.url)) {
              this.authEpoch += 1;
              this.pendingAuthHost = '';
              this.authCancel();
              this.authCancel = (): void => {};
              this.authConfirm = (_user: string, _pwd: string): void => {};
              this.authPrompt = false;
            }
          }
          if (url === NEW_VAULT_WINDOW_URI || url === NEW_VAULT_WINDOW_URI + '/') {
            if (event.data.isMainFrame()) { this.openRemoteWindow(); }
            return true;
          }
          if (url.startsWith('vitreus://')) {
            if (url.startsWith('vitreus://remote-clip-read?id=')) {
              this.readRemoteClipboard(parseInt(url.split('id=')[1] ?? '0'));
            } else if (url.includes('switch')) {
              this.returnToLogin();
            }
            return true;
          }
          if (isObsidianUri(url)) {
            // 主页面里直接跳 obsidian://（插件 location.href 回调）→ 投递给 Obsidian
            this.deliverObsidianUri(url);
            return true;
          }
          return false;
        })
        .onPageBegin((event) => {
          this.cancelBackGesture();
          if (/^https?:\/\//i.test(event.url)) { this.beginRemoteLoad(); }
          this.openDocumentReady = false;
          this.pdfExport.cancel('PDF document navigated');
        })
        .onPageEnd((event) => {
          // ArkWeb can end its own error document after notifying the main-frame failure.
          if (!/^https?:\/\//i.test(event.url) || !this.finishRemoteLoad()) { return; }
          console.info('[remote-load] document complete +' + (Date.now() - this.loadStartedAt) + 'ms');
          this.openDocumentReady = true;
          if (this.desktopWindow) { this.safeRun(desktopWebChrome(this.desktopWindowReserve)); }
          this.deliverPendingOpen();
          this.deliverPendingObsidianUri();
          // 一句可核实的诊断：客户端缓存层到底有没有装上、分区是否已定。
          // 没装上（scope 空）就等于没有加速，速度问题要按"未启用"排查。
          // 诊断必须可核实：取值走 runJavaScript 回调（console 与 hilog 都可能抓不到），
          // 结果直接画在屏幕上，截图即证据。
          this.injectObsidianInset();
          const trustedMatch = this.url.match(/^https?:\/\/[^/]+/i);
          if (trustedMatch) {
            this.safeRun(themeFolderScript(trustedMatch[0], false));
            this.safeRun("(function(trusted){if(location.origin.toLowerCase()!==trusted||window.__vtRemoteClipRead)return;var seq=0,pending={};window.__vtRemoteClipRead=function(){return new Promise(function(resolve){var id=++seq;pending[id]=resolve;try{window.vtRemoteClip.read(id);}catch(e){delete pending[id];resolve('');}setTimeout(function(){if(pending[id]){delete pending[id];resolve('');}},20000);});};window.__vtClipRead=window.__vtRemoteClipRead;window.__vtRemoteClipDone=function(id,text){var resolve=pending[id];if(resolve){delete pending[id];resolve(text);}};function patch(){try{var c=navigator.clipboard;if(c)c.readText=window.__vtRemoteClipRead;}catch(e){}try{var e=window.require&&window.require('electron');if(e&&e.clipboard)e.clipboard.readText=window.__vtRemoteClipRead;var r=window.require&&window.require('@electron/remote');if(r&&r.clipboard)r.clipboard.readText=window.__vtRemoteClipRead;}catch(e){}}patch();setTimeout(patch,1500);setTimeout(patch,4000);})(" + JSON.stringify(trustedMatch[0].toLowerCase()) + ")");
          }
          // 用户反馈：网页内按钮触发的手机振动体验差——覆盖 navigator.vibrate 让页面
          // 认为设备不支持振动（App 原生 Haptics.ets 不走此通道，不受影响）
          this.webController.runJavaScript("(function(){if(window.__vtNoVibe)return;window.__vtNoVibe=1;var off=function(){return false;};try{if(typeof Navigator!=='undefined'&&Navigator.prototype)Object.defineProperty(Navigator.prototype,'vibrate',{value:off,writable:true,configurable:true});}catch(e){}try{navigator.vibrate=off;}catch(e){}})()");
          // 注入可拖动悬浮球（吸附+入场动画+2秒吸回）；点击 = 回 Login 换地址
          const origin = this.authOrigin(event.url);
          if (supportsVaultWindow() && origin !== '' && origin === this.authOrigin(this.credentialServerUrl)) {
            const webOrigin = new urlParser.URL(event.url).origin;
            this.safeRun(floatingToolbarScript(false, vaultWindowLabel(), NEW_VAULT_WINDOW_URI, webOrigin));
          } else {
            this.safeRun(floatingToolbarScript(false));
          }
        })

        .width('100%')
        .layoutWeight(1)
      }
      .width('100%')
      .height('100%')

      // 原生加载入口不依赖 onPageEnd：慢资源/认证等待时也随时能回地址页。
      if (this.pageLoading && !this.authPrompt && !this.showRescue) {
        Row({ space: 10 }) {
          Button('‹ 返回地址')
            .onClick(() => { this.returnToLogin(); })
          Text('正在连接服务器…')
            .fontSize(12)
            .fontColor('#9AA3D8')
        }
        .padding(12)
        .backgroundColor('#E623265C')
        .borderRadius(16)
        .position({ x: 16, y: this.sbH + 12 })
      }

      if (this.authPrompt) {
        Column({ space: 14 }) {
          Text(this.authAttempted ? '认证未通过，请重新输入' : '服务器认证')
            .fontSize(18)
            .fontColor(Color.White)
          TextInput({ placeholder: '账号', text: this.authInputUser })
            .fontColor('#F3F4FF')
            .placeholderColor('#B9C0E3')
            .backgroundColor('#363A70')
            .border({ width: 1, color: '#747FAE' })
            .height(48)
            .type(InputType.USER_NAME)
            .enableAutoFill(true)
            .onChange((value: string) => { this.authInputUser = value; })
          TextInput({ placeholder: '密码', text: this.authInputPwd })
            .fontColor('#F3F4FF')
            .placeholderColor('#B9C0E3')
            .backgroundColor('#363A70')
            .border({ width: 1, color: '#747FAE' })
            .height(48)
            .type(InputType.Password)
            .enableAutoFill(true)
            .onChange((value: string) => { this.authInputPwd = value; })
          Button(this.authSaving ? '保存中…' : '保存并登录')
            .width('100%')
            .enabled(!this.authSaving)
            .onClick(() => { this.submitAuth(); })
          Button('返回地址页').width('100%').onClick(() => { this.returnToLogin(); })
        }
        .width('86%')
        .padding(24)
        .backgroundColor('#F223265C')
        .borderRadius(18)
      }

      // ── 救援浮层：连接看门狗超时（地址不可达/非 ignis 服务/白屏）时浮出，
      //    给用户一条活路回登录页重填地址——否则只能卸载重装 ──
      if (this.showRescue) {
        Column({ space: 10 }) {
          Text('无法连接服务器')
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor(Color.White)
          Text('地址可能填写有误，或服务未启动')
            .fontSize(12)
            .fontColor('#9AA3D8')
          Text(this.url)
            .fontSize(12)
            .fontColor('#7A85C4')
            .maxLines(1)
            .width('80%')
            .textAlign(TextAlign.Center)
          Button('重新配置地址')
            .width('70%')
            .height(44)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .linearGradient({ angle: 90, colors: [['#7A88E8', 0], ['#5F6BD8', 1]] })
            .fontColor(Color.White)
            .borderRadius(16)
            .margin({ top: 10 })
            .onClick(() => {
              this.returnToLogin();
            })
          Text(this.mainFrameFailed ? '重试连接' : '继续等待')
            .fontSize(13)
            .fontColor('#7A85C4')
            .padding({ top: 6, bottom: 6 })
            .onClick(() => { this.resumeRemoteLoad(); })
        }
        .width('78%')
        .padding({ left: 24, right: 24, top: 28, bottom: 26 })
        .backgroundEffect({ radius: 5, saturation: 1.1, brightness: 1.0, color: 'rgba(255,255,255,0)', adaptiveColor: AdaptiveColor.AVERAGE })
        .linearGradient({ angle: 180, colors: [['rgba(255,255,255,0)', 0], ['rgba(255,255,255,0.03)', 0.45], ['rgba(255,255,255,0)', 1]] })
        .shadow({ radius: 22, color: 'rgba(0,0,0,0.22)', offsetY: 6 })
        .borderRadius(18)
        .border({ width: 1, color: 'rgba(255,255,255,0.32)' })
        .alignItems(HorizontalAlign.Center)
        .transition(TransitionEffect.OPACITY
          .combine(TransitionEffect.scale({ x: 0.94, y: 0.94 }))
          .animation({ duration: 160, curve: Curve.EaseOut }))
      }

      // ── 网页弹窗层：window.open / OAuth 登录窗落点（issue#3 Custom Frames）──
      // 底部半屏面板（WebPopupSheet）：从下方滑入、不盖住 Obsidian，✕ / 下拉关闭。
      // epoch 作 ForEach key：弹窗里再弹窗时强制重建 Web 组件绑定新 controller
      WebPopupSheet({
        show: this.popupShow,
        host: this.popupHost,
        onClose: () => { this.popupShow = false; }
      }) {
        ForEach([this.popupEpoch], (ep: number) => {
          Web({ src: 'about:blank', controller: this.popupCtrl })
            .javaScriptAccess(true)
            .darkMode(WebDarkMode.Auto)
            .domStorageAccess(true)
            .imageAccess(true)
            .mediaPlayGestureAccess(true)
            .multiWindowAccess(true)
            .allowWindowOpenMethod(true)
            .zoomAccess(false) // 同上：弹窗内同样禁缩放
            .onWindowNew((event: OnWindowNewEvent) => {
              console.info('[popup] onWindowNew chained: ' + event.targetUrl);
              if (event.targetUrl.toLowerCase().startsWith('vitreus:')) {
                event.handler.setWebController(null);
                return;
              }
              if (!this.popupShow || ep !== this.popupEpoch) {
                event.handler.setWebController(null);
                return;
              }
              if (isObsidianUri(event.targetUrl)) {
                // 登录流程以 obsidian:// 回调收尾：不开新窗，直接投递给 Obsidian 并收起弹窗
                event.handler.setWebController(null);
                this.deliverObsidianUri(event.targetUrl);
                return;
              }
              // 链式弹窗：同一层替换（popupEpoch 变化触发 ForEach 重建）
              const npc: webview.WebviewController = new webview.WebviewController();
              event.handler.setWebController(npc);
              this.popupCtrl = npc;
              this.popupHost = '';
              this.popupEpoch += 1;
            })
            .onLoadIntercept((event) => {
              if (!this.popupShow || ep !== this.popupEpoch) { return true; }
              // 重定向回调：弹窗里的页面跳到 obsidian://（OAuth 回调 / 插件协议处理）→ 投递给 Obsidian
              const url = event.data.getRequestUrl();
              if (isObsidianUri(url)) {
                this.deliverObsidianUri(url);
                return true;
              }
              return false;
            })
            .onPageEnd(() => {
              if (!this.popupShow || ep !== this.popupEpoch) { return; }
              try {
                const u: string = this.popupCtrl.getUrl();
                let host: string = u;
                if (host.indexOf('//') >= 0) {
                  const rest: string = host.substring(host.indexOf('//') + 2);
                  host = rest.split('/')[0];
                }
                this.popupHost = host;
              } catch (err) {
                console.info('[popup] getUrl fail: ' + JSON.stringify(err));
              }
            })
            .onWindowExit(() => {
              if (!this.popupShow || ep !== this.popupEpoch) { return; }
              // 页面 window.close()——OAuth 完成的标准收尾
              this.popupShow = false;
            })
            .onAppear(() => {
              console.info('[popup] overlay web mounted');
            })
            .layoutWeight(1)
        }, (ep: number) => 'pop' + ep.toString())
      }

    }
    .width('100%').height('100%')
  }

  build() {
    Stack({ alignContent: Alignment.TopEnd }) {
      this.webContent()
      if (this.desktopWindow) {
        DesktopWindowBar({
          active: this.desktopWindowActive,
          webEdge: this.webEdge,
          onReserveChange: (width: number): void => {
            this.desktopWindowReserve = width;
            if (this.openDocumentReady) { this.safeRun(desktopWebChrome(width)); }
          }
        })
      }
    }
    .width('100%')
    .height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .onAreaChange(() => {
      this.refreshSafeArea();
    })
  }
  // 页面转场：进入=淡入+上浮，退出=淡出（全 app 统一节奏）
  // 方向感转场：前进从右滑入（旧页左移淡出）；返回从左回位（旧页向右滑走）
  pageTransition() {
    PageTransitionEnter({ type: RouteType.Push, duration: 200, curve: Curve.EaseOut })
      .translate({ x: 320 })
    PageTransitionEnter({ type: RouteType.Pop, duration: 200, curve: Curve.EaseOut })
      .translate({ x: -36 })
    // 卡片小窗压上来时（MiniWindow.enter）：本页立即消失，不做左滑（窗口已变透明，滑动会露出 App 画面）
    PageTransitionExit({ type: RouteType.Push, duration: this.miniEntering ? 0 : 160, curve: Curve.EaseIn })
      .translate({ x: this.miniEntering ? 0 : -110 })
      .opacity(this.miniEntering ? 0 : 1)
    PageTransitionExit({ type: RouteType.Pop, duration: 160, curve: Curve.EaseIn })
      .translate({ x: 320 })
  }
}
