import { floatingToolbarScript } from '../common/FloatingToolbar';
import { ObsidianSession } from '../common/ObsidianSession';
import { PdfExport } from '../common/PdfExport';
import { WebDavSettings } from '../common/WebDavSettings';
import { ServiceVaultApi, ServiceVaultStatus, ServiceVault } from '../common/ServiceVaultApi';
import { http } from '@kit.NetworkKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { FileLocationBridge } from '../common/FileLocationBridge';
import { DISABLE_NOTE_VIBRATION, LOCAL_NOTE_METHODS, LocalNoteBridge, localClipboardScript } from '../common/LocalNoteBridge';
import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { pasteboard, BusinessError } from '@kit.BasicServicesKit';
import { router } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { getStatusbarHeightVp } from '../common/SafeArea';
import { getObsidianInsetScript } from '../common/ObsidianInset';
import { themeFolderScript } from '../common/ObsidianThemeFolder';
import { DESKTOP_EDGE_PROXY, DesktopEdgeBridge, DesktopWindowBar, desktopWebChrome, isDesktopWindowDevice } from '../components/DesktopWindowBar';
import { LanShareApi, LanShareStatus } from '../common/LanShareApi';
import { PublicShareApi, PublicShareStatus } from '../common/PublicShareApi';
import { VipService } from '../common/VipService';
import { LocalNotePopup } from '../common/LocalNotePopup';
import { NOTE_BACK_SCRIPT, WebBackProbe } from '../common/WebBackProbe';
import { isObsidianUri, obsidianUriScript, obsidianUriWhenReadyScript, takePendingObsidianUri } from '../common/ObsidianUri';
import { OpenMarkdown } from '../common/OpenMarkdown';
import { SrvSafetyDialog } from '../common/SrvSafetyDialog';
import { UpdateNoticeDialog, UPDATE_NOTICE_ID } from '../components/UpdateNotice';
import { NoticeState } from '../common/NoticeState';
import { BackgroundLease } from '../common/BackgroundLease';
import { AiLanApi, AiLanStatus } from '../common/AiLanApi';
import { WidgetSnapshot } from '../common/WidgetSnapshot';
import { WidgetStore, WIDGET_NOTE, WIDGET_COMMAND, BLOCK_WIDTH } from '../common/WidgetStore';
import { CommandCache, LIST_COMMANDS_JS } from '../common/CommandCache';
import { NEW_VAULT_WINDOW_URI, startVaultWindow, supportsVaultWindow, vaultWindowLabel, VAULT_WINDOW_ORIGIN } from '../common/VaultWindow';

// Deliberately excludes pairing codes, fingerprints and device identifiers from the Web state.
interface LocalAiPanelState {
  known: boolean;
  running: boolean;
  busy: boolean;
  vip: boolean;
  accessReady: boolean;
  vaultCount: number;
  allowWrite: boolean;
  pairedClients: number;
  message: string;
}

interface ActiveVaultSnapshot {
  id: string;
}

// 本地模式全屏壳：ignis server 就在本机 6791，无需登录/Basic Auth
// 沉浸式：无返回键/无日志面板，切模式靠网页内悬浮球 ‹（对齐 VPS 模式）
@Entry
@Component
struct LocalWeb {
  private webController: webview.WebviewController = new webview.WebviewController();
  private pdfExport: PdfExport = new PdfExport(this.webController,
    () => this.getUIContext().getHostContext() as common.UIAbilityContext,
    () => this.pageAlive && this.localVisible,
    (url: string): boolean => /^http:\/\/127\.0\.0\.1:6791(?:\/|$)/.test(url));
  private url: string = 'http://127.0.0.1:6791';
  private fileLocation: FileLocationBridge = new FileLocationBridge(
    () => this.getUIContext().getHostContext() as common.UIAbilityContext,
    () => this.isLocalFileLocationCurrent(),
    (message: string) => this.getUIContext().getPromptAction().showToast({ message, duration: 3000 }));
  private clipBridge: LocalNoteBridge = new LocalNoteBridge(this.fileLocation, this.webController,
    () => this.getUIContext().getHostContext() as common.UIAbilityContext,
    () => this.pageAlive, (url: string) => /^http:\/\/127\.0\.0\.1:6791(?:\/|$)/.test(url));
  // 桌面卡片在 App 已打开时的请求：EntryAbility.onNewWant 递增，本页直接执行
  @StorageLink('openRequestTick') @Watch('onOpenRequestTick') private openRequestTick: number = 0;
  // 外部深链（vitreus:// / obsidian://）里交给 Obsidian 自己处理的动作
  @StorageLink('obsidianUriTick') @Watch('onObsidianUriTick') private obsidianUriTick: number = 0;
  @StorageLink('webDavVaultListRevision') @Watch('onWebDavVaultListChanged') private webDavVaultListRevision: number = 0;
  @StorageProp('miniEntering') private miniEntering: boolean = false;
  @State private lastBackTime: number = 0;
  @State private exitTime: number = 0;
  private backProbe: WebBackProbe = new WebBackProbe();
  // 服务器凭证保存流程：安全提示弹窗 + 暂存（srv-cred-form / srv-cred 两入口共用，确认后 confirmSrvCred 落库）
  @State private srvSafetyShow: boolean = false;
  private pendingCredUser: string = '';
  private pendingCredPass: string = '';
  // 网页弹窗（window.open / OAuth）：Custom Frames 等插件会在 iframe 里弹登录窗，
  // ArkWeb 宿主必须接住（不接=渲染进程阻塞、点击无响应）。issue#3
  @State private popupShow: boolean = false;
  @State private popupEpoch: number = 0;
  // Obsidian 1.13.7 兼容性公告：本地 Web 入口也要覆盖，仍按同一公告 ID 只展示一次。
  @State private showUpdateNotice: boolean = false;
  // Obsidian 前端自己启动要几秒（加载 app.js、建索引），期间 Web 是空白——盖一层深色载入层，
  // 轮询到 .workspace 出现再淡出，避免用户看到几秒白屏
  @State private loadingCover: boolean = true;
  @State private coverFailed: boolean = false;
  private coverEpoch: number = 0;
  private coverDeadline: number = -1;
  private coverPollTimer: number = -1;
  private readonly updateNoticeId: string = UPDATE_NOTICE_ID;
  private updateNoticeTimer: number = -1;
  private noticeFilesDir: string = '';
  private popupCtrl: webview.WebviewController = new webview.WebviewController();

  // 安全提示确认后：VIP 门禁自证 + 存凭证 + enable + 回推（原两分支的保存逻辑合并于此，单一事实源）
  private confirmSrvCred(): void {
    this.srvAction('credentials');
  }

  private isLocalFileLocationCurrent(): boolean {
    try {
      return this.pageAlive && this.localVisible && /^http:\/\/127\.0\.0\.1:6791(?:\/|$)/.test(this.webController.getUrl());
    } catch (_) {
      return false;
    }
  }

  private srvBusy: boolean = false;
  private srvEpoch: number = 0;
  private srvStatusSeq: number = 0;

  private srvCurrent(epoch: number): boolean {
    return this.pageAlive && this.localVisible && epoch === this.srvEpoch;
  }

  // Floating actions never write the dedicated page's saved enable intent.
  private async srvAction(action: string): Promise<void> {
    if (!this.pageAlive || !this.localVisible || this.srvBusy) { return; }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const epoch = ++this.srvEpoch;
    this.srvBusy = true;
    this.safeRun('if(window.__vtSrvState){window.__vtSrvState.busy=true;window.__vtSrvSync&&window.__vtSrvSync();}');
    try {
      const user = action === 'credentials' ? this.pendingCredUser : (AppStorage.get<string>('lanShareUser') ?? '');
      const pass = action === 'credentials' ? this.pendingCredPass : (AppStorage.get<string>('lanSharePass') ?? '');
      if (action === 'credentials') {
        AppStorage.setOrCreate('lanShareUser', user);
        AppStorage.setOrCreate('lanSharePass', pass);
        if (!VipService.isVip()) {
          this.getUIContext().getPromptAction().showToast({ message: '凭证已保存，开通会员后即可手动开启服务器', duration: 2600 });
          this.safeRun('window.__vtSrvClose&&window.__vtSrvClose();');
          router.pushUrl({ url: 'pages/VipPanelPage' });
          return;
        }
      }
      let result: LanShareStatus | null = null;
      if (action === 'credentials') {
        result = await LanShareApi.enable(user, pass, AppStorage.get<number>('lanSharePort') ?? 0);
      } else {
        const status = await LanShareApi.status();
        // Unknown is not stopped: never turn a failed status request into an enable.
        if (!this.srvCurrent(epoch) || status === null) { return; }
        if (action === 'toggle' && status.running) {
          result = await LanShareApi.disable();
        } else if (action === 'tls') {
          // A running server switches relative to what it actually serves; a restart needs the
          // saved credentials and membership, otherwise say so instead of flipping the preference.
          if (status.running && (user === '' || pass === '' || !VipService.isVip())) {
            this.getUIContext().getPromptAction().showToast({ message: '切换连接方式需要有效的访问凭证和会员资格', duration: 2600 });
            return;
          }
          const on = status.running ? status.tls !== true : !LanShareApi.tlsPreferred();
          AppStorage.setOrCreate('lanShareTls', on);
          if (!status.running) { return; }
          result = await LanShareApi.enable(user, pass, AppStorage.get<number>('lanSharePort') ?? 0, on);
        } else if (user !== '' && pass !== '' && VipService.isVip()) {
          result = await LanShareApi.enable(user, pass, AppStorage.get<number>('lanSharePort') ?? 0);
        }
      }
      // Issued operation results remain authoritative after leaving the page.
      if (result !== null) {
        AppStorage.setOrCreate('srvRunning', result.running);
        if (result.running) { AppStorage.setOrCreate('lanSharePort', result.port); }
        BackgroundLease.reconcile(context);
        if (action === 'tls' && result.running && this.srvCurrent(epoch)) {
          this.getUIContext().getPromptAction().showToast({
            message: result.tls === true ? '已切换为内网加密，请用新的 https 地址访问' : '已切换为普通连接，请用新的 http 地址访问',
            duration: 2600
          });
        }
      }
    } catch (e) {
      // Preserve known state until an explicit refresh can confirm it.
    } finally {
      this.srvBusy = false;
      if (this.srvCurrent(epoch)) { this.pushSrvState(); }
    }
  }
  // Starting public access requires a running server and membership.
  // An existing tunnel can still be stopped after membership expires.
  private async pubAction(enable: boolean): Promise<void> {
    if (!this.pageAlive || !this.localVisible || this.srvBusy) { return; }
    const epoch = ++this.srvEpoch;
    this.srvBusy = true;
    this.safeRun('if(window.__vtSrvState){window.__vtSrvState.busy=true;window.__vtSrvSync&&window.__vtSrvSync();}');
    try {
      const lan = await LanShareApi.status();
      if (!this.srvCurrent(epoch)) { return; }
      if (enable && (lan === null || !lan.running || !VipService.isVip())) { return; }
      const status = enable ? await PublicShareApi.enable() : await PublicShareApi.disable();
      if (!this.srvCurrent(epoch)) { return; }
      if (status === null) {
        this.getUIContext().getPromptAction().showToast({ message: '公网操作失败，请稍后重试' });
      } else if (status.error === 'relay-not-configured') {
        this.getUIContext().getPromptAction().showToast({ message: '公网访问暂不可用' });
      } else if (status.error === 'relay-unavailable') {
        this.getUIContext().getPromptAction().showToast({ message: '暂时无法建立公网连接，请稍后重试' });
      }
    } catch (e) {
      if (this.srvCurrent(epoch)) {
        this.getUIContext().getPromptAction().showToast({ message: '公网操作失败，请稍后重试' });
      }
    } finally {
      this.srvBusy = false;
      if (this.srvCurrent(epoch)) { this.pushSrvState(); }
    }
  }

