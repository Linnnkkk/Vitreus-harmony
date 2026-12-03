import common from '@ohos.app.ability.common';
import { fileIo as fs, picker, fileUri } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Want } from '@kit.AbilityKit';
import { VipService } from './VipService';
import { CapturePathSettings } from './CapturePathSettings';
import { CapturePathTemplate, CapturePathTemplates } from './CapturePathTemplate';
import { VaultRootSettings } from './VaultRootSettings';

const DOMAIN = 0x0000;
const TAG = 'QuickCapture';

// 默认库名（用户拍板 2026-09-17）：自动建的库叫 vault（ignis 的 "My Vault" 约定不再沿用）
const DEFAULT_VAULT_NAME = 'vault';
// 删除的笔记由 Ignis 挪到库根目录下的这个文件夹（与 ignis config.js 的 TRASH_BIN_NAME 一致），它不是库
const TRASH_BIN_NAME = 'Vitreus 回收站';

export interface QuickCaptureFormattingOptions {
  isTask: boolean;
  addTime: boolean;
}

// T0 快捷捕获共用层（v1.2.0）：分享速记 + 小组件速记 + 网页剪藏
// 设计约束：不依赖 ignis 是否在跑（冷启分享场景 ignis 未启动）→ 一律直写 fs
export class QuickCapture {
  // 最近一次 vault 解析过程（调试面板用）
  static lastVaultDebug: string = '';

  static isPremiumFeature(): boolean {
    return VipService.isVip();
  }

  static previewQuickTarget(context: common.UIAbilityContext, text: string): string {
    const capture = QuickCapture.createQuickCaptureContextAt(context, text, Date.now());
    return capture.quickPath;
  }

  static destinationLabel(context: common.UIAbilityContext, text: string): string {
    const target = QuickCapture.previewQuickTarget(context, text);
    return target === 'Inbox.md' ? 'Inbox.md' : '自定义规则';
  }

  static createCaptureContext(context: common.UIAbilityContext, title: string, site: string): CaptureContext {
    return QuickCapture.createCaptureContextAt(context, title, site, Date.now());
  }

  static createCaptureContextAt(context: common.UIAbilityContext, title: string, site: string,
    capturedAt: number): CaptureContext {
    const settings = CapturePathSettings.load(context);
    return QuickCapture.createCaptureContextAtWithSettings(context, title, site, capturedAt, settings);
  }

  private static createCaptureContextAtWithSettings(context: common.UIAbilityContext, title: string, site: string,
    capturedAt: number, settings: CapturePathTemplates, vaultOverride?: string, strictPath: boolean = false,
    clipping: boolean = false): CaptureContext {
    const vault = vaultOverride ?? QuickCapture.resolveVault(context);
    const vaultName = QuickCapture.vaultName(vault);
    const actualTitle = title.trim() !== '' ? title.trim() : '速记';
    const actualSite = site.trim() !== '' ? site.trim() : '无站点';
    let quickPath = 'Inbox.md';
    let quickHeading = '';
    let quickPathError = '';
    let clipPath = '';
    if (vault !== '' && QuickCapture.isPremiumFeature()) {
      const quickValues = CapturePathTemplate.makeValues(capturedAt, actualTitle, '速记', vaultName);
      const pathTemplate = clipping ? (settings.clipRecordPath ?? settings.quickNotePath) : settings.quickNotePath;
      const heading = clipping ? (settings.clipRecordHeading ?? settings.quickNoteHeading) : settings.quickNoteHeading;
      const headingCheck = CapturePathTemplate.validateHeading(heading);
      if (headingCheck.valid) {
        quickHeading = heading.trim();
      }
      if (pathTemplate !== '') {
        const quick = CapturePathTemplate.expand(pathTemplate, quickValues);
        if (quick.valid) {
          quickPath = quick.path;
        } else if (strictPath) {
          quickPathError = quick.error;
        }
      }
      if (settings.clipPath !== '') {
        const clipValues = CapturePathTemplate.makeValues(capturedAt, actualTitle, actualSite, vaultName);
        const clip = CapturePathTemplate.expand(settings.clipPath, clipValues);
        // 剪藏正文不能写到索引目标，也不能写到旧版 Inbox 根文件。
        if (clip.valid && clip.path !== 'Inbox.md' && clip.path !== quickPath) {
          clipPath = clip.path;
        }
      }
    }
    return {
      vault: vault,
      vaultName: vaultName,
      capturedAt: capturedAt,
      title: actualTitle,
      site: actualSite,
      quickPath: quickPath,
      quickHeading: quickHeading,
      quickPathError: quickPathError,
      clipPath: clipPath
    };
  }

