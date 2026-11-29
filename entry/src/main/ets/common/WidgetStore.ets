import { appManager } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { process } from '@kit.ArkTS';
import { fileIo as fs, fileShare } from '@kit.CoreFileKit';
import { formBindingData, formProvider } from '@kit.FormKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { OpenRequest } from './OpenMarkdown';
import { WidgetSnapshot, NoteShot } from './WidgetSnapshot';
import { NoteStruct, NoteStructData, PaintStyle, PaintOp } from './NoteStruct';
import { RemoteText } from './RemoteText';
import { WebDavSettings } from './WebDavSettings';
import { CapturePathSettings } from './CapturePathSettings';
import { CapturePathTemplate } from './CapturePathTemplate';

// 桌面卡片（1.5.0）：查看笔记 / 日记 / 新建笔记 / 搜索。
// 每张卡片按 formId 记一条配置，存在 filesDir/widgets.json；卡片进程（FormExtension）与
// 界面进程（EntryAbility/ShareAbility）同一个沙箱，读写同一份文件。
// 卡片点击只带 formId + 种类，执行时再查配置，所以改配置后无需重建卡片。

export const WIDGET_QUICK: string = 'QuickCard';
export const WIDGET_NOTE: string = 'NoteCard';
export const WIDGET_DAILY: string = 'DailyCard';
export const WIDGET_NEW: string = 'NewNoteCard';
// 命令按钮（1x2，会员）：点一下在 Obsidian 里执行设定的命令
export const WIDGET_COMMAND: string = 'CommandCard';
export const WIDGET_SEARCH: string = 'SearchCard';

// 非会员的文字卡片最多显示的行数/字数（卡片可以上下滑动）
const MAX_LINES = 200;
const MAX_CHARS = 8000;
const MAX_NOTE_BYTES = 256 * 1024;

export class WidgetConfig {
  kind: string = '';
  // 指定的本地库（目录名 + 完整路径）；都为空 = 跟随当前库
  vault: string = '';
  vaultPath: string = '';
  // 查看笔记：库内相对路径
  file: string = '';
  // 搜索：预设搜索词
  query: string = '';
  // 新建笔记：创建唯一笔记（Obsidian「唯一笔记创建器」）
  unique: boolean = false;
  // 日记 / 新建笔记：在新标签页打开
  newTab: boolean = false;
  // 查看笔记：点开小窗直接进编辑模式（默认阅读模式）
  edit: boolean = false;
  // 查看笔记：WebDAV 等远程库（vault = 本地服务里的库 id，vaultPath 为空；内容只来自 Obsidian 渲染的快照）
  remote: boolean = false;
  // Empty on legacy WebDAV cards until the user explicitly selects a vault again.
  webDavFingerprint: string = '';
  // 卡片尺寸（formInfo.FormDimension：2 = 2x2，3 = 2x4，4 = 4x4；0 = 未知）。决定截图宽度
  dim: number = 0;
  // 查看笔记（会员）：true = 轻量文字卡片（直接读 Markdown，不用 Obsidian）；false = Obsidian 渲染的完整卡片。
  // 只对本地库的 Markdown 有效（远程库、非 Markdown 读不了文件，照旧用 Obsidian 渲染）
  text: boolean = false;
  // 日记 / 新建笔记（会员）：用这个 Templater 模板建文件（库内路径，'' = 不用模板，照 Obsidian 自己的设置）
  template: string = '';
  // 查看笔记（会员）：带变量的笔记路径，例如 日记/{{今天}}.md（'' = 固定的 file）。
  // 每次读配置时按当前日期展开成 file，所以卡片、小窗、↻、后台刷新都自动跟着日期走
  pattern: string = '';
  // 命令按钮：Obsidian 命令 id 与显示名
  cmd: string = '';
  cmdName: string = '';
  quickCustom: boolean = false;
  quickPath: string = '';
  quickHeading: string = '';
  quickLabel: string = '';
}

// 卡片笔记路径能用的变量（与速记路径同一套；{{时间}} 精确到秒、{{标题}} {{站点}} 是剪藏用的，卡片上对不上文件，不提供）
export const CARD_VARIABLES: string[] = ['{{今天}}', '{{年}}', '{{月}}', '{{日}}', '{{星期}}', '{{周几}}', '{{库名}}'];

// 卡片上的一块截图：img / imgDark = 浅色、深色画面（memory:// 图片名，卡片按系统深浅模式显示其一）；ratio = 宽/高
export class CardTile {
  img: string = '';
  imgDark: string = '';
  ratio: number = 1;
}

export class CardLine {
  // h 标题 | p 正文 | li 列表 | todo 未完成 | done 已完成 | quote 引用 | gap 空行
  // blk 插件代码块的位置（s = 语言）；img 插件代码块图（2×4 卡片，img/imgDark/ratio）
  k: string = 'p';
  s: string = '';
  // 待办：c = 非空格、非 x 的自定义状态字符（如 /），卡片显示为 ◐
  c?: string;
  img?: string;
  imgDark?: string;
  ratio?: number;
  // 原生绘制的图形块：在 Obsidian 里占的宽度（卡片宽的百分比）；一行并排的几张图
  pct?: number;
  row?: string[];
  rowRatio?: number[];
  rowPct?: number[];
  // 原生绘制（NATIVE_CARD）：标题级别、缩进层级、源文件行号（待办可在卡片上勾选）、表格单元格、是否在框（标注/嵌入）里
  lv?: number;
  d?: number;
  ln?: number;
  cells?: string[];
  box?: boolean;
  // 行内样式片段 [[文字, 样式字母]]（b 粗 i 斜 s 删除线 c 代码 m 高亮 l 链接 t 标签）；上方留白（块与块之间）
  sp?: string[][];
  gap?: number;
  // 待办在笔记渲染结果里的序号（文字相同的第几条），卡片点勾选时交给小窗里的插件去勾
  tq?: number;
}

// 卡片原生绘制开关（Obsidian 出结构、卡片自己画，见 NoteStruct）。真机验证通过前保持关闭，现有截图方案不受影响
export const NATIVE_CARD = true;

// 卡片按尺寸分工（1.5.0）：2×2 卡片自己显示文字；2×4 文字 + 插件代码块图；4×4 整篇画面。
// 非 Markdown 文件、WebDAV 远程库读不到原文：任何尺寸都用整篇画面。
export const TIER_TEXT = 'text';
export const TIER_MIXED = 'mixed';
export const TIER_FULL = 'full';
// 插件代码块图的渲染宽度（2×4 卡片正文宽度）
export const BLOCK_WIDTH = 330;

// 原生绘制的一项（卡片按坐标画；单位 vp，相对所在段的左上角；颜色已按当前深浅模式选好）
//   t 0 色块/边框 | 1 文字 | 2 图形（从图集图片里裁一块） | 3 复选框
export class PaintItem {
  t: number = 0;
  x: number = 0;
  y: number = 0;
  w: number = 0;
  h: number = 0;
  s?: string;
  z?: number;
  fw?: number;
  it?: boolean;
  dc?: string;
  mono?: boolean;
  c?: string;
  bg?: string;
  bc?: string;
  bw?: number[];
  bs?: string;
  r?: number;
  img?: string;
  iw?: number;
  ih?: number;
  ix?: number;
  iy?: number;
  on?: boolean;
  tq?: number;
  // 文字被父级裁掉一截：只画 w 这么宽，文字从 ox（负数 = 左边被裁）开始
  cl?: boolean;
  ox?: number;
}

