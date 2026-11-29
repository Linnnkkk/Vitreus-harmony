import common from '@ohos.app.ability.common';
import { webview } from '@kit.ArkWeb';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { formBindingData, formProvider } from '@kit.FormKit';
import { WebDavSettings } from './WebDavSettings';
import { CaptureNode } from './CaptureNode';
import { WidgetSnapshot } from './WidgetSnapshot';
import { WidgetStore, WidgetConfig, TIER_FULL, TIER_MIXED, BLOCK_WIDTH } from './WidgetStore';

// 卡片用的 Obsidian 实例（1.5.x）：配置页出第一张画面、↻ 后台刷新、点卡片的小窗，三处共用。
// 每处页面自己放一个 Web 组件（src 绑定到页面的 @State url），把控制器交给这里：
//   prepare()  确保本地服务在跑（App 关着时冷启动），WebDAV 库先和服务器对齐
//   open()     打开这个库的 Obsidian，只加载指定插件（vtHeadless=…，'*' = 全部启用的插件），等到就绪
//   shoot()    截这篇笔记的画面并保存，更新这个库的「查看笔记」卡片
// 每一步失败都抛带原因的 Error，调用方原样显示给用户（卡片副标题或小窗里），方便定位。

const READY_TIMEOUT_MS = 25000;
const SHOT_TIMEOUT_MS = 45000;
const DOMAIN = 0x0000;
const TAG = 'VtWidget';

export class ObsidianSession {
  readonly ctrl: webview.WebviewController = new webview.WebviewController();
  private setUrl: (url: string) => void;
  private loaded: boolean = false;
  private plugins: string = '';
  private vault: string = '';
  private fingerprint: string = '';
  private filesDir: string = '';
  // 最近一次冷启动 Obsidian 的拆分耗时
  openDetail: string = '';

  constructor(setUrl: (url: string) => void) {
    this.setUrl = setUrl;
  }

  static log(msg: string): void {
    hilog.info(DOMAIN, TAG, '%{public}s', msg);
  }

  // 本地服务 + WebDAV 对齐
  // sync：WebDAV 库先向服务器列一次（截图前要；小窗不用——Obsidian 打开后本地服务会马上轮询一次远程变化）
  async prepare(context: common.UIAbilityContext, config: WidgetConfig, sync: boolean = true): Promise<void> {
    const t0 = Date.now();
    if (!WidgetStore.connectionMatches(context.filesDir, config)) { throw new Error(WebDavSettings.REBIND_MESSAGE); }
    if (!await CaptureNode.ensureRunning(context)) {
      ObsidianSession.log('service failed: ' + CaptureNode.lastError);
      throw new Error(CaptureNode.lastError !== '' ? CaptureNode.lastError : '本地服务没能启动');
    }
    this.filesDir = context.filesDir;
    this.assertMounted(config.vault, config.webDavFingerprint);
    if (config.remote && sync) { await WidgetSnapshot.freshen(config.vault); }
    this.assertMounted(config.vault, config.webDavFingerprint);
    ObsidianSession.log('prepared in ' + (Date.now() - t0) + 'ms');
  }

  private assertMounted(vault: string, fingerprint: string): void {
    if (fingerprint !== '' && !WebDavSettings.runtimeMatches(this.filesDir, vault, fingerprint)) {
      throw new Error(WebDavSettings.RESTART_MESSAGE);
    }
  }

  private sameMount(vault: string, fingerprint: string): boolean {
    return this.loaded && this.vault === vault && this.fingerprint === fingerprint &&
      (fingerprint === '' || WebDavSettings.runtimeMatches(this.filesDir, vault, fingerprint));
  }

  // 打开（或换插件重开）这个库
  // 已经开着同一个库、插件也够用（小窗收起后留在后台，下次直接复用）：不重开
  // 后台刷新用：这个库的 Obsidian 是否已经开着、可以直接用（不管插件，打开时已按卡片需要加载过）
  async readyFor(vault: string, fingerprint: string = ''): Promise<boolean> {
    if (!this.sameMount(vault, fingerprint)) { return false; }
    const ok = await this.evalJs("(function(){var a=window.app;return a&&a.workspace&&a.workspace.layoutReady?'1':'0';})()");
    return ok === '1' && this.sameMount(vault, fingerprint);
  }