  // 状态栏高度(vp)：横屏平板时钟会压住 Obsidian 顶部UI(issue#1)，Web 从状态栏下开始布局
  @State private sbH: number = 0;
  private mountedKeyAtLoad: string = '';

  aboutToAppear() {
    this.mountedKeyAtLoad = AppStorage.get<string>('webDavRuntimeKey') ?? '';
    AppStorage.setOrCreate('obsidianPageAlive', true);
    ObsidianSession.appCtrl = this.webController;
    const remoteId = AppStorage.get<string>('webDavOpenVault') ?? '';
    const preferLocal = AppStorage.get<boolean>('webDavPreferLocal') === true;
    const localId = AppStorage.get<string>('webDavLocalVault') ?? '';
    // 远程库关闭时清掉上次的远程库选择，直接按本地打开，不指定不存在的库。
    if (remoteId !== '') {
      this.url = 'http://127.0.0.1:6791/?vault=' + encodeURIComponent(remoteId);
      AppStorage.setOrCreate('webDavOpenVault', '');
      AppStorage.setOrCreate('webDavPreferLocal', false);
    } else if (preferLocal) {
      if (localId !== '') {
        const pending = OpenMarkdown.parseRequest(AppStorage.get<string>('openRequest'));
        const key = pending?.kind === 'local' && pending.vault === localId ? 'vault' : 'vtLocalFallback';
        this.url = 'http://127.0.0.1:6791/?' + key + '=' + encodeURIComponent(localId);
      }
      AppStorage.setOrCreate('webDavPreferLocal', false);
      AppStorage.setOrCreate('webDavOpenVault', '');
    }
    // Older releases have no marker. Establish it when their first workspace is ready.
    PersistentStorage.persistProp('lastPresentedVaultRootUri', 'uninitialized');
    // 放行 iframe 第三方 cookie：Custom Frames 等插件嵌的站点（百度/Google）登录依赖
    // 3P cookie，内核默认不发不收导致"请开启cookie"无法登录（issue#3）
    webview.WebCookieManager.putAcceptThirdPartyCookieEnabled(true);
    this.refreshSafeArea();
    // 服务器面板依赖的持久键（与 LanServerPage 幂等共持）
    PersistentStorage.persistProp('lanShareUser', '');
    PersistentStorage.persistProp('lanSharePass', '');
    PersistentStorage.persistProp('lanSharePort', 0);
    PersistentStorage.persistProp('lanShareTls', false);
  }

  private refreshSafeArea(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    getStatusbarHeightVp(ctx).then((h: number) => {
      this.sbH = h;
      this.safeRun(getObsidianInsetScript(h));
    });
  }

  private stopCoverWatch(): void {
    this.coverEpoch++;
    if (this.coverDeadline !== -1) {
      clearTimeout(this.coverDeadline);
      this.coverDeadline = -1;
    }
    if (this.coverPollTimer !== -1) {
      clearInterval(this.coverPollTimer);
      this.coverPollTimer = -1;
    }
  }

  private startCoverWatch(recover: boolean = false): void {
    if (!this.pageAlive || !this.loadingCover) { return; }
    this.stopCoverWatch();
    this.coverFailed = false;
    const epoch = this.coverEpoch;
    this.coverDeadline = setTimeout(() => {
      if (epoch !== this.coverEpoch) { return; }
      if (recover) { this.failCover(); } else { this.startCoverWatch(true); }
    }, recover ? 5000 : 20000);
    if (recover) { this.startCoverPoll(true); }
  }

  private startCoverPoll(recover: boolean = false): void {
    if (!this.loadingCover || this.coverFailed || this.coverDeadline === -1 || this.coverPollTimer !== -1) { return; }
    const epoch = this.coverEpoch;
    const rootUri = AppStorage.get<string>('nodeVaultConfigUri');
    const presentedRoot = AppStorage.get<string>('lastPresentedVaultRootUri') ?? 'uninitialized';
    const forcePicker = rootUri !== undefined && presentedRoot !== 'uninitialized' && rootUri !== presentedRoot;
    let pending = false;
    const tick = (): void => {
      if (pending || epoch !== this.coverEpoch || !this.pageAlive) { return; }
      try {
        pending = true;
        const script = `(() => {
          if (location.origin !== 'http://127.0.0.1:6791') return '';
          const manager = () => document.querySelector('.modal-overlay .vault-list');
          if (manager()) return 'manager';
          if (!${forcePicker} && document.querySelector('.workspace') && !document.querySelector('.app-container.mod-loading')) return 'workspace';
          if (!window.IgnisUI?.VaultManager || typeof window.require !== 'function') return '';
          // When no vault is configured, Ignis may already be opening its own manager.
          // Give that path the normal boot window before attempting recovery ourselves.
          if (${recover} || (${forcePicker} && window.__vaultConfig?.id)) {
            window.require('electron').ipcRenderer.sendSync('starter');
            if (manager()) return 'manager';
          }
          return '';
        })()`;
        this.webController.runJavaScript(script)
          .then((result: string): void => {
            if (epoch !== this.coverEpoch) { return; }
            const managerReady = result === 'manager' || result === '"manager"';
            const workspaceReady = result === 'workspace' || result === '"workspace"';
            if (managerReady || workspaceReady) {
              if (rootUri !== undefined && (managerReady || presentedRoot === 'uninitialized')) {
                AppStorage.setOrCreate('lastPresentedVaultRootUri', rootUri);
              }
              this.hideCover();
            }
          })
          .catch((): void => {})
          .finally((): void => { pending = false; });
      } catch (err) {
        pending = false;
      }
    };
    this.coverPollTimer = setInterval(tick, 250);
    tick();
  }

  private failCover(): void {
    if (!this.pageAlive || !this.loadingCover) { return; }
    this.stopCoverWatch();
    this.coverFailed = true;
  }

  private retryCover(): void {
    this.startCoverWatch();
    try {
      this.webController.loadUrl(this.url);
    } catch (err) {
      this.failCover();
    }
  }

  private hideCover(): void {
    if (!this.pageAlive) { return; }
    this.stopCoverWatch();
    this.getUIContext().animateTo({ duration: 260, curve: Curve.EaseOut }, () => {
      this.loadingCover = false;
    });
  }

  // 页面已销毁标志：延迟任务/异步回调落到已销毁的 Web 上，runJavaScript 会抛
  // "WebviewController must be associated with a Web component"，在定时器里是未捕获异常，直接闪退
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

  private injectObsidianInset(): void {
    // 立即注入 + 延迟补注：Obsidian 启动期可能重建 head，样式被冲掉时再补一次
    const run = () => { this.safeRun(getObsidianInsetScript(this.sbH)); };
    run();
    setTimeout(run, 1500);
    setTimeout(run, 4000);
  }

  // ── 服务器面板：状态回推（网页侧 __vtSrvSync 渲染）──
  private vaultPanelBusy: boolean = false;
  private vaultPanelSeq: number = 0;
  private async refreshVaultPanel(): Promise<void> {
    const seq = ++this.vaultPanelSeq;
    const epoch = this.srvEpoch;
    const activeEpoch = this.activeVaultEpoch;
    // A poll already in flight may have sampled the previous vault; sample again after it.
    if (this.activeVaultPending !== null) {
      await this.activeVaultPending;
      if (!this.activeVaultCurrent(activeEpoch) || epoch !== this.srvEpoch || seq !== this.vaultPanelSeq) { return; }
    }
    await this.syncActiveVault();
    if (!this.activeVaultCurrent(activeEpoch) || epoch !== this.srvEpoch || seq !== this.vaultPanelSeq) { return; }
    const data = await ServiceVaultApi.status();
    if (!this.activeVaultCurrent(activeEpoch) || epoch !== this.srvEpoch || seq !== this.vaultPanelSeq) { return; }
    const ai = await AiLanApi.status();
    if (!this.activeVaultCurrent(activeEpoch) || epoch !== this.srvEpoch || seq !== this.vaultPanelSeq) { return; }
    const authorized = ai !== null && ai.access !== undefined ? ai.access.vaultIds : [];
    this.safeRun('window.__vtVaultState=' + JSON.stringify({ data: data, authorized: authorized, busy: this.vaultPanelBusy }) + ';window.__vtSrvSync&&window.__vtSrvSync();');
  }

