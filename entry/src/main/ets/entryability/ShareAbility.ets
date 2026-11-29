import { ShareNav } from '../common/ShareNav';
import { AbilityConstant, Configuration, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { systemShare } from '@kit.ShareKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { isDesktopWindowDevice } from '../components/DesktopWindowBar';
import { QuickCapture, SharePayload } from '../common/QuickCapture';
import { VipService } from '../common/VipService';
import { CapturePathSettings } from '../common/CapturePathSettings';
import { RemoteServerSettings } from '../common/RemoteServerSettings';
import { OpenMarkdown } from '../common/OpenMarkdown';
import { formInfo } from '@kit.FormKit';
import { WidgetStore } from '../common/WidgetStore';
import { Theme } from '../common/Theme';

const DOMAIN = 0x0000;
const TAG = 'ShareAbility';

// T0 分享接收 + 速记入口（v1.2.0）
// 两个进入路径：
//   1) 系统分享面板（ohos.want.action.sendData）→ 确认页 pages/ShareCapture
//   2) 桌面小组件 router 事件（params.mode === 'quicknote'）→ 输入页 pages/QuickNote
// 独立于 EntryAbility（各自 singleton）：分享/速记不打扰 Obsidian 主流程，
// ignis 不在跑也完全可用（直写 fs，见 common/QuickCapture）
//
// 分享数据获取：官方契约是 systemShare.getSharedData(want)（异步，返回 SharedData.records），
// 不是读 want.parameters——后者拿不到 Share Kit 的数据（2026-09-16 查官方示例实锤）
export default class ShareAbility extends UIAbility {
  private pendingMode: string = 'share';
  private loadedQuickTick: number = 0;
  private windowStage: window.WindowStage | null = null;
  private loadedPage: string = '';
  private pageLoadSeq: number = 0;
  private pageLoading: boolean = false;
  private shareRequestSeq: number = 0;
  private tabletCardStage: window.WindowStage | null = null;
  private tabletPresentation: Promise<void> = Promise.resolve();

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    WidgetStore.setColorMode(this.context.config.colorMode);
    // 分享冷启动时 EntryAbility 未运行，这里也要注册持久键（读盘恢复 vault 根）
    PersistentStorage.persistProp('vaultRootPath', '');
    PersistentStorage.persistProp('activeVault', '');
    PersistentStorage.persistProp('activeVaultPath', '');
    // 分享/小组件独立冷启动时也恢复远程目标，密码仍只留在内存。
    PersistentStorage.persistProp('serverUrl', '');
    PersistentStorage.persistProp('authUser', '');
    PersistentStorage.persistProp('appMode', '');
    // 远程配置以文件为准：分享/速记独立冷启动时 PersistentStorage 未必已恢复，
    // 之前就会出现"App 关掉后速记说未配置远程服务器"。文件读得到就以文件覆盖。
    try {
      RemoteServerSettings.restore(this.context);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'restore remote server failed');
    }
    ShareNav.openMini = (formId: string) => { this.openMiniInPlace(formId); };
    this.handleWant('onCreate', want);
  }

  // 同一 Ability 内切到小窗（见 ShareNav）
  private openMiniInPlace(formId: string): void {
    hilog.info(DOMAIN, TAG, 'openMiniInPlace %{public}s loaded=%{public}s loading=%{public}s', formId, this.loadedPage, String(this.pageLoading));
    this.pendingMode = 'widgetView';
    AppStorage.setOrCreate('launchMode', 'widgetView');
    AppStorage.setOrCreate('widgetViewForm', formId);
    AppStorage.setOrCreate('widgetTaskText', '');
    AppStorage.setOrCreate('widgetRefreshOnly', false);
    AppStorage.setOrCreate('widgetViewTick', Date.now());
    this.switchPageIfNeeded();
  }

  // singleton 热启路径：App 已在跑时再次分享 / 再次点小组件
  // 系统切换深浅色：原生绘制的卡片颜色跟着换
  onConfigurationUpdate(config: Configuration): void {
    if (WidgetStore.setColorMode(config.colorMode)) {
      try { WidgetStore.refreshNotes(this.context.filesDir); } catch (e) { /* 卡片下次刷新时再换 */ }
    }
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.handleWant('onNewWant', want);
  }

  private handleWant(where: string, want: Want): void {
    // 每次分享/小组件请求都刷新本地会员状态；singleton 热启不能依赖 onCreate 只执行一次。
    VipService.init(this.context);
    CapturePathSettings.init(this.context);
    this.pendingMode = this.wantMode(want);
    this.applyTouchable();
    this.dumpWant(where, want);
    AppStorage.setOrCreate('launchMode', this.pendingMode);
    if (this.pendingMode === 'quicknote') {
      AppStorage.setOrCreate('quickNoteForm', this.widgetFormId(want));
      AppStorage.setOrCreate('quickNoteTick', (AppStorage.get<number>('quickNoteTick') ?? 0) + 1);
    }
    AppStorage.setOrCreate('launchTick', Date.now());
    const requestSeq = ++this.shareRequestSeq;
    if (this.pendingMode === 'open') {
      // 系统「选择打开方式」交来的 Markdown 文件；页面按 tick 消费，热启再次打开也会重新开始。
      AppStorage.setOrCreate('openIncomingUri', want.uri ?? '');
      AppStorage.setOrCreate('openIncomingTick', (AppStorage.get<number>('openIncomingTick') ?? 0) + 1);
    }
    if (this.pendingMode === 'widgetView') {
      // 点「查看笔记」卡片：玻璃小窗里的真 Obsidian
      AppStorage.setOrCreate('widgetViewForm', this.widgetFormId(want));
      // 卡片上点了待办的勾选框：小窗打开后交给插件去勾
      const taskText = want.parameters?.['taskText'];
      const taskQ = want.parameters?.['taskQ'];
      AppStorage.setOrCreate('widgetTaskText', typeof taskText === 'string' ? taskText : '');
      AppStorage.setOrCreate('widgetTaskQ', typeof taskQ === 'number' ? taskQ : 0);
      // 卡片上的 ↻：小窗打开后立即更新卡片，更新完自动收起
      const refresh = want.parameters?.['vtRefresh'];
      AppStorage.setOrCreate('widgetRefreshOnly', refresh === true || refresh === 'true' || refresh === 1);
      hilog.info(DOMAIN, TAG, 'widgetView refresh=%{public}s', String(refresh));
      AppStorage.setOrCreate('widgetViewTick', Date.now());
    }
    if (this.pendingMode === 'widgetConfig') {
      // 桌面卡片配置：长按「编辑」（桌面带卡片 ID）或点了还没配置的卡片
      AppStorage.setOrCreate('widgetConfigForm', this.widgetFormId(want));
      AppStorage.setOrCreate('widgetConfigTick', Date.now());
    }
    if (this.pendingMode === 'share') {
      AppStorage.setOrCreate('shareReady', 0);
      AppStorage.setOrCreate('shareReceiving', requestSeq);
      this.extractShared(where, want, requestSeq);
    }
    this.switchPageIfNeeded();
  }

  // 窗口始终可触摸（1.5.0 测试版曾在后台刷新时设为不可触摸，单实例窗口接着显示别的页面就点不动；
  // 已去掉后台刷新，这里保留恢复，防止升级前留下的状态）。冷启动时由 onWindowStageCreate 再调一次。
  private applyTouchable(): void {
    if (this.windowStage === null) { return; }
    try {
      this.windowStage.getMainWindowSync().setWindowTouchable(true);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'set touchable failed');
    }
  }

  private pageForMode(mode: string): string {
    if (mode === 'open') { return 'pages/OpenMarkdownPage'; }
    if (mode === 'widgetConfig') { return 'pages/WidgetConfig'; }
    if (mode === 'widgetView') { return 'pages/WidgetView'; }
    return mode === 'quicknote' ? 'pages/QuickNote' : 'pages/ShareCapture';
  }

  private applyCardWindowPresentation(win: window.Window, page: string, loadSeq: number): void {
    if (deviceInfo.deviceType !== 'tablet') { return; }
    // Tablet freeform windows may be composited as opaque surfaces. Use the fullscreen
    // presentation for the launcher overlay and recover the previous window on other pages.
    const stage = this.windowStage;
    this.tabletPresentation = this.tabletPresentation.then(async () => {
      if (stage === null || this.windowStage !== stage || loadSeq !== this.pageLoadSeq) { return; }
      if (page === 'pages/WidgetView') {
        try {
          if (win.getWindowStatus() === window.WindowStatusType.FLOATING) {
            await win.maximize(window.MaximizePresentation.ENTER_IMMERSIVE_DISABLE_TITLE_AND_DOCK_HOVER);
            if (this.windowStage === stage) { this.tabletCardStage = stage; }
          }
        } catch (err) {
          hilog.warn(DOMAIN, TAG, 'tablet card maximize failed: %{public}s', JSON.stringify(err));
        }
        if (this.windowStage === stage && loadSeq === this.pageLoadSeq) { win.setWindowBackgroundColor('#00000000'); }
      } else if (stage !== null && this.tabletCardStage === stage) {
        await win.recover();
        if (this.tabletCardStage === stage) { this.tabletCardStage = null; }
      }
    }).catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'tablet presentation failed: %{public}s', JSON.stringify(err));
    });
  }

  // Pad 的主窗口外面套着系统的窗口装饰容器（ContainerModal），自带不透明底色（浅色模式 #E5E5EA），
  // 盖在透明窗口上 → 卡片小窗在 Pad 上是一整块灰（真机 MLR-AL10 渲染树实证 2026-11-20；手机没有这层容器）。
  // 只有 setWindowContainerColor 能把它设透明（需 SET_WINDOW_TRANSPARENT，API 23 起平板可用）。
  // 系统要求失焦色不透明，用面板深色。必须在内容加载后调用（之前 UI 内容为空会报 1300002）。
  private applyTabletContainerColor(win: window.Window, page: string): void {
    if (deviceInfo.deviceType !== 'tablet' || this.contentBackground(page) !== '#00000000') { return; }
    try {
      win.setWindowContainerColor('#00000000', '#FF' + Theme.CARD_SOLID.substring(1));
      hilog.info(DOMAIN, TAG, 'tablet container color transparent');
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'tablet container color failed: %{public}s', JSON.stringify(err));
    }
  }

  private contentBackground(page: string): string {
    return page === 'pages/WidgetView' && isDesktopWindowDevice() ? Theme.CARD_SOLID : '#00000000';
  }

  private switchPageIfNeeded(): void {
    const stage = this.windowStage;
    if (stage === null || this.pageLoading) { return; }
    const target = this.pageForMode(this.pendingMode);
    const quickTick = AppStorage.get<number>('quickNoteTick') ?? 0;
    if (target === this.loadedPage && (this.pendingMode !== 'quicknote' || quickTick === this.loadedQuickTick)) {
      // A minimized tablet window can be restored in freeform mode without reloading its page.
      if (target === 'pages/WidgetView' && deviceInfo.deviceType === 'tablet') {
        try {
          this.applyCardWindowPresentation(stage.getMainWindowSync(), target, this.pageLoadSeq);
        } catch (err) {
          hilog.warn(DOMAIN, TAG, 'tablet card window unavailable: %{public}s', JSON.stringify(err));
        }
      }
      return;
    }
    const loadSeq = ++this.pageLoadSeq;
    this.pageLoading = true;
    try {
      const mainWindow = stage.getMainWindowSync();
      mainWindow.setWindowBackgroundColor(this.contentBackground(target));
      mainWindow.setWindowLayoutFullScreen(true).catch((err: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'switch layout failed: %{public}s', JSON.stringify(err));
      });
      mainWindow.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        statusBarContentColor: '#FFFFFF',
      });
      stage.loadContent(target, (err) => {
        if (loadSeq !== this.pageLoadSeq) {
          return;
        }
        this.pageLoading = false;
        if (err.code) {
          hilog.error(DOMAIN, TAG, 'switch page failed: %{public}s', JSON.stringify(err));
          // 保持旧页面标记，下一次 intent 仍可重试目标页。
          return;
        }
        this.loadedPage = target;
        if (target === 'pages/QuickNote') { this.loadedQuickTick = quickTick; }
        // 收起：透明窗口的系统销毁动画默认用快照，透明像素会被画成整块黑；
        // 显式让窗口自己线性淡出（API 20+，仅主窗口），收起时桌面透出来、不再黑屏闪一帧
        // 不支持的设备会同步抛 801（模拟器实证 2026-11-17：没包 try 时整个进程崩掉，连同常驻的 Obsidian）
        try {
          mainWindow.setWindowTransitionAnimation(window.WindowTransitionType.DESTROY, {
            config: { curve: window.WindowAnimationCurve.LINEAR, duration: 180 },
            opacity: 0
          }).catch((e: BusinessError) => {
            hilog.warn(DOMAIN, TAG, 'destroy transition failed: %{public}s', JSON.stringify(e));
          });
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'destroy transition unsupported: %{public}s', JSON.stringify(e));
        }
        try {
          mainWindow.setWindowBackgroundColor(this.contentBackground(target));
        } catch (err2) {
          hilog.error(DOMAIN, TAG, 'bg set after switch failed: %{public}s', JSON.stringify(err2));
        }
        this.applyTabletContainerColor(mainWindow, target);
        this.applyCardWindowPresentation(mainWindow, target, loadSeq);
        // loadContent 期间可能收到新的 quicknote/share intent；补处理最后一次目标。
        if (this.pageForMode(this.pendingMode) !== this.loadedPage ||
          (this.pendingMode === 'quicknote' && (AppStorage.get<number>('quickNoteTick') ?? 0) !== this.loadedQuickTick)) {
          this.switchPageIfNeeded();
        }
      });
    } catch (err) {
      this.pageLoading = false;
      if (this.loadedPage === '') {
        this.loadedPage = '__load_failed__';
      }
      hilog.error(DOMAIN, TAG, 'switch page failed before load: %{public}s', JSON.stringify(err));
    }
  }

  // 官方 API 取分享数据：SharedData.records[]，逐条读 utd/content/uri/title
  // 文本类分享 content 即正文；链接类可能只有 uri/title
  private extractShared(where: string, want: Want, requestSeq: number): void {
    // 取分享数据即刻进行；vault 定位由页面层负责
    // （picker 需要 UIContext，在 Ability.onCreate 阶段调用不可靠）
    this.fetchShareData(where, want, requestSeq);
  }

  private fetchShareData(where: string, want: Want, requestSeq: number): void {
    systemShare.getSharedData(want)
      .then((data: systemShare.SharedData) => {
        if (requestSeq !== this.shareRequestSeq || this.pendingMode !== 'share') {
          return;
        }
        const records: systemShare.SharedRecord[] = data.getRecords();
        const recLines: string[] = [];
        // 按 utd 分类收集：链接类记录（有 uri）优先于纯文本类
        let linkUri = '';
        let linkTitle = '';
        let plainText = '';
        let anyTitle = '';
        records.forEach((rec: systemShare.SharedRecord, i: number) => {
          const c: string = rec.content ?? '';
          const t: string = rec.title ?? '';
          const u: string = rec.uri ?? '';
          recLines.push('#' + i + ' utd=' + (rec.utd ?? '') +
            ' title=' + ShareAbility.cut(t, 40) +
            ' content=' + ShareAbility.cut(c, 50) +
            ' uri=' + ShareAbility.cut(u, 50));
          if (linkUri === '' && u.length > 0) {
            linkUri = u;
            linkTitle = t;
          }
          if (plainText === '' && c.length > 0) {
            plainText = c;
          }
          if (anyTitle === '' && t.length > 0) {
            anyTitle = t;
          }
        });
        // 组装正文：链接类优先（并带上标题，Obsidian 可直接点）；
        // 无链接才退回纯文本内容——避免把 "entry" 这类附属字段当正文
        let text = '';
        if (linkUri !== '') {
          text = (linkTitle !== '' && linkTitle !== linkUri) ? '[' + linkTitle + '](' + linkUri + ')' : linkUri;
        } else if (plainText !== '') {
          text = plainText;
        } else if (anyTitle !== '') {
          text = anyTitle;
        }
        AppStorage.setOrCreate('shareDebug', ShareAbility.buildDebug(where, want, recLines, ''));
        const payload: SharePayload = { text: text, source: '' };
        AppStorage.setOrCreate('sharePayload', payload);
        AppStorage.setOrCreate('shareReady', requestSeq);
      })
      .catch((err: BusinessError) => {
        if (requestSeq !== this.shareRequestSeq || this.pendingMode !== 'share') {
          return;
        }
        // 兜底：非 Share Kit 发送方（直发 sendData want）时从 parameters 扫
        const fallback: SharePayload = QuickCapture.parseWantFallback(want);
        const why: string = 'code=' + (err.code ?? -1) + ' msg=' + (err.message ?? '');
        AppStorage.setOrCreate('shareDebug', ShareAbility.buildDebug(where, want, [], why));
        AppStorage.setOrCreate('sharePayload', fallback);
        AppStorage.setOrCreate('shareReady', requestSeq);
      });
  }

  // 调试面板数据（真机定位用）：getSharedData 成败 + 每条 record 原始字段 + want 全参数
  private static buildDebug(where: string, want: Want, recLines: string[], failed: string): string {
    const out: string[] = [];
    out.push('[' + where + '] action=' + (want.action ?? '') + ' type=' + (want.type ?? ''));
    out.push('bundle=' + (want.bundleName ?? '') + ' uri=' + ShareAbility.cut(want.uri ?? '', 60));
    if (failed !== '') {
      out.push('getSharedData 失败: ' + ShareAbility.cut(failed, 140));
    } else {
      out.push('records=' + recLines.length);
      recLines.forEach((l: string) => out.push(l));
    }
    out.push('--- want.parameters ---');
    try {
      const p = want.parameters as Record<string, Object> | undefined;
      if (p) {
        const keys: string[] = Object.keys(p);
        out.push('keys(' + keys.length + ')');
        keys.forEach((k: string) => {
          const v = p[k];
          if (typeof v === 'string') {
            out.push(k + ' = ' + ShareAbility.cut(v, 70));
          } else {
            out.push(k + ' = (' + typeof v + ')');
          }
        });
      } else {
        out.push('(none)');
      }
    } catch (e) {
      out.push('(param dump error)');
    }
    let s = out.join('\n');
    return ShareAbility.cut(s, 2200);
  }

  private static cut(s: string, n: number): string {
    return s.length > n ? s.substring(0, n) + '…' : s;
  }

  private wantMode(want: Want): string {
    if (want.action === OpenMarkdown.ACTION_VIEW) {
      return 'open';
    }
    const m = want.parameters?.['mode'];
    if (m === 'quicknote') {
      return 'quicknote';
    }
    // 旧版卡片的 ↻（widgetRefresh）也当作打开小窗：小窗就是刷新
    if (m === 'widgetView' || m === 'widgetRefresh') {
      return 'widgetView';
    }
    if (m === 'widgetConfig' || this.widgetFormId(want) !== '') {
      return 'widgetConfig';
    }
    return 'share';
  }

  private widgetFormId(want: Want): string {
    const fromCard = want.parameters?.['widgetForm'];
    if (typeof fromCard === 'string' && fromCard !== '') { return fromCard; }
    // 桌面长按「编辑」：系统把卡片 ID 放在 parameters.formId（官方编辑页示例）；IDENTITY_KEY 留作兼容
    const fromEdit = want.parameters?.['formId'];
    if (typeof fromEdit === 'string' && fromEdit !== '') { return fromEdit; }
    if (typeof fromEdit === 'number') { return String(fromEdit); }
    const fromLauncher = want.parameters?.[formInfo.FormParam.IDENTITY_KEY];
    if (typeof fromLauncher === 'string') { return fromLauncher; }
    if (typeof fromLauncher === 'number') { return String(fromLauncher); }
    // 小窗在后台时（ShareAbility 已在运行）长按「编辑」曾被认成「分享」（真机 2026-11-17：页面显示 entry）：
    // 不同入口卡片 ID 的键名、类型不一，凡是像卡片 ID 的键都认
    const params = want.parameters as Record<string, Object> | undefined;
    if (params !== undefined) {
      for (const key of Object.keys(params)) {
        const k = key.toLowerCase();
        if (k.includes('form_identity') || k.endsWith('formid') || k.endsWith('form_id')) {
          const v = String(params[key] ?? '');
          if (v !== '' && v !== '0' && v !== 'undefined') { return v; }
        }
      }
    }
    return '';
  }

  private dumpWant(where: string, want: Want): void {
    hilog.info(DOMAIN, TAG, '%{public}s: action=%{public}s uri=%{public}s bundle=%{public}s',
      where, want.action ?? '', want.uri ?? '', want.bundleName ?? '');
    try {
      const p = want.parameters as Record<string, Object> | undefined;
      if (p) {
        hilog.info(DOMAIN, TAG, '%{public}s params keys: %{public}s', where, JSON.stringify(Object.keys(p)));
      }
    } catch (e) {
      // ignore
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.windowStage = windowStage;
    this.applyTouchable();
    // 透明窗口：分享/速记是瞬时叠加操作，只显示一张浮层卡片,
    // 不再像"另一个应用界面"那样铺满全屏
    // 触屏端在加载前后都设置透明背景，桌面端卡片使用原生窗体承载内容。
    const mainWindow = windowStage.getMainWindowSync();
    // 多任务快照：透明窗口在深色模式下被系统画成整块黑。隐私模式让多任务显示系统遮罩而不是快照
    try {
      mainWindow.setWindowPrivacyMode(true).catch((e: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'privacy mode failed: %{public}s', JSON.stringify(e));
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'privacy mode unsupported: %{public}s', JSON.stringify(e));
    }
    const page = this.pageForMode(this.pendingMode);
    try {
      mainWindow.setWindowBackgroundColor(this.contentBackground(page));
      mainWindow.setWindowLayoutFullScreen(true).catch((err: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'initial layout failed: %{public}s', JSON.stringify(err));
      });
      // 注：setWindowSystemBarEnable([]) 实测隐藏不掉系统条（Mate70 Air），
      // 顶部/底部横条与中间深浅不一致的根因是遮罩没延伸进安全区——
      // 由页面层 expandSafeArea 解决（见 QuickNote/ShareCapture）
      mainWindow.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        statusBarContentColor: '#FFFFFF',
      });
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'window style failed: %{public}s', JSON.stringify(err));
    }

    const quickTick = AppStorage.get<number>('quickNoteTick') ?? 0;
    this.pageLoading = true;
    const loadSeq = ++this.pageLoadSeq;
    windowStage.loadContent(page, (err) => {
      if (loadSeq !== this.pageLoadSeq) {
        return;
      }
      this.pageLoading = false;
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        this.loadedPage = '__load_failed__';
        return;
      }
      this.loadedPage = page;
      if (page === 'pages/QuickNote') { this.loadedQuickTick = quickTick; }
      // 第二时机：内容加载后再设一次，双保险
      try {
        mainWindow.setWindowBackgroundColor(this.contentBackground(page));
      } catch (err2) {
        hilog.error(DOMAIN, TAG, 'bg set after load failed: %{public}s', JSON.stringify(err2));
      }
      this.applyTabletContainerColor(mainWindow, page);
      this.applyCardWindowPresentation(mainWindow, page, loadSeq);
      if (this.pageForMode(this.pendingMode) !== this.loadedPage ||
        (this.pendingMode === 'quicknote' && (AppStorage.get<number>('quickNoteTick') ?? 0) !== this.loadedQuickTick)) {
        this.switchPageIfNeeded();
      }
    });
  }

  onWindowStageDestroy(): void {
    this.tabletCardStage = null;
    this.windowStage = null;
    this.loadedPage = '';
    this.pageLoading = false;
    this.pageLoadSeq++;
  }

  onDestroy(): void {
    this.windowStage = null;
    this.loadedPage = '';
    this.pageLoading = false;
    this.pageLoadSeq++;
    this.shareRequestSeq++;
    hilog.info(DOMAIN, TAG, 'onDestroy');
  }
}