  async canReuse(vault: string, plugins: string[], fingerprint: string = ''): Promise<boolean> {
    if (!this.sameMount(vault, fingerprint)) { return false; }
    // 主 App 改过插件设置：这份 Obsidian 的插件拿的是旧设置，重开
    const stale = await this.evalJs("(function(){return window.__vtStale?String(window.__vtStaleKey||'?'):'';})()");
    if (stale !== '') {
      ObsidianSession.log('obsidian stale (plugin setting ' + stale + ' changed), reopening');
      return false;
    }
    // '' = 全部启用的插件，什么都够用
    if (this.plugins !== '') {
      const have = this.plugins.split(',');
      if (plugins.length === 0 || plugins.some((p: string) => !have.includes(p))) { return false; }
    }
    const ok = await this.evalJs("(function(){var a=window.app;return a&&a.workspace&&a.workspace.layoutReady?'1':'0';})()");
    return ok === '1' && this.sameMount(vault, fingerprint);
  }

  async open(vault: string, plugins: string[], fingerprint: string = ''): Promise<void> {
    this.assertMounted(vault, fingerprint);
    // 同一个库要重开（换了一张要别的插件的卡片）：带上原来已有的插件，来回切卡片不会每次都重开（每次 3–5 秒）
    if (this.sameMount(vault, fingerprint) && this.plugins !== '' && plugins.length > 0 &&
      !plugins.includes('*') && !this.plugins.split(',').includes('*')) {
      const merged = this.plugins.split(',').filter((p: string) => p !== '');
      for (const p of plugins) { if (!merged.includes(p)) { merged.push(p); } }
      plugins = merged;
    }
    const list = plugins.join(',');
    if (await this.canReuse(vault, plugins, fingerprint)) {
      ObsidianSession.log('obsidian reused, plugins=' + this.plugins);
      return;
    }
    const url = 'http://127.0.0.1:6791/?vault=' + encodeURIComponent(vault) + '&vtHeadless=' + encodeURIComponent(list);
    const t0 = Date.now();
    this.assertMounted(vault, fingerprint);
    this.vault = vault;
    this.fingerprint = fingerprint;
    if (!this.loaded) {
      this.loaded = true;
      this.setUrl(url);
    } else {
      // 旧页面做个记号，就绪判断要等新页面
      await this.evalJs('window.__vtOld=1');
      this.assertMounted(vault, fingerprint);
      try { this.ctrl.loadUrl(url); } catch (e) { this.setUrl(url); }
    }
    this.plugins = list;
    let kicked = Date.now();
    while (Date.now() - t0 < READY_TIMEOUT_MS) {
      await ObsidianSession.sleep(150);
      this.assertMounted(vault, fingerprint);
      // 冷启动时网页组件可能还没挂上就收到了地址（真机：第一次打开 25 秒超时、第二次正常）：
      // 每 3 秒看一眼，页面还不在 Obsidian 上就重新导航一次
      if (Date.now() - kicked > 3000) {
        kicked = Date.now();
        // 只在确实停在别的地址（about:blank 等）时重来；取不到地址（页面正在加载）不能打断它
        const href = await this.evalJs('location.href');
        if (href !== '' && href.indexOf('127.0.0.1:6791') < 0) {
          this.assertMounted(vault, fingerprint);
          ObsidianSession.log('obsidian page not loaded (' + href + '), retry navigation');
          try { this.ctrl.loadUrl(url); } catch (e) { this.setUrl(url); }
        }
      }
      const ok = await this.evalJs("(function(){var a=window.app;return !window.__vtOld&&a&&a.workspace&&" +
        "a.workspace.layoutReady?'1':'0';})()");
      if (ok === '1') {
        // 冷启动拆分：页面下载完 / 脚本跑起来 / Obsidian 就绪（毫秒，从开始导航算）
        this.openDetail = await this.evalJs("(function(){var t=performance.timing,n=t.navigationStart;" +
          "return '页面 '+((t.responseEnd-n)/1000).toFixed(1)+'s · 脚本 '+((t.domContentLoadedEventEnd-n)/1000).toFixed(1)+" +
          "'s · 就绪 '+(performance.now()/1000).toFixed(1)+'s';})()");
        this.assertMounted(vault, fingerprint);
        ObsidianSession.log('obsidian ready in ' + (Date.now() - t0) + 'ms (' + this.openDetail + '), plugins=' + list);
        return;
      }
    }
    throw new Error('Obsidian 没能在 25 秒内打开');
  }