// 卡片上下滚动的一段（段与段之间没有东西跨着，切开不影响画面）
export class PaintBand {
  h: number = 0;
  items: PaintItem[] = [];
}

// 卡片里最多画多高（vp），再往下提示点开看全文
const PAINT_MAX_H = 2600;

class TileData {
  tiles: CardTile[] = [];
  images: Record<string, number> = {};
}

export class WidgetStore {
  static connectionMatches(filesDir: string, config: WidgetConfig): boolean {
    return !config.remote || WebDavSettings.matches(filesDir, config.vault, config.webDavFingerprint);
  }

  static runtimeMatches(filesDir: string, config: WidgetConfig): boolean {
    return !config.remote || WebDavSettings.runtimeMatches(filesDir, config.vault, config.webDavFingerprint);
  }

  static cacheVault(config: WidgetConfig): string {
    return config.remote ? WebDavSettings.cacheVault(config.vault, config.webDavFingerprint) : config.vault;
  }

  static sameVault(config: WidgetConfig, vault: string, fingerprint: string): boolean {
    return config.vault === vault && (config.remote ? fingerprint !== '' && config.webDavFingerprint === fingerprint : fingerprint === '');
  }

  static path(filesDir: string): string {
    return filesDir + '/widgets.json';
  }

  static loadAll(filesDir: string): Record<string, WidgetConfig> {
    const p = WidgetStore.path(filesDir);
    try {
      if (!fs.accessSync(p)) { return {}; }
      const data = JSON.parse(fs.readTextSync(p)) as Record<string, WidgetConfig>;
      return data !== null && typeof data === 'object' ? data : {};
    } catch (e) {
      return {};
    }
  }

  private static saveAll(filesDir: string, all: Record<string, WidgetConfig>): void {
    const p = WidgetStore.path(filesDir);
    const tmp = p + '.tmp';
    const file = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try { fs.writeSync(file.fd, JSON.stringify(all)); } finally { fs.closeSync(file); }
    fs.renameSync(tmp, p);
  }

  // ── 卡片 ↻ 走哪条路 ──
  // 后台有常驻的 Obsidian：卡片 call 静默刷新；没有（进程被清掉、刚装完、从没开过小窗）：卡片直接打开小窗刷新。
  // 卡片扩展在单独的进程里看不到 Obsidian，也收不到「卡片可见」通知（仅系统应用），进程被清掉时也没有回调：
  // 只能在小窗的 Obsidian 就绪时设回静默刷新；后台 call 发现没有 Obsidian 时设成打开小窗（见 WidgetBgAbility）。
  static warmFile(filesDir: string): string {
    return filesDir + '/obsidian-warm.json';
  }

  // App 进程：小窗的 Obsidian 就绪了 / 没了
  static markWarm(filesDir: string, vault: string, fingerprint: string = ''): void {
    try {
      const f = fs.openSync(WidgetStore.warmFile(filesDir), fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { fs.writeSync(f.fd, JSON.stringify({ pid: process.pid, vault: vault, fingerprint: fingerprint })); } finally { fs.closeSync(f); }
    } catch (e) { /* 写不了：卡片按冷的处理（打开小窗），不影响刷新 */ }
    WidgetStore.setCold(filesDir, vault, false, fingerprint);
  }

  static clearWarm(filesDir: string): void {
    try { fs.unlinkSync(WidgetStore.warmFile(filesDir)); } catch (e) { /* 没有 */ }
  }

  // 设这个库所有「查看笔记」卡片的 ↻ 走哪条路
  static setCold(filesDir: string, vault: string, cold: boolean, fingerprint: string = ''): void {
    const all = WidgetStore.loadAll(filesDir);
    for (const id of Object.keys(all)) {
      const c = WidgetStore.normalize(all[id]);
      if (c.kind !== 'NoteCard' || !WidgetStore.sameVault(c, vault, fingerprint)) { continue; }
      const data: Record<string, Object> = {};
      data['rcold'] = cold;
      formProvider.updateForm(id, formBindingData.createFormBindingData(data)).catch(() => {});
    }
  }

  // 这个库的常驻 Obsidian 还在吗（标记里的进程还活着）
  static async isWarm(filesDir: string, vault: string, fingerprint: string = ''): Promise<boolean> {
    let pid = -1;
    try {
      const m = JSON.parse(fs.readTextSync(WidgetStore.warmFile(filesDir))) as Record<string, Object>;
      if (m['vault'] !== vault || (m['fingerprint'] ?? '') !== fingerprint) { return false; }
      pid = Number(m['pid'] ?? -1);
    } catch (e) {
      return false;
    }
    try {
      const list = await appManager.getRunningProcessInformation();
      return list.some((p: appManager.ProcessInformation) => p.pid === pid);
    } catch (e) {
      return false;
    }
  }

  // 卡片扩展：按常驻 Obsidian 在不在设卡片的 rcold（装完新包 / 卡片出现在桌面 / 定时刷新时）
  static async syncCold(filesDir: string, formIds: string[]): Promise<void> {
    const all = WidgetStore.loadAll(filesDir);
    for (const id of formIds) {
      const raw = all[id];
      if (raw === undefined) { continue; }
      const c = WidgetStore.normalize(raw);
      if (c.kind !== 'NoteCard') { continue; }
      const data: Record<string, Object> = {};
      data['rcold'] = !WidgetStore.connectionMatches(filesDir, c) || !(await WidgetStore.isWarm(filesDir, c.vault, c.webDavFingerprint));
      hilog.info(0x0000, 'VtWidget', 'syncCold %{public}s cold=%{public}s', id, String(data['rcold']));
      formProvider.updateForm(id, formBindingData.createFormBindingData(data)).catch((e: Error) => {
        hilog.warn(0x0000, 'VtWidget', 'syncCold update failed %{public}s', JSON.stringify(e));
      });
    }
  }

  static get(filesDir: string, formId: string): WidgetConfig | undefined {
    const all = WidgetStore.loadAll(filesDir);
    const raw = all[formId];
    if (raw === undefined || raw === null) { return undefined; }
    return WidgetStore.normalize(raw);
  }

  static normalize(raw: WidgetConfig): WidgetConfig {
    const c = new WidgetConfig();
    c.kind = typeof raw.kind === 'string' ? raw.kind : '';
    c.vault = typeof raw.vault === 'string' ? raw.vault : '';
    c.vaultPath = typeof raw.vaultPath === 'string' ? raw.vaultPath : '';
    c.file = typeof raw.file === 'string' ? raw.file : '';
    c.query = typeof raw.query === 'string' ? raw.query : '';
    c.unique = raw.unique === true;
    c.newTab = raw.newTab === true;
    c.edit = raw.edit === true;
    c.remote = raw.remote === true;
    c.webDavFingerprint = c.remote && typeof raw.webDavFingerprint === 'string' &&
      WebDavSettings.validFingerprint(raw.webDavFingerprint) ? raw.webDavFingerprint : '';
    c.dim = typeof raw.dim === 'number' ? raw.dim : 0;
    c.text = raw.text === true;
    c.template = typeof raw.template === 'string' ? raw.template : '';
    c.pattern = typeof raw.pattern === 'string' ? raw.pattern : '';
    c.cmd = typeof raw.cmd === 'string' ? raw.cmd : '';
    c.cmdName = typeof raw.cmdName === 'string' ? raw.cmdName : '';
    c.quickCustom = raw.quickCustom === true;
    c.quickPath = typeof raw.quickPath === 'string' ? raw.quickPath : '';
    c.quickHeading = typeof raw.quickHeading === 'string' ? raw.quickHeading : '';
    c.quickLabel = typeof raw.quickLabel === 'string' ? raw.quickLabel : '';
    if (c.pattern !== '' && c.kind === WIDGET_NOTE) { c.file = WidgetStore.resolvePattern(c.pattern, c.vault, Date.now()); }
    return c;
  }

  // 带变量的路径 → 某一时刻对应的笔记路径（'' = 写法不对）
  static resolvePattern(pattern: string, vault: string, at: number): string {
    const r = CapturePathTemplate.expand(pattern, CapturePathTemplate.makeValues(at, '', '', vault));
    return r.valid ? r.path : '';
  }

  // 检查带变量的路径：'' = 可以用；否则是原因
  static checkPattern(pattern: string): string {
    const p = pattern.trim();
    const vars = p.match(/\{\{[^}]*\}\}/g) ?? [];
    for (const v of vars) {
      if (CARD_VARIABLES.indexOf(v) < 0) { return '卡片不支持变量 ' + v; }
    }
    const r = CapturePathTemplate.expand(p.toLowerCase().endsWith('.md') ? p : p + '.md',
      CapturePathTemplate.makeValues(Date.now(), '', '', 'x'));
    return r.valid ? '' : r.error;
  }

