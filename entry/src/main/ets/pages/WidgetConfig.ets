import { KeyboardAvoidMode as ConfigKeyboardAvoidMode } from '@kit.ArkUI';
import { ShareNav } from '../common/ShareNav';
import { MiniWeb } from '../common/MiniWeb';
import common from '@ohos.app.ability.common';
import { fileIo as fs } from '@kit.CoreFileKit';
import { QuickCapture } from '../common/QuickCapture';
import { NoteStruct } from '../common/NoteStruct';
import { WidgetStore, NATIVE_CARD, WidgetConfig, WIDGET_NOTE, WIDGET_DAILY, WIDGET_NEW, WIDGET_SEARCH, TIER_TEXT, TIER_MIXED, BLOCK_WIDTH, CardLine, CARD_VARIABLES, WIDGET_COMMAND, WIDGET_QUICK } from '../common/WidgetStore';
import { CommandCache, ObsidianCommand, LIST_COMMANDS_JS } from '../common/CommandCache';
import { GlassCard } from '../components/GlassCard';
import { Theme } from '../common/Theme';
import { hapticLight } from '../common/Haptics';
import { WidgetSnapshot } from '../common/WidgetSnapshot';
import { CaptureNode } from '../common/CaptureNode';
import { WebDavConfig, WebDavSettings } from '../common/WebDavSettings';
import { VipService } from '../common/VipService';
import { CapturePathSettings } from '../common/CapturePathSettings';
import { CapturePathTemplate } from '../common/CapturePathTemplate';
import { TemplaterCapture } from '../common/TemplaterCapture';
import { ObsidianSession } from '../common/ObsidianSession';
import { http } from '@kit.NetworkKit';
import { ensurePermissions, LOCATION_PERMISSIONS } from '../common/AppPermissions';


// 桌面卡片配置页（ShareAbility 宿主，透明浮层，1.5.0）。
// 入口：桌面长按卡片 →「编辑」，或点了还没选笔记的「查看笔记」卡片。
// 查看笔记：选库 → 选笔记（可搜索）；日记/新建/搜索：选库（默认跟随当前库）+ 选项。
// 库列表：本地库 + 本地服务里挂载的 WebDAV 库（远程库的笔记由服务端列出，卡片内容只能来自 Obsidian 渲染的快照）。

const MAX_FILES = 3000;
const MAX_SHOWN = 200;

class VaultItem {
  // 选择用的唯一键：本地库 = 目录路径；远程库 = 'remote:' + 连接指纹
  key: string = '';
  name: string = '';
  path: string = '';
  remote: boolean = false;
  webDavFingerprint: string = '';
}

// 选项行：选中状态用 @Prop 传入（@Builder 的普通参数按值传，点了不会刷新，真机实测选不中）
@Component
struct ChoiceRow {
  @Prop label: string = '';
  @Prop tag: string = '';
  @Prop selected: boolean = false;
  onPick: () => void = () => {};