  // 速记回退和纯文本分享共用的上下文入口，标题严格取正文首个非空行。
  static createQuickCaptureContextAt(context: common.UIAbilityContext, text: string,
    capturedAt: number, settings?: CapturePathTemplates, vaultOverride?: string): CaptureContext {
    return QuickCapture.createCaptureContextAtWithSettings(context, QuickCapture.firstLine(text), '速记', capturedAt,
      settings ?? CapturePathSettings.load(context), vaultOverride, settings !== undefined);
  }

  // 网页剪藏在抓取完成后才知道标题，但仍沿用抓取开始时传入的时间戳。
  static createClipCaptureContextAt(context: common.UIAbilityContext, title: string, url: string,
    metadata: ClipMetadata | undefined, capturedAt: number, vaultOverride?: string): CaptureContext {
    const actualTitle = title.trim() !== '' ? title.trim() : '网页剪藏';
    const site = metadata !== undefined && metadata.site !== '' ? metadata.site :
      CapturePathTemplate.hostFromUrl(url);
    return QuickCapture.createCaptureContextAtWithSettings(context, actualTitle, site, capturedAt,
      CapturePathSettings.load(context), vaultOverride, false, true);
  }

  // ── vault 根定位 ──
  // 真实 VAULT_ROOT = NodeTest 用 DOWNLOAD 模式 picker 拿到的 Download 区目录
  // （node_embed.cpp: vaultOverride 探针通过则用它，失败才退回沙箱 filesDir/vaults）
  // 冷启动（app 没开）时必须能拿到，所以做了三重来源 + 沙箱文件落盘：
  //   1. AppStorage 持久键 vaultRootPath（PersistentStorage）
  //   2. 沙箱文件 filesDir/vault-root.txt（同步可读，不依赖 AppStorage 时序）
  //   3. filesDir/vaults（沙箱模式兜底）
  // 三处都没有 → 页面层再用 picker 兜底（见 resolveVaultAsync）

  static vaultRootFile(context: common.UIAbilityContext): string {
    return context.filesDir + '/vault-root.txt';
  }

  static readVaultRootFile(context: common.UIAbilityContext): string {
    try {
      const p = QuickCapture.vaultRootFile(context);
      if (fs.accessSync(p)) {
        return fs.readTextSync(p).trim();
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'readVaultRootFile failed: %{public}s', JSON.stringify(e));
    }
    return '';
  }