  // 带变量的笔记：今天对应的文件在不在（本地库直接看；WebDAV 库看最近一次向服务器问的结果，没问过当作在）
  static patternFileExists(filesDir: string, config: WidgetConfig): boolean {
    if (config.pattern === '' || config.file === '') { return true; }
    if (config.remote) { return WidgetStore.connectionMatches(filesDir, config) &&
      RemoteText.existsCached(filesDir, WidgetStore.cacheVault(config), config.file) !== false; }
    try { return fs.accessSync(config.vaultPath + '/' + config.file); } catch (e) { return true; }
  }

  static set(filesDir: string, formId: string, config: WidgetConfig): void {
    const all = WidgetStore.loadAll(filesDir);
    all[formId] = config;
    WidgetStore.saveAll(filesDir, all);
  }

  // 新加卡片：只记种类，已有配置（系统重建同一 formId）不覆盖
  static register(filesDir: string, formId: string, kind: string, dim: number = 0): WidgetConfig {
    const existing = WidgetStore.get(filesDir, formId);
    if (existing !== undefined) {
      if (dim > 0 && existing.dim !== dim) {
        existing.dim = dim;
        try { WidgetStore.set(filesDir, formId, existing); } catch (e) { /* 下次再记 */ }
      }
      return existing;
    }
    const c = new WidgetConfig();
    c.kind = kind;
    c.dim = dim;
    try { WidgetStore.set(filesDir, formId, c); } catch (e) { /* 写失败也能先显示，点击时按种类兜底 */ }
    return c;
  }

  static remove(filesDir: string, formId: string): void {
    const all = WidgetStore.loadAll(filesDir);
    if (all[formId] === undefined) { return; }
    // ArkTS 不允许 delete：重建一份不含该卡片的表
    const next: Record<string, WidgetConfig> = {};
    for (const key of Object.keys(all)) {
      if (key !== formId) { next[key] = all[key]; }
    }
    try { WidgetStore.saveAll(filesDir, next); } catch (e) { /* 忽略 */ }
  }

  // 卡片点击 → 主界面要执行的请求。指定了库 = 切到该本地库；否则 current = 在当前打开的库里执行。
  // vip：会员才带上 Templater 模板（日记 / 新建笔记的模板是会员功能；到期后照 Obsidian 自己的方式）
  static requestFor(config: WidgetConfig, now: number, vip: boolean = false): OpenRequest | undefined {
    if (!vip && (config.remote || config.kind === WIDGET_NOTE)) { return undefined; }
    if (config.remote && !WebDavSettings.validFingerprint(config.webDavFingerprint)) { return undefined; }
    let act = '';
    if (config.kind === WIDGET_NOTE) {
      if (config.file === '' || config.vault === '') { return undefined; }
      act = 'open';
    } else if (config.kind === WIDGET_DAILY) {
      act = 'daily';
    } else if (config.kind === WIDGET_NEW) {
      act = config.unique ? 'unique' : 'new';
    } else if (config.kind === WIDGET_SEARCH) {
      act = 'search';
    } else if (config.kind === WIDGET_COMMAND) {
      // 会员功能；没设命令时卡片自己去设置页
      if (!vip || config.cmd === '') { return undefined; }
      act = 'command';
    } else {
      return undefined;
    }
    // 远程库走「用 Vitreus 打开」的 WebDAV 通道（挂载 id 由启动流程解析）
    const request: OpenRequest = {
      kind: config.remote ? 'webdav' : (config.vault !== '' ? 'local' : 'current'),
      vault: config.vault,
      file: config.file,
      at: now,
      act: act,
      query: config.kind === WIDGET_COMMAND ? config.cmd : config.query,
      pane: config.newTab ? 'tab' : '',
      tpl: vip && (config.kind === WIDGET_DAILY || config.kind === WIDGET_NEW) ? config.template : ''
    };
    if (config.remote) { request.webDavFingerprint = config.webDavFingerprint; }
    return request;
  }

  // ── 卡片显示数据 ──

