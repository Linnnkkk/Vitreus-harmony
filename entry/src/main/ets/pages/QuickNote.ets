import { MiniWeb } from '../common/MiniWeb';
import common from '@ohos.app.ability.common';
import { QuickCapture, QuickCaptureFormattingOptions, VaultEntry, CaptureContext } from '../common/QuickCapture';
import { SuccessCheck } from '../components/SuccessCheck';
import { hapticSuccess, hapticLight } from '../common/Haptics';
import { GlassCard } from '../components/GlassCard';
import { Theme } from '../common/Theme';
import { fileIo as fs } from '@kit.CoreFileKit';
import { RemoteCapture } from '../common/RemoteCapture';
import { CaptureRemoteTarget, WebDavQuickTarget, RemoteCaptureService } from '../common/RemoteCaptureService';
import { CaptureModeSettings } from '../common/CaptureModeSettings';
import { CapturePathTemplates } from '../common/CapturePathTemplate';
import { WidgetConfig, WidgetStore, WIDGET_QUICK } from '../common/WidgetStore';
import { TemplaterCapture } from '../common/TemplaterCapture';
import { CaptureNode } from '../common/CaptureNode';
import { WebDavSettings } from '../common/WebDavSettings';
import { webview } from '@kit.ArkWeb';
import { ensurePermissions, LOCATION_PERMISSIONS } from '../common/AppPermissions';

// 本次速记要先用 Templater 模板建的文件
class TemplatePlan {
  vault: string = '';
  vaultName: string = '';
  fingerprint: string = '';
  path: string = '';
  template: string = '';
}

const TEMPLATE_READY_TIMEOUT_MS = 30000;
// 模板脚本可能定位、联网（如取天气、节假日），给足时间
const TEMPLATE_RUN_TIMEOUT_MS = 60000;

interface QuickNoteDraft {
  version: number;
  text: string;
  isTask: boolean;
  addTime: boolean;
  intentId?: string;
  remoteVaultId?: string;
  remoteVaultFingerprint?: string;
  remoteMode?: boolean;
  localVaultPath?: string;
}

// 速记输入页（ShareAbility 宿主）：桌面小组件直达
// 输入 → 保存追加 Inbox.md → 对勾动效 1.2s 自动退出；多库时可点选目标库
@Entry
@Component
struct QuickNote {
  @State private text: string = '';
  @State private isTask: boolean = false;
  @State private addTime: boolean = true;
  @State private vaultName: string = '';
  private vaultPath: string = '';
  private draftLocalPath: string = '';
  private draftRemoteMode: boolean | undefined = undefined;
  @State private vaultOptions: string[] = [];
  @State private saved: boolean = false;
  @State private saveFailed: boolean = false;
  @State private saving: boolean = false;
  @State private emptyHint: boolean = false;
  @State private leaving: boolean = false;
  @State private restored: boolean = false;
  private closeTimer: number = -1;
  private leaveTimer: number = -1;
  private pageGeneration: number = 0;
  @State private choosingVault: boolean = false;
  @State private destination: string = 'Inbox.md';
  @State private remoteMode: boolean = false;
  @State private remoteVaults: CaptureRemoteTarget[] = [];
  @State private remoteVaultId: string = '';
  @State private remoteVaultFingerprint: string = '';
  @State private remoteLoading: boolean = false;
  @State private remoteError: string = '';
  @State private saveError: string = '';
  private intentId: string = RemoteCapture.newIntent();
  private remoteSeq: number = 0;
  private abandoning: boolean = false;
  private destinationRefreshTimer: number = -1;
  // 页面会话内复用同一份 vault 列表，避免预览/保存重复扫描文件系统。
  private vaultEntries: VaultEntry[] = [];
  // Templater 模板：隐藏的精简 Obsidian（只加载 Templater），打字期间预热
  @State private tplUrl: string = '';
  @State private tplHint: string = '';
  @State private tplFallback: boolean = false;
  private tplCtrl: webview.WebviewController = new webview.WebviewController();
  private tplWarm: Promise<boolean> | null = null;
  private tplGeneration: number = 0;
  private tplVault: string = '';
  private tplFingerprint: string = '';
  // 隐藏实例里发现这个库没装 Templater：照常追加，不套模板
  private tplMissing: boolean = false;
  private skipTemplate: boolean = false;

  private cardForm: string = '';
  private cardConfig: WidgetConfig | undefined = undefined;

  private cardRules(): CapturePathTemplates | undefined {
    const card = this.cardConfig;
    if (card === undefined || !card.quickCustom || !QuickCapture.isPremiumFeature()) { return undefined; }
    return { version: 1, quickNotePath: card.quickPath, quickNoteHeading: card.quickHeading, clipPath: '' };
  }

  private templateFor(context: common.UIAbilityContext): string {
    if (!QuickCapture.isPremiumFeature()) { return ''; }
    return this.cardRules() !== undefined ? (this.cardConfig?.template ?? '') : TemplaterCapture.load(context).template;
  }

  private targetLabel(context: common.UIAbilityContext, text: string): string {
    const capture = QuickCapture.createQuickCaptureContextAt(context, text, Date.now(), this.cardRules(),
      this.vaultPath || undefined);
    return (capture.quickPathError ?? '') !== '' ? '路径无法展开' : capture.quickPath;
  }

