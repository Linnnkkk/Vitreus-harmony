import { BackgroundLease } from '../common/BackgroundLease';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { NATIVE_CARD } from '../common/WidgetStore';
import { NoteStruct } from '../common/NoteStruct';
import common from '@ohos.app.ability.common';
import { ConfigurationConstant, Want } from '@kit.AbilityKit';
import { fileUri, fileIo as fs } from '@kit.CoreFileKit';
import { curves, window } from '@kit.ArkUI';
import { WidgetStore, WidgetConfig, WIDGET_NOTE, BLOCK_WIDTH } from '../common/WidgetStore';
import { WidgetSnapshot } from '../common/WidgetSnapshot';
import { ObsidianSession } from '../common/ObsidianSession';
import { OpenMarkdown } from '../common/OpenMarkdown';
import { Theme } from '../common/Theme';
import { hapticLight } from '../common/Haptics';
import { CaptureNode } from '../common/CaptureNode';
import { WebDavSettings } from '../common/WebDavSettings';
import { NativeShot } from '../common/NativeShot';
import { MiniWeb, MiniWebController } from '../common/MiniWeb';
import { deviceInfo } from '@kit.BasicServicesKit';
import { DesktopWindowBar, isDesktopWindowDevice } from '../components/DesktopWindowBar';

// 「查看笔记」卡片的小窗（会员，1.5.0）：点卡片 → 桌面上浮起一个透明背景的玻璃小窗，里面就是真的 Obsidian，
// 只显示这篇笔记（隐去侧栏、底栏等界面），可以勾选、编辑、滚动、点链接，插件照常工作。
// 小窗由 ShareAbility（透明窗口）承载。曾改由主 App 承载（2026-11-17），但主窗口的系统开合动画会带出整屏 App 快照，已改回。
// Obsidian 在常驻的 Web 组件里（见 MiniWeb），关掉小窗不销毁，下次点卡片直接换成那篇笔记；
// 本地服务也一直在。进程被系统清掉了才从头启动。
// 关小窗时：先用定格画面盖住，滚动截下这一页给卡片（系统截图，见 NativeShot），再离开。

// 把 Obsidian 伪装成一张纸：隐去移动端底栏、侧栏开关、侧栏抽屉、状态栏（编辑/阅读切换与「更多」保留）
// 点按区保持透明，由窗口系统提供底图。
// 卡片内容超过这么久，打开小窗时顺手更新一次
const STALE_MS = 5 * 60 * 1000;


// 小窗里的正文原来按 Obsidian 的「可读行宽」排版：宽屏（平板、电脑）中间只占一条，两边大片空白。
// 小窗本身就是用户主动打开的阅读区，正文按可用宽度铺满。
// 注意别去改 .markdown-preview-view 的左右内边距：那里是浮动控件（进度环、属性入口）的锚点，
// 改小了会让它们压住标题（模拟器实证）
const MINI_CSS = 'body.vt-mini .mobile-navbar,body.vt-mini .view-header-left,body.vt-mini .workspace-drawer,' +
  'body.vt-mini .workspace-drawer-backdrop,body.vt-mini .status-bar{display:none!important;}' +
  'body.vt-mini{--file-line-width:100%!important;}' +
  'body.vt-mini .markdown-preview-sizer{max-width:100%!important;}';
// 小窗框存过这一版才认（旧版框是按原来顶部留白调的，默认值改了以后它显得更空）
const FRAME_VERSION = 2;

@Entry
@Component
struct WidgetView {
  private readonly desktop: boolean = isDesktopWindowDevice();
  private readonly tablet: boolean = deviceInfo.deviceType === 'tablet';
  @State private desktopWindowActive: boolean = false;
  @State private shown: boolean = false;
  // 小窗的位置和大小（vp，相对整个窗口）。用户拖顶部把手移动、拖右下角调大小，记在 filesDir/widget-mini-frame.json
  // （按屏幕比例存，换横竖屏、换设备也合适）。frameW = 0：还没量到屏幕大小
  @State private frameX: number = 0;
  @State private frameY: number = 0;
  @State private frameW: number = 0;
  @State private frameH: number = 0;
  private rootW: number = 0;
  private rootH: number = 0;
  private rootY: number = 0;
  private topInset: number = 36;
  private bottomInset: number = 24;
  private windowHeight: number = 0;
  private avoidSeq: number = 0;
  private dragStart: number[] = [0, 0, 0, 0];
  @State private ready: boolean = false;
  @State private leaving: boolean = false;
  @State private title: string = '';
  @State private hint: string = '正在打开…';
  @State private failed: boolean = false;
  // 这次打开各步耗时（调试用，显示在标题下方）
  @State private timing: string = '';
  // 卡片更新状态（测试用，显示在耗时下面）
  @State private cardState: string = '';
  // 关窗截图期间盖在 Web 上的定格画面
  @State private cover: PixelMap | undefined = undefined;
  @StorageLink('widgetViewTick') @Watch('onTick') private tick: number = 0;
  private consumedTick: number = 0;
  // 常驻的小窗 Obsidian（见 MiniWeb）：页面每次新建，会话和 Web 组件不变
  private session: ObsidianSession = MiniWeb.session;
  private nodeCtrl: MiniWebController = new MiniWebController();
  private formId: string = '';
  private config: WidgetConfig | undefined = undefined;
  // 打开时先显示卡片上已有的画面（真 Obsidian 准备好后淡入替换），不让用户对着转圈干等
  @State private placeholder: string[] = [];
  // 卡片画面是否过时（这篇或库里有文件比卡片画面新，或小窗里改过）。过时才截：
  // 用户停手 2 秒就在小窗里悄悄截好（定格画面盖住，碰屏幕立即中止），关窗时没改过就直接关
  private dirtySince: number = 0;
  private shotAt: number = 0;
  private capturing: boolean = false;
  private abortShot: boolean = false;
  private abortNative: boolean = false;
  // 打开时发现卡片过时：关窗时更新（不在用户看的时候取）
  private updateOnClose: boolean = false;
  private idleTimer: number = -1;

  aboutToAppear(): void {
    MiniWeb.bind(this.getUIContext(), this.ctx());
    this.session = MiniWeb.session;
    MiniWeb.attachTo = this.nodeCtrl;
    AppStorage.setOrCreate('miniPageAlive', true);
    this.onTick('');
  }

  onPageShow(): void {
    this.desktopWindowActive = this.desktop;
    if (!this.desktop) { this.refreshAvoidInsets(); }
    this.startIdleWatch();
  }

  onPageHide(): void {
    this.desktopWindowActive = false;
    this.stopIdleWatch();
    // 系统最小化后可能原样恢复同一个桌面窗口，没有新的卡片请求。
    if (this.desktop && !this.leaving) { return; }
    // 小窗收到后台：清掉这次的内容。下次点另一张卡片时，窗口回到前台的第一帧不会先露出上一篇
    this.ready = false;
    this.updating = false;
    this.placeholder = [];
  }

  aboutToDisappear(): void {
    ++this.startSeq;
    this.editorSeq = -1;
    this.updating = false;
    this.stopIdleWatch();
    this.clearCover();
    if (MiniWeb.attachTo === this.nodeCtrl) {
      MiniWeb.attachTo = null;
      AppStorage.setOrCreate('miniPageAlive', false);
    }
  }

  onTick(propName: string): void {
    if (!this.ownsPage() || this.tick === 0 || this.tick === this.consumedTick) { return; }
    this.consumedTick = this.tick;
    this.start(AppStorage.get<string>('widgetViewForm') ?? '');
  }

  onBackPress(): boolean {
    this.close();
    return true;
  }

  private ctx(): common.UIAbilityContext {
    return getContext(this) as common.UIAbilityContext;
  }

  // 第几次打开：Obsidian 冷启动要好几秒，期间用户关掉又点开另一张卡片，前一次的打开流程还在跑，
  // 它晚完成就会把自己那篇显示出来、盖掉后点的那张（真机实证：两次「Obsidian 就绪」）。每一步都看自己还是不是最新的一次
  private startSeq: number = 0;
  private editorSeq: number = -1;
  private editorFlush: Promise<boolean> | undefined = undefined;
  private revocationFlush: Promise<boolean> | undefined = undefined;
  // 关窗时存盘失败的时间：短时间内再点关闭就不再拦（离线或网页卡住时不能把小窗困在桌面上）
  private unsavedCloseAt: number = 0;
  private revoked: boolean = false;