  static fileTitle(file: string): string {
    const name = file.substring(file.lastIndexOf('/') + 1);
    const dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  // 卡片副标题：库名（跟随当前库时不写）+ 选项
  static subtitle(config: WidgetConfig): string {
    const parts: string[] = [];
    if (config.kind === WIDGET_SEARCH && config.query !== '') { parts.push(config.query); }
    if (config.kind === WIDGET_NEW && config.unique) { parts.push('唯一笔记'); }
    if (config.vault !== '') { parts.push(config.vault); }
    return parts.join(' · ');
  }

  // 当前系统深浅模式（卡片扩展、界面进程各自按自己的 Configuration 设置）：原生绘制按它选颜色
  static dark: boolean = false;

  // 原生绘制的卡片宽度（vp）：Obsidian 按这个宽度（换算成正文字号）排版，卡片 1:1 画
  // ConfigurationConstant.ColorMode：0 深色，1 浅色。返回是否有变化
  static setColorMode(mode: number | undefined): boolean {
    const dark = mode === 0;
    const changed = dark !== WidgetStore.dark;
    WidgetStore.dark = dark;
    return changed;
  }

  static paintWidth(config: WidgetConfig): number {
    return config.dim === 2 ? 156 : 324;
  }

  static paintWidthsFor(filesDir: string, vault: string, file: string, fingerprint: string = ''): number[] {
    const out: number[] = [];
    for (const c of WidgetStore.cardsFor(filesDir, vault, file, fingerprint)) {
      const w = WidgetStore.paintWidth(c);
      if (out.indexOf(w) < 0) { out.push(w); }
    }
    return out;
  }

  // 截图宽度（CSS 像素）：比卡片内容区宽约三成，缩放后字号接近卡片原来的 12vp
  // 整篇画面统一一种宽度（小窗里截的就是这个宽度左右；小卡片缩小显示）
  static shotWidth(config: WidgetConfig): number {
    return 420;
  }

  static tier(config: WidgetConfig): string {
    const md = config.file.toLowerCase().endsWith('.md') && !config.remote;
    if (!md) { return TIER_FULL; }
    if (config.dim === 2) { return TIER_TEXT; }
    if (config.dim === 3) { return TIER_MIXED; }
    return TIER_FULL;
  }

  // 显示这篇的卡片里，要不要整篇画面 / 插件代码块图
  static needsFull(filesDir: string, vault: string, file: string, fingerprint: string = ''): boolean {
    return WidgetStore.cardsFor(filesDir, vault, file, fingerprint).some((c: WidgetConfig) => WidgetStore.tier(c) === TIER_FULL);
  }

  static needsBlocks(filesDir: string, vault: string, file: string, fingerprint: string = ''): boolean {
    return WidgetStore.cardsFor(filesDir, vault, file, fingerprint).some((c: WidgetConfig) => WidgetStore.tier(c) === TIER_MIXED);
  }

  static cardsFor(filesDir: string, vault: string, file: string, fingerprint: string = ''): WidgetConfig[] {
    const all = WidgetStore.loadAll(filesDir);
    const out: WidgetConfig[] = [];
    for (const id of Object.keys(all)) {
      const c = WidgetStore.normalize(all[id]);
      if (c.kind === WIDGET_NOTE && WidgetStore.sameVault(c, vault, fingerprint) && c.file === file) { out.push(c); }
    }
    return out;
  }

  // 这个库里显示这篇笔记的卡片要哪些宽度的截图
  static widthsFor(filesDir: string, vault: string, file: string, fingerprint: string = ''): number[] {
    const all = WidgetStore.loadAll(filesDir);
    const out: number[] = [];
    for (const id of Object.keys(all)) {
      const c = WidgetStore.normalize(all[id]);
      if (c.kind === WIDGET_NOTE && WidgetStore.sameVault(c, vault, fingerprint) && c.file === file) {
        const w = WidgetStore.shotWidth(c);
        if (out.indexOf(w) < 0) { out.push(w); }
      }
    }
    return out;
  }

  // fds：截图文件打开后的描述符，由调用方在 updateForm 完成后关闭；不传则不带图片（只出文字状态）
  static bindingFor(filesDir: string, formId: string, config: WidgetConfig,
    fds?: number[]): formBindingData.FormBindingData {
    const data: Record<string, Object> = {};
    data['formId'] = formId;
    data['kind'] = config.kind;
    if (!WidgetStore.connectionMatches(filesDir, config)) {
      data['sub'] = WebDavSettings.REBIND_MESSAGE;
      data['ready'] = false;
      if (config.kind === WIDGET_COMMAND) { data['label'] = '自定义命令'; }
      if (config.kind === WIDGET_NOTE) {
        data['title'] = '显示卡片';
        data['state'] = 'rebind';
        data['vip'] = false;
        data['rcold'] = true;
        data['rvis'] = false;
        data['bands'] = [] as PaintBand[];
        data['tiles'] = [] as CardTile[];
        data['lines'] = [] as CardLine[];
      }
      return formBindingData.createFormBindingData(data);
    }
    if (config.kind === WIDGET_QUICK) {
      const vip = WidgetStore.vipActive(filesDir);
      const legacy = vip && !config.quickCustom ? CapturePathSettings.loadFromDir(filesDir) : undefined;
      const path = vip ? (legacy?.quickNotePath ?? config.quickPath) : '';
      const heading = vip ? (legacy?.quickNoteHeading ?? config.quickHeading) : '';
      data['quickLabel'] = config.quickCustom && vip ? config.quickLabel : '';
      // 保留变量原样。标题、日期等只能在实际保存时解析。
      const destination = path || 'Inbox.md';
      const section = CapturePathTemplate.parseHeadingLine(heading);
      data['quickTarget'] = section.valid ? destination + ' · ' + section.text : destination;
    }
    data['sub'] = WidgetStore.subtitle(config);
    // 会员：点卡片弹出小窗（真的 Obsidian）；非会员：点卡片打开 App
    data['vip'] = config.kind === WIDGET_NOTE && WidgetStore.vipActive(filesDir);
    if (config.kind === WIDGET_NOTE) {
      WidgetStore.fillNote(filesDir, data, config, fds);
    }
    if (config.kind === WIDGET_COMMAND) {
      // ready = 会员且设好了命令：点一下执行；否则点了去设置页
      data['ready'] = config.cmd !== '' && WidgetStore.vipActive(filesDir);
      // 「插件名: 命令名」：卡片窄，命令名放大字，插件名放小字
      const sep = config.cmdName.indexOf(': ');
      const name = sep > 0 ? config.cmdName.substring(sep + 2) : config.cmdName;
      const plugin = sep > 0 ? config.cmdName.substring(0, sep) : '';
      data['label'] = name !== '' ? name : '自定义命令';
      data['sub'] = config.cmd === '' ? '点击设置命令' :
        (WidgetStore.vipActive(filesDir) ? [plugin, config.vault].filter((x: string) => x !== '').join(' · ') : '会员功能');
    }
    return formBindingData.createFormBindingData(data);
  }

  // 卡片显示什么（state）：
  //   empty   还没选笔记               img    Obsidian 渲染的截图（会员）
  //   ok      直接读 Markdown 的文字（非会员本地库，或会员还没截过图的本地 Markdown）
  //   noshot  会员、远程库/非 Markdown、还没截过图 → 提示点 ↻
  //   remote  非会员、远程库            view   非会员、非 Markdown
  //   missing 本地文件读不到
  private static fillNote(filesDir: string, data: Record<string, Object>, config: WidgetConfig, fds?: number[]): void {
    const vip = WidgetStore.vipActive(filesDir);
    if (!vip) {
      data['state'] = 'locked';
      data['title'] = '显示卡片';
      data['sub'] = '';
      data['tiles'] = [] as CardTile[];
      data['lines'] = [] as CardLine[];
      return;
    }
    if (config.file === '' || (config.vaultPath === '' && !config.remote)) {
      data['state'] = 'empty';
      data['title'] = '显示卡片';
      data['lines'] = [] as CardLine[];
      return;
    }
    data['title'] = WidgetStore.fileTitle(config.file);
    data['tiles'] = [] as CardTile[];
    data['lines'] = [] as CardLine[];
    // Obsidian 渲染的截图（会员功能）：画面与 Obsidian 里完全一致
    const tier = WidgetStore.tier(config);
    // 带变量的笔记（如 {{今天}}）：过了零点新的一天的文件还没建 → 显示「未创建文件」
    if (!WidgetStore.patternFileExists(filesDir, config)) {
      data['state'] = 'nofile';
      data['sub'] = WidgetStore.subtitle(config);
      return;
    }
    // 会员选了轻量文字卡片（本地 Markdown）：直接读文件，不走 Obsidian
    if (WidgetStore.isTextCard(config)) {
      WidgetStore.fillText(filesDir, data, config);
      return;
    }
    // 原生绘制（优先于旧截图）：有 Obsidian 出的结构就用它（插件结果、嵌入、图形块的图都在）。
    // 比文件旧也照样画（标「待更新」），不退回截图；WebDAV 库读不到修改时间，按最近一次取的显示
    if (NATIVE_CARD && vip) {
      const st = NoteStruct.load(filesDir, WidgetStore.cacheVault(config), config.file, WidgetStore.paintWidth(config));
      if (st !== undefined) {
        let stale = false;
        if (!config.remote) {
          try { stale = fs.statSync(config.vaultPath + '/' + config.file).mtime * 1000 > st.at + 3000; } catch (e) { stale = false; }
        }
        data['state'] = 'paint';
        data['pbg'] = st.bg[WidgetStore.dark ? 1 : 0] ?? '#FFFFFFFF';
        data['bands'] = WidgetStore.paintBands(filesDir, st, fds, data);
        data['rvis'] = NoteStruct.needsForeground(filesDir);
        data['sub'] = [WidgetStore.subtitle(config), WidgetStore.clock(st.at) + (stale ? ' · 待更新' : '')]
          .filter((x: string) => x !== '').join(' · ');
        return;
      }
    }
    const width = WidgetStore.shotWidth(config);
    // 原生绘制下不再拿旧截图兜底（会显示过时的、和 Obsidian 不一致的画面）：还没取到就提示点开
    const full = vip && tier === TIER_FULL && !NATIVE_CARD;
    const light = full ? WidgetSnapshot.shot(filesDir, WidgetStore.cacheVault(config), config.file, width, 'light') : undefined;
    const dark = full ? WidgetSnapshot.shot(filesDir, WidgetStore.cacheVault(config), config.file, width, 'dark') : undefined;
    // 只有一套时两种模式都用它
    const shot = light ?? dark;
    if (shot !== undefined && fds !== undefined) {
      let stale = false;
      if (!config.remote) {
        try { stale = fs.statSync(config.vaultPath + '/' + config.file).mtime * 1000 > shot.at + 5000; } catch (e) { stale = false; }
      }
      const tiles = WidgetStore.tilesFor(filesDir, shot, dark ?? shot, fds);
      if (tiles !== undefined) {
        data['state'] = 'img';
        data['tiles'] = tiles.tiles;
        data['formImages'] = tiles.images;
        data['sub'] = [WidgetStore.subtitle(config), WidgetStore.clock(shot.at) + (stale ? ' · 待刷新' : '')]
          .filter((s: string) => s !== '').join(' · ');
        return;
      }
    }
    if (config.remote || !config.file.toLowerCase().endsWith('.md')) {
      // 远程库读不到 / 非 Markdown 只能由 Obsidian 渲染：等截图（点 ↻ 或打开 Vitreus）
      data['state'] = vip ? 'noshot' : (config.remote ? 'remote' : 'view');
      return;
    }
    try {
      const text = WidgetStore.readNote(config.vaultPath + '/' + config.file);
      data['state'] = 'ok';
      const lines = WidgetStore.toLines(text, WidgetStore.pluginLangs(filesDir));
      data['lines'] = vip && tier === TIER_MIXED && fds !== undefined && !NATIVE_CARD ?
        WidgetStore.withBlocks(filesDir, config, lines, fds, data) : lines.filter((l: CardLine) => l.k !== 'blk');
    } catch (e) {
      // 读不到（文件被删/改名，或本进程暂未拿到自定义位置的授权）：不清空旧内容，只提示
      data['state'] = 'missing';
    }
  }

  // 这张卡片是不是轻量文字卡片（会员自选；只限 Markdown。本地库直接读文件，WebDAV 库从服务器取，见 RemoteText）
  static isTextCard(config: WidgetConfig): boolean {
    return config.kind === WIDGET_NOTE && config.text && config.file.toLowerCase().endsWith('.md');
  }

  // 轻量文字卡片：直接读 Markdown 显示文字（插件代码块不显示）
  private static fillText(filesDir: string, data: Record<string, Object>, config: WidgetConfig): void {
    if (config.remote) {
      // WebDAV：显示最近一次从服务器取到的内容；取失败时标出来，内容保留
      const m = RemoteText.meta(filesDir, WidgetStore.cacheVault(config), config.file);
      const path = RemoteText.bodyPath(filesDir, WidgetStore.cacheVault(config), config.file);
      if (m.err === 'missing') { data['state'] = 'missing'; return; }
      if (!fs.accessSync(path)) {
        data['state'] = 'ok';
        data['lines'] = [] as CardLine[];
        data['sub'] = [WidgetStore.subtitle(config), m.err === '' ? '正在获取…' : (m.err === 'auth' ? 'WebDAV 账号无法访问' : '没联网，点 ↻ 重试')]
          .filter((x: string) => x !== '').join(' · ');
        return;
      }
      try {
        const lines = WidgetStore.toLines(WidgetStore.readNote(path), WidgetStore.pluginLangs(filesDir));
        data['state'] = 'ok';
        data['lines'] = lines.filter((l: CardLine) => l.k !== 'blk');
        const when = m.at > 0 ? WidgetStore.clock(m.at) : '';
        const status = m.err === '' ? when : (m.err === 'auth' ? 'WebDAV 账号无法访问' : '离线 · 上次 ' + when);
        data['sub'] = [WidgetStore.subtitle(config), status].filter((x: string) => x !== '').join(' · ');
      } catch (e) {
        data['state'] = 'missing';
      }
      return;
    }
    try {
      const text = WidgetStore.readNote(config.vaultPath + '/' + config.file);
      data['state'] = 'ok';
      const lines = WidgetStore.toLines(text, WidgetStore.pluginLangs(filesDir));
      data['lines'] = lines.filter((l: CardLine) => l.k !== 'blk');
    } catch (e) {
      data['state'] = 'missing';
    }
  }

  // 绘制数据 → 卡片的段。坐标乘 k 变成 vp；颜色按当前深浅模式选；图集页打开成卡片图片
  static paintBands(filesDir: string, st: NoteStructData, fds: number[] | undefined, data: Record<string, Object>): PaintBand[] {
    const k = st.k > 0 ? st.k : 1;
    const dk = WidgetStore.dark ? 1 : 0;
    const color = (i: number | string | undefined): string => {
      const n = Number(i ?? -1);
      if (n < 0 || n >= st.st.length) { return ''; }
      const c = st.st[n].c ?? ['', ''];
      return c[dk] ?? c[0] ?? '';
    };
    const style = (i: number | string | undefined): PaintStyle | undefined => {
      const n = Number(i ?? -1);
      return n >= 0 && n < st.st.length ? st.st[n] : undefined;
    };
    // 图集页 → memory:// 图片
    const pages: string[] = [];
    const opened: number[] = [];
    const images = new TileData();
    if (fds !== undefined) {
      for (const name of st.pages) {
        let src = '';
        if (name !== '') {
          try { src = WidgetStore.openImage(NoteStruct.dir(filesDir), name, opened, images); } catch (e) { src = ''; }
        }
        pages.push(src);
      }
      for (const fd of opened) { fds.push(fd); }
      if (Object.keys(images.images).length > 0) { data['formImages'] = images.images; }
    }
    const items: PaintItem[] = [];
    const seenTask: Map<string, number> = new Map<string, number>();
    for (const o of st.o) {
      const it = new PaintItem();
      it.t = Number(o[0]);
      it.x = Number(o[1]) * k;
      it.y = Number(o[2]) * k;
      it.w = Number(o[3]) * k;
      it.h = Number(o[4]) * k;
      if (it.y > PAINT_MAX_H) { continue; }
      if (it.t === 0 || it.t === 3) {
        const bg = color(o[5]);
        if (bg !== '') { it.bg = bg; }
        const bs = style(o[6]);
        const bc = color(o[6]);
        if (bs !== undefined && bc !== '') {
          it.bc = bc;
          it.bw = (bs.bw ?? [1, 1, 1, 1]).map((v: number) => v > 0 ? Math.max(0.5, v * k) : 0);
          if (bs.bs !== undefined) { it.bs = bs.bs; }
        }
        it.r = Number(o[7] ?? 0) * k;
        if (it.t === 3) {
          it.on = Number(o[8]) === 1;
          it.s = String(o[9] ?? '');
          it.c = color(o[10]);
          it.tq = Number(o[11] ?? (seenTask.get(it.s) ?? 0));
          seenTask.set(it.s, it.tq + 1);
          if (it.bg === undefined && it.bc === undefined) { it.bc = '#99888888'; it.bw = [1, 1, 1, 1]; }
        } else if (it.bg === undefined && it.bc === undefined) {
          continue;
        }
      } else if (it.t === 1) {
        const ts = style(o[6]);
        it.s = String(o[5] ?? '');
        it.c = color(o[6]);
        if (ts === undefined || it.c === '' || it.s === '') { continue; }
        it.z = Math.max(5, (ts.z ?? 16) * k);
        it.fw = ts.w ?? 400;
        if (ts.i === 1) { it.it = true; }
        if (ts.d !== undefined) { it.dc = ts.d; }
        if (ts.f === 1) { it.mono = true; }
        if (Number(o[7] ?? 0) === 1) { it.cl = true; it.ox = Number(o[8] ?? 0) * k; }
      } else if (it.t === 2) {
        const dark = WidgetStore.dark && o.length > 12;
        const page = Number(dark ? o[10] : o[5]);
        const src = pages[page] ?? '';
        const size = st.pw[page];
        const aw = Number(o[8]);
        const ah = Number(o[9]);
        if (src === '' || size === undefined || aw <= 0 || ah <= 0) { continue; }
        const sx = it.w / aw;
        const sy = it.h / ah;
        it.img = src;
        it.iw = size[0] * sx;
        it.ih = size[1] * sy;
        it.ix = Number(dark ? o[11] : o[6]) * sx;
        it.iy = Number(dark ? o[12] : o[7]) * sy;
      } else {
        continue;
      }
      items.push(it);
    }
    // 内容比卡片宽（宽表格、Base 视图）：卡片可以左右滑；0 = 不用
    let right = 0;
    for (const it of items) { right = Math.max(right, it.x + it.w); }
    data['pcw'] = right > st.cw + 4 ? Math.ceil(right + 8) : 0;
    // 按上沿排好，切成互不跨越的段（一段里的东西上下有重叠的都在一起：框和框里的字、并排的图）
    items.sort((a: PaintItem, b: PaintItem) => a.y - b.y);
    const bands: PaintBand[] = [];
    let cur: PaintBand | undefined = undefined;
    let top = 0;
    let bottom = 0;
    for (const it of items) {
      if (cur === undefined || (it.y >= bottom - 0.5 && bottom - top >= 24)) {
        if (cur !== undefined) { cur.h = bottom - top; }
        const start = cur === undefined ? 0 : bottom;
        cur = new PaintBand();
        bands.push(cur);
        top = start;
        bottom = Math.max(start, it.y + it.h);
      }
      const band: PaintBand = cur;
      it.y -= top;
      band.items.push(it);
      bottom = Math.max(bottom, top + it.y + it.h);
    }
    if (cur !== undefined) { cur.h = bottom - top + 8; }
    return bands;
  }

  // 2×4：把插件代码块的位置换成 Obsidian 渲染的图（按文中顺序对应；语言对不上或还没截到的就去掉）
  private static withBlocks(filesDir: string, config: WidgetConfig, lines: CardLine[], fds: number[],
    data: Record<string, Object>): CardLine[] {
    const light = WidgetSnapshot.blocks(filesDir, WidgetStore.cacheVault(config), config.file, BLOCK_WIDTH, 'light');
    const dark = WidgetSnapshot.blocks(filesDir, WidgetStore.cacheVault(config), config.file, BLOCK_WIDTH, 'dark');
    const set = light ?? dark;
    const darkSet = dark ?? set;
    const out: CardLine[] = [];
    const dir = WidgetSnapshot.shotDir(filesDir);
    const opened: number[] = [];
    const images = new TileData();
    let index = 0;
    try {
      for (const line of lines) {
        if (line.k !== 'blk') { out.push(line); continue; }
        const item = set !== undefined ? set.items[index] : undefined;
        const itemDark = darkSet !== undefined ? darkSet.items[index] : undefined;
        index++;
        if (item === undefined || item.lang !== line.s) { continue; }
        for (let j = 0; j < item.files.length; j++) {
          const th = item.th[j] ?? 0;
          if (th <= 0) { break; }
          const img = new CardLine();
          img.k = 'img';
          img.img = WidgetStore.openImage(dir, item.files[j], opened, images);
          img.imgDark = itemDark !== undefined && itemDark.lang === item.lang && j < itemDark.files.length ?
            WidgetStore.openImage(dir, itemDark.files[j], opened, images) : img.img;
          img.ratio = item.w / th;
          out.push(img);
        }
      }
    } catch (e) {
      for (const fd of opened) { try { fs.closeSync(fd); } catch (err) { /* 已关 */ } }
      return lines.filter((l: CardLine) => l.k !== 'blk');
    }
    for (const fd of opened) { fds.push(fd); }
    if (Object.keys(images.images).length > 0) { data['formImages'] = images.images; }
    if (set !== undefined) { data['sub'] = WidgetStore.clock(set.at); }
    return out;
  }

  // 打开截图文件，生成卡片数据（每块一张图）
  private static tilesFor(filesDir: string, shot: NoteShot, darkShot: NoteShot, fds: number[]): TileData | undefined {
    const dir = WidgetSnapshot.shotDir(filesDir);
    const opened: number[] = [];
    const out = new TileData();
    try {
      for (let i = 0; i < shot.files.length; i++) {
        const th = shot.th[i] ?? 0;
        if (th <= 0) { break; }
        const tile = new CardTile();
        tile.img = WidgetStore.openImage(dir, shot.files[i], opened, out);
        // 深色那套块数可能差一两块（主题字体略有差异）：缺的用浅色这块补
        tile.imgDark = i < darkShot.files.length ? WidgetStore.openImage(dir, darkShot.files[i], opened, out) : tile.img;
        tile.ratio = shot.w / th;
        out.tiles.push(tile);
      }
    } catch (e) {
      for (const fd of opened) { try { fs.closeSync(fd); } catch (err) { /* 已关 */ } }
      return undefined;
    }
    for (const fd of opened) { fds.push(fd); }
    return out.tiles.length > 0 ? out : undefined;
  }

  private static openImage(dir: string, file: string, opened: number[], out: TileData): string {
    const name = 'vt' + file.replace(/[^A-Za-z0-9]/g, '');
    if (out.images[name] === undefined) {
      const f = fs.openSync(dir + '/' + file, fs.OpenMode.READ_ONLY);
      opened.push(f.fd);
      out.images[name] = f.fd;
    }
    return 'memory://' + name;
  }

  // 卡片进程里没有 VipService 的 AppStorage 状态：直接读同一份会员状态文件（判定规则与 VipService.isVip 一致）
  static vipActive(filesDir: string): boolean {
    try {
      const rec = JSON.parse(fs.readTextSync(filesDir + '/vip_state.json')) as Record<string, Object>;
      if (rec['perm'] === true) { return true; }
      const until = rec['until'];
      return typeof until === 'number' && until > Date.now();
    } catch (e) {
      return false;
    }
  }

  // 由插件渲染的代码块语言：只认主 App 运行时登记的（每个人装的插件不同，不写死任何插件）；
  // 还没登记时不隐藏任何代码块
  static pluginLangs(filesDir: string): string[] {
    try {
      const reg = JSON.parse(fs.readTextSync(WidgetSnapshot.registryPath(filesDir))) as Record<string, Object>;
      const blocks = reg['blocks'] as Record<string, Object> | undefined;
      if (blocks !== undefined && blocks !== null) { return Object.keys(blocks).map((l: string) => l.toLowerCase()); }
    } catch (e) {
      // 没有登记
    }
    return [];
  }

  static clock(at: number): string {
    const d = new Date(at);
    const now = new Date();
    const hm = (d.getHours() < 10 ? '0' : '') + d.getHours() + ':' + (d.getMinutes() < 10 ? '0' : '') + d.getMinutes();
    if (d.toDateString() === now.toDateString()) { return hm; }
    return (d.getMonth() + 1) + '/' + d.getDate() + ' ' + hm;
  }

  static readNote(path: string): string {
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      const size = Math.min(fs.statSync(file.fd).size, MAX_NOTE_BYTES);
      if (size <= 0) { return ''; }
      const buffer = new ArrayBuffer(size);
      const n = fs.readSync(file.fd, buffer, { offset: 0, length: size });
      const decoder = new util.TextDecoder('utf-8', { ignoreBOM: true });
      return decoder.decodeToString(new Uint8Array(buffer, 0, n), { stream: false });
    } finally {
      fs.closeSync(file);
    }
  }