  aboutToAppear(): void {
    const ctx0 = getContext(this) as common.UIAbilityContext;
    const form = AppStorage.get<string>('quickNoteForm') ?? '';
    this.cardForm = /^\d+$/.test(form) ? form : '';
    const config = this.cardForm !== '' ? WidgetStore.get(ctx0.filesDir, this.cardForm) : undefined;
    this.cardConfig = config?.kind === WIDGET_QUICK ? config : undefined;
    const draft = this.loadDraft(ctx0);
    if (draft !== '') {
      this.text = draft;
      this.restored = true;
    }
    this.remoteMode = this.draftRemoteMode ?? CaptureModeSettings.isRemote(ctx0);
    if (this.remoteMode) {
      this.loadRemoteVaults();
    } else {
      this.refreshVaults(ctx0);
      this.destination = this.targetLabel(ctx0, this.text);
      // 自定义根需先在本进程激活授权（小组件冷启动时本地服务还没跑）
      QuickCapture.prepareRoot(ctx0).then((custom: boolean) => {
        if (custom && !this.remoteMode) {
          this.refreshVaults(ctx0);
          this.destination = this.targetLabel(ctx0, this.text);
        }
        // 这次速记大概率要按模板新建文件：趁打字时预热
        const plan = this.templatePlan(ctx0, this.text, Date.now());
        if (plan !== undefined) { this.warmTemplater(ctx0, plan.vaultName); }
      }).catch((e: Error) => {
        if (!this.remoteMode) { this.saveFailed = true; }
      });
    }
    // 聚焦由 TextArea 的 defaultFocus(true) 承担（controller.requestFocus 在本 SDK 不存在）
  }

  onPageShow(): void {
    const savedText = AppStorage.get<string>('remoteCaptureQuickSavedText') ?? '';
    if (this.cardForm === '' && savedText !== '' && savedText === this.text.trim()) {
      this.text = '';
      this.restored = false;
      this.saveDraft(getContext(this) as common.UIAbilityContext, '');
      AppStorage.setOrCreate('remoteCaptureQuickSavedText', '');
    }
  }

  // 草稿落盘到 filesDir：进程被杀也不丢（此前存在 AppStorage 内存里）
  private draftFile(ctx: common.UIAbilityContext, form: string = this.cardForm): string {
    return ctx.filesDir + (form !== '' ? '/quick_note_draft-' + form + '.txt' : '/quick_note_draft.txt');
  }

  private formatOptions(): QuickCaptureFormattingOptions {
    return { isTask: this.isTask, addTime: this.addTime };
  }

  private previewEntry(): string {
    return QuickCapture.formatEntry(this.text, '', this.formatOptions());
  }

  private loadDraft(ctx: common.UIAbilityContext): string {
    try {
      const f = this.draftFile(ctx);
      if (!fs.accessSync(f)) {
        const legacy = this.draftFile(ctx, '');
        if (this.cardForm === '' || !fs.accessSync(legacy)) { return ''; }
        // 升级前所有卡片共用一个草稿。原子移动到第一个没有独立草稿的卡片；失败时保留原文件。
        fs.renameSync(legacy, f);
      }
      const raw = fs.readTextSync(f);
      // 新草稿正文与选项同文件保存；旧纯文本草稿仍可直接恢复。
      try {
        const draft = JSON.parse(raw) as QuickNoteDraft;
        if (draft.version === 1 && typeof draft.text === 'string' &&
          typeof draft.isTask === 'boolean' && typeof draft.addTime === 'boolean') {
          this.isTask = draft.isTask;
          this.addTime = draft.addTime;
          if (draft.intentId && /^[a-zA-Z0-9-]+$/.test(draft.intentId)) { this.intentId = draft.intentId; }
          this.remoteVaultId = typeof draft.remoteVaultId === 'string' ? draft.remoteVaultId : '';
          this.remoteVaultFingerprint = typeof draft.remoteVaultFingerprint === 'string' ? draft.remoteVaultFingerprint : '';
          if (draft.text.trim() !== '') {
            this.draftRemoteMode = typeof draft.remoteMode === 'boolean' ? draft.remoteMode : undefined;
            this.draftLocalPath = typeof draft.localVaultPath === 'string' ? draft.localVaultPath : '';
          }
          return draft.text;
        }
      } catch (e) {
        // 旧草稿不是 JSON，不影响恢复正文。
      }
      // 只迁移明确的首行任务标记，不把“09:30 开会”这样的正文当元数据删掉。
      const task = raw.match(/^(?:[-*+]\s+)?\[ \]\s*/);
      if (task !== null) {
        this.isTask = true;
        return raw.substring(task[0].length);
      }
      return raw;
    } catch (e) {
      return '';
    }
  }