  build() {
    Row({ space: 10 }) {
      Text(this.selected ? '●' : '○')
        .fontSize(16)
        .fontColor(this.selected ? Theme.ACCENT : Theme.TEXT_TERTIARY)
      Column({ space: 2 }) {
        Text(this.label)
          .fontSize(Theme.FS_BODY)
          .fontColor(Theme.TEXT_PRIMARY)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.tag !== '') {
          Text(this.tag)
            .fontSize(Theme.FS_FOOT)
            .fontColor(Theme.TEXT_TERTIARY)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .backgroundColor(this.selected ? Theme.FIELD : '#00000000')
    .borderRadius(12)
    .onClick(() => { this.onPick(); })
  }
}

class NoteItem {
  path: string = '';
  title: string = '';
  folder: string = '';
  mtime: number = 0;
}

@Extend(TextInput)
function quickField() {
    .width('100%')
    .height(44)
    .fontSize(Theme.FS_BODY)
    .fontColor(Theme.TEXT_PRIMARY)
    .placeholderColor(Theme.TEXT_SECONDARY)
    .caretColor(Theme.ACCENT)
    .selectedBackgroundColor(Theme.ACCENT_DEEP)
    .backgroundColor(Theme.CARD_SOLID)
    .border({ width: 1, color: Theme.CONFIG_BORDER })
    .borderRadius(Theme.R_CONTROL)
}

@Entry
@Component
struct WidgetConfigPage {
  @State private phase: string = 'loading';
  @State private kind: string = '';
  @State private vaults: VaultItem[] = [];
  @State private vaultKey: string = '';
  @State private notes: NoteItem[] = [];
  @State private filter: string = '';
  @State private file: string = '';
  @State private query: string = '';
  @State private unique: boolean = false;
  @State private newTab: boolean = false;
  @State private editMode: boolean = false;
  // 会员：轻量文字卡片（直接读 Markdown）
  @State private textMode: boolean = false;
  // 日记 / 新建笔记（会员）：Templater 模板（库内路径）与可点选的模板列表（本地库才列得出）
  @State private template: string = '';
  // 查看笔记（会员）：用变量指定笔记（如 日记/{{今天}}.md），每天自动换成当天的文件
  // 命令卡片（会员）：选中的命令、这个库的命令列表、搜索词、列表来源的提示
  @State private cmd: string = '';
  @State private cmdName: string = '';
  @State private commands: ObsidianCommand[] = [];
  @State private cmdFilter: string = '';
  @State private cmdHint: string = '';
  private commandLoadSeq: number = 0;
  @State private quickPath: string = '';
  @State private quickVariablesOpen: boolean = false;
  private readonly quickVariables: string[] = ['今天', '年', '月', '日', '星期', '周几', '时间', '标题', '站点', '库名'];
  private readonly quickPathController: TextInputController = new TextInputController();
  private quickSelectionStart: number = -1;
  private quickSelectionEnd: number = -1;
  @State private quickHeading: string = '';
  @State private quickLabel: string = '';
  @State private quickError: string = '';
  @State private patternMode: boolean = false;
  @State private targetLocked: boolean = false;
  @State private pattern: string = '';
  @State private templates: string[] = [];
  @State private message: string = '';
  @State private hint: string = '正在读取笔记库…';
  @StorageLink('widgetConfigTick') @Watch('onTick') private tick: number = 0;
  private consumedTick: number = 0;
  private formId: string = '';
  private runSeq: number = 0;
  @State private savingConfig: boolean = false;
  @State private saveConfigError: string = '';
  @State private missingVault: string = '';
  @State private noteLoadError: string = '';
  @State private refreshing: boolean = false;
  @State private vip: boolean = false;
  // 隐藏的精简 Obsidian：只加载渲染这篇笔记需要的插件，给「查看笔记」卡片出第一份快照
  @State private renderUrl: string = '';
  private session: ObsidianSession = new ObsidianSession((url: string) => { this.renderUrl = url; });

  private previousKeyboardAvoidMode: ConfigKeyboardAvoidMode = ConfigKeyboardAvoidMode.OFFSET;

  aboutToAppear(): void {
    const ui = this.getUIContext();
    this.previousKeyboardAvoidMode = ui.getKeyboardAvoidMode();
    ui.setKeyboardAvoidMode(ConfigKeyboardAvoidMode.RESIZE);
    this.onTick('');
  }

  aboutToDisappear(): void {
    this.getUIContext().setKeyboardAvoidMode(this.previousKeyboardAvoidMode);
  }

  onBackPress(): boolean {
    return this.savingConfig;
  }

  // 回到这个页面（比如去 Obsidian 新建了文件再回来）：静默刷新笔记列表
  onPageShow(): void {
    if (this.phase === 'note') { this.loadNotes(true); }
  }

  onTick(propName: string): void {
    if (this.tick === 0 || this.tick === this.consumedTick) { return; }
    this.consumedTick = this.tick;
    this.start(AppStorage.get<string>('widgetConfigForm') ?? '');
  }

  private ctx(): common.UIAbilityContext {
    return getContext(this) as common.UIAbilityContext;
  }

  private async start(formId: string): Promise<void> {
    const seq = ++this.runSeq;
    this.formId = formId;
    this.phase = 'loading';
    this.hint = '正在读取笔记库…';
    this.notes = [];
    this.filter = '';
    this.missingVault = '';
    this.saveConfigError = '';
    this.noteLoadError = '';
    this.savingConfig = false;
    this.refreshing = false;
    this.targetLocked = false;
    this.commandLoadSeq++;
    this.commands = [];
    this.cmdHint = '';
    this.cmdFilter = '';
    const context = this.ctx();
    const config = formId !== '' ? WidgetStore.get(context.filesDir, formId) : undefined;
    if (config === undefined || config.kind === '') {
      this.fail('没找到这张卡片的信息，请从桌面删除后重新添加。');
      return;
    }
    this.kind = config.kind;
    this.vip = VipService.isVip();
    if (config.kind === WIDGET_NOTE && !this.vip) { this.phase = 'locked'; return; }
    if (config.kind === WIDGET_QUICK) {
      const legacy = config.quickCustom ? undefined : CapturePathSettings.load(context);
      this.quickLabel = config.quickCustom ? config.quickLabel : '';
      this.quickPath = legacy?.quickNotePath ?? config.quickPath;
      this.quickHeading = legacy?.quickNoteHeading ?? config.quickHeading;
      this.template = config.quickCustom ? config.template : TemplaterCapture.load(context).template;
      this.quickError = '';
      this.quickVariablesOpen = false;
      this.quickSelectionStart = -1;
      this.quickSelectionEnd = -1;
      this.phase = 'quick';
      return;
    }
    this.vaultKey = config.remote ? 'remote:' + config.webDavFingerprint : config.vaultPath;
    this.file = config.file;
    this.query = config.query;
    this.unique = config.unique;
    this.newTab = config.newTab;
    this.editMode = config.edit;
    this.textMode = config.text;
    this.template = config.template;
    this.pattern = config.pattern;
    this.cmd = config.cmd;
    this.cmdName = config.cmdName;
    this.patternMode = config.pattern !== '';
    const found: VaultItem[] = [];
    try {
      await QuickCapture.prepareRoot(context);
      const root = QuickCapture.currentRoot(context);
      for (const v of QuickCapture.listVaults(context)) {
        // 主界面只能打开 Vitreus 库根目录下的库
        if (root !== '' && !v.path.startsWith(root + '/')) { continue; }
        const item = new VaultItem();
        item.key = v.path;
        item.name = v.path.substring(v.path.lastIndexOf('/') + 1);
        item.path = v.path;
        found.push(item);
      }
    } catch (e) {
      if (seq === this.runSeq) { this.fail((e as Error).message || '读取笔记库失败'); }
      return;
    }
    // WebDAV 等远程库只在本地服务里：服务在跑（或能按主 App 的配置启动）时一并列出
    // WebDAV 远程库是会员功能：非会员不列出（也不为此启动本地服务）
    this.vip = VipService.isVip();
    const remotes = this.vip ? await this.remoteVaults(context) : [];
    for (const r of remotes) { found.push(r); }
    // A valid existing selection stays visible if the mount is temporarily unavailable.
    if (this.vip && config.remote && WidgetStore.connectionMatches(context.filesDir, config) &&
      !remotes.some((r: VaultItem) => r.webDavFingerprint === config.webDavFingerprint)) {
      const kept = new VaultItem();
      kept.key = 'remote:' + config.webDavFingerprint;
      kept.name = config.vault;
      kept.remote = true;
      kept.webDavFingerprint = config.webDavFingerprint;
      found.push(kept);
    }
    if (seq !== this.runSeq) { return; }
    this.vaults = found;
    this.targetLocked = !this.vip && (config.remote || config.pattern !== '');
    if (this.targetLocked) {
      this.patternMode = false;
      this.file = '';
    }
    if (this.vaultKey !== '' && !found.some((v: VaultItem) => v.key === this.vaultKey)) {
      this.missingVault = config.vault || this.vaultKey;
      this.vaultKey = '';
      this.file = '';
    }
    if (this.kind !== WIDGET_NOTE) {
      this.loadTemplates();
      if (this.kind === WIDGET_COMMAND) {
        // 命令跟库走：没指定库时选第一个
        if (this.vaultKey === '' && this.missingVault === '' && !this.targetLocked && found.length > 0) { this.vaultKey = found[0].key; }
        this.loadCommands();
      }
      this.phase = 'options';
      return;
    }
    if (found.length === 0 && this.missingVault === '') {
      this.fail('还没有笔记库。请先打开 Vitreus 新建或导入一个笔记库。');
      return;
    }
    if (this.vaultKey === '' && this.missingVault === '' && found.length === 1) { this.vaultKey = found[0].key; }
    if (this.vaultKey === '') {
      this.phase = 'vault';
    } else {
      await this.loadNotes();
    }
  }

  private async remoteVaults(context: common.UIAbilityContext): Promise<VaultItem[]> {
    const out: VaultItem[] = [];
    try {
      const configs = WebDavSettings.list(context).filter((config: WebDavConfig) => config.enabled);
      if (configs.length === 0 || (!CaptureNode.ready() && !await CaptureNode.ensureRunning(context))) { return out; }
      const list = JSON.parse(await this.localGet('/api/vault/list')) as Array<Record<string, Object>>;
      if (!VipService.isVip()) { return out; }
      for (const config of configs) {
        const fingerprint = WebDavSettings.fingerprint(config);
        if (!WebDavSettings.runtimeMatches(context.filesDir, config.vaultName, fingerprint) ||
          !list.some((v: Record<string, Object>) => v['remote'] === true && v['id'] === config.vaultName)) { continue; }
        const item = new VaultItem();
        item.key = 'remote:' + fingerprint;
        item.name = config.vaultName;
        item.remote = true;
        item.webDavFingerprint = fingerprint;
        out.push(item);
      }
    } catch (e) {
      // 拿不到远程库就只列本地库
    }
    return out;
  }

  private async localGet(path: string): Promise<string> {
    const request = http.createHttp();
    try {
      const result = await request.request('http://127.0.0.1:6791' + path, {
        method: http.RequestMethod.GET, connectTimeout: 3000, readTimeout: 15000,
        expectDataType: http.HttpDataType.STRING
      });
      if (result.responseCode !== 200) { throw new Error('HTTP ' + result.responseCode); }
      return result.result as string;
    } finally {
      request.destroy();
    }
  }

  private selectedVault(): VaultItem | undefined {
    const hit = this.vaults.filter((v: VaultItem) => v.key === this.vaultKey);
    return hit.length === 1 ? hit[0] : undefined;
  }

  private async pickVault(key: string): Promise<void> {
    if (this.savingConfig) { return; }
    if (key.startsWith('remote:') && !VipService.isVip()) {
      this.vip = false;
      return;
    }
    hapticLight();
    // 换了库：原来选的笔记、模板都属于旧库，清掉
    if (key !== this.vaultKey || this.missingVault !== '' || this.targetLocked) {
      this.file = '';
      this.notes = [];
      this.template = '';
      this.pattern = '';
      this.patternMode = false;
      this.cmd = '';
      this.cmdName = '';
      this.commands = [];
      this.cmdHint = '';
    }
    this.vaultKey = key;
    this.missingVault = '';
    this.saveConfigError = '';
    if (this.kind !== WIDGET_NOTE) { this.targetLocked = false; }
    if (this.kind === WIDGET_NOTE) { await this.loadNotes(); }
    if (this.kind === WIDGET_DAILY || this.kind === WIDGET_NEW) { this.loadTemplates(); }
    if (this.kind === WIDGET_COMMAND) { this.loadCommands(); }
  }

  // 这个库的命令：小窗的 Obsidian 正开着这个库就现读（顺手存一份），否则用主界面记下的列表
  private async loadCommands(): Promise<void> {
    const seq = ++this.commandLoadSeq;
    const vault = this.selectedVault();
    if (vault === undefined || !this.vip) { this.commands = []; this.cmdHint = ''; return; }
    const filesDir = this.ctx().filesDir;
    let list: ObsidianCommand[] = [];
    const cacheVault = WebDavSettings.cacheVault(vault.name, vault.webDavFingerprint);
    if (vault.remote && !WebDavSettings.matches(filesDir, vault.name, vault.webDavFingerprint)) {
      this.commands = [];
      this.cmdHint = WebDavSettings.REBIND_MESSAGE;
      return;
    }
    try {
      if (MiniWeb.node !== null && await MiniWeb.session.readyFor(vault.name, vault.webDavFingerprint)) {
        if (seq !== this.commandLoadSeq) { return; }
        const raw = await MiniWeb.session.evalJs(LIST_COMMANDS_JS);
        if (seq !== this.commandLoadSeq) { return; }
        if (!vault.remote || WebDavSettings.runtimeMatches(filesDir, vault.name, vault.webDavFingerprint)) {
          let text = raw;
          try { const parsed = JSON.parse(raw) as Object; if (typeof parsed === 'string') { text = parsed; } } catch (e) { /* 原样 */ }
          if (CommandCache.save(filesDir, cacheVault, text)) { list = CommandCache.parse(text); }
        }
      }
    } catch (e) { /* 用记下的 */ }
    if (seq !== this.commandLoadSeq) { return; }
    if (vault.remote && !WebDavSettings.matches(filesDir, vault.name, vault.webDavFingerprint)) {
      this.commands = [];
      this.cmdHint = WebDavSettings.REBIND_MESSAGE;
      return;
    }
    if (list.length === 0) { list = CommandCache.load(filesDir, cacheVault); }
    this.commands = list;
    const at = CommandCache.at(filesDir, cacheVault);
    this.cmdHint = list.length === 0 ?
      '还没有「' + vault.name + '」库的命令列表：在 Vitreus 里打开一次这个库，等十几秒再回来点 ↻' :
      '命令列表来自 ' + WidgetStore.clock(at) + ' 打开的 Obsidian；装了新插件后在 Vitreus 里打开一次这个库再点 ↻';
  }

  private shownCommands(): ObsidianCommand[] {
    const q = this.cmdFilter.trim().toLowerCase();
    const list = q === '' ? this.commands :
      this.commands.filter((c: ObsidianCommand) => c.name.toLowerCase().includes(q) || c.id.toLowerCase().includes(q));
    return list.slice(0, 200);
  }

  @Builder
  commandSection() {
    if (!this.vip) {
      Text('命令卡片是会员功能：点一下就在 Obsidian 里执行你设定的命令')
        .fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY).width('100%').padding({ top: 12, bottom: 12 })
    } else {
      Row({ space: 8 }) {
        Text(this.cmd === '' ? '选一个命令' : '已选：' + this.cmdName)
          .fontSize(Theme.FS_FOOT).fontColor(Theme.TEXT_SECONDARY).layoutWeight(1)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text('↻ 刷新')
          .fontSize(Theme.FS_FOOT)
          .fontColor(Theme.TEXT_SECONDARY)
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          .backgroundColor(Theme.CHIP)
          .borderRadius(Theme.R_PILL)
          .onClick(() => { hapticLight(); this.loadCommands(); })
      }
      .width('100%')
      TextInput({ text: this.cmdFilter, placeholder: '搜索命令' })
        .height(40)
        .fontSize(Theme.FS_BODY)
        .fontColor(Theme.TEXT_PRIMARY)
        .placeholderColor(Theme.TEXT_TERTIARY)
        .backgroundColor(Theme.FIELD)
        .caretColor(Theme.ACCENT)
        .onChange((v: string) => { this.cmdFilter = v; })
      if (this.commands.length > 0) {
        List({ space: 2 }) {
          ForEach(this.shownCommands(), (c: ObsidianCommand) => {
            ListItem() {
              ChoiceRow({ label: c.name, tag: c.id, selected: this.cmd === c.id,
                onPick: () => { hapticLight(); this.cmd = c.id; this.cmdName = c.name; } })
            }
          }, (c: ObsidianCommand) => c.id)
        }
        .width('100%')
        .height(260)
        .scrollBar(BarState.Off)
      }
      Text(this.cmdHint)
        .fontSize(Theme.FS_FOOT).fontColor(Theme.TEXT_TERTIARY).width('100%').padding({ left: 4, right: 4 })
    }
  }

  // 选中的本地库里 Templater 模板文件夹下的模板（远程库、跟随当前库列不出：改为手填路径）
  private loadTemplates(): void {
    const vault = this.selectedVault();
    this.templates = this.vip && vault !== undefined && !vault.remote && (this.kind === WIDGET_DAILY || this.kind === WIDGET_NEW) ?
      TemplaterCapture.listTemplates(vault.path) : [];
  }

  private templateError(value: string, template: string, vault: VaultItem | undefined): string {
    if (value.trim() === '') { return ''; }
    if (template === '') { return '模板路径无效，请填写库内相对路径，或留空。'; }
    // 跟随当前库和 WebDAV 目标没有可同步读取的路径，交给实际打开的库核对。
    if (vault === undefined || vault.remote) { return ''; }
    try {
      if (fs.statSync(vault.path + '/' + template).isFile()) { return ''; }
    } catch (e) { /* 文件缺失或不可访问 */ }
    return '选中的本地库无法读取此模板，请重新选择或留空。';
  }

  @Builder
  templateSection() {
    this.sectionLabel(this.vip ? 'Templater 模板（可选）' : 'Templater 模板 · 会员功能')
    if (!this.vip) {
      Text('会员可以给这张卡片选一个 Templater 模板，新建时自动套用')
        .fontSize(Theme.FS_FOOT).fontColor(Theme.TEXT_TERTIARY).width('100%').padding({ left: 12, right: 12 })
    } else if (this.templates.length > 0) {
      Scroll() {
        Column({ space: 4 }) {
          ChoiceRow({ label: '不用模板', tag: '照 Obsidian 自己的设置', selected: this.template === '',
            onPick: () => { hapticLight(); this.template = ''; } })
          ForEach(this.templates, (t: string) => {
            ChoiceRow({ label: WidgetStore.fileTitle(t), tag: t.substring(0, Math.max(0, t.lastIndexOf('/'))),
              selected: TemplaterCapture.normalizeTemplate(this.template) === t,
              onPick: () => { hapticLight(); this.template = t; } })
          }, (t: string) => t)
        }
        .width('100%')
      }
      .constraintSize({ maxHeight: 200 })
      .width('100%')
    }
    if (this.vip) {
      TextInput({ text: this.template, placeholder: '例如 Templates/日记模板，留空不用' })
        .height(40)
        .fontSize(Theme.FS_BODY)
        .fontColor(Theme.TEXT_PRIMARY)
        .placeholderColor(Theme.TEXT_TERTIARY)
        .backgroundColor(Theme.FIELD)
        .caretColor(Theme.ACCENT)
        .onChange((v: string) => { this.template = v; this.saveConfigError = ''; })
      Text(this.kind === WIDGET_DAILY ? '今天的日记还不存在时，用 Templater 按这个模板建好再打开；已存在直接打开' :
        '用 Templater 按这个模板新建笔记（位置按 Obsidian 的「新笔记存放位置」）')
        .fontSize(Theme.FS_FOOT).fontColor(Theme.TEXT_TERTIARY).width('100%').padding({ left: 12, right: 12 })
    }
  }

  // silent：保留当前列表，只在拿到新列表后替换（刷新按钮、回到页面时）
  private async loadNotes(silent: boolean = false): Promise<void> {
    if (this.savingConfig) { return; }
    const seq = ++this.runSeq;
    const vault = this.selectedVault();
    if (vault === undefined) { this.phase = 'vault'; return; }
    this.refreshing = true;
    this.noteLoadError = '';
    if (!silent) {
      this.phase = 'loading';
      this.hint = vault.remote ? '正在从远程库列出笔记…' : '正在列出笔记…';
    }
    try { await this.listNotes(seq, vault); } finally { if (seq === this.runSeq) { this.refreshing = false; } }
  }

  private async listNotes(seq: number, vault: VaultItem): Promise<void> {
    try {
      if (vault.remote) {
        const items = await this.remoteNotes(vault);
        if (seq !== this.runSeq) { return; }
        this.notes = items;
        this.phase = 'note';
        return;
      }
      const root = vault.path;
      // 所有文件都列出：插件可以注册自己的后缀（canvas、PDF、思维导图……），不只是 Markdown
      const all: string[] = await fs.listFile(root, { recursion: true, listNum: 0 });
      const items: NoteItem[] = [];
      for (const rel of all) {
        if (items.length >= MAX_FILES) { break; }
        const path = rel.startsWith('/') ? rel.substring(1) : rel;
        // 跳过隐藏目录（.obsidian / .trash / .git 等）
        if (path.split('/').some((seg: string) => seg.startsWith('.'))) { continue; }
        try { if (!fs.statSync(root + '/' + path).isFile()) { continue; } } catch (e) { continue; }
        const item = new NoteItem();
        item.path = path;
        item.title = WidgetConfigPage.label(path);
        const slash = path.lastIndexOf('/');
        item.folder = slash > 0 ? path.substring(0, slash) : '';
        try { item.mtime = fs.statSync(root + '/' + path).mtime; } catch (e) { item.mtime = 0; }
        items.push(item);
      }
      items.sort((a: NoteItem, b: NoteItem) => b.mtime - a.mtime);
      if (seq !== this.runSeq) { return; }
      this.notes = items;
      this.phase = 'note';
    } catch (e) {
      if (seq === this.runSeq) {
        this.noteLoadError = vault.remote ? ((e as Error).message || '未能读取远程笔记列表。') :
          '未能读取笔记列表，请刷新或更换笔记库。';
        this.phase = 'note';
      }
    }
  }

  // 远程库：服务端文件表（路径 → {type, mtime}）
  private async remoteNotes(vault: VaultItem): Promise<NoteItem[]> {
    const filesDir = this.ctx().filesDir;
    if (!WebDavSettings.matches(filesDir, vault.name, vault.webDavFingerprint)) { throw new Error(WebDavSettings.REBIND_MESSAGE); }
    if (!VipService.isVip()) { throw new Error('WebDAV 远程库需要会员，请选择本地库'); }
    if (!CaptureNode.ready() && !await CaptureNode.ensureRunning(this.ctx())) {
      throw new Error(CaptureNode.lastError !== '' ? CaptureNode.lastError : '本地服务没能启动');
    }
    // fresh=1：直接向 WebDAV 服务器列一次（缓存的文件表只在 Obsidian 页面开着时才跟踪远程变化）
    if (!VipService.isVip()) { throw new Error('WebDAV 远程库需要会员，请选择本地库'); }
    if (!WebDavSettings.runtimeMatches(filesDir, vault.name, vault.webDavFingerprint)) { throw new Error(WebDavSettings.RESTART_MESSAGE); }
    const tree = JSON.parse(await this.localGet('/api/fs/tree?fresh=1&vault=' + encodeURIComponent(vault.name))) as Record<string, Record<string, Object>>;
    if (!VipService.isVip()) { throw new Error('WebDAV 远程库需要会员，请选择本地库'); }
    if (!WebDavSettings.runtimeMatches(filesDir, vault.name, vault.webDavFingerprint)) { throw new Error(WebDavSettings.REBIND_MESSAGE); }
    const items: NoteItem[] = [];
    for (const path of Object.keys(tree)) {
      if (items.length >= MAX_FILES) { break; }
      const entry = tree[path];
      if (entry['type'] !== 'file') { continue; }
      if (path.split('/').some((seg: string) => seg.startsWith('.'))) { continue; }
      const item = new NoteItem();
      item.path = path;
      item.title = WidgetConfigPage.label(path);
      const slash = path.lastIndexOf('/');
      item.folder = slash > 0 ? path.substring(0, slash) : '';
      item.mtime = typeof entry['mtime'] === 'number' ? (entry['mtime'] as number) / 1000 : 0;
      items.push(item);
    }
    items.sort((a: NoteItem, b: NoteItem) => b.mtime - a.mtime);
    return items;
  }

  // 列表里的名字：Markdown 不带后缀，其他文件带后缀以便区分
  static label(path: string): string {
    const name = path.substring(path.lastIndexOf('/') + 1);
    return name.toLowerCase().endsWith('.md') ? WidgetStore.fileTitle(path) : name;
  }

  // 非会员的卡片只是打开笔记的按钮，任何格式都一样，不用另外标
  private noteTag(n: NoteItem): string {
    return n.folder;
  }

  // 轻量文字卡片：会员、Markdown 才能选（本地库直接读文件，WebDAV 库从服务器取；非 Markdown 只能由 Obsidian 渲染）
  private textAllowed(): boolean {
    const vault = this.selectedVault();
    return this.vip && vault !== undefined && this.effectiveFile().toLowerCase().endsWith('.md');
  }

  private shownNotes(): NoteItem[] {
    const f = this.filter.trim().toLowerCase();
    const list = f === '' ? this.notes : this.notes.filter((n: NoteItem) => n.path.toLowerCase().indexOf(f) >= 0);
    return list.slice(0, MAX_SHOWN);
  }

  private vaultName(): string {
    const v = this.selectedVault();
    return v === undefined ? '' : v.name;
  }

  private insertQuickVariable(variable: string): void {
    const text = this.quickPath;
    const filenameEnd = text.endsWith('.md') ? text.length - 3 : text.length;
    const selectionStart = Math.max(0, Math.min(this.quickSelectionStart, text.length));
    const selectionEnd = Math.max(selectionStart, Math.min(this.quickSelectionEnd, text.length));
    const hasSelection = selectionStart !== selectionEnd;
    const start = this.quickSelectionStart < 0 ? filenameEnd :
      (hasSelection ? selectionStart : Math.min(selectionStart, filenameEnd));
    const end = hasSelection ? selectionEnd : start;
    const token = '{{' + variable + '}}';
    this.quickPath = text.substring(0, start) + token + text.substring(end) + (text.trim() === '' ? '.md' : '');
    const next = start + token.length;
    this.quickSelectionStart = next;
    this.quickSelectionEnd = next;
    this.quickError = '';
    setTimeout(() => {
      if (this.phase === 'quick' && this.quickSelectionStart === next) { this.quickPathController.caretPosition(next); }
    }, 0);
  }

  @Builder
  quickVariablePanel() {
    if (this.quickVariablesOpen) {
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(this.quickVariables, (variable: string) => {
          Button('{{' + variable + '}}', { type: ButtonType.Normal })
            .fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_PRIMARY).backgroundColor(Theme.CHIP)
            .height(32).padding({ left: 9, right: 9 }).borderRadius(8)
            .margin({ right: 6, bottom: 6 })
            .onClick(() => { this.insertQuickVariable(variable); })
        }, (variable: string) => variable)
      }.width('100%')
    }
  }

  private quickPathPreview(value: string): string {
    const path = value.trim();
    if (path === '') { return '示例落点 · Inbox.md'; }
    const result = CapturePathTemplate.expand(path, CapturePathTemplate.makeValues(Date.now(), '示例速记', '速记', '笔记库'));
    return result.valid ? '示例落点 · ' + result.path : result.error;
  }

  private async saveQuick(): Promise<void> {
    if (this.savingConfig) { return; }
    this.quickError = '';
    this.saveConfigError = '';
    this.vip = VipService.isVip();
    if (!this.vip) { return; }
    const path = CapturePathTemplate.validateTemplate(this.quickPath);
    const heading = CapturePathTemplate.validateHeading(this.quickHeading);
    const template = TemplaterCapture.normalizeTemplate(this.template);
    if ((!path.valid && !path.empty) || (!heading.valid && !heading.empty) ||
      (this.template.trim() !== '' && template === '')) {
      this.quickError = path.error || heading.error || '请输入库内的模板文件路径';
      return;
    }
    const dir = this.ctx().filesDir;
    const config = WidgetStore.get(dir, this.formId);
    if (config === undefined || config.kind !== WIDGET_QUICK) { this.fail('这张速记卡片已不可用'); return; }
    config.quickCustom = true;
    config.quickLabel = this.quickLabel.trim();
    config.quickPath = this.quickPath.trim();
    config.quickHeading = this.quickHeading.trim();
    config.template = template;
    if (await this.persistConfig(dir, config)) { this.exit(); }
  }

  private async save(): Promise<void> {
    if (this.savingConfig || this.missingVault !== '') { return; }
    this.saveConfigError = '';
    this.vip = VipService.isVip();
    if (this.kind === WIDGET_NOTE && !this.vip) { this.phase = 'locked'; return; }
    const vault = this.selectedVault();
    if (!this.vip && (vault?.remote === true || (this.kind !== WIDGET_NOTE && this.targetLocked))) { return; }
    if (this.kind === WIDGET_NOTE && (vault === undefined || this.effectiveFile() === '')) { return; }
    if (this.kind === WIDGET_COMMAND && !this.canSave()) { return; }
    const context = this.ctx();
    const config = new WidgetConfig();
    config.kind = this.kind;
    config.vault = vault !== undefined ? vault.name : '';
    config.vaultPath = vault !== undefined ? vault.path : '';
    config.remote = vault !== undefined && vault.remote;
    config.webDavFingerprint = vault?.webDavFingerprint ?? '';
    if (!WidgetStore.connectionMatches(context.filesDir, config)) {
      this.saveConfigError = WebDavSettings.REBIND_MESSAGE;
      return;
    }
    config.file = this.kind === WIDGET_NOTE ? this.effectiveFile() : '';
    config.pattern = this.kind === WIDGET_NOTE && this.patternMode && this.vip ? this.patternFull() : '';
    config.cmd = this.kind === WIDGET_COMMAND ? this.cmd : '';
    config.cmdName = this.kind === WIDGET_COMMAND ? this.cmdName : '';
    config.query = this.kind === WIDGET_SEARCH ? this.query.trim() : '';
    config.unique = this.kind === WIDGET_NEW && this.unique;
    config.newTab = (this.kind === WIDGET_DAILY || this.kind === WIDGET_NEW) && this.newTab;
    config.edit = this.kind === WIDGET_NOTE && this.editMode;
    config.text = this.kind === WIDGET_NOTE && this.textMode && this.textAllowed();
    // 模板：会员才改（非会员保存时保留原来的设置，续费后接着用）
    const previous = WidgetStore.get(context.filesDir, this.formId);
    const prevTpl = previous !== undefined && WidgetStore.sameVault(previous, config.vault, config.webDavFingerprint) ? previous.template : '';
    if (this.kind === WIDGET_DAILY || this.kind === WIDGET_NEW) {
      const template = TemplaterCapture.normalizeTemplate(this.template);
      if (this.vip) {
        this.saveConfigError = this.templateError(this.template, template, vault);
        if (this.saveConfigError !== '') { return; }
      }
      config.template = this.vip ? template : prevTpl;
    }
    // 卡片尺寸是添加时记下的，换笔记时保留
    config.dim = previous !== undefined ? previous.dim : 0;
    if (!await this.persistConfig(context.filesDir, config)) { return; }
    const needs = config.kind === WIDGET_NOTE && this.needsRender(context, config);
    ObsidianSession.log('config saved: needsRender=' + needs + ' nav=' + (ShareNav.openMini !== null));
    if (needs) {
      // 需要 Obsidian 渲染的画面：不在这里另开一个 Obsidian（慢，而且和小窗里常驻的那个同时跑会闪退），
      // 直接打开这张卡片的小窗——用的是常驻的 Obsidian（已在运行就是秒开），停手后自动截给卡片
      const open = ShareNav.openMini;
      if (open !== null) {
        open(this.formId);
        return;
      }
    }
    try { MiniWeb.leaveAbility(context); } catch (e) { /* 已在退出 */ }
  }

  private async persistConfig(dir: string, config: WidgetConfig): Promise<boolean> {
    const id = this.formId;
    const seq = this.runSeq;
    this.savingConfig = true;
    this.saveConfigError = '';
    let persisted = false;
    try {
      const current = WidgetStore.get(dir, id);
      if (current === undefined || current.kind !== config.kind) {
        this.saveConfigError = '这张卡片已不可用。';
        return false;
      }
      WidgetStore.set(dir, id, config);
      persisted = true;
      await WidgetStore.update(dir, id, config, true);
      return seq === this.runSeq && id === this.formId;
    } catch (e) {
      if (seq === this.runSeq) {
        if (persisted && WidgetStore.get(dir, id) === undefined) {
          this.saveConfigError = '这张桌面卡片已被移除，无法更新。';
        } else {
          this.saveConfigError = persisted ? '设置已保存，桌面卡片未刷新，请重试。' : '设置保存失败，请重试。';
        }
      }
      return false;
    } finally {
      if (seq === this.runSeq) { this.savingConfig = false; }
    }
  }

  // 没有快照或快照比笔记旧。主 App 的 Obsidian 即使开着也在后台（这个页面盖在上面），不会替我们渲染
  private needsRender(context: common.UIAbilityContext, config: WidgetConfig): boolean {
    if (!VipService.isVip() && !WidgetStore.vipActive(context.filesDir)) { return false; }
    // 轻量文字卡片直接读文件，不用 Obsidian
    if (WidgetStore.isTextCard(config)) { return false; }
    // 原生绘制：没有结构或结构比文件旧（WebDAV 库看不到修改时间：只看有没有）→ 打开小窗取一次（任何尺寸、任何格式）
    if (NATIVE_CARD) {
      const st = NoteStruct.load(context.filesDir, WidgetStore.cacheVault(config), config.file, WidgetStore.paintWidth(config));
      if (st === undefined) { return true; }
      if (config.remote) { return false; }
      try { return fs.statSync(config.vaultPath + '/' + config.file).mtime * 1000 > st.at + 3000; } catch (e) { return false; }
    }
    const tier = WidgetStore.tier(config);
    // 2×2 Markdown：卡片自己显示文字，不用 Obsidian
    if (tier === TIER_TEXT) { return false; }
    if (tier === TIER_MIXED) {
      // 2×4：只要插件代码块图；正文里没有插件代码块就不用渲染
      const langs = WidgetStore.pluginLangs(context.filesDir);
      let text = '';
      try { text = WidgetStore.readNote(config.vaultPath + '/' + config.file); } catch (e) { return false; }
      if (!WidgetStore.toLines(text, langs).some((l: CardLine) => l.k === 'blk')) { return false; }
      const set = WidgetSnapshot.blocks(context.filesDir, WidgetStore.cacheVault(config), config.file, BLOCK_WIDTH, 'light') ??
        WidgetSnapshot.blocks(context.filesDir, WidgetStore.cacheVault(config), config.file, BLOCK_WIDTH, 'dark');
      if (set === undefined) { return true; }
      try { return fs.statSync(config.vaultPath + '/' + config.file).mtime * 1000 > set.at + 5000; } catch (e) { return false; }
    }
    const snap = WidgetSnapshot.shot(context.filesDir, WidgetStore.cacheVault(config), config.file, WidgetStore.shotWidth(config)) ??
      WidgetSnapshot.shot(context.filesDir, WidgetStore.cacheVault(config), config.file, WidgetStore.shotWidth(config), 'dark');
    if (snap === undefined) { return true; }
    try {
      return !config.remote && fs.statSync(config.vaultPath + '/' + config.file).mtime * 1000 > snap.at + 5000;
    } catch (e) {
      return false;
    }
  }

  // 出第一张画面。失败不影响保存：卡片照常显示（文字或「点 ↻ 刷新」），把原因写在副标题里
  private async renderHeadless(context: common.UIAbilityContext, config: WidgetConfig): Promise<boolean> {
    try {
      await this.session.prepare(context, config);
      await this.session.open(config.vault,
        WidgetSnapshot.necessaryPlugins(context.filesDir, WidgetStore.cacheVault(config), config.vaultPath, config.file), config.webDavFingerprint);
      await this.session.shoot(context, config);
      return true;
    } catch (e) {
      const reason = (e as Error).message ?? '';
      ObsidianSession.log('config first shot failed: ' + reason);
      // 配置已保存；画面没出来就把原因写在卡片上，用户可以点 ↻ 再试
      ObsidianSession.cardNote(this.formId, '画面没生成：' + reason);
      return false;
    }
  }

  private fail(text: string): void {
    this.message = text;
    this.phase = 'failed';
  }

  private exit(): void {
    try { MiniWeb.leaveAbility(this.ctx()); } catch (e) { /* 已在退出 */ }
  }

  private title(): string {
    if (this.kind === WIDGET_NOTE) { return '显示卡片'; }
    if (this.kind === WIDGET_QUICK) { return '速记卡片'; }
    if (this.kind === WIDGET_DAILY) { return '日记卡片'; }
    if (this.kind === WIDGET_NEW) { return '新建笔记卡片'; }
    if (this.kind === WIDGET_SEARCH) { return '搜索卡片'; }
    if (this.kind === WIDGET_COMMAND) { return '命令卡片'; }
    return '桌面卡片';
  }

  // 注意：@Builder 的普通参数按值传，状态变了不会刷新——可变状态一律在 Builder 里直接读 this.xxx
  @Builder
  toggleRow(label: string, note: string, which: string) {
    Row({ space: 10 }) {
      Column({ space: 2 }) {
        Text(label).fontSize(Theme.FS_BODY).fontColor(Theme.TEXT_PRIMARY)
        if (note !== '') {
          Text(note).fontSize(Theme.FS_FOOT).fontColor(Theme.TEXT_TERTIARY)
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Toggle({ type: ToggleType.Switch, isOn: which === 'unique' ? this.unique : (which === 'edit' ? this.editMode :
        (which === 'text' ? this.textMode : this.newTab)) })
        .selectedColor(Theme.ACCENT_DEEP)
        .onChange((v: boolean) => {
          hapticLight();
          if (which === 'unique') { this.unique = v; } else if (which === 'edit') { this.editMode = v; }
          else if (which === 'text') { this.textMode = v; } else { this.newTab = v; }
        })
    }
    .width('100%')
    .padding({ left: 12, right: 6, top: 6, bottom: 6 })
  }

  @Builder
  sectionLabel(text: string) {
    Text(text)
      .fontSize(Theme.FS_FOOT)
      .fontColor(Theme.TEXT_TERTIARY)
      .width('100%')
      .padding({ left: 4 })
  }

  @Builder
  vaultList(withCurrent: boolean) {
    Scroll() {
      Column({ space: 4 }) {
        if (withCurrent) {
          ChoiceRow({ label: '跟随当前库', tag: 'Vitreus 正在打开的库', selected: this.vaultKey === '' && this.missingVault === '' && !this.targetLocked,
            onPick: () => { this.pickVault(''); } })
        }
        ForEach(this.vaults, (v: VaultItem) => {
          ChoiceRow({ label: v.name, tag: v.remote ? (this.vip ? 'WebDAV 远程库' : 'WebDAV 远程库 · 会员功能') : '本地库', selected: this.vaultKey === v.key,
            onPick: () => { this.pickVault(v.key); } })
        }, (v: VaultItem) => v.key)
      }
      .width('100%')
    }
    .constraintSize({ maxHeight: 220 })
    .width('100%')
  }

  // 变量路径补上 .md
  private patternFull(value: string = this.pattern): string {
    const p = value.trim();
    return p === '' || p.toLowerCase().endsWith('.md') ? p : p + '.md';
  }

  private appendPatternVariable(variable: string): void {
    const path = this.pattern.trim();
    this.pattern = path.toLowerCase().endsWith('.md') ? path.slice(0, -3) + variable + '.md' : path + variable;
  }

  // 这张卡片现在要显示的文件（变量模式 = 按今天展开）
  private effectiveFile(): string {
    if (!this.patternMode) { return this.file; }
    if (!this.vip || WidgetStore.checkPattern(this.patternFull()) !== '') { return ''; }
    const vault = this.selectedVault();
    return WidgetStore.resolvePattern(this.patternFull(), vault !== undefined ? vault.name : '', Date.now());
  }

  // 笔记列表有数量上限，未命中列表不能说明文件不存在。
  private patternHint(path: string): string {
    if (path === '') { return '例如 日记/{{今天}}.md。点下面的变量插入'; }
    const err = WidgetStore.checkPattern(path);
    if (err !== '') { return err; }
    const vault = this.selectedVault();
    return '今天 → ' + WidgetStore.resolvePattern(path, vault?.name ?? '', Date.now());
  }

  // 主按钮能否点击：查看笔记要选好库和笔记
  private canSave(): boolean {
    if (this.savingConfig || this.missingVault !== '') { return false; }
    if (!this.vip && (this.selectedVault()?.remote === true || (this.kind !== WIDGET_NOTE && this.targetLocked))) { return false; }
    if (this.kind === WIDGET_COMMAND) { return this.vip && this.selectedVault() !== undefined && this.cmd !== ''; }
    return this.kind !== WIDGET_NOTE || (this.selectedVault() !== undefined && this.effectiveFile() !== '');
  }

  // 选中状态在 Builder 里直接读 this.patternMode（Builder 的普通参数按值传，切换后不会刷新）
  @Builder
  modeTab(label: string, pattern: boolean) {
    Text(label)
      .fontSize(Theme.FS_FOOT)
      .fontColor(this.patternMode === pattern ? Theme.TEXT_PRIMARY : Theme.TEXT_SECONDARY)
      .fontWeight(this.patternMode === pattern ? FontWeight.Medium : FontWeight.Normal)
      .padding({ left: 12, right: 12, top: 5, bottom: 5 })
      .backgroundColor(this.patternMode === pattern ? Theme.CHIP : Color.Transparent)
      .borderRadius(Theme.R_PILL)
      .onClick(() => { hapticLight(); this.patternMode = pattern; })
  }

  @Builder
  patternSection() {
    if (!this.vip) {
      Text('会员可以用 {{今天}} 等变量指定笔记，卡片每天自动显示当天的那一篇')
        .fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY).width('100%').padding({ top: 12, bottom: 12 })
    } else {
      TextInput({ text: this.pattern, placeholder: '例如 日记/{{今天}}.md' })
        .height(40)
        .fontSize(Theme.FS_BODY)
        .fontColor(Theme.TEXT_PRIMARY)
        .placeholderColor(Theme.TEXT_TERTIARY)
        .backgroundColor(Theme.FIELD)
        .caretColor(Theme.ACCENT)
        .onChange((v: string) => { this.pattern = v; })
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(CARD_VARIABLES, (v: string) => {
          Text(v)
            .fontSize(Theme.FS_FOOT)
            .fontColor(Theme.TEXT_SECONDARY)
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .margin({ right: 6, bottom: 6 })
            .backgroundColor(Theme.CHIP)
            .borderRadius(Theme.R_PILL)
            .onClick(() => { hapticLight(); this.appendPatternVariable(v); })
        }, (v: string) => v)
      }
      .width('100%')
      Text(this.patternHint(this.patternFull(this.pattern)))
        .fontSize(Theme.FS_FOOT)
        .fontColor(Theme.TEXT_TERTIARY)
        .width('100%')
        .padding({ left: 4, right: 4 })
    }
  }

  @Builder
  actions(primary: string) {
    if (this.saveConfigError !== '') {
      Text(this.saveConfigError).fontColor(Theme.DANGER).fontSize(Theme.FS_CAPTION).width('100%')
    }
    Row({ space: 8 }) {
      Button('取消').height(40).backgroundColor(Theme.CHIP).fontColor(Theme.TEXT_SECONDARY)
        .onClick(() => { this.exit(); })
      Button(this.savingConfig ? '正在保存…' : primary).layoutWeight(1).height(40).backgroundColor(Theme.ACCENT_DEEP).fontColor(Color.White)
        .enabled(this.canSave())
        .opacity(this.canSave() ? 1 : 0.5)
        .onClick(() => { hapticLight(); this.save(); })
    }
    .width('100%')
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.renderUrl !== '') {
        Web({ src: this.renderUrl, controller: this.session.ctrl })
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .fileAccess(true)
          .geolocationAccess(true)
          .onGeolocationShow((event: OnGeolocationShowEvent) => {
            // 模板/插件脚本请求定位（如按位置取天气）：与主 App 一样，此刻才向用户要系统位置权限
            if (event && event.geolocation) {
              ensurePermissions(getContext(this) as common.UIAbilityContext, LOCATION_PERMISSIONS).then((ok: boolean) => {
                event.geolocation.invoke(event.origin, ok, false);
              });
            }
          })
          .width('100%')
          .height('100%')
          .opacity(0)
          .hitTestBehavior(HitTestMode.None)
      }
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#00000000')
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
        .onClick(() => { if (this.phase === 'failed') { this.exit(); } })
      GlassCard({ faded: false }) {
        Scroll() {
          Column({ space: 12 }) {
            if (this.phase === 'loading') {
              LoadingProgress().width(40).height(40).color(Theme.ACCENT)
              Text(this.hint).fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY)
            } else if (this.phase === 'locked' || this.phase === 'quick') {
              Text(this.title()).fontSize(Theme.FS_TITLE).fontWeight(FontWeight.Bold).fontColor(Theme.TEXT_PRIMARY)
              if (!this.vip) {
                this.sectionLabel(this.phase === 'locked' ? '开通会员后可设置笔记、显示内容和小窗。' :
                  '基础速记可免费使用。为这张卡片设置名称、保存路径、追加标题和模板需要会员。')
                Button('关闭').width('100%').onClick(() => { this.exit(); })
              } else {
                this.sectionLabel('卡片名称')
                TextInput({ text: $$this.quickLabel, placeholder: '速记' }).quickField().maxLength(24)
                 Row({ space: 8 }) {
                   Text('保存路径').fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY).layoutWeight(1)
                   Button(this.quickVariablesOpen ? '收起变量' : '插入变量')
                     .height(30).fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_PRIMARY).backgroundColor(Theme.CHIP)
                     .onClick(() => { this.quickVariablesOpen = !this.quickVariablesOpen; })
                 }.width('100%')
                 TextInput({ text: $$this.quickPath, placeholder: 'Inbox.md', controller: this.quickPathController }).quickField()
                   .onTextSelectionChange((start: number, end: number) => {
                     this.quickSelectionStart = start;
                     this.quickSelectionEnd = end;
                   })
                 this.quickVariablePanel()
                Text(this.quickPathPreview(this.quickPath)).width('100%')
                   .fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY)
                this.sectionLabel('追加到标题下 · 可选')
                TextInput({ text: $$this.quickHeading, placeholder: '## 速记' }).quickField()
                this.sectionLabel('首次创建文件时使用的 Templater 模板 · 可选')
                TextInput({ text: $$this.template, placeholder: 'Templates/速记.md' }).quickField()
                if (this.quickError !== '' || this.saveConfigError !== '') {
                   Text(this.saveConfigError || this.quickError).fontColor(Theme.DANGER)
                 }
                Row({ space: 8 }) {
                  Button('取消').layoutWeight(1).onClick(() => { this.exit(); })
                  Button(this.savingConfig ? '正在保存…' : '保存卡片').layoutWeight(1)
                     .enabled(!this.savingConfig).onClick(() => { this.saveQuick(); })
                }.width('100%')
              }
            } else if (this.phase === 'vault') {
              Text(this.title()).fontSize(Theme.FS_TITLE).fontWeight(FontWeight.Bold).fontColor(Theme.TEXT_PRIMARY)
              if (this.targetLocked) { this.sectionLabel('原目标需要会员。选择本地固定笔记后可继续使用。') }
              if (this.missingVault !== '') {
                 Text('原笔记库「' + this.missingVault + '」暂不可用，请重新选择。')
                   .fontSize(Theme.FS_CAPTION).fontColor(Theme.WARN).width('100%')
               }
               Text('先选择笔记所在的库').fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY).width('100%')
              this.vaultList(false)
              Button('取消').width('100%').height(40).backgroundColor(Theme.CHIP).fontColor(Theme.TEXT_SECONDARY)
                .onClick(() => { this.exit(); })
            } else if (this.phase === 'note') {
              Row({ space: 8 }) {
                Text(this.title()).fontSize(Theme.FS_TITLE).fontWeight(FontWeight.Bold).fontColor(Theme.TEXT_PRIMARY)
                  .layoutWeight(1)
                Text(this.refreshing ? '刷新中…' : '↻ 刷新')
                  .fontSize(Theme.FS_FOOT)
                  .fontColor(Theme.TEXT_SECONDARY)
                  .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                  .backgroundColor(Theme.CHIP)
                  .borderRadius(Theme.R_PILL)
                  .onClick(() => { if (!this.refreshing) { hapticLight(); this.loadNotes(true); } })
                if (this.vaults.length > 1) {
                  Text(this.vaultName() + ' ▾')
                    .fontSize(Theme.FS_FOOT)
                    .fontColor(Theme.TEXT_SECONDARY)
                    .maxLines(1)
                    .constraintSize({ maxWidth: 140 })
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                    .backgroundColor(Theme.CHIP)
                    .borderRadius(Theme.R_PILL)
                    .onClick(() => { hapticLight(); this.phase = 'vault'; })
                }
              }
              .width('100%')
              Row({ space: 6 }) {
                this.modeTab('固定笔记', false)
                this.modeTab(this.vip ? '按日期切换' : '按日期切换 · 会员', true)
              }
              .width('100%')
              if (this.patternMode) {
                this.patternSection()
              } else {
              TextInput({ text: this.filter, placeholder: '搜索笔记' })
                .height(40)
                .fontSize(Theme.FS_BODY)
                .fontColor(Theme.TEXT_PRIMARY)
                .placeholderColor(Theme.TEXT_TERTIARY)
                .backgroundColor(Theme.FIELD)
                .caretColor(Theme.ACCENT)
                .onChange((v: string) => { this.filter = v; })
              if (this.noteLoadError !== '') {
                 Text(this.noteLoadError).fontSize(Theme.FS_CAPTION).fontColor(Theme.WARN).width('100%')
               }
               if (this.notes.length === 0 && this.noteLoadError === '') {
                Text('这个库里还没有笔记').fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY)
                  .padding({ top: 16, bottom: 16 })
              } else {
                List({ space: 2 }) {
                  ForEach(this.shownNotes(), (n: NoteItem) => {
                    ListItem() {
                      ChoiceRow({ label: n.title, tag: this.noteTag(n), selected: this.file === n.path,
                        onPick: () => { hapticLight(); this.file = n.path; } })
                    }
                  }, (n: NoteItem) => n.path)
                }
                .width('100%')
                .height(300)
                .scrollBar(BarState.Off)
              }
              }
              if (this.targetLocked) { this.sectionLabel('原目标需要会员。选择并保存一篇本地固定笔记可替换原目标。') }
              if (this.vip) {
                this.sectionLabel('桌面显示与打开方式')
                if (this.textAllowed()) {
                  this.toggleRow('轻量文字卡片', '只显示 Markdown 文字，刷新更快；关闭后使用完整渲染', 'text')
                }
                this.toggleRow('在小窗中直接编辑', '关闭后以阅读模式打开小窗', 'edit')
              } else {
                this.sectionLabel('基础卡片点击后在 App 打开笔记。桌面内容和小窗需要会员。')
              }
              this.actions('保存卡片')
            } else if (this.phase === 'options') {
              Text(this.title()).fontSize(Theme.FS_TITLE).fontWeight(FontWeight.Bold).fontColor(Theme.TEXT_PRIMARY)
              if (this.kind === WIDGET_SEARCH) {
                this.sectionLabel('预设搜索词（留空 = 只打开搜索）')
                TextInput({ text: this.query, placeholder: '例如 tag:#待办' })
                  .height(40)
                  .fontSize(Theme.FS_BODY)
                  .fontColor(Theme.TEXT_PRIMARY)
                  .placeholderColor(Theme.TEXT_TERTIARY)
                  .backgroundColor(Theme.FIELD)
                  .caretColor(Theme.ACCENT)
                  .onChange((v: string) => { this.query = v; })
              }
              if (this.kind === WIDGET_NEW) {
                this.toggleRow('唯一笔记', '用「唯一笔记创建器」按时间戳命名', 'unique')
              }
              if (this.kind === WIDGET_DAILY || this.kind === WIDGET_NEW) {
                this.toggleRow('在新标签页打开', '', 'newTab')
              }
              if (this.missingVault !== '') {
                 Text('原笔记库「' + this.missingVault + '」暂不可用，请重新选择。')
                   .fontSize(Theme.FS_CAPTION).fontColor(Theme.WARN).width('100%')
               }
               if (this.vaults.length > 0 || this.missingVault !== '' || this.targetLocked) {
                this.sectionLabel('在哪个库执行')
                this.vaultList(this.kind !== WIDGET_COMMAND)
              }
              if (this.kind === WIDGET_COMMAND) {
                this.commandSection()
              }
              if (this.kind === WIDGET_DAILY || this.kind === WIDGET_NEW) {
                this.templateSection()
              }
              if (this.targetLocked) { this.sectionLabel('原 WebDAV 目标需要会员，请选择本地库后再保存。') }
              this.actions('保存卡片')
            } else {
              Text('无法设置卡片').fontSize(Theme.FS_TITLE).fontWeight(FontWeight.Bold).fontColor(Theme.TEXT_PRIMARY)
              Text(this.message).fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY)
                .textAlign(TextAlign.Center).width('90%')
              Button('关闭').height(40).backgroundColor(Theme.CHIP).fontColor(Theme.TEXT_SECONDARY)
                .onClick(() => { this.exit(); })
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Center)
          .enabled(!this.savingConfig)
        }
        .width('100%')
        .constraintSize({ maxHeight: '88%' })
        .scrollBar(BarState.Auto)
      }
    }
    .width('100%')
    .height('100%')
  }
}