  private ownsPage(): boolean {
    // A different ShareAbility request can arrive before loadContent destroys this component.
    return MiniWeb.attachTo === this.nodeCtrl && AppStorage.get<string>('launchMode') === 'widgetView';
  }

  private ownsRequest(seq: number): boolean {
    return seq === this.startSeq && this.ownsPage() && AppStorage.get<number>('widgetViewTick') === this.consumedTick;
  }

  // The app may update the entitlement file while this window is open.
  private requireVip(config: WidgetConfig): boolean {
    const filesDir = this.ctx().filesDir;
    if (this.revoked) { return false; }
    if (WidgetStore.vipActive(filesDir)) { return true; }
    this.revoked = true;
    this.stopIdleWatch();
    this.abortNative = true;
    this.abortShot = true;
    this.ready = false;
    this.failed = true;
    this.title = '';
    this.placeholder = [];
    this.clearCover();
    this.hint = '显示卡片是会员功能';
    if (!this.leaving) {
      // ↻ 静默刷新时被拒（会员失效、连接变更）：不弹大面板，收起窗口，卡片自己说明原因
      if (this.quiet) { this.endQuiet(); } else { this.reveal(); }
    }
    // Keep the paid view hidden and flush only the editor already opened by this request.
    if (this.editorSeq !== -1) { this.revocationFlush = this.flushSave(); }
    WidgetStore.update(filesDir, this.formId, config).catch(() => {});
    return false;
  }

  private requireCardAccess(config: WidgetConfig, seq: number, runtime: boolean = true): boolean {
    if (!this.ownsRequest(seq) || !this.requireVip(config)) { return false; }
    const filesDir = this.ctx().filesDir;
    const matches = WidgetStore.connectionMatches(filesDir, config);
    if (matches && (!runtime || WidgetStore.runtimeMatches(filesDir, config))) { return true; }
    this.stopIdleWatch();
    this.abortNative = true;
    this.abortShot = true;
    this.ready = false;
    this.failed = true;
    this.title = '';
    this.placeholder = [];
    this.clearCover();
    this.hint = matches ? WebDavSettings.RESTART_MESSAGE : WebDavSettings.REBIND_MESSAGE;
    if (!this.leaving) {
      if (this.quiet) {
        ObsidianSession.cardNote(this.formId, this.hint);
        this.endQuiet();
      } else { this.reveal(); }
    }
    return false;
  }

  private clearCover(): void {
    const cover = this.cover;
    this.cover = undefined;
    if (cover !== undefined) { try { cover.release(); } catch (e) { /* 已释放 */ } }
  }

  private async start(formId: string): Promise<void> {
    const seq = ++this.startSeq;
    const stale = (): boolean => !this.ownsRequest(seq);
    if (stale()) { return; }
    if (this.leaving) { this.setTouchable(true, seq); }
    this.editorSeq = -1;
    this.editorFlush = undefined;
    this.clearCover();
    this.saving = false;
    this.openingInApp = false;
    this.saveLabel = '保存';
    this.revocationFlush = undefined;
    this.revoked = false;
    // 上次关窗后在后台更新卡片、被系统冻在半路的那次，这时会被叫醒接着跑（遍历、改写正在显示的页面，滑动会卡）：
    // 一打开小窗就作废它，小窗只留给用户用；卡片下次关窗时再更新
    this.abortNative = true;
    this.abortShot = true;
    this.session.evalJs('window.__vtStruct&&window.__vtStruct.release()');
    this.formId = formId;
    this.ready = false;
    this.failed = false;
    this.leaving = false;
    this.updateOnClose = false;
    this.nativeFailed = false;
    this.hint = '正在打开…';
    this.title = '';
    this.placeholder = [];
    this.updating = false;
    this.timing = '';
    this.cardState = '';
    // 卡片上点 ↻：小窗不显示（窗口全透明），只在前台把卡片取一遍就收起——后台网页不出帧，取不全，所以还得在前台；
    // 用户看到的只是卡片上「正在刷新…」和屏幕中间一个「更新卡片中」的小提示。
    // 要冷启动 Obsidian（好几秒）时也不再弹出整窗：提示照旧，免得用户以为点空了
    const refreshOnly = AppStorage.get<boolean>('widgetRefreshOnly') === true;
    this.quiet = refreshOnly;
    this.updating = refreshOnly;
    if (this.quiet) {
      this.shown = false;
      // 只浮提示、其余透明：不接管触摸，刷新期间点桌面照常是点桌面
      this.setTouchable(false, seq);
    } else {
      // 刷新途中用户又直接点了这张卡片：恢复可触摸，正常打开小窗
      this.setTouchable(true, seq);
      this.reveal();
    }
    const context = this.ctx();
    const config = WidgetStore.get(context.filesDir, formId);
    this.config = config;
    try {
      if (config === undefined || config.kind !== WIDGET_NOTE || config.file === '') { throw new Error('找不到这张卡片的笔记'); }
      if (!this.requireCardAccess(config, seq, false)) { return; }
      this.title = WidgetStore.fileTitle(config.file);
      this.showPlaceholder(context, config);
      const t0 = Date.now();
      const warmService = CaptureNode.ready();
      if (!warmService) { this.hint = '正在启动本地服务…'; }
      // 小窗不需要先和 WebDAV 对齐：Obsidian 打开后本地服务会立即轮询远程变化
      await this.session.prepare(context, config, false);
      if (!this.requireCardAccess(config, seq)) { return; }
      const t1 = Date.now();
      this.hint = '正在打开 Obsidian…';
      // 显示要的插件 + 交互（勾选等）要的插件
      // 同一个库所有卡片要的插件一起加载：来回点不同的卡片时 Obsidian 不用重开（重开一次 3–5 秒）
      const plugins = WidgetSnapshot.interactionPlugins(context.filesDir, WidgetStore.cacheVault(config), config.vaultPath, config.file);
      const all = WidgetStore.loadAll(context.filesDir);
      for (const id of Object.keys(all)) {
        const c = WidgetStore.normalize(all[id]);
        if (c.kind !== WIDGET_NOTE || c.vault !== config.vault || c.webDavFingerprint !== config.webDavFingerprint ||
          c.file === config.file || c.file === '') { continue; }
        if (plugins.includes('*')) { break; }
        const more = WidgetSnapshot.interactionPlugins(context.filesDir, WidgetStore.cacheVault(c), c.vaultPath, c.file);
        if (more.includes('*')) { plugins.length = 0; plugins.push('*'); break; }
        for (const p of more) { if (!plugins.includes(p)) { plugins.push(p); } }
      }
      const warmObsidian = await this.session.canReuse(config.vault, plugins, config.webDavFingerprint);
      if (!this.requireCardAccess(config, seq)) { return; }
      if (this.quiet) { ObsidianSession.cardNote(formId, '正在刷新…'); }
      await this.session.open(config.vault, plugins, config.webDavFingerprint);
      if (!this.requireCardAccess(config, seq)) { return; }
      // 后台有常驻 Obsidian 了：卡片 ↻ 改回静默刷新
      WidgetStore.markWarm(context.filesDir, config.vault, config.webDavFingerprint);
      const t2 = Date.now();
      await this.evalJs(this.openScript(config.file, plugins, config.edit));
      const started = Date.now();
      let state = '';
      // 打开脚本先最多等 4 秒插件，再打开笔记（大文件、Bases 也要时间）：总共给 15 秒
      while (state === '' && Date.now() - started < 15000) {
        await this.sleep(100);
        if (stale()) { return; }
        state = await this.evalJs("(function(){return window.__vtMini||'';})()");
      }
      if (stale()) { return; }
      if (state === 'missing') { throw new Error('这篇笔记不存在了，可能已移动或删除'); }
      if (state !== 'ok') { throw new Error('没能打开这篇笔记'); }
      if (!warmObsidian) {
        // 刚启动/重开的 Obsidian 会先恢复上次的标签、插件启动动作也可能换标签：目标笔记稳定显示了再露出来，避免跳来跳去
        const want = JSON.stringify(config.file);
        let stable = 0;
        const s0 = Date.now();
        while (stable < 3 && Date.now() - s0 < 3000) {
          await this.sleep(200);
          if (!this.ownsRequest(seq)) { return; }
          const ok = await this.evalJs('(function(){var a=app.workspace.activeLeaf;return a&&a.view&&a.view.file&&a.view.file.path===' + want + "?'1':'0';})()");
          stable = ok === '1' ? stable + 1 : 0;
        }
      }
      if (!this.requireCardAccess(config, seq)) { return; }
      const t3 = Date.now();
      this.timing = '服务 ' + (warmService ? '已在运行' : ((t1 - t0) / 1000).toFixed(1) + 's') +
        ' · Obsidian ' + (warmObsidian ? '复用' : ((t2 - t1) / 1000).toFixed(1) + 's（' + this.session.openDetail + '）') +
        ' · 打开笔记 ' + ((t3 - t2) / 1000).toFixed(1) + 's';
      const lastShot = AppStorage.get<string>('widgetLastShot') ?? '';
      if (lastShot !== '') { this.timing += '\n上次关窗截图：' + lastShot; }
      ObsidianSession.log('mini window: ' + this.timing);
      this.editorSeq = seq;
      this.getUIContext().animateTo({ duration: 220, curve: Curve.EaseOut }, () => { this.ready = true; });
      // 卡片画面比库里的文件旧就标记过时（Bases、查询结果依赖别的文件，所以看整个库）
      this.shotAt = this.cardShotAt(context.filesDir, config);
      // 只看这篇笔记本身的修改时间：库里别的文件（日记、插件数据）一改就判「要更新」会让卡片几乎每次都重取（真机日志实证）
      const newest = Number(await this.evalJs('(function(){var f=app.vault.getAbstractFileByPath(' + JSON.stringify(config.file) +
        ');return String(f&&f.stat?f.stat.mtime:0);})()'));
      if (!this.requireCardAccess(config, seq)) { return; }
      this.dirtySince = this.shotAt < 0 ? 0 : (newest > this.shotAt + 2000 || this.shotAt === 0 ? Date.now() : 0);
      if (this.isNative(config)) {
        // 原生绘制：没有结构，或库里有比结构新的改动（插件结果可能变了）→ 停手后取一次（本地库、WebDAV 库一样）
        // 显示这篇的每种宽度的卡片都要有（取最旧的那份比）
        const at = NoteStruct.newest(context.filesDir, WidgetStore.cacheVault(config), config.file,
          WidgetStore.paintWidthsFor(context.filesDir, config.vault, config.file, config.webDavFingerprint));
        this.textAt = at;
        // 打开时只在需要时取：没有结构、库里有比它新的改动，或者已经超过 5 分钟
        // （WebDAV 别的设备的改动、查询结果、按日期变化的内容文件没改也会变，所以有时限）。
        // 每次打开都取会让刚打开就关的小窗也要等 1–2 秒
        // 还没有画面：马上取（卡片上要有东西）。笔记改过或超过 5 分钟：关窗时再取——打开时取会让用户滑动卡顿
        this.dirtySince = at === 0 ? Date.now() : 0;
        this.updateOnClose = at !== 0 && (newest > at || Date.now() - at > STALE_MS);
        ObsidianSession.log('open: card at ' + (at === 0 ? 'none' : Math.round((Date.now() - at) / 1000) + 's ago') +
          ', note changed ' + Math.round((Date.now() - newest) / 1000) + 's ago → ' +
          (at === 0 ? 'update now' : (this.updateOnClose ? 'update on close' : 'fresh')));
      }
      this.startIdleWatch();
      await this.tickFromCard(config, seq);
      if (!this.requireCardAccess(config, seq)) { return; }
      if (refreshOnly && this.isNative(config)) {
        // 卡片上点了 ↻：马上更新卡片，更新完自动收起
        AppStorage.setOrCreate('widgetRefreshOnly', false);
        this.cardState = '正在刷新卡片…';
        const refreshed = await this.saveNative(config);
        if (!this.leaving && this.requireCardAccess(config, seq)) {
          if (refreshed) {
            this.updating = false;
            await this.close();
          } else {
            ObsidianSession.cardNote(formId, '刷新失败 · 点击打开');
            this.getUIContext().getPromptAction().showToast({ message: '卡片刷新失败，已保留原内容' });
            this.endQuiet();
          }
        }
      }
    } catch (e) {
      if (stale()) { return; }
      this.hint = (e as Error).message || '没能打开';
      this.failed = true;
      this.ready = false;
      if (this.quiet) {
        ObsidianSession.cardNote(formId, '刷新失败 · 点击打开');
        this.getUIContext().getPromptAction().showToast({ message: '刷新失败，已保留原内容' });
        this.endQuiet();
      }
    }
  }

