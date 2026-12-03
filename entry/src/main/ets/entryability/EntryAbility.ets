import shortcutManager from '@ohos.bundle.shortcutManager';
import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { webview } from '@kit.ArkWeb';
import { fileIo } from '@kit.CoreFileKit';
import { isDesktopWindowDevice } from '../components/DesktopWindowBar';
import { acquireDesktopLock, desktopWindowLeasePath } from '../common/DesktopInstanceLock';
import { VipService } from '../common/VipService';
import { CapturePathSettings } from '../common/CapturePathSettings';
import { RemoteServerSettings } from '../common/RemoteServerSettings';
import { AiLanApi } from '../common/AiLanApi';
import { BackgroundLease } from '../common/BackgroundLease';
import { StartupPreferences } from '../common/StartupPreferences';
import { OpenMarkdown, OpenRequest } from '../common/OpenMarkdown';
import { DeepLink, parseDeepLink } from '../common/DeepLink';
import { WindowFrames } from '../common/WindowFrames';
import { WidgetStore, WidgetConfig } from '../common/WidgetStore';
import { WebDavSettings } from '../common/WebDavSettings';
import { WebDavRuntime } from '../common/WebDavRuntime';
import BuildProfile from 'BuildProfile';

const DOMAIN = 0x0000;
// A PC system instance has its own AppStorage and Node runtime, but shares the app files.
// Retain the lock for the process lifetime, including when the owner is running in the background.
let desktopPrimaryLock: fileIo.File | undefined;

export default class EntryAbility extends UIAbility {
  private vipCheckQueue: Promise<void> = Promise.resolve();
  private windowStage: window.WindowStage | null = null;
  private desktopCompanion: boolean = false;
  private stopFrameTracking: (() => void) | undefined = undefined;

  private desktopWindowLease: fileIo.File | undefined;

  private isDesktopCompanion(): boolean {
    if (!isDesktopWindowDevice() || desktopPrimaryLock !== undefined) { return false; }
    try {
      desktopPrimaryLock = acquireDesktopLock(this.context.filesDir + '/desktop-primary.lock', true);
      return desktopPrimaryLock === undefined;
    } catch (error) {
      hilog.error(DOMAIN, 'Vitreus', 'Desktop instance lock unavailable: %{public}s', JSON.stringify(error));
      // Without ownership this process cannot safely initialize the shared runtime.
      return true;
    }
  }