  // Markdown → 卡片行：去掉 frontmatter、代码块围栏、注释，内联语法只留文字。
  // hideLangs：由插件渲染的代码块（dataview/tasks 等查询）直接读时只有查询语句，不显示
  static toLines(text: string, hideLangs: string[] = []): CardLine[] {
    const out: CardLine[] = [];
    let raw = text.replace(/\r\n?/g, '\n');
    if (raw.startsWith('---\n')) {
      const end = raw.indexOf('\n---', 4);
      if (end >= 0) {
        const after = raw.indexOf('\n', end + 4);
        raw = after >= 0 ? raw.substring(after + 1) : '';
      }
    }
    raw = raw.replace(/%%[\s\S]*?%%/g, '');
    let chars = 0;
    let inCode = false;
    let hideCode = false;
    let lastBlank = true;
    for (const src of raw.split('\n')) {
      if (out.length >= MAX_LINES || chars >= MAX_CHARS) { break; }
      const trimmed = src.trim();
      if (trimmed.startsWith('```') || trimmed.startsWith('~~~')) {
        inCode = !inCode;
        const lang = trimmed.substring(3).trim().split(/\s/)[0].toLowerCase();
        hideCode = inCode && hideLangs.indexOf(lang) >= 0;
        // 插件代码块的位置：2×4 卡片在这里放插件渲染的图，其他情况由调用方去掉
        if (hideCode) {
          const mark = new CardLine();
          mark.k = 'blk';
          mark.s = lang;
          out.push(mark);
          lastBlank = false;
        }
        continue;
      }
      if (inCode && hideCode) { continue; }
      const line = new CardLine();
      if (inCode) {
        line.k = 'p';
        line.s = src;
      } else if (trimmed === '') {
        // 连续空行只留一个，开头不留
        if (lastBlank) { continue; }
        lastBlank = true;
        line.k = 'gap';
        out.push(line);
        continue;
      } else {
        let m = trimmed.match(/^(#{1,6})\s+(.*)$/);
        if (m !== null) {
          line.k = 'h';
          line.s = WidgetStore.inline(m[2]);
        } else if ((m = trimmed.match(/^(?:[-*+]|\d+[.)])\s+\[(.)\]\s*(.*)$/)) !== null) {
          line.k = m[1] === 'x' || m[1] === 'X' ? 'done' : 'todo';
          if (line.k === 'todo' && m[1] !== ' ') { line.c = m[1]; }
          line.s = WidgetStore.inline(m[2]);
        } else if ((m = trimmed.match(/^([-*+]|\d+[.)])\s+(.*)$/)) !== null) {
          line.k = 'li';
          const indent = src.length - src.trimStart().length;
          const bullet = m[1].length > 1 || /\d/.test(m[1]) ? m[1] + ' ' : '• ';
          line.s = ' '.repeat(Math.min(indent, 8)) + bullet + WidgetStore.inline(m[2]);
        } else if (trimmed.startsWith('>')) {
          line.k = 'quote';
          line.s = WidgetStore.inline(trimmed.replace(/^(>\s?)+/, '').replace(/^\[![^\]]*\][+-]?\s*/, ''));
        } else if (/^([-*_]\s*){3,}$/.test(trimmed)) {
          line.k = 'gap';
        } else if (trimmed.startsWith('|')) {
          if (/^\|?[\s:|-]+\|?$/.test(trimmed)) { continue; }
          line.k = 'p';
          line.s = trimmed.replace(/^\||\|$/g, '').split('|').map((c: string) => WidgetStore.inline(c.trim())).join('  ');
        } else {
          line.k = 'p';
          line.s = WidgetStore.inline(trimmed);
        }
      }
      if (line.k !== 'gap' && line.s.trim() === '') { continue; }
      lastBlank = line.k === 'gap';
      chars += line.s.length;
      out.push(line);
    }
    while (out.length > 0 && out[out.length - 1].k === 'gap') { out.pop(); }
    return out;
  }

  static inline(s: string): string {
    return s
      .replace(/!\[\[[^\]]*\]\]/g, '')
      .replace(/!\[[^\]]*\]\([^)]*\)/g, '')
      .replace(/\[\[([^\]|]*)\|([^\]]*)\]\]/g, '$2')
      .replace(/\[\[([^\]#|]*)#?([^\]]*)\]\]/g, (_m: string, a: string, b: string) => a !== '' ? a : b)
      .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
      .replace(/(\*\*|__)(.+?)\1/g, '$2')
      .replace(/(\*|_)(\S.*?)\1/g, '$2')
      .replace(/~~(.+?)~~/g, '$1')
      .replace(/==(.+?)==/g, '$1')
      .replace(/`([^`]*)`/g, '$1')
      .replace(/<[^>]+>/g, '')
      .replace(/\s\^[A-Za-z0-9-]+$/, '');
  }

  // ── 主动刷新（界面进程调用：本进程已激活库位置授权，读得到文件） ──

  static update(filesDir: string, formId: string, config: WidgetConfig, reportFailure: boolean = false): Promise<void> {
    if (!WidgetStore.connectionMatches(filesDir, config)) { return WidgetStore.updateNow(filesDir, formId, config, reportFailure); }
    if (config.kind === WIDGET_NOTE && config.pattern !== '') {
      WidgetStore.scheduleMidnight(formId);
      WidgetStore.pruneDaily(filesDir);
      // 完整渲染的 WebDAV 卡片只查文件是否存在。文字卡片从 GET 的结果判断，无需再发 HEAD。
      if (config.remote && config.file !== '' && !WidgetStore.isTextCard(config) && WidgetStore.vipActive(filesDir)) {
        return RemoteText.checkExists(filesDir, config.vault, config.file, config.webDavFingerprint).catch(() => true)
          .then(() => WidgetStore.updateText(filesDir, formId, config, reportFailure));
      }
    }
    return WidgetStore.updateText(filesDir, formId, config, reportFailure);
  }

  // 带变量的卡片每天换一篇：一天最多一次，清掉没有卡片在用的旧结构（配置读不到或没有查看笔记卡片时不动）
  private static pruneDaily(filesDir: string): void {
    const mark = filesDir + '/widget-struct-pruned.txt';
    const today = new Date().toDateString();
    try { if (fs.accessSync(mark) && fs.readTextSync(mark) === today) { return; } } catch (e) { /* 没记过 */ }
    const all = WidgetStore.loadAll(filesDir);
    const keep: string[] = [];
    for (const id of Object.keys(all)) {
      const c = WidgetStore.normalize(all[id]);
      if (c.kind !== WIDGET_NOTE || c.file === '') { continue; }
      for (const w of WidgetStore.paintWidthsFor(filesDir, c.vault, c.file, c.webDavFingerprint)) {
         keep.push(NoteStruct.key(WidgetStore.cacheVault(c), c.file, w));
       }
    }
    if (keep.length === 0) { return; }
    const n = NoteStruct.prune(filesDir, keep);
    hilog.info(0x0000, 'VtWidget', 'pruned %{public}d old card structures (keep %{public}s)', n, keep.join(','));
    try {
      const f = fs.openSync(mark, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { fs.writeSync(f.fd, today); } finally { fs.closeSync(f); }
    } catch (e) { /* 明天再记 */ }
  }

  // 带变量的卡片：过了零点马上刷新一次（变量换成新的一天）。系统最少 5 分钟
  private static scheduleMidnight(formId: string): void {
    const now = new Date();
    const next = new Date(now.getFullYear(), now.getMonth(), now.getDate() + 1, 0, 0, 30);
    const minutes = Math.max(5, Math.ceil((next.getTime() - now.getTime()) / 60000));
    try {
      formProvider.setFormNextRefreshTime(formId, minutes).catch(() => {});
    } catch (e) { /* 不支持就靠 30 分钟定时刷新 */ }
  }

  private static updateText(filesDir: string, formId: string, config: WidgetConfig, reportFailure: boolean): Promise<void> {
    // WebDAV 库的文字卡片：先从服务器取这一篇（没变时服务器回 304，很快），再出卡片
    if (WidgetStore.isTextCard(config) && config.remote && WidgetStore.vipActive(filesDir)) {
      return RemoteText.fetch(filesDir, config.vault, config.file, config.pattern !== '', config.webDavFingerprint).catch(() => 'error')
        .then(() => WidgetStore.updateNow(filesDir, formId, config, reportFailure));
    }
    return WidgetStore.updateNow(filesDir, formId, config, reportFailure);
  }

  private static updateNow(filesDir: string, formId: string, config: WidgetConfig, reportFailure: boolean): Promise<void> {
    // A slower WebDAV refresh may finish after the user explicitly rebound the form.
    if (config.remote) {
      const current = WidgetStore.get(filesDir, formId);
      if (current === undefined || !current.remote || current.vault !== config.vault ||
        current.webDavFingerprint !== config.webDavFingerprint || current.file !== config.file) { return Promise.resolve(); }
    }
    const fds: number[] = [];
    let binding: formBindingData.FormBindingData;
    try { binding = WidgetStore.bindingFor(filesDir, formId, config, fds); }
    catch (e) {
      for (const fd of fds) { try { fs.closeSync(fd); } catch (err) { /* 已关 */ } }
      return reportFailure ? Promise.reject(e) : Promise.resolve();
    }
    return formProvider.updateForm(formId, binding).catch((e: BusinessError) => {
      // 卡片已被移除：顺手清掉配置
      if (e.code === 16501001) { WidgetStore.remove(filesDir, formId); }
      if (reportFailure) { throw new Error(e.message || '桌面卡片刷新失败'); }
    }).finally(() => {
      for (const fd of fds) { try { fs.closeSync(fd); } catch (err) { /* 已关 */ } }
    });
  }

  // 卡片进程访问自定义库位置前要先激活持久授权（默认位置不需要）
  private static async activateRoot(filesDir: string): Promise<void> {
    try {
      const rootConfig = filesDir + '/vault-root-config.json';
      if (fs.accessSync(rootConfig)) {
        const root = JSON.parse(fs.readTextSync(rootConfig)) as Record<string, Object>;
        const uri = root['uri'];
        if (typeof uri === 'string' && uri !== '') {
          const policy: fileShare.PolicyInfo = {
            uri: uri, operationMode: fileShare.OperationMode.READ_MODE
          };
          await fileShare.activatePermission([policy]);
        }
      }
    } catch (e) {
      // 激活失败：照样尝试读；读不到时卡片保留上次内容并提示
    }
  }

  // 卡片进程里刷新一张卡
  static async refreshFromExtension(filesDir: string, formId: string): Promise<void> {
    const config = WidgetStore.get(filesDir, formId);
    if (config === undefined || config.kind !== WIDGET_NOTE || config.file === '') { return; }
    await WidgetStore.activateRoot(filesDir);
    await WidgetStore.update(filesDir, formId, config);
  }

  static refreshWebDavCards(filesDir: string): void {
    const all = WidgetStore.loadAll(filesDir);
    for (const id of Object.keys(all)) {
      const config = WidgetStore.normalize(all[id]);
      if (config.remote) { WidgetStore.updateNow(filesDir, id, config, false); }
    }
  }

  // 刷新所有「查看笔记」卡片（App 退到后台时调，让桌面看到刚写的内容）
  static refreshNotes(filesDir: string, membershipChanged: boolean = false): void {
    const all = WidgetStore.loadAll(filesDir);
    for (const formId of Object.keys(all)) {
      const config = WidgetStore.normalize(all[formId]);
      if ((config.kind === WIDGET_NOTE && config.file !== '') ||
        (membershipChanged && ((config.kind === WIDGET_COMMAND && config.cmd !== '') || config.kind === WIDGET_QUICK))) {
        WidgetStore.update(filesDir, formId, config);
      }
    }
  }
}