  private async setPanelVault(kind: string, vault: string): Promise<void> {
    if (!this.pageAlive || !this.localVisible || this.vaultPanelBusy) { return; }
    this.vaultPanelBusy = true;
    this.vaultPanelSeq++;
    try {
      const result = await ServiceVaultApi.set(kind, vault);
      if (result === null && this.pageAlive && this.localVisible) {
        this.getUIContext().getPromptAction().showToast({ message: '默认库保存失败，请检查库是否可用或已授权' });
      }
    } finally {
      this.vaultPanelBusy = false;
      await this.refreshVaultPanel();
    }
  }

  // ── 桌面「查看笔记」卡片：主 App 不再在后台截图（太耗电、会卡），卡片画面只在用户点开小窗或点 ↻ 时生成。
  // 这里只做一件很轻的事：每 15 秒记一次「哪个插件渲染哪种代码块 / 注册了哪种后缀」，
  // 小窗与刷新据此只加载必要的插件；非会员卡片据此隐藏插件查询语句。
  private snapTimer: number = -1;
  private snapRegistry: string = '';

  private stopWidgetSnapshots(): void {
    if (this.snapTimer !== -1) {
      clearInterval(this.snapTimer);
      this.snapTimer = -1;
    }
  }

  private startWidgetSnapshots(): void {
    this.stopWidgetSnapshots();
    if (!this.pageAlive || !this.localVisible) { return; }
    // 不能立刻执行：onPageShow 时 Web 组件可能还没绑定，runJavaScript 会同步抛错（上一版就是这样闪退的）
    this.snapTimer = setInterval(() => { this.syncWidgetSnapshots(); }, 15000);
  }

  private flushWidgetSnapshots(): void {
    this.stopWidgetSnapshots();
  }

  private syncWidgetSnapshots(): void {
    if (!this.pageAlive || !this.localVisible) { return; }
    try {
      const filesDir = (this.getUIContext().getHostContext() as common.UIAbilityContext).filesDir;
      const vault = AppStorage.get<string>('obsidianVault') ?? '';
      if (vault === '') { return; }
      const fingerprint = WebDavSettings.runtimeFingerprint(vault, this.mountedKeyAtLoad);
      if (fingerprint !== '' && !WebDavSettings.runtimeMatches(filesDir, vault, fingerprint)) { return; }
      this.webController.runJavaScript('JSON.stringify(window.__vtRenderReg||null)', (err: BusinessError, result: string) => {
        if (err || !this.pageAlive || (AppStorage.get<string>('obsidianVault') ?? '') !== vault ||
          WebDavSettings.runtimeFingerprint(vault) !== fingerprint ||
          (fingerprint !== '' && !WebDavSettings.runtimeMatches(filesDir, vault, fingerprint))) { return; }
        let raw = String(result ?? '');
        try { const parsed = JSON.parse(raw) as Object; if (typeof parsed === 'string') { raw = parsed; } } catch (e) { return; }
        if (raw === '' || raw === 'null') { return; }
        const registryKey = fingerprint + ':' + raw;
        if (registryKey === this.snapRegistry) { return; }
        try {
          WidgetSnapshot.saveRegistry(filesDir, JSON.parse(raw) as Object, fingerprint);
          this.snapRegistry = registryKey;
        } catch (e) { /* 下次再存 */ }
      });
      this.autoShotCards(filesDir);
      this.cacheCommands(filesDir);
    } catch (e) {
      // Web 还没绑定或已解绑：下一轮再记
    }
  }

  // ── 打开 Vitreus 时顺手更新桌面「查看笔记」卡片（会员，1.5.0）：
  // 只在本页在前台时、每 15 秒看一眼；只处理卡片上的笔记里「改过（比卡片画面新）且已停手 3 秒」的那篇；
  // 每篇最多 10 分钟一次，一次只截一篇；截图在页面外离屏完成，不打扰正在看的界面，只截当前主题。
  private autoShotBusy: boolean = false;
  private autoShotAt: Map<string, number> = new Map<string, number>();

  private evalPage(js: string): Promise<string> {
    return new Promise<string>((resolve) => {
      try {
        this.webController.runJavaScript(js).then((result: string) => {
          let value = result ?? '';
          try { const parsed = JSON.parse(value) as Object; if (typeof parsed === 'string') { value = parsed; } } catch (e) { /* 原样 */ }
          resolve(value);
        }).catch(() => { resolve(''); });
      } catch (e) {
        resolve('');
      }
    });
  }

  // 命令卡片（会员）：桌面上有命令卡片时，每 10 分钟记一次当前库的命令列表，给卡片设置页选
  private commandsAt: Map<string, number> = new Map<string, number>();

  private async cacheCommands(filesDir: string): Promise<void> {
    const vault = AppStorage.get<string>('obsidianVault') ?? '';
    if (vault === '' || !VipService.isVip() || Date.now() - (this.commandsAt.get(vault) ?? 0) < 10 * 60 * 1000) { return; }
    const fingerprint = WebDavSettings.runtimeFingerprint(vault, this.mountedKeyAtLoad);
    if (fingerprint !== '' && !WebDavSettings.runtimeMatches(filesDir, vault, fingerprint)) { return; }
    const all = WidgetStore.loadAll(filesDir);
    if (!Object.keys(all).some((id: string) => WidgetStore.normalize(all[id]).kind === WIDGET_COMMAND)) { return; }
    const raw = await this.evalPage(LIST_COMMANDS_JS);
    if ((AppStorage.get<string>('obsidianVault') ?? '') !== vault || WebDavSettings.runtimeFingerprint(vault) !== fingerprint ||
      (fingerprint !== '' && !WebDavSettings.runtimeMatches(filesDir, vault, fingerprint))) { return; }
    if (CommandCache.save(filesDir, WebDavSettings.cacheVault(vault, fingerprint), raw)) { this.commandsAt.set(vault, Date.now()); }
  }

  private async autoShotCards(filesDir: string): Promise<void> {
    if (this.autoShotBusy || !this.pageAlive || !this.localVisible || !VipService.isVip()) { return; }
    const vault = AppStorage.get<string>('obsidianVault') ?? '';
    if (vault === '') { return; }
    const fingerprint = WebDavSettings.runtimeFingerprint(vault, this.mountedKeyAtLoad);
    if (fingerprint !== '' && !WebDavSettings.runtimeMatches(filesDir, vault, fingerprint)) { return; }
    const cacheVault = WebDavSettings.cacheVault(vault, fingerprint);
    const current = (): boolean => this.pageAlive && this.localVisible && VipService.isVip() &&
      (AppStorage.get<string>('obsidianVault') ?? '') === vault && WebDavSettings.runtimeFingerprint(vault) === fingerprint &&
      (fingerprint === '' || WebDavSettings.runtimeMatches(filesDir, vault, fingerprint));
    const files: string[] = [];
    const all = WidgetStore.loadAll(filesDir);
    for (const id of Object.keys(all)) {
      const c = WidgetStore.normalize(all[id]);
      if (c.kind === 'NoteCard' && WidgetStore.sameVault(c, vault, fingerprint) &&
        c.file !== '' && !files.includes(c.file)) { files.push(c.file); }
    }
    if (files.length === 0) { return; }
    const now = Date.now();
    this.autoShotBusy = true;
    try {
      const mtimes = await this.evalPage('(function(){var o={};' + JSON.stringify(files) +
        '.forEach(function(p){var f=window.app&&app.vault.getAbstractFileByPath(p);o[p]=f&&f.stat?f.stat.mtime:0;});return JSON.stringify(o);})()');
      if (!current()) { return; }
      let map: Record<string, number> = {};
      try { map = JSON.parse(mtimes) as Record<string, number>; } catch (e) { return; }
      for (const file of files) {
        const mtime = Number(map[file] ?? 0);
        if (mtime <= 0 || now - mtime < 3000) { continue; }
        if (now - (this.autoShotAt.get(file) ?? 0) < 10 * 60 * 1000) { continue; }
        const snap = WidgetSnapshot.get(filesDir, cacheVault, file);
        let shotAt = 0;
        if (snap !== undefined) {
          for (const k of Object.keys(snap.shots)) { shotAt = Math.max(shotAt, snap.shots[k].at ?? 0); }
        }
        if (mtime <= shotAt + 2000) { continue; }
        this.autoShotAt.set(file, now);
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
        const evaluate = async (js: string): Promise<string> => {
          if (!current()) { return ''; }
          const result = await this.evalPage(js);
          return current() ? result : '';
        };
        await evaluate(WidgetSnapshot.installScript(context));
        if (!current()) { return; }
        // 按卡片尺寸分工：2×4 截插件代码块；4×4 / 非 Markdown 截整篇；2×2 只显示文字不用截
        if (WidgetStore.needsBlocks(filesDir, vault, file, fingerprint)) {
          await WidgetSnapshot.shootBlocksAndSave(evaluate, filesDir, cacheVault, file, BLOCK_WIDTH, 30000, () => !current());
        }
        if (!current()) { return; }
        if (WidgetStore.needsFull(filesDir, vault, file, fingerprint)) {
          const widths = WidgetStore.widthsFor(filesDir, vault, file, fingerprint);
          const result = await WidgetSnapshot.shootAndSave(evaluate, filesDir, cacheVault, file, widths, 30000, [''], () => !current());
          if (result === 'ok' && current()) {
            const dark = (await evaluate("document.body.classList.contains('theme-dark')?'1':'0'")) === '1';
            if (!current()) { return; }
            for (const w of widths) {
              WidgetSnapshot.dropSlot(filesDir, cacheVault, file, WidgetSnapshot.shotKey(w, dark ? 'light' : 'dark'));
            }
          }
        }
        if (current()) { await ObsidianSession.updateCards(filesDir, vault, fingerprint); }
        return;
      }
    } finally {
      this.autoShotBusy = false;
    }
  }