  // 截这篇的画面（这张卡片以及显示同一篇的其他卡片要的宽度），保存后刷新这个库的「查看笔记」卡片
  // allowReload：截不了时可以换成加载全部插件重开（小窗里不行，会把用户正在看的页面刷掉）
  // themes：要截的主题，默认浅色、深色各一套（卡片跟着手机深浅模式切换）
  async shoot(context: common.UIAbilityContext, config: WidgetConfig, allowReload: boolean = true,
    themes: string[] = ['light', 'dark']): Promise<void> {
    const t0 = Date.now();
    if (!this.sameMount(config.vault, config.webDavFingerprint) || !WidgetStore.runtimeMatches(context.filesDir, config)) {
      throw new Error(WebDavSettings.REBIND_MESSAGE);
    }
    const cacheVault = WidgetStore.cacheVault(config);
    const aborted = (): boolean => !this.sameMount(config.vault, config.webDavFingerprint);
    await this.evalJs(WidgetSnapshot.installScript(context));
    // 按卡片尺寸分工：要整篇画面的（4×4、非 Markdown）截整篇；2×4 截插件代码块；2×2 不用截
    const needFull = WidgetStore.tier(config) === TIER_FULL || WidgetStore.needsFull(context.filesDir, config.vault, config.file, config.webDavFingerprint);
    const needBlocks = WidgetStore.tier(config) === TIER_MIXED ||
      WidgetStore.needsBlocks(context.filesDir, config.vault, config.file, config.webDavFingerprint);
    if (needBlocks) {
      const r = await WidgetSnapshot.shootBlocksAndSave((js: string) => this.evalJs(js), context.filesDir, cacheVault,
        config.file, BLOCK_WIDTH, SHOT_TIMEOUT_MS, aborted);
      ObsidianSession.log('blocks ' + r);
    }
    if (!needFull) {
      await ObsidianSession.updateCards(context.filesDir, config.vault, config.webDavFingerprint);
      return;
    }
    const widths: number[] = [WidgetStore.shotWidth(config)];
    let result = await WidgetSnapshot.shootAndSave((s: string) => this.evalJs(s), context.filesDir, cacheVault,
      config.file, widths, SHOT_TIMEOUT_MS, themes, aborted);
    if (result === 'noview' && this.plugins !== '*' && allowReload) {
      // 已加载的插件里没有能打开这个格式的：加载全部插件再截
      await this.open(config.vault, ['*'], config.webDavFingerprint);
      await this.evalJs(WidgetSnapshot.installScript(context));
      result = await WidgetSnapshot.shootAndSave((s: string) => this.evalJs(s), context.filesDir, cacheVault,
        config.file, widths, SHOT_TIMEOUT_MS, themes, aborted);
    }
    ObsidianSession.log('shot ' + result + ' in ' + (Date.now() - t0) + 'ms');
    if (result === 'noview') { throw new Error('没有插件能打开这类文件'); }
    if (result === 'missing') { throw new Error('这篇笔记不存在了，可能已移动或删除'); }
    if (result !== 'ok') { throw new Error(result !== '' ? '截取画面失败：' + result : '截取画面超时'); }
    await ObsidianSession.updateCards(context.filesDir, config.vault, config.webDavFingerprint);
  }

  // 只改卡片副标题一行（其他内容不动）：后台刷新的进度、失败原因。
  // cold=true：后台没有能用的 Obsidian（进程被系统清掉过），卡片的 ↻ 改成直接打开小窗刷新
  static cardNote(formId: string, text: string, cold: boolean = false): void {
    const data: Record<string, Object> = {};
    data['sub'] = text;
    if (cold) { data['rcold'] = true; }
    formProvider.updateForm(formId, formBindingData.createFormBindingData(data)).catch(() => {});
  }

  // 刷新这个库的所有「查看笔记」卡片（小窗里勾选可能改到别的笔记，查询结果也会变）
  static async updateCards(filesDir: string, vault: string, fingerprint: string = ''): Promise<void> {
    const all = WidgetStore.loadAll(filesDir);
    for (const id of Object.keys(all)) {
      const c = WidgetStore.normalize(all[id]);
      if (c.kind === 'NoteCard' && WidgetStore.sameVault(c, vault, fingerprint)) { await WidgetStore.update(filesDir, id, c); }
    }
  }

  // 主 App 正在用的 Obsidian（LocalWeb 页面在时登记）：卡片 ↻ 优先用它——用户刚在里面改过，内容一定最新
  static appCtrl: webview.WebviewController | null = null;

  evalJs(script: string): Promise<string> {
    return ObsidianSession.run(this.ctrl, script);
  }

  static run(ctrl: webview.WebviewController, script: string): Promise<string> {
    return new Promise<string>((resolve) => {
      try {
        ctrl.runJavaScript(script).then((result: string) => {
          let value = result ?? '';
          try { const parsed = JSON.parse(value) as Object; if (typeof parsed === 'string') { value = parsed; } } catch (e) { /* 原样 */ }
          resolve(value);
        }).catch(() => { resolve(''); });
      } catch (e) {
        // Web 组件还没绑定：当作还没结果
        resolve('');
      }
    });
  }

  static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve) => { setTimeout(resolve, ms); });
  }
}