  // 打开笔记：放进主标签页（隐藏实例不保存工作区布局，不影响主 App），默认阅读视图
  // 先等要用的插件都加载完、元数据缓存建好（最多 8 秒），再打开笔记——否则代码块在插件注册前就渲染了，显示成报错/原文
  private openScript(file: string, plugins: string[], edit: boolean): string {
    const ids = plugins.filter((p: string) => p !== '*' && p !== '');
    return "window.__vtMini='';(async function(){" +
      "var seq=window.__vtOpenSeq=(window.__vtOpenSeq||0)+1;function cur(){return window.__vtOpenSeq===seq;}try{" +
      "var want=" + JSON.stringify(ids) + ";var t0=Date.now();" +
      "if(!want.length&&app.plugins.enabledPlugins)want=Array.from(app.plugins.enabledPlugins);" +
      "want=want.filter(function(id){return app.plugins.manifests&&app.plugins.manifests[id]&&(!app.plugins.enabledPlugins||app.plugins.enabledPlugins.has(id));});" +
      "while(Date.now()-t0<4000){if(!cur())return;var ps=app.plugins.plugins;" +
      "var ok=want.every(function(id){var p=ps[id];return p&&p._loaded!==false;});" +
      "if(ok)break;await new Promise(function(r){setTimeout(r,100);});}" +
      "if(!cur())return;if(!window.__vtMiniInit){window.__vtMiniInit=1;" +
      // 插件注册渲染（代码块、后处理器）的时间：注册晚于笔记打开的，要重画这篇才显示得出来（不认插件名）
      "try{var MR=require('obsidian').MarkdownPreviewRenderer;['registerCodeBlockPostProcessor','registerPostProcessor'].forEach(function(k){var o=MR[k];if(typeof o==='function')MR[k]=function(){window.__vtRegAt=Date.now();return o.apply(this,arguments);};});}catch(e){}" +
      // 主 App 改了插件存在 localStorage 里的设置（如 Tasks 的 JavaScript 开关，按库 id 存）：
      // 插件只在加载时读，常驻的这份就过时了，下次打开小窗时整份重开
      // 只认开关类设置（值短、真的变了）；主 App 写的缓存（长 JSON）不算，不然小窗动不动就重开、变慢、跳来跳去
      "window.addEventListener('storage',function(e){if(e.key&&e.key.indexOf(app.appId+'-')===0&&e.newValue!==e.oldValue&&String(e.newValue||'').length<=64&&String(e.oldValue||'').length<=64){window.__vtStale=1;window.__vtStaleKey=e.key;}});" +

      "var st=document.createElement('style');st.textContent=" + JSON.stringify(MINI_CSS) + ";document.head.appendChild(st);" +
      "document.body.classList.add('vt-mini');" +
      "['modify','create','delete','rename'].forEach(function(ev){app.vault.on(ev,function(){window.__vtChanged=Date.now();});});" +
      "['pointerdown','touchstart','touchmove','keydown','wheel','input'].forEach(function(ev){document.addEventListener(ev,function(){window.__vtTouch=Date.now();},true);});" +
      "document.addEventListener('scroll',function(){window.__vtTouch=Date.now();},true);" +
       "['pointerdown','touchstart','keydown'].forEach(function(ev){document.addEventListener(ev,function(e){if(e.isTrusted)window.__vtMiniInteraction=(window.__vtMiniInteraction||0)+1;},true);});}" +
      "window.__vtTouch=Date.now();" +
      // 这次打开的编号：之前几次打开留下的「被换掉就再打开」守护、重画监视看到编号变了就退出，
      // 否则快速来回点几张卡片时，旧的守护会把上一篇抢回来，两篇来回跳（真机反馈）
      "var userInteraction=window.__vtMiniInteraction||0;function untouched(){return (window.__vtMiniInteraction||0)===userInteraction;}" +
      "var f=app.vault.getAbstractFileByPath(" + JSON.stringify(file) + ");if(!f){window.__vtMini='missing';return;}" +
      "var mode=" + (edit ? "'source'" : "'preview'") + ";" +
      "async function show(){if(!cur())return;var leaf=app.workspace.getLeaf(false);await leaf.openFile(f,{active:true,state:{mode:mode}});if(!cur())return;" +
      // 有的插件（如 open-tab-settings）把打开改到新标签页：找到真正显示这篇的标签，切过去，关掉留下的空标签
      "var hit=null;app.workspace.iterateAllLeaves(function(l){var vf=l.view&&l.view.file;if(vf&&vf.path===f.path&&l.getRoot()===app.workspace.rootSplit&&(!hit||l===leaf))hit=l;});" +
      "if(hit&&hit!==leaf){try{if(leaf.view&&leaf.view.getViewType()==='empty')leaf.detach();}catch(e){}leaf=hit;}" +
      "app.workspace.setActiveLeaf(leaf,{focus:false});try{app.workspace.revealLeaf(leaf);}catch(e){}}" +
      "function shown(){var a=app.workspace.activeLeaf;return !!(a&&a.view&&a.view.file&&a.view.file.path===f.path);}" +
      "await show();if(!cur())return;" +
      // 刚启动的 Obsidian：恢复工作区、插件的启动动作可能在之后把标签换掉（模拟器实证）。3 秒内被换掉就再打开
      "(async function(){for(var r=0,g=0;g<15;g++){await new Promise(function(x){setTimeout(x,200);});if(!cur()||!untouched())return;if(!shown()){if(++r>3)break;await show();}}})();" +
      "var openedAt=window.__vtOpenedAt=Date.now();" +
      "(async function(){var done=openedAt;for(var g=0;g<70;g++){await new Promise(function(x){setTimeout(x,300);});if(!cur()||!untouched())return;" +
      "var at=window.__vtRegAt||0;if(at>done&&Date.now()-at>500){done=Date.now();" +
      "app.workspace.iterateAllLeaves(function(l){var v=l.view;if(!(v&&v.file&&v.file.path===f.path&&l.getRoot()===app.workspace.rootSplit))return;" +
      "try{if(v.getMode&&v.getMode()==='preview'&&v.previewMode)v.previewMode.rerender(true);else if(l.rebuildView)l.rebuildView();}catch(e){}});}}})();" +
      "window.__vtChanged=0;" +
      "window.__vtMini='ok';}catch(e){if(cur())window.__vtMini='error';}})();";
  }