  private activeVaultEpoch: number = 0;
  private activeVaultTimer: number = -1;
  private activeVaultAck: string = '';
  private activeVaultPending: Promise<void> | null = null;

  private activeVaultCurrent(epoch: number): boolean {
    return this.pageAlive && this.localVisible && epoch === this.activeVaultEpoch;
  }

  private stopActiveVaultPoll(): void {
    this.activeVaultEpoch++;
    this.activeVaultAck = '';
    // Preserve the in-flight lock across document epochs: its POST may still
    // commit on the server, so the next document must report after it settles.
    if (this.activeVaultTimer !== -1) {
      clearInterval(this.activeVaultTimer);
      this.activeVaultTimer = -1;
    }
  }

  private startActiveVaultPoll(): void {
    this.stopActiveVaultPoll();
    if (!this.pageAlive || !this.localVisible) { return; }
    this.syncActiveVault();
    this.activeVaultTimer = setInterval(() => { this.syncActiveVault(); }, 1700);
  }

  private syncActiveVault(): Promise<void> {
    if (!this.pageAlive || !this.localVisible) { return Promise.resolve(); }
    if (this.activeVaultPending !== null) { return this.activeVaultPending; }
    const epoch = this.activeVaultEpoch;
    const pending = this.readAndReportActiveVault(epoch).finally(() => {
      if (this.activeVaultPending === pending) { this.activeVaultPending = null; }
    });
    this.activeVaultPending = pending;
    return pending;
  }

  private async readActiveVault(): Promise<string> {
    // __vaultConfig is published by successful bootstrap; a selection alone is not active.
    const result = await this.webController.runJavaScript("(function(){var id=window.__vaultConfig&&window.__vaultConfig.id;return JSON.stringify({id:location.origin==='http://127.0.0.1:6791'&&!document.hidden&&typeof id==='string'&&id===window.__currentVaultId?id:''});})()");
    // ArkWeb versions may wrap the returned JSON string once more.
    const decoded = JSON.parse(result) as ActiveVaultSnapshot | string;
    const snapshot = typeof decoded === 'string' ? JSON.parse(decoded) as ActiveVaultSnapshot : decoded;
    return snapshot !== null && typeof snapshot.id === 'string' ? snapshot.id : '';
  }

  private async readAndReportActiveVault(epoch: number): Promise<void> {
    try {
      const vault = await this.readActiveVault();
      if (!this.activeVaultCurrent(epoch)) { return; }
      // 记下 Obsidian 当前打开的库：桌面卡片点开同一个库的笔记时直接在页面里打开，不重新加载
      if (vault !== '') { AppStorage.setOrCreate('obsidianVault', vault); }
      if (vault !== '') {
        WebDavSettings.consumeAutoOpen(this.getUIContext().getHostContext() as common.UIAbilityContext, vault);
      }
      if (vault === '') { this.activeVaultAck = ''; return; }
      if (vault === this.activeVaultAck) { return; }
      this.activeVaultAck = '';
      if (!await this.reportActiveVault(vault, epoch)) { return; }
      if (!this.activeVaultCurrent(epoch)) { return; }
      const current = await this.readActiveVault();
      if (!this.activeVaultCurrent(epoch)) { return; }
      if (current === vault) { this.activeVaultAck = vault; }
    } catch (e) { /* Bootstrap/Web/HTTP failures retry at the next native tick. */ }
  }

  private async reportActiveVault(vault: string, epoch: number): Promise<boolean> {
    if (!this.activeVaultCurrent(epoch) || vault === '') { return false; }
    const request = http.createHttp();
    try {
      const response = await request.request('http://127.0.0.1:6791/api/admin/service-vaults', {
        method: http.RequestMethod.POST, header: { 'Content-Type': 'application/json' },
        extraData: JSON.stringify({ action: 'active', vault: vault }), connectTimeout: 2000, readTimeout: 3000,
        expectDataType: http.HttpDataType.STRING
      });
      if (!this.activeVaultCurrent(epoch) || response.responseCode !== 200) { return false; }
      const status = JSON.parse(response.result as string) as ServiceVaultStatus;
      return status !== null && status.activeVault === vault;
    } catch (e) { return false; }
    finally { request.destroy(); }
  }

  private lastSrvAddr: string = '';
  private lastPubUrl: string = '';
  private pushSrvState(): void {
    if (!this.pageAlive || !this.localVisible) { return; }
    const srvEpoch = this.srvEpoch;
    const srvSeq = ++this.srvStatusSeq;
    const epoch = this.aiEpoch;
    AiLanApi.status().then((status: AiLanStatus | null) => {
      if (!this.pageAlive || !this.localVisible || this.aiBusy || epoch !== this.aiEpoch) {
        return;
      }
      this.aiStatus = status;
      if (status !== null) {
        AppStorage.setOrCreate('aiRunning', status.running);
      }
      this.pushAiState();
    });
    LanShareApi.status().then(async (st: LanShareStatus | null) => {
      if (!this.srvCurrent(srvEpoch) || srvSeq !== this.srvStatusSeq || this.srvBusy) { return; }
      // Public access only exists while the server runs.
      let pub: PublicShareStatus | null = null;
      if (st !== null && st.running) {
        try { pub = await PublicShareApi.status(); } catch (e) { pub = null; }
      }
      if (!this.srvCurrent(srvEpoch) || srvSeq !== this.srvStatusSeq || this.srvBusy) { return; }
      this.lastPubUrl = pub !== null && pub.enabled && pub.running ? pub.url : '';
      if (st === null) {
        this.safeRun('if(window.__vtSrvState){window.__vtSrvState.known=false;window.__vtSrvState.busy=false;window.__vtSrvSync&&window.__vtSrvSync();}');
        return;
      }
      let js: string;
      if (st !== null && st.running) {
        this.lastSrvAddr = LanShareApi.fullAddr(st);
        js = JSON.stringify({ running: true, known: true, busy: false, addr: this.lastSrvAddr, user: st.user, tls: st.tls === true, vip: VipService.isVip(),
          pubKnown: pub !== null, pubEnabled: pub !== null && pub.enabled, pubUrl: this.lastPubUrl });
      } else {
        const u = AppStorage.get<string>('lanShareUser') ?? '';
        js = JSON.stringify({ running: false, known: true, busy: false, addr: '', user: u, tls: LanShareApi.tlsPreferred(), vip: VipService.isVip() });
      }
      this.safeRun('window.__vtSrvState=' + js + ';window.__vtSrvSync&&window.__vtSrvSync();');
      AppStorage.setOrCreate('srvRunning', st.running);
    }).catch(() => {
      if (this.srvCurrent(srvEpoch) && srvSeq === this.srvStatusSeq && !this.srvBusy) {
        this.safeRun('if(window.__vtSrvState){window.__vtSrvState.known=false;window.__vtSrvState.busy=false;window.__vtSrvSync&&window.__vtSrvSync();}');
      }
    });
  }

  // AI operations are serialized; every await is fenced by both lifecycle and request epoch.
  private aiPanelVisible: boolean = false;
  private localVisible: boolean = true;
  private aiBusy: boolean = false;
  private aiEpoch: number = 0;
  private aiStatus: AiLanStatus | null = null;
  private aiMessage: string = '';

  private aiCurrent(epoch: number): boolean {
    return this.pageAlive && this.localVisible && this.aiPanelVisible && epoch === this.aiEpoch;
  }

  private pushAiState(): void {
    if (!this.pageAlive || !this.localVisible) {
      return;
    }
    const status = this.aiStatus;
    const accessReady = AiLanApi.hasAccessPolicy(status);
    const state: LocalAiPanelState = {
      known: status !== null,
      running: status !== null && status.running === true,
      busy: this.aiBusy,
      vip: VipService.isVip(),
      accessReady: accessReady,
      vaultCount: accessReady && status !== null && status.access !== undefined ? status.access.vaultIds.length : 0,
      allowWrite: accessReady && status !== null && status.access !== undefined && status.access.allowWrite,
      pairedClients: status !== null && typeof status.pairedClients === 'number' ? status.pairedClients : 0,
      message: this.aiMessage
    };
    this.safeRun('window.__vtAiState=' + JSON.stringify(state) + ';window.__vtAiSync&&window.__vtAiSync();');
  }

  private dismissAiPanel(): void {
    this.aiPanelVisible = false;
    this.aiEpoch++;
    this.aiStatus = null;
  }