  // 记录 vault 根（AppStorage + 沙箱文件双写，确保冷启动可读）
  static saveVaultRoot(context: common.UIAbilityContext, root: string): void {
    if (root === '') {
      return;
    }
    AppStorage.setOrCreate('vaultRootPath', root);
    try {
      const p = QuickCapture.vaultRootFile(context);
      const f = fs.openSync(p, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, root);
      fs.closeSync(f);
      hilog.info(DOMAIN, TAG, 'vault root saved: %{public}s', root);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'saveVaultRoot failed: %{public}s', JSON.stringify(e));
    }
  }

  // 候选 VAULT_ROOT（按优先级）：持久键 → 沙箱文件 → 沙箱默认目录
  private static candidateRoots(context: common.UIAbilityContext): string[] {
    const roots: string[] = [];
    // A selected custom root must be activated in this process before capture.
    // Never include old roots or sandbox when its authorization is unavailable.
    try {
      const config = VaultRootSettings.load(context);
      const nodeUri = AppStorage.get<string>('nodeVaultConfigUri');
      if (nodeUri !== undefined && nodeUri !== config.uri) { return []; }
      if (config.uri !== '') {
        const activeUri = AppStorage.get<string>('customVaultActiveUri') ?? '';
        const activeRoot = AppStorage.get<string>('customVaultActiveRoot') ?? '';
        if (activeUri === config.uri && activeRoot !== '') { return [activeRoot]; }
        // 本进程已激活过授权（如本地服务刚启动）时同步可用；未激活则访问失败，仍返回空
        const direct = new fileUri.FileUri(config.uri).path;
        return direct !== '' && fs.accessSync(direct) ? [direct] : [];
      }
    } catch (e) { return []; }
    const persisted: string = AppStorage.get<string>('vaultRootPath') ?? '';
    if (persisted !== '') {
      roots.push(persisted);
    }
    const fromFile = QuickCapture.readVaultRootFile(context);
    if (fromFile !== '' && roots.indexOf(fromFile) < 0) {
      roots.push(fromFile);
    }
    const sandbox = context.filesDir + '/vaults';
    if (roots.indexOf(sandbox) < 0) {
      roots.push(sandbox);
    }
    return roots;
  }

  // 列出所有库（多库支持）：root 下每个子目录 = 一个库；带 .obsidian 的排前面
  static listVaults(context: common.UIAbilityContext): VaultEntry[] {
    const roots = QuickCapture.candidateRoots(context);
    const found: VaultEntry[] = [];
    const seenPaths: string[] = [];
    for (const root of roots) {
      let names: string[] = [];
      try {
        if (root === '' || !fs.accessSync(root)) {
          continue;
        }
        names = fs.listFileSync(root).map((n: string) => n);
      } catch (e) {
        continue;
      }
      const withMeta: string[] = [];
      const others: string[] = [];
      for (const n of names) {
        if (n.startsWith('.') || n === TRASH_BIN_NAME) {
          continue;
        }
        const p = root + '/' + n;
        try {
          if (!fs.statSync(p).isDirectory()) {
            continue;
          }
        } catch (e) {
          continue;
        }
        if (fs.accessSync(p + '/.obsidian')) {
          withMeta.push(n);
        } else {
          others.push(n);
        }
      }
      const ordered = withMeta.concat(others);
      for (const n of ordered) {
        const fullPath = root + '/' + n;
        if (seenPaths.indexOf(fullPath) < 0) {
          seenPaths.push(fullPath);
          // 显式类型变量：ArkTS 严格模式对匿名对象字面量会报 arkts-no-untyped-obj-literals
          const ent: VaultEntry = { name: n, path: fullPath };
          found.push(ent);
        }
      }
    }
    // 同名库也要能在多库选择页中区分；写入时始终按 path 记忆，避免误落到另一个根目录。
    const nameCounts: Record<string, number> = {};
    for (const v of found) {
      const count: number = nameCounts[v.name] ?? 0;
      nameCounts[v.name] = count + 1;
    }
    const out: VaultEntry[] = [];
    for (const v of found) {
      const displayName = (nameCounts[v.name] ?? 0) > 1 ? v.name + ' (' + v.path + ')' : v.name;
      const ent: VaultEntry = { name: displayName, path: v.path };
      out.push(ent);
    }
    return out;
  }

  // 记住用户选的目标库（多库时用；跨进程持久）。保存完整路径，避免同名库被根目录优先级误选。
  static setActiveVault(name: string): void {
    AppStorage.setOrCreate('activeVault', name);
    // 旧式按名称设置必须清掉旧路径，否则名称选择会被路径记忆覆盖。
    AppStorage.setOrCreate('activeVaultPath', '');
  }

  static setActiveVaultPath(path: string): void {
    AppStorage.setOrCreate('activeVaultPath', path);
    const slash = path.lastIndexOf('/');
    AppStorage.setOrCreate('activeVault', slash >= 0 ? path.substring(slash + 1) : path);
  }

  // 同步解析 vault 目录：优先用户选过的库，其次带 .obsidian 的首个；找不到返回 ''
  static resolveVault(context: common.UIAbilityContext): string {
    const list = QuickCapture.listVaults(context);
    const detail: string[] = [];
    detail.push('库数=' + list.length + ' [' + list.map((v: VaultEntry) => v.name).join(', ') + ']');
    if (list.length > 0) {
      const wantedPath: string = AppStorage.get<string>('activeVaultPath') ?? '';
      if (wantedPath !== '') {
        for (const v of list) {
          if (v.path === wantedPath) {
            detail.push('选中(记忆)=' + v.path);
            QuickCapture.lastVaultDebug = detail.join('\n');
            return v.path;
          }
        }
        // 换过根目录后旧记忆会失效；列表只含当前根下的库，按名称/默认选即可
        detail.push('记忆的库路径不存在: ' + wantedPath);
      }
      const want: string = AppStorage.get<string>('activeVault') ?? '';
      if (want !== '') {
        const matches: VaultEntry[] = list.filter((v: VaultEntry) => v.name === want);
        if (matches.length === 1) {
          detail.push('选中(兼容名称)=' + matches[0].name);
          QuickCapture.lastVaultDebug = detail.join('\n');
          return matches[0].path;
        }
        if (matches.length > 1) {
          detail.push('记忆的库名称有歧义: ' + want);
        } else {
          detail.push('记忆的库不存在: ' + want);
        }
      }
      detail.push('选中(默认)=' + list[0].name);
      QuickCapture.lastVaultDebug = detail.join('\n');
      return list[0].path;
    }
    // Custom selections never implicitly create a vault in a user's directory.
    try { if (VaultRootSettings.load(context).uri !== '') { return ''; } } catch (e) { return ''; }
    // 一个库都没有：根存在则自动建默认库，避免"未找到笔记库"卡死快捷捕获
    for (const root of QuickCapture.candidateRoots(context)) {
      try {
        if (root !== '' && fs.accessSync(root)) {
          const created = QuickCapture.createVault(root, DEFAULT_VAULT_NAME);
          if (created !== '') {
            detail.push('已自动建库: ' + created);
            QuickCapture.lastVaultDebug = detail.join('\n');
            return created;
          }
        }
      } catch (e) {
        // ignore
      }
    }
    QuickCapture.lastVaultDebug = detail.join('\n') + '\n(均无库)';
    return '';
  }

  // 页面层兜底（需 UIContext，故不在 Ability.onCreate 里调）：
  // 三重来源都失败时用 picker 解析 Download 落点并落盘
  // 自定义根：在本进程激活授权并记下根路径（冷启动的速记/分享/打开方式进程也要先调）
  // 返回 true 表示使用自定义根；授权失效会抛错，绝不回退到旧根或沙箱
  static async prepareRoot(context: common.UIAbilityContext): Promise<boolean> {
    const config = VaultRootSettings.load(context);
    const nodeUri = AppStorage.get<string>('nodeVaultConfigUri');
    if (nodeUri !== undefined && nodeUri !== config.uri) {
      throw new Error('笔记库位置已更改，请完全退出应用后重新打开');
    }
    if (config.uri === '') { return false; }
    const activeUri = AppStorage.get<string>('customVaultActiveUri') ?? '';
    const activeRoot = AppStorage.get<string>('customVaultActiveRoot') ?? '';
    if (activeUri !== config.uri || activeRoot === '') {
      const root = await VaultRootSettings.activate(config.uri);
      AppStorage.setOrCreate('customVaultActiveUri', config.uri);
      AppStorage.setOrCreate('customVaultActiveRoot', root);
    }
    return true;
  }

  // 当前生效的库根目录（自定义根优先；默认根由本地服务确认后写入）
  static currentRoot(context: common.UIAbilityContext): string {
    try {
      const config = VaultRootSettings.load(context);
      if (config.uri !== '') {
        const roots = QuickCapture.candidateRoots(context);
        return roots.length > 0 ? roots[0] : '';
      }
    } catch (e) { return ''; }
    return AppStorage.get<string>('vaultRootPath') ?? '';
  }

  static async resolveVaultAsync(context: common.UIAbilityContext): Promise<string> {
    if (await QuickCapture.prepareRoot(context)) {
      return QuickCapture.resolveVault(context);
    }
    const v = QuickCapture.resolveVault(context);
    if (v !== '') {
      return v;
    }
    try {
      const docPicker = new picker.DocumentViewPicker(context);
      const opt = new picker.DocumentSaveOptions();
      opt.pickerMode = picker.DocumentPickerMode.DOWNLOAD;
      const uris: string[] = await docPicker.save(opt);
      if (uris.length > 0) {
        const root = new fileUri.FileUri(uris[0]).path;
        QuickCapture.saveVaultRoot(context, root);
        QuickCapture.ensureDir(root);
        const created = QuickCapture.createVault(root, DEFAULT_VAULT_NAME);
        QuickCapture.lastVaultDebug += '\npicker → ' + root + ' → ' + created;
        return created;
      }
    } catch (e) {
      QuickCapture.lastVaultDebug += '\npicker 失败: ' + JSON.stringify(e);
      hilog.error(DOMAIN, TAG, 'picker vault resolve failed: %{public}s', JSON.stringify(e));
    }
    return '';
  }

  // 取（或建）指定名字的库；返回库目录路径，失败返回 ''
  private static createVault(root: string, name: string): string {
    try {
      const dir = root + '/' + name;
      QuickCapture.ensureDir(dir);
      QuickCapture.ensureDir(dir + '/.obsidian');
      if (fs.accessSync(dir)) {
        return dir;
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'createVault failed: %{public}s', JSON.stringify(e));
    }
    return '';
  }

  private static ensureDir(path: string): boolean {
    try {
      if (fs.accessSync(path)) {
        return true;
      }
      const parts: string[] = path.split('/');
      let cur = '';
      for (const p of parts) {
        if (p === '') {
          cur = '/';
          continue;
        }
        cur = cur === '/' ? '/' + p : (cur === '' ? p : cur + '/' + p);
        if (!fs.accessSync(cur)) {
          fs.mkdirSync(cur);
        }
      }
      return true;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'ensureDir failed (%{public}s): %{public}s', path, JSON.stringify(e));
      return false;
    }
  }

  static vaultName(vaultPath: string): string {
    if (vaultPath === '') {
      return '';
    }
    const i = vaultPath.lastIndexOf('/');
    return i >= 0 ? vaultPath.substring(i + 1) : vaultPath;
  }

  // ── 写入 ──

  // 追加一条速记到当前有效目标。返回写入的完整行，失败返回 ''。
  static appendInbox(context: common.UIAbilityContext, text: string, source: string,
    options?: QuickCaptureFormattingOptions): string {
    return QuickCapture.appendInboxAt(context, text, source, Date.now(), options);
  }

  // 使用调用方提供的时间戳，保证模板路径与可见时间来自同一次捕获。
  static appendInboxAt(context: common.UIAbilityContext, text: string, source: string,
    capturedAt: number, options?: QuickCaptureFormattingOptions, settings?: CapturePathTemplates): string {
    const capture = QuickCapture.createQuickCaptureContextAt(context, text, capturedAt, settings);
    return QuickCapture.appendInboxWithContext(capture, text, source, options, settings === undefined);
  }

  // 一次保存始终复用同一份库、路径及时间快照。
  static appendInboxWithContext(context: CaptureContext, text: string, source: string,
    options?: QuickCaptureFormattingOptions, allowFallback: boolean = true): string {
    const line = QuickCapture.formatEntryAt(text, source, context.capturedAt, options);
    if (line === '' || context.vault === '' || (context.quickPathError ?? '') !== '') {
      return '';
    }
    if (QuickCapture.appendLine(context.vault, context.quickPath, line, context.quickHeading)) {
      return line;
    }
    if (allowFallback && context.quickPath !== 'Inbox.md' && QuickCapture.appendLine(context.vault, 'Inbox.md', line)) {
      return line;
    }
    return '';
  }

  // 追加一行到 vault-relative Markdown 文件；先临时文件后原子替换。
  private static appendLine(vault: string, relativePath: string, line: string,
    heading: string = ''): boolean {
    const file = vault + '/' + relativePath;
    const tmp = file + '.tmp';
    try {
      const slash = file.lastIndexOf('/');
      if (slash > 0 && !QuickCapture.ensureDir(file.substring(0, slash))) {
        return false;
      }
      let prev = '';
      if (fs.accessSync(file)) {
        prev = fs.readTextSync(file);
      } else {
        prev = relativePath === 'Inbox.md' ? '# Inbox\n\n' : '';
      }
      const updated = CapturePathTemplate.insertUnderHeading(prev, line, heading);
      const f = fs.openSync(tmp, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, updated);
      fs.closeSync(f);
      fs.renameSync(tmp, file);
      return true;
    } catch (e) {
      try {
        if (fs.accessSync(tmp)) {
          fs.unlinkSync(tmp);
        }
      } catch (cleanup) {
        // 临时文件清理失败不覆盖原始写入错误。
      }
      hilog.error(DOMAIN, TAG, 'appendLine failed: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  // 网页剪藏落盘：默认 Clippings/<日期 时间 标题>.md，VIP 时使用自定义模板。
  // 返回去掉 .md 的 vault-relative 笔记名，供 wikilink；失败返回 ''。
  static saveClip(context: common.UIAbilityContext, title: string, url: string, body: string,
    metadata?: ClipMetadata): string {
    const capturedAt = Date.now();
    const capture = QuickCapture.createClipCaptureContextAt(context, title, url, metadata, capturedAt);
    return QuickCapture.saveClipWithContext(capture, title, url, body, metadata);
  }

  // 使用共享捕获上下文写入正文；索引可继续复用同一时间戳和路径快照。
  static saveClipWithContext(capture: CaptureContext, title: string, url: string, body: string,
    metadata?: ClipMetadata): string {
    if (capture.vault === '') {
      return '';
    }
    const d = new Date(capture.capturedAt);
    const stamp = '' + d.getFullYear() + '-' + QuickCapture.pad2(d.getMonth() + 1) + '-' +
      QuickCapture.pad2(d.getDate()) + ' ' + QuickCapture.pad2(d.getHours()) +
      QuickCapture.pad2(d.getMinutes()) + QuickCapture.pad2(d.getSeconds());
    const actualTitle = title.trim() !== '' ? title.trim() : '网页剪藏';
    const custom = capture.clipPath;
    const written = QuickCapture.writeClip(capture.vault, custom, actualTitle, url, body, metadata, stamp, capture.quickPath);
    if (written !== '') {
      return written;
    }
    return QuickCapture.writeClip(capture.vault, '', actualTitle, url, body, metadata, stamp, capture.quickPath);
  }

  private static writeClip(vault: string, relativeTarget: string, title: string, url: string, body: string,
    metadata: ClipMetadata | undefined, stamp: string, recordPath: string): string {
    let tmp = '';
    try {
      let baseName = relativeTarget;
      if (baseName === '') {
        const safeTitle = QuickCapture.safeName(title);
        baseName = 'Clippings/' + stamp + ' ' + safeTitle + '.md';
      }
      if (!baseName.endsWith('.md')) {
        baseName += '.md';
      }
      const slash = baseName.lastIndexOf('/');
      const dir = slash >= 0 ? vault + '/' + baseName.substring(0, slash) : vault;
      if (!QuickCapture.ensureDir(dir)) {
        return '';
      }
      const relWithoutExt = baseName.substring(0, baseName.length - 3);
      let name = relWithoutExt;
      let file = vault + '/' + name + '.md';
      let suffix = 2;
      while ((name + '.md' === recordPath || fs.accessSync(file)) && suffix <= 50) {
        name = relWithoutExt + ' (' + suffix + ')';
        file = vault + '/' + name + '.md';
        suffix += 1;
      }
      if (name + '.md' === recordPath || fs.accessSync(file)) {
        hilog.error(DOMAIN, TAG, 'saveClip: too many filename collisions');
        return '';
      }
      // 字段对齐 Obsidian 官方 Web Clipper（title/source/author/published/created/description/tags），
      // 用户现成的 Dataview / Bases 查询可直接复用
      let head = '---\ntitle: ' + QuickCapture.yamlValue(title) + '\nsource: ' + QuickCapture.yamlValue(url);
      if (metadata !== undefined && metadata.author !== '') {
        head += '\nauthor: ' + QuickCapture.yamlValue(metadata.author);
      }
      if (metadata !== undefined && metadata.published !== '') {
        head += '\npublished: ' + QuickCapture.yamlValue(metadata.published);
      }
      head += '\ncreated: ' + stamp.substring(0, 10);
      if (metadata !== undefined && metadata.description !== '') {
        head += '\ndescription: ' + QuickCapture.yamlValue(metadata.description);
      }
      head += '\ntags:\n  - "clippings"';
      if (metadata !== undefined) {
        if (metadata.site !== '') {
          head += '\nsite: ' + QuickCapture.yamlValue(metadata.site);
        }
        if (metadata.canonical !== '') {
          head += '\ncanonical: ' + QuickCapture.yamlValue(metadata.canonical);
        }
      }
      head += '\n---\n\n# ' + title + '\n\n> 来源：' + url + '\n\n';
      tmp = file + '.tmp';
      const f = fs.openSync(tmp, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, head + body + '\n');
      fs.closeSync(f);
      fs.renameSync(tmp, file);
      hilog.info(DOMAIN, TAG, 'clip saved: %{public}s', file);
      return name;
    } catch (e) {
      try {
        if (fs.accessSync(tmp)) {
          fs.unlinkSync(tmp);
        }
      } catch (cleanup) {
        // 临时文件清理失败不覆盖原始写入错误。
      }
      hilog.error(DOMAIN, TAG, 'saveClip failed: %{public}s', JSON.stringify(e));
      return '';
    }
  }

  // 剪藏记录使用独立模板，基础模式写入 Inbox.md。
  static appendClipIndex(context: common.UIAbilityContext, noteName: string, url: string): string {
    const capturedAt = Date.now();
    const title = noteName !== '' ? noteName.substring(noteName.lastIndexOf('/') + 1) : '网页剪藏';
    const capture = QuickCapture.createClipCaptureContextAt(context, title, url, undefined, capturedAt);
    return QuickCapture.appendClipIndexWithContext(capture, noteName, url);
  }

  // 使用同一网页标题和同一时间戳生成索引，避免正文与索引模板展开不一致。
  static appendClipIndexWithContext(capture: CaptureContext, noteName: string, url: string): string {
    if (capture.vault === '') {
      return '';
    }
    const d = new Date(capture.capturedAt);
    const line = '- ' + QuickCapture.pad2(d.getHours()) + ':' + QuickCapture.pad2(d.getMinutes()) +
      ' 📄 [[' + noteName + ']]  <' + url + '>';
    if (QuickCapture.appendLine(capture.vault, capture.quickPath !== '' ? capture.quickPath : 'Inbox.md', line,
      capture.quickHeading)) {
      return line;
    }
    if (capture.quickPath !== '' && capture.quickPath !== 'Inbox.md' &&
      QuickCapture.appendLine(capture.vault, 'Inbox.md', line)) {
      return line;
    }
    return '';
  }


  // 撤销一次保存：删掉剪藏笔记文件，并把写进 Inbox/速记文件的那一行摘掉。
  // 只摘"最后一次出现的完全相同的行"，不会误伤用户后来追加的内容。
  static undoSave(capture: CaptureContext, noteName: string, line: string): boolean {
    if (capture.vault === '') {
      return false;
    }
    let ok = true;
    if (noteName !== '') {
      try {
        const file = capture.vault + '/' + noteName + '.md';
        if (fs.accessSync(file)) {
          fs.unlinkSync(file);
        }
      } catch (e) {
        ok = false;
        hilog.error(DOMAIN, TAG, 'undo delete note failed: %{public}s', JSON.stringify(e));
      }
    }
    if (line !== '') {
      const targets: string[] = [];
      if (capture.quickPath !== '') {
        targets.push(capture.quickPath);
      }
      if (targets.indexOf('Inbox.md') < 0) {
        targets.push('Inbox.md');
      }
      let removed = false;
      for (const rel of targets) {
        if (QuickCapture.removeLine(capture.vault, rel, line)) {
          removed = true;
          break;
        }
      }
      ok = ok && removed;
    }
    return ok;
  }

  private static removeLine(vault: string, relativePath: string, line: string): boolean {
    const file = vault + '/' + relativePath;
    const tmp = file + '.tmp';
    try {
      if (!fs.accessSync(file)) {
        return false;
      }
      const prev = fs.readTextSync(file);
      const at = prev.lastIndexOf(line);
      if (at < 0) {
        return false;
      }
      let end = at + line.length;
      if (end < prev.length && prev.charAt(end) === '\n') {
        end += 1;
      }
      const updated = prev.substring(0, at) + prev.substring(end);
      const f = fs.openSync(tmp, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, updated);
      fs.closeSync(f);
      fs.renameSync(tmp, file);
      return true;
    } catch (e) {
      try {
        if (fs.accessSync(tmp)) {
          fs.unlinkSync(tmp);
        }
      } catch (cleanup) {
        // 临时文件清理失败不覆盖原始错误。
      }
      hilog.error(DOMAIN, TAG, 'removeLine failed: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  private static firstLine(text: string): string {
    const normalized = text.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
    const lines = normalized.split('\n');
    for (const raw of lines) {
      const line = raw.trim();
      if (line !== '') {
        return line;
      }
    }
    return '';
  }

  // 文件名安全化：去掉路径分隔符与 wikilink/正则敏感字符
  private static safeName(s: string): string {
    let t = s.replace(/[\\/:*?"<>|\[\]#^\r\n]/g, ' ');
    t = t.replace(/\s+/g, ' ').trim();
    if (t.length > 40) {
      t = t.substring(0, 40);
      const last = t.charCodeAt(t.length - 1);
      if (last >= 55296 && last <= 56319) {
        t = t.substring(0, t.length - 1);
      }
    }
    return t !== '' ? t : '网页剪藏';
  }

  static formatEntry(text: string, source: string, options?: QuickCaptureFormattingOptions): string {
    return QuickCapture.formatEntryAt(text, source, Date.now(), options);
  }

  static formatEntryAt(text: string, source: string, capturedAt: number,
    options?: QuickCaptureFormattingOptions): string {
    const d = new Date(capturedAt);
    const hh = QuickCapture.pad2(d.getHours());
    const mm = QuickCapture.pad2(d.getMinutes());
    const normalized = text.replace(/\r\n/g, '\n').replace(/\r/g, '\n').trim();
    const rawLines: string[] = normalized.split('\n');
    const lines: string[] = [];
    for (const raw of rawLines) {
      const line = raw.trim();
      if (line !== '') {
        lines.push(line);
      }
    }
    if (lines.length === 0) {
      return '';
    }
    const src = source !== '' ? ' (来自 ' + source + ')' : '';
    const out: string[] = [];
    if (options !== undefined) {
      let first = lines[0].replace(/^(?:[-*+]\s+)+/, '');
      const task = first.match(/^\[([ xX])\]\s*/);
      // 显式选择决定记录类型，正文中的旧任务标记不能覆盖开关。
      const isTask = options.isTask;
      const checked = task !== null ? task[1] : ' ';
      if (task !== null) {
        first = first.substring(task[0].length);
      }
      const timeMatch = first.match(/^(\d{1,2}:\d{2})\s+/);
      if (timeMatch !== null) {
        first = first.substring(timeMatch[0].length);
      }
      if (first.trim() === '' && lines.length === 1) {
        return '';
      }
      const stamp = options.addTime && timeMatch === null ? hh + ':' + mm + ' ' :
        (timeMatch !== null ? timeMatch[1] + ' ' : '');
      out.push(isTask ? '- [' + checked + '] ' + stamp + first + src : '- ' + stamp + first + src);
      for (let i = 1; i < lines.length; i++) {
        out.push('  ' + lines[i]);
      }
      return out.join('\n');
    }
    const first = lines[0];
    const task = first.match(/^(?:[-*+]\s+)?(?:(\d{1,2}:\d{2})\s+)?\[([ xX])\]\s*(.*)$/);
    if (task) {
      const taskTime = task[1] !== undefined ? task[1] : hh + ':' + mm;
      out.push('- [' + task[2] + '] ' + taskTime + (task[3] !== '' ? ' ' + task[3] : '') + src);
    } else {
      out.push('- ' + hh + ':' + mm + ' ' + first + src);
    }
    for (let i = 1; i < lines.length; i++) {
      // 两个空格让后续行保持在同一列表项中；首行任务标记必须紧跟列表符号。
      out.push('  ' + lines[i]);
    }
    return out.join('\n');
  }

  // 写入 YAML frontmatter 时统一双引号并清掉换行，避免元数据破坏 frontmatter 结构。
  private static yamlValue(value: string): string {
    const clean = value.replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/[\r\n]+/g, ' ');
    return '"' + clean + '"';
  }

  private static pad2(n: number): string {
    return n < 10 ? '0' + n : '' + n;
  }

  // ── 兜底解析（非 Share Kit 直发 sendData want 的场景）──
  static parseWantFallback(want: Want): SharePayload {
    const out: SharePayload = { text: '', source: '' };
    try {
      const params = want.parameters as Record<string, Object> | undefined;
      let best = '';
      let bestScore = 0;
      if (params) {
        const keys = Object.keys(params);
        for (const k of keys) {
          const v = params[k];
          if (typeof v !== 'string' || k.startsWith('ability.') ||
            k.startsWith('ohos.extra.param.key.form')) {
            continue;
          }
          const s = v.trim();
          if (s === '') {
            continue;
          }
          // 打分而非"第一个非空"：URL 型最优，其次长文本，避免捞到
          // 发送方的附属标记（真机实测曾写入 "entry" 这类垃圾值）
          let score = 1;
          if (s.startsWith('http://') || s.startsWith('https://')) {
            score = 3;
          } else if (s.length >= 16) {
            score = 2;
          }
          if (score > bestScore) {
            bestScore = score;
            best = s;
          }
        }
      }
      if (best !== '') {
        out.text = best;
      } else if (want.uri && want.uri !== 'undefined') {
        out.text = want.uri;
      }
      out.source = '';
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'parseWantFallback failed: %{public}s', JSON.stringify(e));
    }
    return out;
  }
}

// 库条目（多库选择用）
export interface CaptureContext {
  vault: string;
  vaultName: string;
  capturedAt: number;
  title: string;
  site: string;
  quickPath: string;
  quickHeading: string;
  quickPathError?: string;
  clipPath: string;
}

export interface VaultEntry {
  name: string;
  path: string;
}

export interface SharePayload {
  text: string;
  source: string;
}

// 网页剪藏可识别的元数据；未识别字段保持空字符串，不虚构内容。
export interface ClipMetadata {
  description: string;
  site: string;
  author: string;
  published: string;
  canonical: string;
}