  // 这张卡片以及显示同一篇的卡片要的画面里最旧的时间；-1 = 不需要画面（2×2 文字卡片）
  private cardShotAt(filesDir: string, config: WidgetConfig): number {
    let at = -1;
    if (WidgetStore.needsFull(filesDir, config.vault, config.file, config.webDavFingerprint)) {
      const w = WidgetStore.shotWidth(config);
      const shot = WidgetSnapshot.shot(filesDir, WidgetStore.cacheVault(config), config.file, w, 'light') ??
        WidgetSnapshot.shot(filesDir, WidgetStore.cacheVault(config), config.file, w, 'dark');
      at = shot !== undefined ? shot.at : 0;
    }
    if (WidgetStore.needsBlocks(filesDir, config.vault, config.file, config.webDavFingerprint)) {
      const set = WidgetSnapshot.blocks(filesDir, WidgetStore.cacheVault(config), config.file, BLOCK_WIDTH, 'light') ??
        WidgetSnapshot.blocks(filesDir, WidgetStore.cacheVault(config), config.file, BLOCK_WIDTH, 'dark');
      const b = set !== undefined ? set.at : 0;
      at = at < 0 ? b : Math.min(at, b);
    }
    return at;
  }

  private startIdleWatch(): void {
    this.stopIdleWatch();
    if (!this.ready || this.failed) { return; }
    this.idleTimer = setInterval(() => { this.idleCheck(); }, 700);
  }

  private stopIdleWatch(): void {
    if (this.idleTimer !== -1) { clearInterval(this.idleTimer); this.idleTimer = -1; }
  }

  // 每 0.7 秒看一眼：小窗里改过就标记过时；过时且用户已停手 1.2 秒 → 悄悄更新卡片
  // （上滑回桌面时系统马上停止渲染，来不及截，所以只能趁停手时先截好）
  private async idleCheck(): Promise<void> {
    const config = this.config;
    const seq = this.startSeq;
    if (!this.ready || this.leaving || config === undefined || !this.requireCardAccess(config, seq)) { return; }
    if (this.capturing || WidgetStore.isTextCard(config)) { return; }
    const raw = await this.evalJs("(function(){return (window.__vtChanged||0)+'|'+(Date.now()-(window.__vtTouch||0));})()");
    if (!this.ready || this.leaving || !this.requireCardAccess(config, seq)) { return; }
    const parts = raw.split('|');
    const changed = Number(parts[0] ?? 0);
    const idle = Number(parts[1] ?? 0);
    if (changed > Math.max(this.shotAt, this.textAt) && changed > 0 && this.dirtySince === 0) { this.dirtySince = changed; }
    if (this.dirtySince !== 0) { this.cardState = '卡片待更新（停手后自动更新）'; }
    else if (this.cardState === '') { this.cardState = '卡片已是最新'; }
    if (this.dirtySince === 0 || idle < 1200 || this.leaving) { return; }
    if (this.isNative(config)) {
      // 看笔记时不自动更新卡片（Obsidian 停手约 2 秒才写盘，自动探测总慢半拍，取的时候滑动还可能卡）：
      // 用户点「保存」立即更新；忘了点，关窗时也会更新。只有卡片还没有内容（新卡片第一次打开）才自动取
      if (this.textAt === 0) { await this.saveNative(config); }
      return;
    }
    if (this.shotAt < 0) {
      // 文字卡片（2×2 Markdown）：不用截图，让卡片重读文件（Obsidian 已保存到磁盘）
      this.textAt = Date.now();
      this.dirtySince = 0;
      await ObsidianSession.updateCards(this.ctx().filesDir, config.vault, config.webDavFingerprint);
      if (this.requireCardAccess(config, seq)) { this.cardState = '卡片已更新 ' + this.clockNow(); }
      return;
    }
    const r = await this.capture(true);
    if (!this.requireCardAccess(config, seq)) { return; }
    this.cardState = r.startsWith('失败') ? '卡片更新' + r : '卡片已更新 ' + this.clockNow() + '（' + r + '）';
    ObsidianSession.log('mini window idle shot: ' + r);
  }

  private textAt: number = 0;

  // 标题栏「保存」：让 Obsidian 立即写盘（不等它停手 2 秒自动保存），然后更新卡片
  @State private saveLabel: string = '保存';
  @State private saving: boolean = false;
  @State private saveSpin: number = 0;

  // 让 Obsidian 立即把打开的笔记写盘（最多等 3 秒）
  private flushSave(): Promise<boolean> {
    if (this.editorSeq === -1 || !this.ownsRequest(this.startSeq)) { return Promise.resolve(false); }
    if (this.editorFlush !== undefined) { return this.editorFlush; }
    const seq = this.editorSeq;
    this.editorFlush = this.flushEditor(seq).finally(() => {
      if (seq === this.editorSeq) { this.editorFlush = undefined; }
    });
    return this.editorFlush;
  }

  private async flushEditor(seq: number): Promise<boolean> {
    const current = (): boolean => seq === this.editorSeq && this.ownsRequest(this.startSeq);
    const token = Date.now() + ':' + Math.random();
    await this.evalJs('window.__vtSaveToken=' + JSON.stringify(token) + ';window.__vtSaved=0;(async function(){' +
      'var token=window.__vtSaveToken;function done(r){if(window.__vtSaveToken===token)window.__vtSaved=r;}' +
      "try{var ps=[];app.workspace.iterateAllLeaves(function(l){var v=l.view;" +
      "if(v&&v.file&&l.getRoot()===app.workspace.rootSplit&&typeof v.save==='function'){ps.push(v.save());}});" +
      "await Promise.all(ps);done(1);}catch(e){done(-1);}})();1");
    const poll = 'window.__vtSaveToken===' + JSON.stringify(token) + "?String(window.__vtSaved):''";
    const t0 = Date.now();
    while (current() && Date.now() - t0 < 3000) {
      const done = await this.evalJs(poll);
      if (done === '1' || done === '-1') { return current() && done === '1'; }
      await this.sleep(50);
    }
    return false;
  }