  private protectDesktopService(mainWindow: window.Window): void {
    if (!isDesktopWindowDevice()) { return; }
    const path = desktopWindowLeasePath(this.context.filesDir);
    try {
      if (this.desktopCompanion) {
        this.desktopWindowLease = acquireDesktopLock(path, false);
        return;
      }
      mainWindow.on('windowWillClose', async (): Promise<boolean> => {
        try {
          const processes = await this.context.getApplicationContext().getRunningProcessInformation();
          if (processes.filter(process => process.processName === this.context.abilityInfo.bundleName).length < 2) {
            const probe = acquireDesktopLock(path, true);
            if (probe !== undefined) {
              fileIo.closeSync(probe);
              return false;
            }
          }
        } catch (error) {
          hilog.warn(DOMAIN, 'Vitreus', 'Unable to check desktop window lock: %{public}s', String(error));
        }
        // Keep Ignis available when another window is using it or ownership is uncertain.
        try {
          await mainWindow.minimize();
          return true;
        } catch (error) {
          hilog.warn(DOMAIN, 'Vitreus', 'Could not minimize desktop window: %{public}s', String(error));
          return false;
        }
      });
    } catch (error) {
      hilog.warn(DOMAIN, 'Vitreus', 'Could not track desktop windows: %{public}s', JSON.stringify(error));
    }
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // 预热 ArkWeb 内核（官方要求在 onCreate 调，早于任何 Web 组件创建）：
    // 否则进本地/远程网页页时要现场拉起渲染进程，白屏时间平白多出一截
    try {
      webview.WebviewController.initializeWebEngine();
      // 仅调试包开网页调试（真机排查手写笔等只能在页面里看的问题）；发布包 DEBUG=false
      if (BuildProfile.DEBUG) {
        webview.WebviewController.setWebDebuggingAccess(true);
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'Vitreus', 'initializeWebEngine failed');
    }
    shortcutManager.setShortcutVisibleForSelf('newVaultWindow', !isDesktopWindowDevice()).catch((error: Error) => {
      hilog.warn(DOMAIN, 'Vitreus', 'Could not update the launcher shortcut: %{public}s', String(error));
    });
    this.desktopCompanion = this.isDesktopCompanion();
    if (this.desktopCompanion) { return; }
    AppStorage.setOrCreate('aiRunning', false);
    // VIP 权益键持久化注册（进程最早点）：漏注册时 AppStorage 只在内存，杀进程权益即丢
    // （2026-08-30 恶性 bug：悬浮球开通会员→杀 App 重进→已购掉，根因即这三个键从未 persistProp）
    PersistentStorage.persistProp('vipPermanent', false);
    PersistentStorage.persistProp('vipUntil', 0);
    PersistentStorage.persistProp('vipSubProduct', '');
    // vault 根（Download 区 picker 返回目录）：分享速记/小组件在 ShareAbility 里
    // 要用与 ignis 同一个 VAULT_ROOT 落点，由 NodeTest 启动本地模式时写入
    PersistentStorage.persistProp('vaultRootPath', '');
    // 多库时用户选定的目标库（速记/剪藏落点）
    PersistentStorage.persistProp('activeVault', '');
    PersistentStorage.persistProp('activeVaultPath', '');
    // 一次性版本公告按公告 ID 记录，后续新公告可再次展示。
    PersistentStorage.persistProp('lastSeenNoticeId', '');
    // 【⑤】VIP 权益从显式状态文件读回（飞行模式实验实锤 PersistentStorage 不可靠）。
    // 必须在所有 persistProp 之后：文件值是权威，覆盖不可靠的持久化默认值
    VipService.init(this.context);
    CapturePathSettings.init(this.context);
    PersistentStorage.persistProp('serverUrl', '');
    PersistentStorage.persistProp('authUser', '');
    PersistentStorage.persistProp('appMode', '');
    StartupPreferences.restore(this.context);
    // 远程服务器地址/账号标签同样从文件权威恢复（冷启动比 PersistentStorage 可靠）
    try {
      RemoteServerSettings.restore(this.context);
    } catch (e) {
      hilog.warn(DOMAIN, 'Vitreus', 'restore remote server failed');
    }
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      hilog.error(DOMAIN, 'testTag', 'Failed to set colorMode. Cause: %{public}s', JSON.stringify(err));
    }
    this.acceptOpenRequest(want);
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onCreate');
  }

  // 「用 Vitreus 打开」：ShareAbility 复制好文件后带着 {库, 文件} 来拉起主界面。
  // 请求存进 AppStorage，由启动流程（Splash→NodeTest→LocalWeb/Index）消费；格式不对或过期的当作没有。
  private acceptOpenRequest(want: Want): OpenRequest | undefined {
    // 1.5.0 测试版的卡片曾把小窗请求发到这里：转给 ShareAbility（小窗所在），不当作打开请求
    if (want.parameters?.['mode'] === 'widgetView') {
      const params: Record<string, Object> = {};
      params['mode'] = 'widgetView';
      params['widgetForm'] = String(want.parameters?.['widgetForm'] ?? '');
      this.context.startAbility({ bundleName: this.context.abilityInfo.bundleName, abilityName: 'ShareAbility', parameters: params })
        .catch((e: Error) => { hilog.error(DOMAIN, 'testTag', 'forward widgetView failed: %{public}s', JSON.stringify(e)); });
      return undefined;
    }
    const raw = want.parameters?.[OpenMarkdown.PARAM];
    const link = typeof raw !== 'string' && typeof want.uri === 'string' ? parseDeepLink(want.uri) : undefined;
    if (link !== undefined && link.kind !== 'open') {
      if (link.kind === 'deliver') {
        AppStorage.setOrCreate('obsidianUriPending', JSON.stringify({ uri: link.uri, at: Date.now() }));
        AppStorage.setOrCreate('obsidianUriTick', (AppStorage.get<number>('obsidianUriTick') ?? 0) + 1);
      }
      return undefined;
    }
    // 文件打开的 Want 只承载打开笔记；卡片的执行动作由本机卡片配置生成。
    const incoming = OpenMarkdown.parseRequest(typeof raw === 'string' ? raw : undefined);
    const request = link !== undefined ? this.deepLinkRequest(link) :
      typeof raw === 'string' ? (incoming?.act === 'open' ? incoming : undefined) : this.widgetRequest(want);
    if (request === undefined || (request.kind === 'webdav' && !VipService.isVip())) { return undefined; }
    if (request.kind === 'webdav' && !WebDavSettings.matches(this.context.filesDir, request.vault,
      request.webDavFingerprint ?? '')) { return undefined; }
    AppStorage.setOrCreate('openRequest', OpenMarkdown.encodeRequest(request));
    return request;
  }

  // 深链打开笔记：不写库 = 当前库；库名对上 WebDAV 库按 WebDAV（仍要会员），否则按本地库目录名。
  private deepLinkRequest(link: DeepLink): OpenRequest {
    const request: OpenRequest = { kind: 'current', vault: '', file: link.file, at: Date.now(), act: 'open' };
    if (link.vault === '') { return request; }
    const config = WebDavSettings.findFromDir(this.context.filesDir, link.vault);
    request.vault = link.vault;
    request.kind = config !== undefined ? 'webdav' : 'local';
    if (config !== undefined) { request.webDavFingerprint = WebDavSettings.fingerprint(config); }
    return request;
  }

  // 桌面卡片点击（postCardAction router）：只带 formId 与种类，按卡片当前配置生成请求。
  // 配置丢失时按种类兜底（跟随当前库）；查看笔记没选笔记时不会走到这里（卡片直接去配置页）。
  private widgetRequest(want: Want): OpenRequest | undefined {
    const formId = want.parameters?.['widgetForm'];
    const kind = want.parameters?.['widgetKind'];
    if (typeof kind !== 'string' || kind === '') { return undefined; }
    let config = typeof formId === 'string' ? WidgetStore.get(this.context.filesDir, formId) : undefined;
    if (config === undefined) {
      config = new WidgetConfig();
      config.kind = kind;
    }
    if (!WidgetStore.connectionMatches(this.context.filesDir, config)) {
      if (typeof formId === 'string' && formId !== '') {
        const params: Record<string, Object> = {};
        params['mode'] = 'widgetConfig';
        params['widgetForm'] = formId;
        this.context.startAbility({ bundleName: this.context.abilityInfo.bundleName, abilityName: 'ShareAbility', parameters: params })
          .catch(() => {});
      }
      return undefined;
    }
    return WidgetStore.requestFor(config, Date.now(), WidgetStore.vipActive(this.context.filesDir));
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    if (this.desktopCompanion) { return; }
    const request = this.acceptOpenRequest(want);
    if (request === undefined || this.windowStage === null) { return; }
    const router = this.windowStage.getMainWindowSync().getUIContext().getRouter();
    const page = router.getState()?.name;
    // Imported files must go through vault selection, even if the cached vault still matches.
    const localImport = (request.kind === 'local' || request.kind === 'webdav') &&
      typeof want.parameters?.[OpenMarkdown.PARAM] === 'string';
    if (page !== 'NodeTest' && !localImport && AppStorage.get<boolean>('obsidianPageAlive') === true && this.inOpenVault(request)) {
      AppStorage.setOrCreate('openRequestTick', (AppStorage.get<number>('openRequestTick') ?? 0) + 1);
      return;
    }
    const hasServer = (AppStorage.get<string>('serverUrl') ?? '') !== '';
    if (request.kind === 'server' && !hasServer) {
      AppStorage.setOrCreate('openRequest', '');
      return;
    }
    if (page === undefined || page === 'Splash' || page === '' ||
      AppStorage.get<boolean>('privacyAccepted') !== true || AppStorage.get<boolean>('disclaimerAccepted') !== true) {
      return;
    }
    if (page === 'NodeTest' && (!localImport || AppStorage.get<boolean>('nodeForcedImportPage') !== true ||
      AppStorage.get<boolean>('nodeComponentPickerActive') === true)) { return; }
    const mode = StartupPreferences.cardOpenMode(this.context, request.kind, hasServer);
    AppStorage.setOrCreate('bootMode', mode);
    const target = mode === 'remote' && AppStorage.get<boolean>('srvModeEnabled') !== true &&
      AppStorage.get<boolean>('aiModeEnabled') !== true ? 'Index' : 'NodeTest';
    if (page === target) {
      // 已在服务器网页页，切到另一个服务器库需要创建新页面实例。
      router.replaceUrl({ url: 'pages/' + target }).catch((err: Error) => {
        hilog.warn(DOMAIN, 'Vitreus', 'open request route failed: %{public}s', err.message);
      });
      return;
    }
    router.pushUrl({ url: 'pages/' + target }).catch((err: Error) => {
      hilog.warn(DOMAIN, 'Vitreus', 'open request route failed: %{public}s', err.message);
    });
  }

  // 请求的目标就是 Obsidian 页面当前打开的库（或不指定库）：不必重走启动流程
  private inOpenVault(request: OpenRequest): boolean {
    if (request.kind === 'current') { return true; }
    const open = AppStorage.get<string>('obsidianVault') ?? '';
    if (open === '') { return false; }
    if (request.kind === 'local') { return request.vault === open; }
    if (request.kind === 'webdav') {
      return request.vault === open && WebDavSettings.runtimeMatches(this.context.filesDir, open,
        request.webDavFingerprint ?? '');
    }
    return false;
  }

  onDestroy(): void {
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // Main window is created, set main page for this ability
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageCreate');
    this.windowStage = windowStage;

    const mainWindow = windowStage.getMainWindowSync();
    mainWindow.setSpecificSystemBarEnabled('navigationIndicator', false);
    this.protectDesktopService(mainWindow);

    // 窗口背景钉深蓝（App 全深色设计语言）：转场淡出露底时露出深蓝与页面渐变连续，
    // 而非系统默认白底——2026-09-01 真机抓拍实锤：旧页 opacity 淡出时左移残影区泛白
    try {
      mainWindow.setWindowBackgroundColor('#0F102B');
    } catch (err) {
      hilog.error(DOMAIN, 'testTag', 'Failed to set window background. Cause: %{public}s', JSON.stringify(err));
    }

    // 沉浸式状态栏：全屏布局 + 状态栏透明，让 Obsidian 页面背景延伸到状态栏区域
    try {
      mainWindow.setWindowLayoutFullScreen(true);
      // 状态栏文字颜色固定白色（登录/启动页紫底需要；Obsidian 多为深色顶栏）
      mainWindow.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        statusBarContentColor: '#FFFFFF',
      });
    } catch (err) {
      hilog.error(DOMAIN, 'testTag', 'Failed to set immersive status bar. Cause: %{public}s', JSON.stringify(err));
    }

    // 主窗口的位置/大小记忆；PC 上额外的笔记窗口（desktopCompanion）按库在 VaultWindowPage 里记
    if (!this.desktopCompanion) {
      WindowFrames.restoreMain(this.context.filesDir, windowStage, mainWindow);
      this.stopFrameTracking = WindowFrames.track(this.context.filesDir, mainWindow, () => 'main');
    }

    windowStage.loadContent(this.desktopCompanion ? 'pages/VaultWindowPage' : 'pages/Splash', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'testTag', 'Failed to load the content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, 'testTag', 'Succeeded in loading the content.');
      if (this.desktopCompanion) { return; }
      // 启动即恢复会员权益（queryPurchases 异步，不阻塞启动；失败保留旧值）
      VipService.restore(this.context).then(() => { this.syncWidgetsToVip(); }).catch(() => {
        // IAP 环境异常（未签约设备等）静默：功能入口会在使用时给出提示
      });
      // VIP 运行中复检（2026-09-20 审计④）：服务器只在开启时刻过门禁，订阅过期后进程不死会一直跑。
      // 进程级 10 分钟定时器（2026-10-13 用户四条规则：不重启 10 分钟内探测收回）——
      // restore 拉华为侧真值后本地踢；enforceFull 内置 10 分钟节流，周期多 5 秒保证每轮都能过闸
      setInterval(() => {
        this.enforceVipAndAi();
      }, 10 * 60 * 1000 + 5000);
    });
  }

  onWindowStageDestroy(): void {
    // Main window is destroyed, release UI related resources
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageDestroy');
    this.stopFrameTracking?.();
    this.stopFrameTracking = undefined;
    if (this.desktopWindowLease !== undefined) {
      fileIo.closeSync(this.desktopWindowLease);
      this.desktopWindowLease = undefined;
    }
    this.windowStage = null;
  }

  // 系统切换深浅色：原生绘制的卡片颜色跟着换
  onConfigurationUpdate(config: Configuration): void {
    if (this.desktopCompanion) { return; }
    if (WidgetStore.setColorMode(config.colorMode)) {
      try { WidgetStore.refreshNotes(this.context.filesDir); } catch (e) { /* 卡片下次刷新时再换 */ }
    }
  }

  onForeground(): void {
    if (this.desktopCompanion) { return; }
    WidgetStore.setColorMode(this.context.config.colorMode);
    // Ability has brought to foreground
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onForeground');
    // VIP 复检（⑥b 完全体）：走 enforceFull=网络 restore（含⑥退款撤权）+本地踢，
    // enforceFull 内置 10 分钟节流（高频回前台只做零网络本地踢，节流命中自动降级）。
    // 退款白嫖窗口由此从 12h 收紧到"回前台+10min 节流"。
    // 放在长时任务自愈之前：先踢再自愈，踢完 srvRunning=false 不会再申请
    this.enforceVipAndAi().then(() => {
      if (AppStorage.get<boolean>('srvRunning') === true || AppStorage.get<boolean>('aiRunning') === true) {
        this.reapplyKeepAlive();
      }
    });
  }

  private async reapplyKeepAlive(): Promise<void> {
    const ctx = this.context;
    try {
      const leaseOk = await BackgroundLease.reapply(ctx);
      if (!leaseOk) {
        throw new Error('DATA_TRANSFER unavailable');
      }
      hilog.info(DOMAIN, 'testTag', 'keepalive reapplied on foreground');
    } catch (e) {
      // 重新申请也失败（罕见，如系统限制）：降级为关闭态，用户手动重开即可走全新流程
      hilog.error(DOMAIN, 'testTag', 'keepalive reapply failed: %{public}s', JSON.stringify(e));
      // Background permission failure is not a change to the owner's saved switch.
    }
  }

  // 会员状态变了（开通、到期、退款被收回）：桌面「查看笔记」卡片立即换成对应的样子
  // （会员 = Obsidian 画面 + 点开小窗；非会员 = 文字 + 点开 App）。卡片进程自己读 vip_state.json。
  private lastWidgetVip: boolean | undefined = undefined;

  private syncWidgetsToVip(): void {
    const vip = VipService.isVip();
    if (this.lastWidgetVip === vip) { return; }
    // 第一次也刷新：App 没开期间可能到期或被退款收回，卡片还停在会员的样子
    this.lastWidgetVip = vip;
    try { WidgetStore.refreshNotes(this.context.filesDir, true); } catch (e) { /* 卡片下次刷新时再变 */ }
  }

  private enforceVipAndAi(): Promise<void> {
    this.vipCheckQueue = this.vipCheckQueue.then(async () => {
      await VipService.enforceFull(this.context);
      this.syncWidgetsToVip();
      if (!VipService.isVip() && AppStorage.get<boolean>('ignisReady') === true &&
        (AppStorage.get<string>('webDavRuntimeKey') ?? '') !== '') {
        await WebDavRuntime.disable().catch(() => {
          hilog.warn(DOMAIN, 'Vitreus', 'Could not detach expired WebDAV mount; will retry entitlement enforcement');
        });
      }
      if (AppStorage.get<boolean>('aiRunning') === true && !VipService.isVip()) {
        const aiStatus = await AiLanApi.disable();
        if (aiStatus !== null) {
          AppStorage.setOrCreate('aiRunning', aiStatus.running);
        }
      }
      if (AppStorage.get<boolean>('srvRunning') !== true && AppStorage.get<boolean>('aiRunning') !== true) {
        await BackgroundLease.reconcile(this.context);
      }
    }).catch(() => {
    });
    return this.vipCheckQueue;
  }

  onBackground(): void {
    // Ability has back to background
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onBackground');
    // 回到桌面时刷新「查看笔记」卡片，刚在 App 里改的内容立即可见
    try {
      WidgetStore.refreshNotes(this.context.filesDir);
    } catch (e) {
      hilog.warn(DOMAIN, 'testTag', 'refresh note widgets failed');
    }
  }
}