  private saveDraft(ctx: common.UIAbilityContext, value: string, required: boolean = false): void {
    try {
      const draft: QuickNoteDraft = {
        version: 1, text: value, isTask: this.isTask, addTime: this.addTime,
        intentId: this.intentId, remoteVaultId: this.remoteVaultId, remoteMode: this.remoteMode,
        remoteVaultFingerprint: this.remoteVaultFingerprint,
        localVaultPath: this.draftLocalPath || this.vaultPath
      };
      const path = this.draftFile(ctx);
      const h = fs.openSync(path + '.tmp', fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try { fs.writeSync(h.fd, JSON.stringify(draft)); } finally { fs.closeSync(h); }
      fs.renameSync(path + '.tmp', path);
    } catch (e) {
      if (required) { throw new Error('草稿保存失败，尚未写入远程库，请重试'); }
    }
  }

  private refreshVaults(context: common.UIAbilityContext): void {
    // 有库时一次扫描即可；只有无库时才调用 resolveVault 触发默认库创建，再重新读取。
    let latest: VaultEntry[] = QuickCapture.listVaults(context);
    if (latest.length === 0) {
      QuickCapture.resolveVault(context);
      latest = QuickCapture.listVaults(context);
    }
    this.vaultEntries = latest;
    this.vaultOptions = latest.map((v: VaultEntry) => v.name);
    if (this.draftLocalPath !== '') {
      const restored = latest.find((entry: VaultEntry) => entry.path === this.draftLocalPath);
      this.vaultPath = restored?.path ?? '';
      this.vaultName = restored?.name ?? '';
      if (restored === undefined && latest.length > 0) {
        this.saveError = '草稿原来的笔记库已不可用，请重新选择笔记库';
        this.saveFailed = true;
      }
      return;
    }
    const wantedPath: string = AppStorage.get<string>('activeVaultPath') ?? '';
    const wantedName: string = AppStorage.get<string>('activeVault') ?? '';
    let current: VaultEntry[] = latest.filter((v: VaultEntry) => v.path === wantedPath);
    if (current.length === 0 && wantedName !== '') {
      current = latest.filter((v: VaultEntry) => v.name === wantedName);
    }
    const selected = current.length > 0 ? current[0] : latest[0];
    this.vaultPath = selected?.path ?? '';
    this.vaultName = selected?.name ?? '';
  }

  private switchMode(remote: boolean): void {
    if (this.saving || this.remoteMode === remote) { return; }
    const context = getContext(this) as common.UIAbilityContext;
    if (!CaptureModeSettings.save(context, remote)) {
      this.saveError = '捕获目标保存失败，请重试';
      this.saveFailed = true;
      return;
    }
    this.intentId = RemoteCapture.newIntent();
    this.remoteMode = remote;
    this.remoteSeq++;
    this.remoteLoading = false;
    this.saveFailed = false;
    if (remote) {
      this.loadRemoteVaults();
    } else {
      this.refreshVaults(context);
      this.destination = this.targetLabel(context, this.text);
    }
    this.saveDraft(context, this.text);
  }

  private async loadRemoteVaults(): Promise<void> {
    const seq = ++this.remoteSeq;
    this.remoteError = '';
    this.remoteLoading = false;
    this.remoteVaults = [];
    const wantedVault = this.remoteVaultId;
    const context = getContext(this) as common.UIAbilityContext;
    RemoteCaptureService.restore(context);
    this.remoteLoading = true;
    try {
      const vaults = await RemoteCaptureService.list(context);
      if (seq !== this.remoteSeq || !this.remoteMode) { return; }
      this.remoteVaults = vaults;
      if (wantedVault === '' && vaults.length === 1) {
        this.remoteVaultId = vaults[0].id;
        this.remoteVaultFingerprint = vaults[0].webDavFingerprint ?? '';
      }
      if (wantedVault.startsWith('webdav:') && this.remoteVaultFingerprint === '') {
        // 旧草稿的连接身份以已存在的操作快照为准。
        const legacy = vaults.find((v: CaptureRemoteTarget) => v.id === wantedVault);
        if (legacy !== undefined && RemoteCaptureService.matchesSavedWebDavTarget(context, legacy, this.intentId)) {
          this.remoteVaultFingerprint = legacy.webDavFingerprint ?? '';
        }
      }
      if (wantedVault !== '' && this.selectedRemoteVault() === undefined && vaults.length > 0) {
        this.saveError = '草稿原来的远程库已不可用，请重新选择笔记库';
        this.saveFailed = true;
      }
      if (vaults.length === 0) { this.remoteError = '服务器没有可用的笔记库'; }
      this.prewarmRemoteTemplate();
    } catch (e) {
      if (seq === this.remoteSeq && this.remoteMode) { this.remoteError = (e as Error).message || '连接远程服务器失败'; }
    } finally {
      if (seq === this.remoteSeq) { this.remoteLoading = false; }
    }
  }

  private selectedRemoteVault(): CaptureRemoteTarget | undefined {
    const matches = this.remoteVaults.filter((v: CaptureRemoteTarget) => v.id === this.remoteVaultId &&
      (v.webDavFingerprint ?? '') === (this.remoteVaultFingerprint ?? ''));
    return matches.length === 1 ? matches[0] : undefined;
  }

  private remoteName(): string {
    return this.selectedRemoteVault()?.name ?? '';
  }

  private showSaved(): void {
    if (this.destinationRefreshTimer !== -1) {
      clearTimeout(this.destinationRefreshTimer);
      this.destinationRefreshTimer = -1;
    }
    this.saveDraft(getContext(this) as common.UIAbilityContext, '');
    this.getUIContext().animateTo({ duration: Theme.MS_SWAP, curve: Curve.FastOutSlowIn }, () => {
      this.saved = true;
    });
    this.closeTimer = setTimeout(() => {
      this.closeTimer = -1;
      this.leave();
    }, 480);
  }

  private async doSave(): Promise<void> {
    if (this.saving || this.saved) {
      return;
    }
    const generation = this.pageGeneration;
    const context = getContext(this) as common.UIAbilityContext;
    const content = this.text.trim();
    if (content === '') {
      this.emptyHint = true;
      return;
    }
    if (this.remoteMode) {
      const vault = this.selectedRemoteVault();
      if (vault === undefined) {
        this.saveError = this.remoteError || '请先选择远程笔记库';
        this.saveFailed = true;
        return;
      }
      this.saving = true;
      this.saveFailed = false;
      this.tplFallback = false;
      this.emptyHint = false;
      const rules = this.cardRules();
      try {
        this.saveDraft(context, this.text, true);
        // 同一次速记重试时沿用第一次的时间，路径与模板日期都不变
        const prior = RemoteCapture.loadOperation(context, this.intentId);
        const capturedAt = prior !== undefined ? prior.capturedAt : Date.now();
        // WebDAV：目标文件还不存在且设置了模板 → 先由 Templater 在挂载的 WebDAV 库里建好，再照常远程追加
        if (!this.skipTemplate && prior === undefined && QuickCapture.isPremiumFeature() &&
          this.templateFor(context) !== '') {
          const target = await RemoteCaptureService.webDavQuickTarget(context, content, vault, capturedAt, rules);
          if (generation !== this.pageGeneration) { return; }
          if (target !== undefined && !target.exists) {
            const plan = new TemplatePlan();
            plan.vaultName = target.ignisVault;
            plan.fingerprint = target.fingerprint;
            plan.path = target.path;
            plan.template = this.templateFor(context);
            const error = await this.applyTemplate(context, plan, capturedAt);
            if (generation !== this.pageGeneration) { return; }
            if (error !== '') {
              this.saveError = error;
              this.saveFailed = true;
              this.tplFallback = true;
              return;
            }
          }
        }
        const op = await RemoteCaptureService.capture(context, content, this.isTask, this.addTime, 'quick', vault,
          this.intentId, capturedAt, rules);
        // 远程请求可能已经提交，但旧页面不能再清除同一张卡片的新草稿或关闭新页面。
        if (generation !== this.pageGeneration) { return; }
        this.destination = op.quickPath;
        this.showSaved();
      } catch (e) {
        if (generation === this.pageGeneration) {
          this.saveError = (e as Error).message || '远程保存失败，内容已保留，请重试';
          this.saveFailed = true;
        }
      } finally {
        if (generation === this.pageGeneration) { this.saving = false; }
      }
      return;
    }
    this.saveError = '';
    this.saving = true;
    this.emptyHint = false;
    this.saveFailed = false;
    this.tplFallback = false;
    try {
      // 只在尚未选到库时进行目录解析。写失败后重新选库会悄悄改写目标。
      const selected = this.vaultPath;
      if (selected === '' && this.draftLocalPath !== '') {
        throw new Error('草稿原来的笔记库已不可用，内容已保留，请重新选择笔记库');
      }
      if (selected !== '') {
        await QuickCapture.prepareRoot(context);
        if (generation !== this.pageGeneration) { return; }
        if (!QuickCapture.listVaults(context).some((entry: VaultEntry) => entry.path === selected)) {
          throw new Error('原笔记库已不可用，内容已保留，请重新选择笔记库');
        }
      }
      const vault = selected || await QuickCapture.resolveVaultAsync(context);
      if (generation !== this.pageGeneration) { return; }
      if (vault === '') { throw new Error('找不到可写入的本地笔记库，内容已保留'); }
      const capturedAt = Date.now();
      const rules = this.cardRules();
      const options = this.formatOptions();
      const capture = QuickCapture.createQuickCaptureContextAt(context, content, capturedAt, rules, vault);
      if (capture.quickPathError) { throw new Error('保存路径无法展开：' + capture.quickPathError + '。内容已保留'); }
      this.destination = capture.quickPath;
      const plan = this.skipTemplate ? undefined : this.templatePlan(context, content, capturedAt, capture);
      if (plan !== undefined) {
        const error = await this.applyTemplate(context, plan, capturedAt);
        if (generation !== this.pageGeneration) { return; }
        if (error !== '') {
          this.tplFallback = true;
          throw new Error(error);
        }
      }
      if (rules !== undefined && !QuickCapture.isPremiumFeature()) {
        throw new Error('会员权益已变更，内容已保留，请重新保存');
      }
      const line = QuickCapture.appendInboxWithContext(capture, content, '', options, rules === undefined);
      if (line === '') { throw new Error('无法写入 ' + capture.quickPath + '，内容已保留，请检查写入权限'); }
      this.showSaved();
    } catch (e) {
      if (generation === this.pageGeneration) {
        this.saveError = (e as Error).message || '本地保存失败，内容已保留';
        this.saveFailed = true;
      }
    } finally {
      if (generation === this.pageGeneration) { this.saving = false; }
    }
  }

  // ── Templater 模板 ──

  private templatePlan(context: common.UIAbilityContext, text: string, at: number,
    target?: CaptureContext): TemplatePlan | undefined {
    if (this.remoteMode || !QuickCapture.isPremiumFeature()) { return undefined; }
    const template = this.templateFor(context);
    if (template === '') { return undefined; }
    const capture = target ?? QuickCapture.createQuickCaptureContextAt(context, text, at, this.cardRules(),
      this.vaultPath || undefined);
    if (capture.vault === '' || capture.quickPathError || fs.accessSync(capture.vault + '/' + capture.quickPath)) { return undefined; }
    if (!TemplaterCapture.pluginEnabled(capture.vault)) { return undefined; }
    const plan = new TemplatePlan();
    plan.vault = capture.vault;
    plan.vaultName = QuickCapture.vaultName(capture.vault);
    plan.path = capture.quickPath;
    plan.template = template;
    return plan;
  }

  // WebDAV 速记：目标文件在 WebDAV 上还不存在且设置了模板，就趁打字时预热（打开的是本地服务里挂载的这个 WebDAV 库）
  private prewarmRemoteTemplate(): void {
    const context = getContext(this) as common.UIAbilityContext;
    const vault = this.selectedRemoteVault();
    if (vault === undefined || !QuickCapture.isPremiumFeature() || this.templateFor(context) === '') { return; }
    const seq = this.remoteSeq;
    RemoteCaptureService.webDavQuickTarget(context, this.text, vault, Date.now(), this.cardRules())
      .then((target: WebDavQuickTarget | undefined) => {
        if (target !== undefined && !target.exists && this.remoteMode && !this.saving &&
          this.remoteSeq === seq && this.remoteVaultId === vault.id &&
          this.remoteVaultFingerprint === (vault.webDavFingerprint ?? '')) {
          this.warmTemplater(context, target.ignisVault, target.fingerprint);
        }
      }).catch(() => { /* 预判失败不影响速记，保存时再判断 */ });
  }

  private templateScriptForVault(vaultName: string, script: string, remote: boolean = false): string {
    // 地址相同也可能命中同名本地库。检查实际启动的库和本次脚本在同一调用内执行。
    return "(function(expected,id,remote){var v=window.__vaultConfig;" +
      "if(window.location.href!==expected||!v||v.id!==id||(v.remote===true)!==remote)return '';return " + script + ";})(" +
      JSON.stringify(TemplaterCapture.headlessUrl(vaultName)) + ',' + JSON.stringify(vaultName) + ',' + String(remote) + ");";
  }

  private warmTemplater(context: common.UIAbilityContext, vaultName: string, fingerprint: string = ''): Promise<boolean> {
    if (this.tplWarm !== null && this.tplVault === vaultName && this.tplFingerprint === fingerprint) { return this.tplWarm; }
    this.tplVault = vaultName;
    this.tplFingerprint = fingerprint;
    this.tplMissing = false;
    const generation = ++this.tplGeneration;
    const warm = (async (): Promise<boolean> => {
      if (!await CaptureNode.ensureRunning(context) || this.tplGeneration !== generation) { return false; }
      if (fingerprint !== '' && !WebDavSettings.runtimeMatches(context.filesDir, vaultName, fingerprint)) { return false; }
      this.tplUrl = TemplaterCapture.headlessUrl(vaultName);
      try { this.tplCtrl.loadUrl(this.tplUrl); } catch (e) { /* 还没挂载：由 Web 的 src 加载 */ }
      const started = Date.now();
      while (this.tplGeneration === generation && Date.now() - started < TEMPLATE_READY_TIMEOUT_MS) {
        const state = await this.evalJs(this.templateScriptForVault(vaultName, TemplaterCapture.readyProbe(), fingerprint !== ''));
        if (this.tplGeneration !== generation) { return false; }
        if (state === '1') { return true; }
        if (state === 'none') { this.tplMissing = true; return false; }
        await this.sleep(250);
      }
      return false;
    })();
    this.tplWarm = warm;
    // 失败的预热不缓存，保存时可以重试
    warm.then((ok: boolean) => { if (!ok && this.tplWarm === warm) { this.tplWarm = null; } });
    return warm;
  }

  private async applyTemplate(context: common.UIAbilityContext, plan: TemplatePlan, at: number): Promise<string> {
    this.tplHint = '正在按模板生成…';
    try {
      const remote = plan.fingerprint !== '';
      const warmed = await this.warmTemplater(context, plan.vaultName, plan.fingerprint);
      if (remote && !WebDavSettings.runtimeMatches(context.filesDir, plan.vaultName, plan.fingerprint)) {
        return '模板所在的 WebDAV 连接尚未生效或已变更。内容已保留，请重启后重试。';
      }
      if (!warmed) {
        // 这个库没装 Templater：和本地库一样，照常追加
        if (this.tplVault === plan.vaultName && this.tplFingerprint === plan.fingerprint && this.tplMissing) { return ''; }
        return '模板没能准备好（本地服务或 Templater 未就绪）。内容已保留，可以重试或不用模板保存。';
      }
      if (!QuickCapture.isPremiumFeature()) { return '会员权益已变更，内容已保留，请重新保存。'; }
      const generation = this.tplGeneration;
      if (this.tplVault !== plan.vaultName || this.tplFingerprint !== plan.fingerprint) {
        return '模板目标已切换，内容已保留，请重新保存。';
      }
      const create = TemplaterCapture.createScript(plan.path, plan.template, at);
      const dispatched = await this.evalJs(this.templateScriptForVault(plan.vaultName,
        '(function(){' + create + ';return "started";})()', remote));
      if (dispatched !== 'started') { return '模板所在的笔记库尚未就绪，内容已保留，请重新保存。'; }
      const started = Date.now();
      while (Date.now() - started < TEMPLATE_RUN_TIMEOUT_MS) {
        if (Date.now() - started > 4000) { this.tplHint = '模板正在执行（可能在定位或联网）…'; }
        const raw = await this.evalJs(this.templateScriptForVault(plan.vaultName, TemplaterCapture.resultProbe(), remote));
        if (this.tplGeneration !== generation) { return '模板目标已切换，内容已保留，请重新保存。'; }
        if (raw !== '') {
          const result = JSON.parse(raw) as Record<string, Object>;
          if (result['ok'] === true) { return ''; }
          return '按模板生成失败：' + String(result['error'] ?? '未知原因') + '。内容已保留。';
        }
        await this.sleep(150);
      }
      return '按模板生成超时。内容已保留，可以重试或不用模板保存。';
    } catch (e) {
      return '按模板生成失败：' + ((e as Error).message || '未知原因') + '。内容已保留。';
    } finally {
      this.tplHint = '';
    }
  }

  // runJavaScript 的返回值是 JSON 序列化后的结果：字符串会带引号
  private evalJs(script: string): Promise<string> {
    return new Promise<string>((resolve) => {
      try {
        this.tplCtrl.runJavaScript(script).then((result: string) => {
          let value = result ?? '';
          try { const parsed = JSON.parse(value) as Object; if (typeof parsed === 'string') { value = parsed; } } catch (e) { /* 原样 */ }
          resolve(value);
        }).catch(() => { resolve(''); });
      } catch (e) {
        resolve('');
      }
    });
  }

  private sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve) => { setTimeout(resolve, ms); });
  }

  // 取消/点空白/返回：有内容就静默存草稿再退出（下次打开自动恢复），不再弹"要放弃吗"
  private requestDismiss(): void {
    if (this.saved || this.saving) {
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    this.saveDraft(ctx, this.text);
    hapticLight();
    this.leave();
  }

  // 离场：先淡出再销毁
  private leave(): void {
    if (this.leaving) {
      return;
    }
    this.getUIContext().animateTo({ duration: Theme.MS_LEAVE, curve: Curve.EaseIn }, () => {
      this.leaving = true;
    });
    this.leaveTimer = setTimeout(() => {
      this.leaveTimer = -1;
      const ctx = getContext(this) as common.UIAbilityContext;
      MiniWeb.leaveAbility(ctx);
    }, Theme.MS_LEAVE + 20);
  }

  private discardDraft(): void {
    if (this.saving || this.saved || this.leaving) { return; }
    this.intentId = RemoteCapture.newIntent();
    this.text = '';
    this.isTask = false;
    this.addTime = true;
    this.restored = false;
    const ctx = getContext(this) as common.UIAbilityContext;
    this.saveDraft(ctx, '');
    hapticLight();
  }

  private async chooseVault(): Promise<void> {
    if (this.saving || this.saved || this.choosingVault) {
      return;
    }
    this.choosingVault = true;
    const context = getContext(this) as common.UIAbilityContext;
    try {
      const v = await QuickCapture.resolveVaultAsync(context);
      if (v !== '') {
        this.saveFailed = false;
        this.refreshVaults(context);
      } else {
        this.saveFailed = true;
      }
    } catch (e) {
      this.saveFailed = true;
    } finally {
      this.choosingVault = false;
    }
  }

  onBackPress(): boolean {
    this.requestDismiss();
    return true;
  }

  aboutToDisappear(): void {
    this.pageGeneration++;
    this.remoteSeq++;
    this.tplGeneration++;
    if (this.leaveTimer !== -1) {
      clearTimeout(this.leaveTimer);
      this.leaveTimer = -1;
    }
    if (this.closeTimer !== -1) {
      clearTimeout(this.closeTimer);
      this.closeTimer = -1;
    }
    if (this.destinationRefreshTimer !== -1) {
      clearTimeout(this.destinationRefreshTimer);
      this.destinationRefreshTimer = -1;
    }
    if (!this.saved && !this.abandoning) {
      const ctx = getContext(this) as common.UIAbilityContext;
      this.saveDraft(ctx, this.text);
    }
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      // Templater 用的隐藏 Obsidian：完全透明、不接收点击，只为在后台执行模板
      if (this.tplUrl !== '') {
        Web({ src: this.tplUrl, controller: this.tplCtrl })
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
      // 不再铺整屏遮罩：窗口本身是透明的，只保留卡片，桌面原样透出来。
      // 这里用完全透明的区域接住"点外面关闭"，视觉上不压暗任何东西。
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#00000000')
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
        .onClick(() => {
          this.requestDismiss();
        })

      GlassCard({ faded: this.leaving }) {
        if (this.saved) {
          Column({ space: 10 }) {
            SuccessCheck({
              speed: 3,
              onDone: () => {
                hapticSuccess();
              }
            })
              .width(72)
              .height(72)
            Text('已记下')
              .fontSize(Theme.FS_TITLE)
              .fontWeight(FontWeight.Bold)
              .fontColor(Theme.TEXT_PRIMARY)
            Text((this.remoteMode ? '远程库 · ' + this.remoteName() : '本地库 · ' + this.vaultName) + ' · ' + this.destination)
              .fontSize(Theme.FS_CAPTION)
              .fontColor(Theme.TEXT_TERTIARY)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Center)
          .transition(TransitionEffect.OPACITY.animation({ duration: Theme.MS_SWAP }))
        } else {
          Column({ space: 12 }) {
            // 标题行：左标题，右库胶囊（多库时点开切换）
            Row() {
              Column({ space: 2 }) {
                Text('速记')
                  .fontSize(Theme.FS_TITLE)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(Theme.TEXT_PRIMARY)
                Text(this.remoteMode ? '远程库 · ' + (this.remoteName() || '请选择笔记库') : '本地库 · ' + this.destination)
                  .fontSize(Theme.FS_FOOT)
                  .fontColor(Theme.TEXT_TERTIARY)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

            }
            .width('100%')
            .alignItems(VerticalAlign.Top)

            Row({ space: 8 }) {
              Button('本地库')
                .layoutWeight(1).height(36)
                .backgroundColor(!this.remoteMode ? Theme.ACCENT_DEEP : Theme.CHIP)
                .fontColor(!this.remoteMode ? Color.White : Theme.TEXT_SECONDARY)
                .enabled(!this.saving)
                .onClick(() => { this.switchMode(false); })
              Button('远程库')
                .layoutWeight(1).height(36)
                .backgroundColor(this.remoteMode ? Theme.ACCENT_DEEP : Theme.CHIP)
                .fontColor(this.remoteMode ? Color.White : Theme.TEXT_SECONDARY)
                .enabled(!this.saving)
                .onClick(() => { this.switchMode(true); })
            }.width('100%')
            if (this.remoteMode) {
              Text(RemoteCaptureService.label(getContext(this) as common.UIAbilityContext) || '未配置远程库')
                .fontSize(Theme.FS_FOOT).fontColor(Theme.TEXT_TERTIARY)
                .width('100%').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              if (this.remoteLoading) {
                Text('正在读取远程笔记库…').fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY)
              } else if (this.remoteError !== '') {
                Text(this.remoteError).fontSize(Theme.FS_FOOT).fontColor(Theme.DANGER).width('100%')
                Button('重新连接').height(34).enabled(!this.saving)
                  .onClick(() => { this.loadRemoteVaults(); })
              } else {
                Select(this.remoteVaults.map((v: CaptureRemoteTarget): SelectOption => ({ value: v.name })))
                  .fontColor(Color.White)
                  .optionFontColor(Color.White)
                  .selectedOptionFontColor(Color.White)
                  .optionBgColor('#30365B')
                  .selectedOptionBgColor('#505B96')
                  .backgroundColor('rgba(255,255,255,0.10)')
                  .value(this.remoteName() || '请选择远程笔记库')
                  .enabled(!this.saving)
                  .onSelect((index: number) => {
                    const vault = this.remoteVaults[index];
                    if (vault === undefined) { return; }
                    this.intentId = RemoteCapture.newIntent();
                    this.remoteVaultId = vault.id;
                    this.remoteVaultFingerprint = vault.webDavFingerprint ?? '';
                    this.saveDraft(getContext(this) as common.UIAbilityContext, this.text);
                    this.saveFailed = false;
                  })
              }
            }

            if (!this.remoteMode) {
              Select(this.vaultOptions.map((name: string): SelectOption => ({ value: name })))
                .fontColor(Color.White)
                .optionFontColor(Color.White)
                .selectedOptionFontColor(Color.White)
                .optionBgColor('#30365B')
                .selectedOptionBgColor('#505B96')
                .backgroundColor('rgba(255,255,255,0.10)')
                .value(this.vaultName || '请选择本地笔记库')
                .enabled(!this.saving && this.vaultOptions.length > 0)
                .onSelect((index: number) => {
                  const selected = this.vaultEntries[index];
                  if (selected === undefined) { return; }
                  this.vaultPath = selected.path;
                  this.vaultName = selected.name;
                  this.draftLocalPath = selected.path;
                  this.saveFailed = false;
                  QuickCapture.setActiveVaultPath(selected.path);
                  const context = getContext(this) as common.UIAbilityContext;
                  this.destination = this.targetLabel(context, this.text);
                  this.saveDraft(context, this.text);
                })
            }

            Column({ space: 8 }) {
              Text('记录类型')
                .fontSize(Theme.FS_FOOT)
                .fontColor(Theme.TEXT_TERTIARY)
              Row({ space: 6 }) {
                Text('事项')
                  .layoutWeight(1)
                  .textAlign(TextAlign.Center)
                  .fontSize(Theme.FS_CAPTION)
                  .fontColor(!this.isTask ? Color.White : Theme.TEXT_SECONDARY)
                  .padding({ top: 10, bottom: 10 })
                  .backgroundColor(!this.isTask ? Theme.ACCENT_DEEP : Theme.CHIP)
                  .borderRadius(Theme.R_CONTROL)
                  .enabled(!this.saving)
                  .onClick(() => { hapticLight(); if (this.isTask) { this.intentId = RemoteCapture.newIntent(); } this.isTask = false; this.saveDraft(getContext(this) as common.UIAbilityContext, this.text); })
                Text('待办')
                  .layoutWeight(1)
                  .textAlign(TextAlign.Center)
                  .fontSize(Theme.FS_CAPTION)
                  .fontColor(this.isTask ? Color.White : Theme.TEXT_SECONDARY)
                  .padding({ top: 10, bottom: 10 })
                  .backgroundColor(this.isTask ? Theme.ACCENT_DEEP : Theme.CHIP)
                  .borderRadius(Theme.R_CONTROL)
                  .enabled(!this.saving)
                  .onClick(() => { hapticLight(); if (!this.isTask) { this.intentId = RemoteCapture.newIntent(); } this.isTask = true; this.saveDraft(getContext(this) as common.UIAbilityContext, this.text); })
              }
              .width('100%')
            }
            .width('100%')

            TextArea({ text: this.text, placeholder: '写下此刻想记住的内容' })
              .defaultFocus(true)
              .fontSize(Theme.FS_BODY)
              .enabled(!this.saving)
              .fontColor(Theme.TEXT_PRIMARY)
              .placeholderColor(Theme.TEXT_TERTIARY)
              .placeholderFont({ size: Theme.FS_BODY })
              .backgroundColor(Theme.FIELD)
              .borderRadius(14)
              .border({ width: 1, color: this.emptyHint ? Theme.WARN : Theme.HAIRLINE })
              .constraintSize({ minHeight: 96, maxHeight: 220 })
              .onChange((v: string) => {
                if (this.text !== v) { this.intentId = RemoteCapture.newIntent(); }
                this.text = v;
                this.emptyHint = false;
                if (this.destinationRefreshTimer !== -1) {
                  clearTimeout(this.destinationRefreshTimer);
                }
                this.destinationRefreshTimer = setTimeout(() => {
                  this.destinationRefreshTimer = -1;
                  const ctx = getContext(this) as common.UIAbilityContext;
                  if (!this.remoteMode) { this.destination = this.targetLabel(ctx, this.text); }
                  this.saveDraft(ctx, this.text);
                }, 120);
                if (v.trim() !== '') {
                  this.saveFailed = false;
                }
              })

            if (this.restored && this.text !== '') {
              Row({ space: 8 }) {
                Text('已恢复上次未保存的草稿')
                  .fontSize(Theme.FS_FOOT)
                  .fontColor(Theme.TEXT_TERTIARY)
                  .layoutWeight(1)
                Text('清空')
                  .fontSize(Theme.FS_FOOT)
                  .fontColor(Theme.ACCENT)
                  .padding({ left: 8, right: 4, top: 4, bottom: 4 })
                  .enabled(!this.saving)
                  .onClick(() => {
                    this.discardDraft();
                  })
              }
              .width('100%')
              .transition(TransitionEffect.OPACITY.animation({ duration: Theme.MS_SWAP }))
            }

            if (this.vaultName === '' && !this.remoteMode) {
              Text('尚未找到笔记库（先在应用内完成初始化）')
                .fontSize(Theme.FS_FOOT)
                .fontColor(Theme.DANGER)
                .width('100%')
              Button(this.choosingVault ? '选择中…' : '选择存储位置')
                .width('100%')
                .height(38)
                .fontSize(13)
                .backgroundColor('rgba(122,136,232,0.18)')
                .fontColor(Theme.TEXT_SECONDARY)
                .borderRadius(13)
                .enabled(!this.saving && !this.choosingVault)
                .onClick(() => {
                  hapticLight();
                  this.chooseVault();
                })
            }

            if (this.emptyHint) {
              Text('先写一点内容，再保存')
                .fontSize(Theme.FS_FOOT)
                .fontColor(Theme.WARN)
                .width('100%')
                .transition(TransitionEffect.OPACITY.animation({ duration: Theme.MS_SWAP }))
            }
            if (this.saveFailed) {
              Text(this.saveError || '保存失败，请重试或先选择存储位置')
                .fontSize(Theme.FS_FOOT)
                .fontColor(Theme.DANGER)
                .width('100%')
                .transition(TransitionEffect.OPACITY.animation({ duration: Theme.MS_SWAP }))
              if (this.tplFallback) {
                Text('不用模板，直接保存')
                  .fontSize(Theme.FS_CAPTION)
                  .fontColor(Theme.ACCENT)
                  .padding({ top: 2, bottom: 2 })
                  .onClick(() => {
                    hapticLight();
                    this.skipTemplate = true;
                    this.tplFallback = false;
                    this.doSave();
                  })
              }
            }
            if (this.tplHint !== '') {
              Text(this.tplHint)
                .fontSize(Theme.FS_FOOT)
                .fontColor(Theme.TEXT_SECONDARY)
                .width('100%')
            }

            if (this.text.trim() !== '') {
              Column({ space: 4 }) {
                Text('保存格式 · 时间以保存时为准')
                  .fontSize(Theme.FS_FOOT)
                  .fontColor(Theme.TEXT_TERTIARY)
                Text(this.previewEntry())
                  .fontSize(Theme.FS_CAPTION)
                  .fontColor(Theme.TEXT_SECONDARY)
                  .width('100%')
                  .maxLines(3)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .width('100%')
              .padding({ left: 12, right: 12, top: 9, bottom: 9 })
              .backgroundColor(Theme.FIELD)
              .borderRadius(12)
            }

            Row({ space: 8 }) {
              Text('添加时间')
                .fontSize(Theme.FS_CAPTION)
                .fontColor(Theme.TEXT_SECONDARY)
                .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.addTime })
                .selectedColor(Theme.ACCENT)
                .enabled(!this.saving)
                .onChange((value: boolean) => {
                  if (this.addTime !== value) { this.intentId = RemoteCapture.newIntent(); }
                  this.addTime = value;
                  this.saveDraft(getContext(this) as common.UIAbilityContext, this.text);
                })
            }
            .width('100%')

            Row({ space: 8 }) {
              Button(this.saving ? '保存中…' : '保存')
                .height(44)
                .width('100%')
                .fontSize(Theme.FS_BODY)
                .fontWeight(FontWeight.Medium)
                .linearGradient({ angle: 90, colors: [[Theme.ACCENT, 0], [Theme.ACCENT_DEEP, 1]] })
                .fontColor(Color.White)
                .borderRadius(Theme.R_CONTROL)
                .padding({ left: 22, right: 22 })
                .enabled(!this.saving)
                .stateStyles({
                  pressed: { .scale({ x: 0.96, y: 0.96 }) }
                })
                .onClick(() => {
                  hapticLight();
                  this.doSave();
                })
            }
            .width('100%')
            .margin({ top: 4 })
            .alignItems(VerticalAlign.Center)
          }
          .width('100%')
          .transition(TransitionEffect.OPACITY.animation({ duration: Theme.MS_SWAP }))
        }
      }
    }
    .width('100%')
    .height('100%')
  }

}