  private async saveNow(): Promise<void> {
    const config = this.config;
    const seq = this.startSeq;
    if (this.saving || this.leaving || !this.ready || this.failed || config === undefined || !this.requireCardAccess(config, seq)) { return; }
    this.saving = true;
    hapticLight();
    // 保存期间按钮里的 ↻ 一直转
    this.saveSpin = 0;
    this.getUIContext().animateTo({ duration: 800, curve: Curve.Linear, iterations: -1 }, () => { this.saveSpin = 360; });
    try {
      if (!await this.flushSave()) { throw new Error('笔记写入失败'); }
      if (!this.requireCardAccess(config, seq)) { return; }
      if (WidgetStore.isTextCard(config)) {
        // 轻量文字卡片：文件写好了，让卡片重读
        await ObsidianSession.updateCards(this.ctx().filesDir, config.vault, config.webDavFingerprint);
      } else if (this.isNative(config) && !await this.saveNative(config)) {
        if (!this.requireCardAccess(config, seq)) { return; }
        this.saveLabel = '卡片未更新';
        this.getUIContext().getPromptAction().showToast({ message: '笔记已保存，桌面卡片更新失败，可重试' });
        return;
      }
      if (this.requireCardAccess(config, seq)) { this.saveLabel = '已保存 ✓'; }
    } catch (e) {
      if (this.ownsRequest(seq)) { this.saveLabel = '保存失败'; }
    } finally {
      if (this.ownsRequest(seq)) {
        this.getUIContext().animateTo({ duration: 0 }, () => { this.saveSpin = 0; });
        this.saving = false;
      }
    }
    setTimeout(() => { if (this.ownsRequest(seq) && !this.saving) { this.saveLabel = '保存'; } }, 1500);
  }

  private isNative(config: WidgetConfig): boolean {
    // 所有格式、本地库和 WebDAV 库都走原生绘制；某种文件 Obsidian 打不开结构时退回截图（见 saveNative）
    return NATIVE_CARD && !this.nativeFailed;
  }

  // 原生绘制：读 Obsidian 渲染出的结构（约 0.5 秒，离屏，不动小窗画面），卡片自己画
  private nativeFailed: boolean = false;

  private nativeBusy: boolean = false;

  // 同一时间只取一次（停手自动更新、↻、关窗可能撞在一起）：正在取就等它取完
  private async saveNative(config: WidgetConfig): Promise<boolean> {
    const seq = this.startSeq;
    while (this.nativeBusy && this.ownsRequest(seq)) { await this.sleep(50); }
    if (!this.requireCardAccess(config, seq)) { return false; }
    this.nativeBusy = true;
    try {
      return await this.saveNativeOnce(config, seq);
    } finally {
      this.nativeBusy = false;
    }
  }

  private async saveNativeOnce(config: WidgetConfig, seq: number): Promise<boolean> {
    this.textAt = Date.now();
    const dirtyAtStart = this.dirtySince;
    const t0 = Date.now();
    // 每种宽度的卡片各排一次版（2×2 窄、2×4/4×4 宽），本卡片的宽度总在内
    const widths = WidgetStore.paintWidthsFor(this.ctx().filesDir, config.vault, config.file, config.webDavFingerprint);
    if (widths.indexOf(WidgetStore.paintWidth(config)) < 0) { widths.push(WidgetStore.paintWidth(config)); }
    let r = 'ok';
    this.abortNative = false;
    for (const w of widths) {
      const one = await NoteStruct.extractAndSave((js: string) => this.evalJs(js), this.ctx(), this.ctx().filesDir,
        WidgetStore.cacheVault(config), config.file, w, 30000, () => this.abortNative ||
          !this.ownsRequest(seq) || !WidgetStore.vipActive(this.ctx().filesDir) ||
          !WidgetStore.runtimeMatches(this.ctx().filesDir, config));
      if (!this.requireCardAccess(config, seq)) { return false; }
      ObsidianSession.log('extract ' + one + ' ' + NoteStruct.lastTiming);
      if (one !== 'ok') { r = one; }
      if (one === 'noview' || one === 'aborted' || one === 'needVisible') { break; }
    }
    if (r === 'needVisible') {
      // 后台取不全：卡片保持原样，不用半成品盖掉
      ObsidianSession.log('native card save: page has no frames in background ' + (Date.now() - t0) + 'ms');
      await ObsidianSession.updateCards(this.ctx().filesDir, config.vault, config.webDavFingerprint);
      return false;
    }
    if (r === 'aborted') {
      // 关窗放弃了：卡片保持原来的样子，下次打开再取
      ObsidianSession.log('native card save: aborted on close ' + (Date.now() - t0) + 'ms');
      return false;
    }
    if (r === 'noview') {
      // 这种文件没有可读的视图：这张卡片退回截图
      this.nativeFailed = true;
      this.dirtySince = Date.now();
      return false;
    }
    // 卡片刚更新过：关窗时不用再取一遍（↻ 打开小窗刷新后自动关窗，原来会再取一次，在后台还取不全）
    await ObsidianSession.updateCards(this.ctx().filesDir, config.vault, config.webDavFingerprint);
    if (!this.requireCardAccess(config, seq)) { return false; }
    if (r === 'ok') {
      this.updateOnClose = false;
      if (this.dirtySince === dirtyAtStart) { this.dirtySince = 0; }
    }
    this.cardState = r === 'ok' ? '卡片已更新 ' + this.clockNow() + '（' + (Date.now() - t0) + 'ms）' : '卡片更新失败：' + r;
    ObsidianSession.log('native card save: ' + r + ' ' + (Date.now() - t0) + 'ms');
    return r === 'ok';
  }

  // 卡片上点了待办的勾选框：交给插件勾，勾完卡片按正常流程（停手后）更新
  private async tickFromCard(config: WidgetConfig, seq: number): Promise<void> {
    const text = AppStorage.get<string>('widgetTaskText') ?? '';
    const q = AppStorage.get<number>('widgetTaskQ') ?? 0;
    AppStorage.setOrCreate('widgetTaskText', '');
    if (text === '') { return; }
    this.cardState = '正在勾选：' + text;
    const r = await NoteStruct.tick((js: string) => this.evalJs(js), this.ctx(), config.file, text, q);
    if (!this.requireCardAccess(config, seq)) { return; }
    if (r === 'ok') {
      this.cardState = '已勾选：' + text + '（卡片稍后更新）';
      this.dirtySince = Date.now();
    } else {
      this.cardState = '没勾上：' + r;
    }
  }

  private clockNow(): string {
    const d = new Date();
    const p = (n: number): string => (n < 10 ? '0' : '') + n;
    return p(d.getHours()) + ':' + p(d.getMinutes()) + ':' + p(d.getSeconds());
  }