  private async aiPanelAction(action: string): Promise<void> {
    if (!this.pageAlive || !this.localVisible) {
      return;
    }
    if (action === 'refresh') {
      this.aiPanelVisible = true;
    }
    if (!this.aiPanelVisible || this.aiBusy) {
      return;
    }
    this.aiBusy = true;
    const epoch = ++this.aiEpoch;
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.aiMessage = '正在确认本机服务状态…';
    this.pushAiState();
    try {
      // Never decide a toggle or pairing from cached/unknown state.
      let result = await AiLanApi.status();
      if (!this.aiCurrent(epoch)) {
        return;
      }
      if (result === null || typeof result.running !== 'boolean') {
        this.aiStatus = null;
        this.aiMessage = '无法确认 AI 服务状态，请刷新后重试。';
        return;
      }
      this.aiStatus = result;
      if ((action === 'toggle' && !result.running) || action === 'pair') {
        if (!VipService.isVip()) {
          this.aiMessage = 'AI 连接是会员功能，请先开通会员。';
          return;
        }
        if (!AiLanApi.hasAccessPolicy(result)) {
          this.aiMessage = '无法确认授权策略，请更新本机服务后重试。';
          return;
        }
        if (LanShareApi.getLanIp() === '') {
          this.aiMessage = '请先连接 Wi-Fi，或开启热点让电脑接入同一局域网。';
          return;
        }
      }
      if (action === 'toggle') {
        result = result.running ? await AiLanApi.disable() : await AiLanApi.enable();
        // Service side effects outlive this popup. Re-read truth and reconcile the
        // shared lease even if the UI closed while the request was in flight.
        const actual = await AiLanApi.status();
        if (actual !== null) {
          AppStorage.setOrCreate('aiRunning', actual.running);
          await BackgroundLease.reconcile(context);
          result = actual;
        }
        if (!this.aiCurrent(epoch)) {
          return;
        }
      } else if (action === 'pair') {
        if (!result.running) {
          this.aiMessage = '请先开启 AI 连接，再生成配对信息。';
          return;
        }
        result = await AiLanApi.pair();
        if (!this.aiCurrent(epoch)) {
          return;
        }
      }
      // Ambiguous action results must not leave a stale enabled state usable in the tab.
      this.aiStatus = result !== null && typeof result.running === 'boolean' ? result : null;
      if (this.aiStatus === null || result === null) {
        this.aiMessage = '操作结果未确认，请刷新；不要假定服务已开启或关闭。';
        return;
      }
      AppStorage.setOrCreate('aiRunning', result.running);
      const leaseOk = await BackgroundLease.reconcile(context);
      if (!this.aiCurrent(epoch)) {
        return;
      }
      this.aiMessage = result.running && !leaseOk ? '服务运行中，但未获后台运行授权，切到后台可能暂停。' : '';
      if (action === 'pair') {
        if (!VipService.isVip() || !result.running || !AiLanApi.hasAccessPolicy(result) ||
          !result.pairingCode || !result.pairingExpiresAt || result.pairingExpiresAt <= Date.now()) {
          this.aiMessage = '配对信息未确认或已过期，未复制，请重试。';
          return;
        }
        // Secret stays native: never put AiLanStatus / pairingInfo in runJavaScript or the DOM.
        await pasteboard.getSystemPasteboard().setData(
          pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, AiLanApi.pairingInfo(result)));
        if (!this.aiCurrent(epoch)) {
          return;
        }
        this.aiMessage = '配对信息已复制：仅一次有效，2 分钟过期。只粘贴到电脑配对终端，勿发给 AI 或公开分享。';
      }
    } catch (error) {
      if (this.aiCurrent(epoch)) {
        this.aiStatus = null;
        this.aiMessage = '操作未确认或复制失败，请刷新状态后重试。';
      }
    } finally {
      this.aiBusy = false;
      if (this.aiCurrent(epoch)) {
        this.pushAiState();
      } else if (this.pageAlive && this.localVisible && this.aiPanelVisible) {
        // A tab was reopened while a previous request was finishing: discard it, then reload.
        this.aiPanelAction('refresh');
      }
    }
  }

  private onWebDavVaultListChanged(): void {
    if (this.webDavVaultListRevision === 0 || !this.localVisible || !this.openDocumentReady) { return; }
    this.safeRun(`(function () {
      if (location.origin === 'http://127.0.0.1:6791' && typeof window.__vtRefreshVaultList === 'function') {
        window.__vtRefreshVaultList().catch(() => {});
      }
    })();`);
  }

  onPageShow() {
    this.desktopWindowActive = true;
    this.localVisible = true;
    this.onWebDavVaultListChanged();
    this.startActiveVaultPoll();
    this.startWidgetSnapshots();
    this.noticeFilesDir = (this.getUIContext().getHostContext() as common.UIAbilityContext).filesDir;
    if (!NoticeState.isSeen(this.noticeFilesDir, this.updateNoticeId)) {
      if (this.updateNoticeTimer !== -1) {
        clearTimeout(this.updateNoticeTimer);
      }
      // Web 页面已经落定后再弹，避免遮住首帧或和网页初始化争抢。
      this.updateNoticeTimer = setTimeout(() => {
        this.updateNoticeTimer = -1;
        if (!NoticeState.isSeen(this.noticeFilesDir, this.updateNoticeId)) {
          this.showUpdateNotice = true;
        }
      }, 900);
    }
    // 从购买页/会员页返回：重推面板状态（VIP 变更后悬浮球按钮与面板文案同步刷新，
    // 否则购买成功后悬浮球仍显示旧状态，须退出本地模式重进才恢复）
    setTimeout(() => { this.pushSrvState(); }, 200);
  }

  onPageHide() {
    this.cancelBackGesture();
    this.desktopWindowActive = false;
    this.pdfExport.cancel('PDF page was hidden');
    this.stopActiveVaultPoll();
    this.flushWidgetSnapshots();
    this.srvEpoch++;
    this.localVisible = false;
    this.dismissAiPanel();
    this.safeRun('window.__vtSrvClose&&window.__vtSrvClose();');
    if (this.updateNoticeTimer !== -1) {
      clearTimeout(this.updateNoticeTimer);
      this.updateNoticeTimer = -1;
    }
  }

  aboutToDisappear() {
    this.cancelBackGesture();
    this.stopCoverWatch();
    if (ObsidianSession.appCtrl === this.webController) { ObsidianSession.appCtrl = null; }
    this.pdfExport.cancel('PDF page was closed');
    this.stopActiveVaultPoll();
    this.stopWidgetSnapshots();
    this.srvEpoch++;
    this.dismissAiPanel();
    this.localVisible = false;
    this.pageAlive = false;
    AppStorage.setOrCreate('obsidianPageAlive', false);
    AppStorage.setOrCreate('obsidianVault', '');
    if (this.updateNoticeTimer !== -1) {
      clearTimeout(this.updateNoticeTimer);
      this.updateNoticeTimer = -1;
    }
  }

  private closeUpdateNotice(): void {
    if (this.noticeFilesDir !== '') {
      NoticeState.markSeen(this.noticeFilesDir, this.updateNoticeId);
    }
    this.showUpdateNotice = false;
  }

  // 重定向回调：把 obsidian://… 投递给主页面的 Obsidian（window.OBS_ACT），并收起弹窗
  // 「用 Vitreus 打开」：库已按请求加载，等 Obsidian 就绪后打开那篇笔记；请求只消费一次。
  // 桌面卡片（kind=current）也走这里：App 已在本页时由 openRequestTick 直接触发，不重载页面。
  private openDocumentReady: boolean = false;
  private deliveringOpen: string = '';

  private async deliverPendingOpen(): Promise<void> {
    if (!this.openDocumentReady) { return; }
    const raw = AppStorage.get<string>('openRequest') ?? '';
    if (raw === this.deliveringOpen) { return; }
    const request = OpenMarkdown.parseRequest(raw);
    if (request === undefined || request.kind === 'server') { return; }
    try {
      let vault = request.kind === 'local' ? request.vault : '';
      if (request.kind === 'webdav') {
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
        if (!VipService.isVip() || !WebDavSettings.runtimeMatches(context.filesDir, request.vault,
          request.webDavFingerprint ?? '')) {
          if (AppStorage.get<string>('openRequest') === raw) { AppStorage.setOrCreate('openRequest', ''); }
          return;
        }
        vault = request.vault;
      }
      const script = OpenMarkdown.requestScript(request, VipService.isVip());
      this.deliveringOpen = raw;
      const guardedScript = `(() => {
        if (location.origin !== 'http://127.0.0.1:6791') return false;
        const expected = ${JSON.stringify(vault)};
        if (expected && (window.__vaultConfig?.id !== expected || window.__currentVaultId !== expected)) return false;
        ${script}
        return true;
      })()`;
      const result = script === '' ? 'true' : await this.webController.runJavaScript(guardedScript);
      if (result === 'true' && AppStorage.get<string>('openRequest') === raw) {
        AppStorage.setOrCreate('openRequest', '');
      }
    } catch (e) {
      console.info('[LocalWeb] open request delivery failed');
    } finally {
      if (this.deliveringOpen === raw) { this.deliveringOpen = ''; }
    }
  }

  onOpenRequestTick(propName: string): void {
    if (this.pageAlive) { this.deliverPendingOpen(); }
  }

  onObsidianUriTick(propName: string): void {
    if (this.pageAlive) { this.deliverPendingObsidianUri(); }
  }

  private deliverPendingObsidianUri(): void {
    if (!this.openDocumentReady) { return; }
    const uri = takePendingObsidianUri();
    if (uri !== '') { this.webController.runJavaScript(obsidianUriWhenReadyScript(uri)); }
  }

  private deliverObsidianUri(url: string): void {
    console.info('[popup] deliver obsidian uri: ' + url.substring(0, 80));
    this.webController.runJavaScript(obsidianUriScript(url));
    this.popupShow = false;
  }

  private returnToModeSelect(): void {
    AppStorage.setOrCreate('navBack', true);
    // Reuse an existing home rather than replacing Web with a second home.
    if (router.getStateByUrl('pages/ModeSelect').length > 0) {
      router.back({ url: 'pages/ModeSelect' });
    } else {
      router.replaceUrl({ url: 'pages/ModeSelect' });
    }
    setTimeout(() => { AppStorage.setOrCreate('navBack', false); }, 600);
  }

  private cancelBackGesture(): void {
    this.backProbe.cancel();
    this.exitTime = 0;
  }

  onBackPress(): boolean {
    console.info('[LocalWeb] onBackPress fired');
    const now = Date.now();
    // 防抖：一次左滑多次触发，500ms 内只处理一次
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
    if (this.loadingCover) {
      this.returnToModeSelect();
      return true;
    }
    this.backProbe.run((done: (handled: boolean) => void): void => {
      this.webController.runJavaScript(
        NOTE_BACK_SCRIPT,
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

  // 双击退出流程（Esc 探测无弹窗 / 死页兜底 共用）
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
  private readonly vaultWindowSupported: boolean = supportsVaultWindow();
  private openingVaultWindow: boolean = false;

  private async openVaultWindow(): Promise<void> {
    if (!this.vaultWindowSupported || !this.pageAlive || !this.localVisible ||
      !this.openDocumentReady || this.openingVaultWindow) { return; }
    try {
      if (!this.webController.getUrl().startsWith(VAULT_WINDOW_ORIGIN + '/')) { return; }
      this.openingVaultWindow = true;
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await startVaultWindow(context);
    } catch (_) {
      if (this.pageAlive) { this.getUIContext().getPromptAction().showToast({ message: '无法打开新窗口' }); }
    } finally {
      this.openingVaultWindow = false;
    }
  }

  @Builder
  webContent() {
    Stack({ alignContent: Alignment.TopStart }) {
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
        // issue#1 终态方案：Web 顶进状态栏（主题色自然延伸），状态栏区盖毛玻璃条（替代死板的白/黑底块）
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
          this.startCoverWatch();
        })
        .backgroundColor('#141736')
        .javaScriptAccess(true)
        .javaScriptProxy({ object: this.clipBridge, name: 'vtClip', methodList: LOCAL_NOTE_METHODS, controller: this.webController })
        .darkMode(WebDarkMode.Auto)
        .domStorageAccess(true)
        .imageAccess(true)
        .mediaPlayGestureAccess(true)
        .fileAccess(true)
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
          this.popupEpoch += 1;
          this.popupShow = true;
        })
        .geolocationAccess(true)
        .onGeolocationShow((event: OnGeolocationShowEvent) => {
          if (event && event.geolocation) { this.clipBridge.requestLocation(event); }
        })
        .onPermissionRequest((event: OnPermissionRequestEvent) => {
          if (event) { this.clipBridge.requestMedia(event); }
        })
        .onConsole((e: OnConsoleEvent): boolean => {
          console.info('[web:' + e.message.getMessageLevel() + '] ' + e.message.getMessage());
          return false;
        })
        .onErrorReceive((e: OnErrorReceiveEvent) => {
          const req: WebResourceRequest = e.request;
          if (req !== null && req !== undefined) {
            // ArkWeb can report a failed main-frame navigation while the existing document
            // is still rendering the vault manager. Let the readiness deadline decide.
            console.info('[web:net-err] ' + req.getRequestUrl() + ' → ' + e.error.getErrorInfo());
          }
        })

        .onPageBegin(() => {
          this.cancelBackGesture();
          this.openDocumentReady = false;
          this.clipBridge.documentChanged();
          this.pdfExport.cancel('PDF document navigated');
          this.stopActiveVaultPoll();
        })
        .onPageEnd((event) => {
          this.startActiveVaultPoll();
          this.startCoverPoll();
          this.startWidgetSnapshots();
          this.openDocumentReady = true;
          this.onWebDavVaultListChanged();
          if (this.desktopWindow) { this.safeRun(desktopWebChrome(this.desktopWindowReserve)); }
          this.deliverPendingOpen();
          this.deliverPendingObsidianUri();
          this.dismissAiPanel(); // A new Web document must not inherit an in-flight pairing request.
          this.injectObsidianInset();
          this.safeRun(themeFolderScript(VAULT_WINDOW_ORIGIN, true));
          this.safeRun(localClipboardScript(VAULT_WINDOW_ORIGIN, true));
          this.safeRun(DISABLE_NOTE_VIBRATION);
          // 注入服务器面板（悬浮球第三按钮 ◉/○ 点击弹出：会话开关+地址复制+账密设置）
          this.webController.runJavaScript(`(function(){if(window.__vtSrvP)return;window.__vtSrvP=1;var S=window.__vtSrvState||{known:false,busy:false,running:false,addr:'',user:'',tls:false,vip:false};var mask=null,panel=null,tab='srv',A=window.__vtAiState||{known:false,busy:false};var st=document.createElement('style');st.textContent='#vt-srv-panel:not([data-open="true"]),#vt-srv-panel:not([data-open="true"]) *{animation:none!important;transition:none!important}#vt-srv-panel{max-height:82vh;overflow-y:auto} .vtinput::placeholder{color:#767FBE!important}.vtinput{background:rgba(255,255,255,0.10)!important;border:1px solid rgba(255,255,255,0.25)!important;color:#F0F2FA!important}@keyframes vtbreath{0%,100%{opacity:1;box-shadow:0 0 8px 2px rgba(155,232,180,.55)}50%{opacity:.55;box-shadow:0 0 3px 1px rgba(155,232,180,.25)}}@keyframes vtin{from{opacity:0;transform:translate(-50%,-40%) scale(.78)}to{opacity:1;transform:translate(-50%,-50%) scale(1)}}#vt-srv-panel .vtswitch{display:flex;align-items:center;justify-content:space-between;gap:12px;width:100%;box-sizing:border-box;margin-top:12px;padding:10px 12px;border-radius:12px;background:transparent!important;box-shadow:none!important;border:1px solid rgba(255,255,255,0.14);color:#E8EAF4!important;font-family:inherit;font-size:13px;font-weight:600;text-align:left;cursor:pointer;min-height:46px}.vtswitch:disabled{opacity:.42;cursor:default}.vtswitch:focus-visible{outline:2px solid #9BA8FF;outline-offset:3px}.vtswitch-track{position:relative;width:40px;height:24px;border-radius:12px;background:rgba(255,255,255,.22);flex:none}.vtswitch[aria-checked=true] .vtswitch-track{background:#5F6BD8}.vtswitch-knob{position:absolute;top:3px;left:3px;width:18px;height:18px;border-radius:50%;background:#fff;transition:transform .15s ease}.vtswitch[aria-checked=true] .vtswitch-knob{transform:translateX(16px)}.vtbtn{transition:transform .12s ease,filter .12s ease}.vtbtn:active{transform:scale(.965);filter:brightness(1.15)}';document.head.appendChild(st);function ensurePanel(){if(mask)return;mask=document.createElement('div');mask.id='vt-srv-mask';mask.style.cssText='position:fixed;left:0;top:0;right:0;bottom:0;background:rgba(8,10,26,0.62);z-index:2147483640;display:none;';panel=document.createElement('div');panel.id='vt-srv-panel';panel.style.cssText='position:fixed;left:50%;top:50%;transform:translate(-50%,-50%);width:86vw;max-width:330px;background:rgba(34,38,82,0.42);-webkit-backdrop-filter:blur(26px) saturate(1.4);backdrop-filter:blur(26px) saturate(1.4);border:1px solid rgba(255,255,255,0.28);border-radius:20px;padding:22px 20px;z-index:2147483641;font-family:system-ui,-apple-system,sans-serif;box-shadow:0 18px 52px rgba(0,0,0,0.5),inset 0 1px 0 rgba(255,255,255,0.18);box-sizing:border-box;display:none;animation:vtin .3s cubic-bezier(.34,1.56,.64,1);';document.body.appendChild(mask);document.body.appendChild(panel);mask._vtcb=close;var frm=document.createElement('iframe');frm.name='vtfrm';frm.setAttribute('style','display:none!important;position:fixed;left:-9999px;top:-9999px;width:0;height:0;border:0;');document.body.appendChild(frm);}function send(act){var a=document.createElement('a');a.href='vitreus://'+act;a.target='vtfrm';document.body.appendChild(a);a.click();a.remove();}function close(notify){var wasOpen=!!(panel&&panel.getAttribute('data-open')==='true');if(mask)mask.style.display='none';if(panel){panel.style.display='none';panel.removeAttribute('data-open');}if(wasOpen&&notify!==false)send('ai-hide');}window.__vtSrvClose=function(){close(false);};function syncLamp(){var b=document.getElementById('vt-c');var on=!!(S.running||(A.known&&A.running));if(b){b.textContent=on?'◉':'○';b.style.color=on?'#9BE8B4':'#E8EAF4';}}window.__vtAiSync=function(){A=window.__vtAiState||{known:false,busy:false};syncLamp();if(mask&&mask.style.display==='block'&&tab==='ai')render();};window.__vtSrvPanel=function(){ensurePanel();send('vault-refresh');panel.scrollTop=0;render();mask.style.display='block';panel.style.display='';panel.setAttribute('data-open','true');if(tab==='ai')send('ai-refresh');};window.__vtSrvSync=function(){S=window.__vtSrvState||S;syncLamp();if(mask&&mask.style.display==='block')render();};function h(txt,color,size,wt){var e=document.createElement('div');e.textContent=txt;e.style.cssText='color:'+(color||'#AAB4E8')+';font-size:'+(size||13)+'px;font-weight:'+(wt||'400')+';line-height:1.55;margin:2px 0;';return e;}function delegate(ev){var el=ev.target;while(el&&el!==document.body){if(el._vtcb){if(el._vtT&&Date.now()-el._vtT<400)return;el._vtT=Date.now();ev.stopPropagation();ev.preventDefault();el._vtcb();return;}el=el.parentNode;}}document.addEventListener('pointerdown',delegate,true);document.addEventListener('pointerdown',function(ev){var el=ev.target;while(el&&el!==document.body){if(el.className==='vtbtn'){el.style.transform='scale(.93)';el.style.filter='brightness(1.2)';setTimeout(function(){el.style.transform='';el.style.filter='';},320);break;}el=el.parentNode;}},true);document.addEventListener('touchstart',delegate,true);function btn(txt,bg,act,small){var e=document.createElement('a');e.href='vitreus://'+act;e.target='vtfrm';e.textContent=txt;e.className='vtbtn';e.style.cssText='display:flex;align-items:center;justify-content:center;width:100%;height:'+(small?38:46)+'px;border-radius:'+(small?11:13)+'px;font-size:'+(small?13:15)+'px;font-weight:600;color:#fff;background:'+bg+';margin-top:10px;cursor:pointer;font-family:inherit;text-decoration:none;box-shadow:0 6px 18px rgba(95,107,216,.28);';return e;}function switchRow(label,on,act,enabled,busy){var r=document.createElement('button');r.type='button';r.className='vtswitch';r.setAttribute('role','switch');r.setAttribute('aria-label',label);r.setAttribute('aria-checked',on?'true':'false');r.setAttribute('aria-busy',busy?'true':'false');r.disabled=!enabled||!!busy;r.setAttribute('aria-disabled',r.disabled?'true':'false');var l=document.createElement('span');l.textContent=label+(busy?' · 处理中…':'');var sw=document.createElement('span');sw.className='vtswitch-track';sw.setAttribute('aria-hidden','true');var kn=document.createElement('span');kn.className='vtswitch-knob';sw.appendChild(kn);r.appendChild(l);r.appendChild(sw);r.onclick=function(){if(!r.disabled)send(act);};return r;}function tlsRow(){return switchRow('内网加密（HTTPS）',!!S.tls,'srv-tls',S.known&&!S.busy,S.busy);}function aiButton(txt,act,enabled,small){var b=btn(txt,'linear-gradient(90deg,#7A88E8,#5F6BD8)',act,small);if(!enabled){b.removeAttribute('href');b.style.opacity='.42';b.style.pointerEvents='none';b.setAttribute('aria-disabled','true');}panel.appendChild(b);}function vaultPicker(kind){var v=window.__vtVaultState;var box=document.createElement('div');box.style.cssText='margin:12px 0;padding:10px 12px;border:1px solid rgba(255,255,255,.18);border-radius:12px;';box.appendChild(h('默认笔记库','#DCE2FF',12,'600'));if(!v||!v.data){box.appendChild(h(v?'笔记库读取失败':'正在读取笔记库…','#AAB4E8',12));if(v){var retry=document.createElement('button');retry.textContent='重试';retry.onclick=function(){retry.disabled=true;send('vault-refresh');};box.appendChild(retry);}return box;}var d=v.data;var sel=document.createElement('select');sel.style.cssText='width:100%;padding:8px;background:#303769;color:#EEF1FF;border:1px solid #6472AE;border-radius:8px;';sel.setAttribute('aria-label','默认笔记库');var follow=document.createElement('option');follow.value='';follow.textContent='跟随上次激活的库'+(d.activeVault?' · '+d.activeVault:'');sel.appendChild(follow);(d.availableVaults||[]).forEach(function(item){if(kind==='ai'&&(v.authorized||[]).indexOf(item.id)<0)return;var o=document.createElement('option');o.value=item.id;o.textContent=item.id+(item.remote?' · WebDAV':' · 本地');sel.appendChild(o);});var configured=kind==='ai'?d.aiDefaultVault:d.srvDefaultVault;if(configured&&!Array.prototype.some.call(sel.options,function(o){return o.value===configured;})){var unavailable=document.createElement('option');unavailable.value=configured;unavailable.textContent=configured+' · 不可用';unavailable.disabled=true;sel.appendChild(unavailable);}sel.value=configured;sel.disabled=!!v.busy;sel.onchange=function(){if(sel.disabled)return;sel.disabled=true;send('vault-set?kind='+kind+'&id='+encodeURIComponent(sel.value));};box.appendChild(sel);var resolved=kind==='ai'?d.aiResolvedVault:d.srvResolvedVault;box.appendChild(h(resolved?'当前默认：'+resolved:(kind==='ai'?'请先授权并激活一个可用笔记库':'尚无激活的笔记库'),'#AAB4E8',11));return box;}function renderAi(){panel.appendChild(vaultPicker('ai'));panel.appendChild(h(A.known?(A.running?'● AI 连接运行中':'○ AI 连接已关闭'):'状态待确认',A.known&&A.running?'#9BE8B4':'#AAB4E8',14,'600'));panel.appendChild(h('让同一局域网内的电脑 AI 通过 MCP 访问授权笔记。不含模型或额度。','#AAB4E8',12));panel.appendChild(h('已配对电脑：'+(A.known?A.pairedClients:'—'),'#AAB4E8',12));panel.appendChild(h(A.accessReady?'授权 '+A.vaultCount+' 个笔记库 · '+(A.allowWrite?'允许编辑':'只读访问'):'授权策略尚未确认，不能开启或配对。',A.allowWrite?'#FFD28A':'#AAB4E8',12));panel.appendChild(h('仅授权的笔记库可访问；编辑权限需在管理页明确开启。可在管理页调整范围、撤销已配对电脑。','#767FBE',11));if(A.message)panel.appendChild(h(A.message,'#FFD28A',12));if(!A.vip)aiButton('了解会员','ai-buy',!A.busy,true);panel.appendChild(switchRow('AI 连接',!!A.running,'ai-toggle',A.known&&(A.running||(A.vip&&A.accessReady)),A.busy));aiButton('生成并复制配对信息','ai-pair',!A.busy&&A.known&&A.running&&A.accessReady&&A.vip);aiButton('刷新状态','ai-refresh',!A.busy,true);aiButton('授权管理与安装指引 ↗','ai-manage',!A.busy,true);panel.appendChild(h('配对秘密只写入系统剪贴板，不显示在网页；仅粘贴到电脑配对终端，请勿发送给 AI 或公开分享。','#767FBE',11));}function render(){var _st=panel.scrollTop;var _u=document.getElementById('vt-srv-u'),_p=document.getElementById('vt-srv-p'),_uv=_u?_u.value:'',_pv=_p?_p.value:'';panel.innerHTML='';var head=document.createElement('div');head.style.cssText='display:flex;justify-content:space-between;align-items:center;margin-bottom:4px;padding-bottom:10px;border-bottom:1px solid rgba(122,136,232,0.16);';var tabs=document.createElement('div');tabs.style.cssText='display:flex;gap:6px;flex:1;';['srv','ai'].forEach(function(id){var t=h(id==='srv'?'服务器模式':'AI 连接',tab===id?'#FFFFFF':'#AAB4E8',14,'700');t.style.cssText+='padding:7px 9px;border-radius:9px;cursor:pointer;background:'+(tab===id?'rgba(122,136,232,.30)':'transparent')+';';t._vtcb=function(){tab=id;panel.scrollTop=0;render();send(id==='ai'?'ai-refresh':'ai-hide');};tabs.appendChild(t);});head.appendChild(tabs);var x=document.createElement('a');x.href='vitreus://srv-close';x.target='vtfrm';x.className='vtbtn';x.textContent='×';x.style.cssText='font-size:24px;color:#767FBE;cursor:pointer;padding:0 6px;line-height:1;text-decoration:none;';head.appendChild(x);panel.appendChild(head);if(tab==='ai'){renderAi();panel.scrollTop=_st;return;}panel.appendChild(vaultPicker('srv'));if(S.running){var dot=document.createElement('span');dot.style.cssText='display:inline-block;width:9px;height:9px;border-radius:50%;background:#9BE8B4;margin-right:7px;animation:vtbreath 1.8s ease-in-out infinite;vertical-align:1px;';var rl=h('运行中','#9BE8B4',13,'600');rl.insertBefore(dot,rl.firstChild);rl.style.cssText+='margin-top:12px;';panel.appendChild(rl);var addr=h(S.addr||'(获取地址中...)','#9BE8B4',18,'700');addr.style.cssText+='word-break:break-all;margin:12px 0 4px;letter-spacing:.5px;';panel.appendChild(addr);panel.appendChild(h(S.tls?'局域网设备浏览器输入上面地址访问；首次会提示证书不受信任，选择继续访问即可':'局域网设备浏览器输入上面地址即可访问','#767FBE',11));panel.appendChild(tlsRow());panel.appendChild(btn('复制地址','linear-gradient(90deg,#7A88E8,#5F6BD8)','srv-copy'));panel.appendChild(switchRow('服务器',!!S.running,'srv-toggle',S.known,S.busy));}else if(S.vip){panel.appendChild(h('○ 已停止','#8F9BD8',13,'600'));if(S.user){panel.appendChild(h('账号：'+S.user+'（Digest 加密，密码不上线）','#767FBE',11));panel.appendChild(tlsRow());panel.appendChild(switchRow('服务器',!!S.running,'srv-toggle',S.known,S.busy));}else{panel.appendChild(h('首次开启需设置访问账号密码','#8F9BD8',12));var iu=document.createElement('input');iu.id='vt-srv-u';iu.placeholder='账号';iu.className='vtinput';iu.style.cssText='width:100%;box-sizing:border-box;border-radius:12px;padding:11px 12px;font-size:14px;margin-top:10px;outline:none;';var ip=document.createElement('input');ip.className='vtinput';ip.id='vt-srv-p';ip.type='password';ip.placeholder='密码（至少4位）';ip.style.cssText=iu.style.cssText;iu.value=_uv;ip.value=_pv;panel.appendChild(iu);panel.appendChild(ip);panel.appendChild(tlsRow());panel.appendChild(switchRow('保存并开启服务器',false,'srv-cred-form',S.known,S.busy));}}else{panel.appendChild(h('服务器模式是 Vitreus 会员功能','#FFFFFF',14,'600'));panel.appendChild(h('熄屏在线，局域网设备浏览器直连。','#8F9BD8',12));panel.appendChild(btn('了解会员','linear-gradient(90deg,#7A88E8,#5F6BD8)','srv-buy'));}
            var pubReady = S.known && S.running && !!S.pubKnown;
            var pubOn = pubReady && !!S.pubEnabled;
            panel.appendChild(switchRow('公网访问', pubOn, pubOn ? 'pub-off' : 'pub-on', pubReady && (pubOn || !!S.vip), S.busy));
            if (pubOn) {
              var pu = h(S.pubUrl || '正在连接公网…', '#9BE8B4', 14, '700');
              pu.style.cssText += 'word-break:break-all;margin:10px 0 2px;';
              panel.appendChild(pu);
              panel.appendChild(h('外网设备用浏览器打开，使用同一账号密码登录；关闭后地址失效', '#767FBE', 11));
              if (S.pubUrl) panel.appendChild(btn('复制公网地址', 'linear-gradient(90deg,#7A88E8,#5F6BD8)', 'pub-copy', true));
            } else if (S.known && !S.vip) {
              panel.appendChild(h('公网访问是会员功能', '#767FBE', 11));
            } else if (S.known && !S.running) {
              panel.appendChild(h('开启上方服务器后，可通过 HTTPS 链接从外网访问笔记。', '#767FBE', 11));
            }
            var ft=h('此处开关仅本次生效，不改变下次启动设置','#5A649E',10);ft.style.cssText+='margin-top:14px;padding-top:10px;border-top:1px solid rgba(122,136,232,0.12);';panel.appendChild(ft);panel.scrollTop=_st;}})();`);
          // 初始状态回推（面板/按钮图标就位后）
          setTimeout(() => { this.pushSrvState(); }, 600);
          const windowLabel = this.vaultWindowSupported ? vaultWindowLabel() : '';
          this.webController.runJavaScript(floatingToolbarScript(true, windowLabel,
            windowLabel !== '' ? NEW_VAULT_WINDOW_URI : '', VAULT_WINDOW_ORIGIN));
        })
        .onLoadIntercept((event) => {
          const url = event.data.getRequestUrl();
          if (url === NEW_VAULT_WINDOW_URI || url === NEW_VAULT_WINDOW_URI + '/') {
            if (event.data.isMainFrame()) { this.openVaultWindow(); }
            return true;
          }
          if (url.startsWith('vitreus://')) {
            if (url.startsWith('vitreus://vault-refresh')) {
              // Sent whenever the panel opens: refresh the server and public state too.
              this.refreshVaultPanel();
              this.pushSrvState();
            } else if (url.startsWith('vitreus://vault-set?')) {
              const args = url.split('?')[1] ?? '';
              const parts = args.split('&');
              let kind = ''; let vault = '';
              for (const part of parts) {
                if (part.startsWith('kind=')) { kind = part.substring(5); }
                if (part.startsWith('id=')) { try { vault = decodeURIComponent(part.substring(3)); } catch (e) {} }
              }
              if (kind === 'srv' || kind === 'ai') { this.setPanelVault(kind, vault); }
            } else if (url === 'vitreus://ai-hide' || url === 'vitreus://ai-hide/') {
              this.dismissAiPanel();
            } else if (url === 'vitreus://ai-refresh' || url === 'vitreus://ai-refresh/') {
              this.aiPanelAction('refresh');
            } else if (url === 'vitreus://ai-toggle' || url === 'vitreus://ai-toggle/') {
              this.aiPanelAction('toggle');
            } else if (url === 'vitreus://ai-pair' || url === 'vitreus://ai-pair/') {
              this.aiPanelAction('pair');
            } else if (url === 'vitreus://ai-manage' || url === 'vitreus://ai-manage/' ||
              url === 'vitreus://ai-buy' || url === 'vitreus://ai-buy/') {
              if (this.pageAlive && this.localVisible && !this.aiBusy) {
                this.dismissAiPanel();
                this.safeRun('window.__vtSrvClose&&window.__vtSrvClose();');
                router.pushUrl({ url: url.includes('ai-buy') ? 'pages/VipPanelPage' : 'pages/AiConnectPage' });
              }
            } else if (url.includes('clip-read')) {
              // 笔记脚本读剪贴板（navigator.clipboard.readText）：此刻才申请 READ_PASTEBOARD 再读
              this.clipBridge.readForDocument(parseInt(url.split('id=')[1] ?? '0'));
            } else if (url.includes('switch')) {
              this.returnToModeSelect();
            } else if (url.includes('srv-close')) {
              // 面板关闭（× 按钮导航链路——零网页事件依赖）
              this.webController.runJavaScript('window.__vtSrvClose&&window.__vtSrvClose();');
            } else if (url.includes('srv-copy')) {
              // 复制地址（ArkTS pasteboard，比网页 clipboard 可靠）
              if (this.lastSrvAddr !== '') {
                const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.lastSrvAddr);
                pasteboard.getSystemPasteboard().setData(data).then(() => {
                  this.getUIContext().getPromptAction().showToast({ message: '已复制访问地址', duration: 2000 });
                });
              } else {
                this.getUIContext().getPromptAction().showToast({ message: '服务器未开启', duration: 1800 });
              }
            } else if (url.includes('srv-cred-form')) {
              if (this.srvBusy) { return true; }
              const credEpoch = this.srvEpoch;
              // 表单提交：ArkTS 主动读输入框值（零网页事件）
              this.webController.runJavaScript(
                "(document.getElementById('vt-srv-u')?document.getElementById('vt-srv-u').value:'')+'|'+(document.getElementById('vt-srv-p')?document.getElementById('vt-srv-p').value:'')",
                (err: BusinessError, result: string) => {
                  if (err || !this.srvCurrent(credEpoch) || this.srvBusy) {
                    return;
                  }
                  const raw = String(result ?? '').replace(/["']/g, '').trim();
                  const sep = raw.indexOf('|');
                  const u = sep >= 0 ? raw.substring(0, sep).trim() : '';
                  const pw = sep >= 0 ? raw.substring(sep + 1).trim() : '';
                  if (u === '' || pw.length < 4) {
                    this.getUIContext().getPromptAction().showToast({ message: '请填账号和至少4位密码', duration: 2000 });
                    return;
                  }
                  // 安全提示前置：暂存凭证，确认后走 confirmSrvCred
                  this.pendingCredUser = u;
                  this.pendingCredPass = pw;
                  this.srvSafetyShow = true;
                });
            } else if (url.includes('srv-cred')) {
              if (this.srvBusy || !this.pageAlive || !this.localVisible) { return true; }
              // 面板内首次设置账密：存凭证 + enable + 回推
              const qi = url.indexOf('?');
              const q = qi >= 0 ? url.substring(qi + 1) : '';
              const um = q.match(/(?:^|&)u=([^&]*)/);
              const pm = q.match(/(?:^|&)p=([^&]*)/);
              const cu = um !== null ? um[1] : '';
              const cp = pm !== null ? pm[1] : '';
              const u = cu !== '' ? decodeURIComponent(cu) : '';
              const p = cp !== '' ? decodeURIComponent(cp) : '';
              if (u !== '' && p.length >= 4) {
                // 安全提示前置：暂存凭证，确认后走 confirmSrvCred（VIP 门禁在 confirm 内自证）
                this.pendingCredUser = u;
                this.pendingCredPass = p;
                this.srvSafetyShow = true;
              }
            } else if (url === 'vitreus://pub-on' || url === 'vitreus://pub-on/' ||
              url === 'vitreus://pub-off' || url === 'vitreus://pub-off/') {
              this.pubAction(url.includes('pub-on'));
            } else if (url === 'vitreus://pub-copy' || url === 'vitreus://pub-copy/') {
              if (this.lastPubUrl !== '') {
                const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.lastPubUrl);
                pasteboard.getSystemPasteboard().setData(data).then(() => {
                  this.getUIContext().getPromptAction().showToast({ message: '已复制公网访问地址', duration: 2000 });
                });
              }
            } else if (url.includes('srv-toggle')) {
              this.srvAction('toggle');
            } else if (url.includes('srv-tls')) {
              this.srvAction('tls');
            } else if (url.includes('srv-buy')) {
              this.webController.runJavaScript('window.__vtSrvClose&&window.__vtSrvClose();');
              router.pushUrl({ url: 'pages/VipPanelPage' });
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
        .width('100%')
        .layoutWeight(1)
      }
      .width('100%')
      .height('100%')


      if (this.loadingCover) {
        Column({ space: 16 }) {
          if (this.coverFailed) {
            Text('无法载入 Obsidian').fontSize(16).fontColor('#E8EAF4')
            Button('重试').onClick(() => { this.retryCover(); })
          } else {
            LoadingProgress().width(40).height(40).color('#7A88E8')
            Text('正在载入 Obsidian…').fontSize(13).fontColor('#8F9BD8')
          }
          Button('返回模式选择').onClick(() => { this.returnToModeSelect(); })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor('#141736')
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
        .zIndex(15)
        .transition(TransitionEffect.OPACITY)
      }
      if (this.showUpdateNotice) {
        UpdateNoticeDialog({ onClose: () => { this.closeUpdateNotice(); } })
      }

      // 凭证保存安全提示（遮罩层）
      SrvSafetyDialog({
        show: this.srvSafetyShow,
        onConfirm: () => {
          this.srvSafetyShow = false;
          this.confirmSrvCred();
        }
      })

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