  // 截给卡片：先截当前这一屏盖在 Web 上（定格画面），再在下面分段截图（面板不能透明，透明了系统截不到）。
  // idle = 用户停手时的悄悄截：碰屏幕就中止，下次停手再来
  private async capture(idle: boolean): Promise<string> {
    const config = this.config;
    const seq = this.startSeq;
    if (config === undefined || this.capturing || !this.requireCardAccess(config, seq)) { return ''; }
    const filesDir = this.ctx().filesDir;
    const aborted = (): boolean => !this.ownsRequest(seq) || !WidgetStore.vipActive(filesDir) ||
      !WidgetStore.runtimeMatches(filesDir, config) || (idle && this.abortShot);
    this.capturing = true;
    this.abortShot = false;
    const t0 = Date.now();
    const started = Date.now();
    let result = '';
    try {
      let cover: PixelMap | undefined;
      try { cover = await NativeShot.grab(this.session.ctrl, 'vtMini'); } catch (e) { /* 截图失败也继续更新卡片 */ }
      if (aborted()) {
        if (cover !== undefined) { try { cover.release(); } catch (e) { /* 已释放 */ } }
        throw new Error('aborted');
      }
      this.cover = cover;
      let detail = '';
      // 按卡片尺寸分工：2×4 要插件代码块图（离屏渲染，不动小窗里的页面）；4×4 / 非 Markdown 要整篇画面
      if (WidgetStore.needsBlocks(filesDir, config.vault, config.file, config.webDavFingerprint)) {
        await this.evalJs(WidgetSnapshot.installScript(this.ctx()));
        const b0 = Date.now();
        const r = await WidgetSnapshot.shootBlocksAndSave((js: string) => this.evalJs(js), filesDir, WidgetStore.cacheVault(config),
          config.file, BLOCK_WIDTH, 20000, aborted);
        detail += '代码块 ' + r + ' ' + (Date.now() - b0) + 'ms';
      }
      if (aborted()) { throw new Error('aborted'); }
      if (WidgetStore.needsFull(filesDir, config.vault, config.file, config.webDavFingerprint)) {
        detail += (detail !== '' ? ' · ' : '') +
          await NativeShot.shoot(this.ctx(), this.session.ctrl, 'vtMini', (js: string) => this.evalJs(js), config,
            aborted);
      }
      // 截图期间又改了：保持过时，下次再截
      if (aborted()) { throw new Error('aborted'); }
      const changed = Number(await this.evalJs('String(window.__vtChanged||0)'));
      if (aborted()) { throw new Error('aborted'); }
      this.shotAt = started;
      this.dirtySince = changed > started ? changed : 0;
      result = ((Date.now() - t0) / 1000).toFixed(1) + 's（' + (idle ? '停手时 · ' : '') + detail + '）';
      AppStorage.setOrCreate('widgetLastShot', result);
      await ObsidianSession.updateCards(filesDir, config.vault, config.webDavFingerprint);
    } catch (e) {
      result = '失败：' + ((e as Error).message ?? '');
      if (this.ownsRequest(seq) && (e as Error).message !== 'aborted') { AppStorage.setOrCreate('widgetLastShot', result); }
    } finally {
      if (this.ownsRequest(seq) && !this.leaving) { this.clearCover(); }
      this.capturing = false;
    }
    return result;
  }

  // ↻ 静默刷新：小窗不显示
  private quiet: boolean = false;
  // 「更新卡片中」小提示：↻ 刷新时、以及关窗后前台更新卡片时都只浮这一小块
  // （不铺全屏遮罩、不挡桌面点击）
  @State private updating: boolean = false;

  // ↻ 刷新没成功：不留一个看不见的全屏窗口，也不弹大面板，收起来让卡片自己说明「刷新失败 · 点击打开」
  private endQuiet(): void {
    if (!this.quiet) { return; }
    this.updating = false;
    this.setTouchable(true, this.startSeq);
    this.hide(this.startSeq).catch(() => {});
  }

  private reveal(): void {
    this.quiet = false;
    this.getUIContext().animateTo({ duration: Theme.MS_ENTER, curve: curves.springMotion(0.55, 0.85) }, () => {
      this.shown = true;
    });
  }

  // 收起：卡片画面过时才截（通常已在停手时截好，直接关），然后小窗淡出、退到后台
  private async close(): Promise<void> {
    if (this.leaving || !this.ownsPage()) { return; }
    if (!this.quiet) { hapticLight(); }
    this.leaving = true;
    const seq = ++this.startSeq;
    this.stopIdleWatch();
    const config = this.config;
    if (config === undefined) { await this.hide(seq); return; }
    const text = WidgetStore.isTextCard(config);
    const allowed = this.requireCardAccess(config, seq);
    // A locked editor still owns its pending edits. If revocation already started a save, wait for it.
    if (this.editorSeq !== -1) {
      const saved = await (this.revocationFlush ?? this.flushSave()).catch(() => false);
      if (!saved && this.revocationFlush !== undefined && this.ownsRequest(seq)) {
        await this.flushSave().catch(() => false);
      }
      if (!this.ownsRequest(seq)) { return; }
      if (!saved && allowed && this.requireCardAccess(config, seq) && Date.now() - this.unsavedCloseAt > 15000) {
        this.unsavedCloseAt = Date.now();
        this.leaving = false;
        this.startIdleWatch();
        this.getUIContext().getPromptAction().showToast({ message: '笔记尚未保存，再关闭一次将放弃未保存的修改' });
        return;
      }
      this.unsavedCloseAt = 0;
      if (saved && allowed && !text) {
        const changed = Number(await this.evalJs('String(window.__vtChanged||0)'));
        if (!this.ownsRequest(seq)) { return; }
        if (changed > this.shotAt) { this.dirtySince = Math.max(this.dirtySince, changed); }
      }
    }
    if (text || !allowed) {
      if (text && this.requireCardAccess(config, seq)) {
        // 轻量文字卡片自己读文件，等 Obsidian 把改动写盘后再让卡片重读。
        await ObsidianSession.updateCards(this.ctx().filesDir, config.vault, config.webDavFingerprint).catch(() => {});
      }
      if (this.ownsRequest(seq) && this.revocationFlush !== undefined) { await this.revocationFlush; }
      await this.hide(seq);
      return;
    }
    const native = this.ready && !this.failed && this.isNative(config);
    if (!native && this.ready && !this.failed && this.dirtySince > 0) {
      // 旧的截图卡片：照旧截完再走
      while (this.capturing && this.ownsRequest(seq)) { await this.sleep(50); }
      if (!this.ownsRequest(seq)) { return; }
      const r = await this.capture(false);
      ObsidianSession.log('mini window close shot: ' + r);
    }
    await this.sleep(120);
    if (!this.ownsRequest(seq)) { return; }
    this.clearCover();
    if (!this.requireCardAccess(config, seq)) {
      if (this.revocationFlush !== undefined) { await this.revocationFlush; }
      await this.hide(seq);
      return;
    }
    // 卡片已是最新（小窗里没改东西、打开时也不过时）：直接收起
    if (!native || (this.dirtySince === 0 && !this.updateOnClose)) { await this.hide(seq); return; }
    // 窗口退到后台后进程几秒内会被系统冻结，卡片更新挂在半路（下次打开小窗才被叫醒接着跑，滑动会卡——真机实证）。
    // 申请到短时任务（或持有长时任务）：窗口立刻收起，卡片在后台更新完；
    // 申请不到（当天额度用完）：先更新完再收起（多等 1–2 秒，保证卡片是新的）
    let delayId = -1;
    // 后台取不全（见 NoteStruct.needsForeground）：先更新再收起
    const virt = NoteStruct.needsForeground(this.ctx().filesDir);
    if (!virt && !BackgroundLease.isActive()) {
      try {
        delayId = backgroundTaskManager.requestSuspendDelay('widget card update', () => { delayId = -1; }).requestId;
      } catch (e) {
        ObsidianSession.log('close: suspend delay failed ' + JSON.stringify(e));
      }
    }
    if (virt || (delayId === -1 && !BackgroundLease.isActive())) {
      // 卡片只能在前台取。小窗先淡出，点击落到桌面上，取完再退到后台。
      this.cardState = '正在更新卡片…';
      this.getUIContext().animateTo({ duration: 160, curve: Curve.EaseOut }, () => { this.shown = false; });
      this.setTouchable(false, seq);
      // 取卡片要一两秒（长笔记更久）：这段时间屏幕只剩系统模糊层，不提示就像卡死了
      this.updating = true;
      try {
        await this.saveNative(config);
      } finally {
        if (this.ownsRequest(seq)) {
          if (this.revocationFlush !== undefined) { await this.revocationFlush; }
          this.updating = false;
          await this.hide(seq);
          this.setTouchable(true, seq);
        }
      }
      return;
    }
    try {
      if (!await this.hide(seq)) { return; }
      try { this.session.ctrl.onActive(); } catch (e) { /* 没挂上 */ }
      try {
        await this.saveNative(config);
      } finally {
        if (this.ownsRequest(seq)) {
          try { this.session.ctrl.onInactive(); } catch (e) { /* 没挂上 */ }
        }
      }
    } finally {
      if (delayId !== -1) {
        try { backgroundTaskManager.cancelSuspendDelay(delayId); } catch (e) { /* 已过期 */ }
      }
    }
  }

  private framePath(): string {
    return this.ctx().filesDir + '/widget-mini-frame.json';
  }

  // 量到屏幕大小：第一次用记下的位置（没有就默认四边各留 15%），之后屏幕变了按比例换算
  private refreshAvoidInsets(): void {
    const seq = ++this.avoidSeq;
    window.getLastWindow(this.ctx()).then((win: window.Window) => {
      if (seq !== this.avoidSeq) { return; }
      const system = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const gesture = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM_GESTURE);
      const navigation = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const cutout = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      const ui = this.getUIContext();
      this.topInset = ui.px2vp(Math.max(system.topRect.height, gesture.topRect.height, cutout.topRect.height));
      this.bottomInset = ui.px2vp(Math.max(system.bottomRect.height, gesture.bottomRect.height, navigation.bottomRect.height));
      this.windowHeight = ui.px2vp(win.getWindowProperties().windowRect.height);
      if (this.frameW > 0) { this.applyFrame(this.frameX, this.frameY, this.frameW, this.frameH); }
    }).catch(() => { /* 系统避让区不可读取时保留保守边距 */ });
  }

  private onRootArea(w: number, h: number, y: number): void {
    if (w <= 0 || h <= 0) { return; }
    const first = this.frameW === 0;
    const fx = first ? -1 : this.frameX / this.rootW;
    const fy = first ? -1 : this.frameY / this.rootH;
    const fw = first ? -1 : this.frameW / this.rootW;
    const fh = first ? -1 : this.frameH / this.rootH;
    this.rootW = w;
    this.rootH = h;
    this.rootY = y;
    let r: number[] = [fx, fy, fw, fh];
    if (first) {
      // 用户没拖动/调整过（没有记录）时，四边各离屏幕边缘 15%（用户 2026-11-20 定，手机和 Pad 相同）
      r = [0.15, 0.15, 0.70, 0.70];
      try {
        const m = JSON.parse(fs.readTextSync(this.framePath())) as Record<string, Object>;
        const v = [Number(m['x']), Number(m['y']), Number(m['w']), Number(m['h'])];
        // 只沿用这一版记下的框：更早的框是按旧默认（顶部留 7%、高 86%）调的，默认放大后沿用会显得更空
        if (Number(m['v']) === FRAME_VERSION && v.every((n: number) => isFinite(n) && n >= 0 && n <= 1)) { r = v; }
      } catch (e) { /* 没调过：默认 */ }
    }
    this.applyFrame(r[0] * w, r[1] * h, r[2] * w, r[3] * h);
    this.refreshAvoidInsets();
  }

  private safeTop(): number {
    return Math.min(this.rootH, Math.max(0, this.topInset - this.rootY) + 8);
  }

  private safeBottom(): number {
    const outside = this.windowHeight > 0 ? Math.max(0, this.windowHeight - this.rootY - this.rootH) : 0;
    return Math.max(this.safeTop(), this.rootH - Math.max(0, this.bottomInset - outside) - 8);
  }

  // 移动时整窗避让上下系统手势区。缩放时固定左上角，只移动右下的把手。
  private applyFrame(x: number, y: number, w: number, h: number, resize: boolean = false): void {
    const top = this.safeTop();
    const bottom = this.safeBottom();
    const minW = Math.min(240, this.rootW);
    const minH = Math.min(320, bottom - top);
    const anchorX = Math.max(0, Math.min(x, this.rootW - minW));
    const anchorY = Math.max(top, Math.min(y, bottom - minH));
    const maxW = resize ? this.rootW - anchorX : this.rootW;
    const maxH = resize ? bottom - anchorY : bottom - top;
    this.frameW = Math.max(minW, Math.min(w, maxW));
    this.frameH = Math.max(minH, Math.min(h, maxH));
    this.frameX = resize ? anchorX : Math.max(0, Math.min(x, this.rootW - this.frameW));
    this.frameY = resize ? anchorY : Math.max(top, Math.min(y, bottom - this.frameH));
  }

  private saveFrame(): void {
    if (this.rootW <= 0 || this.rootH <= 0) { return; }
    try {
      const f = fs.openSync(this.framePath(), fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, JSON.stringify({ v: FRAME_VERSION, x: this.frameX / this.rootW, y: this.frameY / this.rootH,
          w: this.frameW / this.rootW, h: this.frameH / this.rootH }));
      } finally { fs.closeSync(f); }
    } catch (e) { /* 下次再记 */ }
  }

  // 窗口接不接收触摸（关窗后在透明窗口里更新卡片时关掉，让点击落到桌面）。下次打开时 ShareAbility 也会恢复
  private setTouchable(on: boolean, seq: number): void {
    window.getLastWindow(this.ctx()).then((w: window.Window) => {
      if (this.ownsRequest(seq)) { return w.setWindowTouchable(on); }
      return Promise.resolve();
    }).catch(() => {});
  }

  // 收起 ShareAbility，保留常驻 Web。桌面设备使用系统窗口的最小化操作。
  private async hide(seq: number): Promise<boolean> {
    if (!this.ownsRequest(seq)) { return false; }
    const context = this.ctx();
    try {
      if (this.desktop) {
        const win = await window.getLastWindow(context);
        if (!this.ownsRequest(seq)) { return false; }
        await win.minimize();
      } else {
        await context.moveAbilityToBackground();
      }
    } catch (e) {
      if (this.ownsRequest(seq)) { await context.terminateSelf(); }
      return false;
    }
    return this.ownsRequest(seq);
  }

  // 「在 Vitreus 中打开」：交给主 App 按卡片配置打开这篇
  private openingInApp: boolean = false;

  private async openInApp(): Promise<void> {
    if (this.openingInApp || this.saving || this.leaving) { return; }
    const config = this.config;
    const context = this.ctx();
    const seq = this.startSeq;
    const message = this.getUIContext().getPromptAction();
    if (config === undefined || !this.requireCardAccess(config, seq)) { return; }
    const request = WidgetStore.requestFor(config, Date.now(), true);
    if (request === undefined) {
      message.showToast({ message: '当前卡片无法在 App 中打开' });
      return;
    }
    this.openingInApp = true;
    hapticLight();
    try {
      // 主窗口会重新读磁盘。先等小窗可编辑视图写完，避免两个会话拿着不同版本。
      if (this.ready && !this.failed && !await this.flushSave()) {
        if (this.ownsRequest(seq)) { message.showToast({ message: '笔记尚未保存，请重试' }); }
        return;
      }
      if (!this.requireCardAccess(config, seq)) { return; }
      const params: Record<string, Object> = {};
      params[OpenMarkdown.PARAM] = OpenMarkdown.encodeRequest(request);
      const want: Want = { bundleName: context.abilityInfo.bundleName, abilityName: 'EntryAbility', parameters: params };
      await context.startAbility(want);
      if (this.ownsRequest(seq)) {
        if (this.desktop) {
          await this.hide(seq);
        } else {
          await context.moveAbilityToBackground().catch(() => {});
        }
      }
    } catch (e) {
      if (this.ownsRequest(seq)) { message.showToast({ message: '无法打开 Vitreus，请重试' }); }
    } finally {
      if (this.ownsRequest(seq)) { this.openingInApp = false; }
    }
  }

  private showPlaceholder(context: common.UIAbilityContext, config: WidgetConfig): void {
    const w = WidgetStore.shotWidth(config);
    const dir = WidgetSnapshot.shotDir(context.filesDir);
    const theme = context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK ? 'dark' : 'light';
    const shot = WidgetSnapshot.shot(context.filesDir, WidgetStore.cacheVault(config), config.file, w, theme);
    // 只挂载匹配主题的图。深色图缺失或尚未解码时，由小窗背景与加载提示占位。
    this.placeholder = shot === undefined ? [] : shot.files.map((f: string) => fileUri.getUriFromPath(dir + '/' + f));
  }

  private evalJs(script: string): Promise<string> {
    return this.session.evalJs(script);
  }

  private sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve) => { setTimeout(resolve, ms); });
  }

  // 小窗页进出不做页面转场（窗口透明，转场会露出下面 App 的页面）
  pageTransition() {
    PageTransitionEnter({ duration: 0 })
    PageTransitionExit({ duration: 0 })
  }

  // 「保存」：直接读状态（@Builder 传进去的字符串参数不会跟着变，之前点了看不到「保存中…」）
  @Builder
  saveButton() {
    Stack() {
      if (this.saving) {
        Text('↻')
          .fontSize(Theme.FS_CAPTION + 2)
          .fontColor(Theme.TEXT_PRIMARY)
          .rotate({ angle: this.saveSpin })
      } else {
        Text(this.saveLabel)
          .fontSize(Theme.FS_CAPTION)
          .fontColor(Theme.TEXT_SECONDARY)
      }
    }
    .constraintSize({ minWidth: 52 })
    .height(28)
    .padding({ left: 12, right: 12 })
    .backgroundColor(Theme.CHIP)
    .borderRadius(Theme.R_PILL)
    .onClick(() => { this.saveNow(); })
  }

  @Builder
  headerButton(label: string, action: () => void) {
    Text(label)
      .fontSize(Theme.FS_CAPTION)
      .fontColor(Theme.TEXT_SECONDARY)
      .padding({ left: 12, right: 12, top: 6, bottom: 6 })
      .backgroundColor(Theme.CHIP)
      .borderRadius(Theme.R_PILL)
      .onClick(action)
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      // 触屏端保留透明点按区，桌面端由系统窗口承载整个内容。
      if (!this.desktop) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(Color.Transparent)
          .opacity(this.shown ? 1 : 0)
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
          .onClick(() => { this.close(); })
      }

      Column({ space: 6 }) {
        if (!this.desktop) {
          // 顶部把手：按住拖动小窗（做薄一点，正文能多得一行）
          Row() {
            Row({ space: 4 }) {
              Circle().width(6).height(6).fill(Theme.TEXT_TERTIARY)
              Row().width(18).height(6).borderRadius(3).backgroundColor(Theme.TEXT_SECONDARY)
              Circle().width(6).height(6).fill(Theme.TEXT_TERTIARY)
            }
          }
          .width('100%')
          .height(24)
          .id('widget-mini-drag-handle')
          .justifyContent(FlexAlign.Center)
          .margin({ bottom: -8 })
          .gesture(PanGesture({ distance: 1 })
            .onActionStart(() => { this.dragStart = [this.frameX, this.frameY, this.frameW, this.frameH]; })
            .onActionUpdate((e: GestureEvent) => {
              this.applyFrame(this.dragStart[0] + e.offsetX, this.dragStart[1] + e.offsetY, this.dragStart[2], this.dragStart[3]);
            })
            .onActionEnd(() => { this.saveFrame(); }))
        }

        Row({ space: 8 }) {
          Text(this.title)
            .fontSize(Theme.FS_TITLE)
            .fontWeight(FontWeight.Bold)
            .fontColor(Theme.TEXT_PRIMARY)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          this.headerButton('在 App 打开', () => { this.openInApp(); })
          if (this.ready && !this.failed) {
            this.saveButton()
          }
          this.headerButton('✕', () => { this.close(); })
          if (this.desktop) {
            DesktopWindowBar({ active: this.desktopWindowActive && this.shown })
          }
        }
        .width('100%')
        .constraintSize({ minHeight: this.desktop ? 37 : 0 })


        Stack({ alignContent: Alignment.Center }) {
          NodeContainer(this.nodeCtrl)
            .width('100%')
            .height('100%')
            .opacity(this.ready ? 1 : 0)
            .hitTestBehavior(this.ready ? HitTestMode.Default : HitTestMode.None)
          if (this.cover !== undefined) {
            Image(this.cover).width('100%').height('100%').objectFit(ImageFit.Fill)
              .onTouch(() => { this.abortShot = true; })
          }
          if (!this.ready && this.placeholder.length > 0 && !this.failed) {
            // 卡片上的画面（按系统深浅模式选一套），真 Obsidian 好了再淡入
            List() {
              ForEach(this.placeholder, (uri: string) => {
                ListItem() {
                  Image(uri).width('100%').objectFit(ImageFit.Contain)
                }
              }, (uri: string) => uri)
            }
            .width('100%')
            .height('100%')
            .opacity(0.85)
          }
          if (!this.ready) {
            Column({ space: 10 }) {
              if (!this.failed) {
                LoadingProgress().width(26).height(26).color(Theme.ACCENT)
              }
              Text(this.hint)
                .fontSize(Theme.FS_CAPTION)
                .fontColor(this.failed ? Theme.TEXT_PRIMARY : Theme.TEXT_SECONDARY)
                .textAlign(TextAlign.Center)
                .maxLines(4)
            }
            .padding(20)
          }
        }
        .width('100%')
        .layoutWeight(1)
        .borderRadius(Theme.R_CONTROL + 4)
        .clip(true)
      }
      .width(this.desktop ? '100%' : (this.frameW > 0 ? this.frameW : '96%'))
      .height(this.desktop ? '100%' : (this.frameW > 0 ? this.frameH : '86%'))
      .position(!this.desktop && this.frameW > 0 ? { x: this.frameX, y: this.frameY } : undefined)
      .padding({ top: this.desktop ? 0 : 8, bottom: 8, left: 8, right: 8 })
      .backgroundColor(this.desktop || this.tablet ? Theme.CARD_SOLID : Theme.CARD)
      .backgroundBlurStyle(this.desktop || this.tablet ? BlurStyle.NONE : BlurStyle.COMPONENT_THICK,
        { colorMode: ThemeColorMode.DARK })
      .borderRadius(this.desktop ? 0 : Theme.R_CARD)
      .border({ width: this.desktop ? 0 : 1, color: Theme.HAIRLINE })
      .shadow({ radius: this.desktop || this.tablet ? 0 : 40, color: 'rgba(0,0,0,0.45)', offsetX: 0, offsetY: 12 })
      // 离场只轻微缩小、不淡到全透明（系统收起动画用窗口快照，全透明会变成黑块）
      .opacity(this.shown ? 1 : 0)
      .scale({ x: this.desktop ? 1 : (this.shown ? (this.leaving ? 0.97 : 1) : 0.94), y: this.desktop ? 1 : (this.shown ? (this.leaving ? 0.97 : 1) : 0.94) })

      // ↻ 刷新提示：一小块浮层，只有它可见（其余全透明），不铺满屏幕
      if (this.updating) {
        Row({ space: 10 }) {
          LoadingProgress()
            .width(20)
            .height(20)
            .color(Theme.ACCENT)
          Text('更新卡片中')
            .fontSize(Theme.FS_CAPTION)
            .fontColor(Theme.TEXT_PRIMARY)
            .maxLines(1)
        }
        .padding({ left: 18, right: 20, top: 11, bottom: 11 })
        // 透明窗口上不要给这个小浮层加 backgroundBlurStyle：模拟器整块渲染成红黄斜纹（实测）
        .backgroundColor(Theme.CARD_SOLID)
        .borderRadius(Theme.R_PILL)
        .border({ width: 1, color: Theme.HAIRLINE })
        .shadow({ radius: 24, color: 'rgba(0,0,0,0.35)', offsetX: 0, offsetY: 8 })
        .hitTestBehavior(HitTestMode.None)
        .id('widget-mini-updating')
      }

      // 右下角弧形把手：按住拖动调整大小
      if (!this.desktop && this.frameW > 0 && this.shown && !this.leaving) {
        Stack({ alignContent: Alignment.BottomEnd }) {
          Row()
            .width(18)
            .height(18)
            .border({ width: { right: 3, bottom: 3 }, color: Theme.TEXT_SECONDARY })
            .borderRadius({ bottomRight: 14 })
            .margin({ right: 5, bottom: 5 })
        }
        .width(40)
        .height(40)
        .position({ x: this.frameX + this.frameW - 40, y: this.frameY + this.frameH - 40 })
        .gesture(PanGesture({ distance: 1 })
          .onActionStart(() => { this.dragStart = [this.frameX, this.frameY, this.frameW, this.frameH]; })
          .onActionUpdate((e: GestureEvent) => {
            this.applyFrame(this.dragStart[0], this.dragStart[1], this.dragStart[2] + e.offsetX, this.dragStart[3] + e.offsetY, true);
          })
          .onActionEnd(() => { this.saveFrame(); }))
      }
    }
    .width('100%')
    .height('100%')
    .onAreaChange((oldArea: Area, newArea: Area) => {
      if (!this.desktop) { this.onRootArea(Number(newArea.width), Number(newArea.height), Number(newArea.globalPosition.y)); }
    })
  }
}
