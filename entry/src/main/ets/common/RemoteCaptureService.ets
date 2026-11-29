import common from '@ohos.app.ability.common';
import { RemoteCapture, RemoteCaptureEngine, RemoteCaptureOperation, RemoteVault, RemoteResponse } from './RemoteCapture';
import { createNativeRemoteRequester } from './RemoteCaptureHttp';
import { RemoteCredentialStore } from './RemoteCredentialStore';
import { CapturePathTemplates } from './CapturePathTemplate';
import { CapturePathSettings } from './CapturePathSettings';
import { VipService } from './VipService';
import { RemoteServerSettings } from './RemoteServerSettings';
import { WebDavSettings, WebDavConfig } from './WebDavSettings';
import { WebDavCredentialStore } from './WebDavCredentialStore';
import { createWebDavCaptureRequester } from './WebDavCaptureHttp';
import { OpenMarkdown } from './OpenMarkdown';

// 捕获不依赖主窗口正在浏览的模式；只使用统一配置的服务器与保险箱凭据。
export interface WebDavQuickTarget {
  path: string;
  exists: boolean;
  ignisVault: string;
  fingerprint: string;
}

export interface CaptureRemoteTarget extends RemoteVault {
  webDavVault?: string;
  webDavFingerprint?: string;
}

export interface MarkdownRemoteTarget extends CaptureRemoteTarget {
  serverUrl: string;
}

export class RemoteCaptureService {
  private static busy: boolean = false;
  // 冷启动兜底：AppStorage 里的地址可能还没恢复（分享/速记独立进程），
  // 以文件为准补一次，避免误报"尚未配置远程服务器"。
  static restore(context: common.UIAbilityContext): void {
    if (RemoteCaptureService.server() !== '') { return; }
    try {
      RemoteServerSettings.restore(context);
    } catch (e) {
      // 读不到就保持未配置状态
    }
  }

  static server(): string {
    return (AppStorage.get<string>('serverUrl') ?? '').trim().replace(/\/+$/, '');
  }

  // 分享与主窗口可能分属不同进程，文件中的配置（包括清除标记）优先于 AppStorage。
  static markdownServer(context: common.UIAbilityContext): string {
    return RemoteServerSettings.load(context)?.server ?? RemoteCaptureService.server();
  }

  private static requireMarkdownServer(context: common.UIAbilityContext, server: string): void {
    if (server === '' || server !== RemoteCaptureService.markdownServer(context)) {
      throw new Error('服务器连接已变更或清除，请重新选择笔记库');
    }
  }

  private static isWebDavServer(server: string): boolean {
    return /^https:\/\/webdav-[a-z0-9]+\.capture\.invalid$/.test(server);
  }

  private static requireWebDav(context: common.UIAbilityContext, vault: CaptureRemoteTarget): WebDavConfig {
    const config = WebDavSettings.boundConfig(context.filesDir, vault.webDavVault ?? '', vault.webDavFingerprint ?? '');
    if (config === undefined || RemoteCaptureService.webDavId(config) !== vault.id) {
      throw new Error('WebDAV 连接已变更或停用，请重新选择笔记库');
    }
    return config;
  }

  private static async webDavEngine(context: common.UIAbilityContext, config: WebDavConfig): Promise<RemoteCaptureEngine> {
    const fingerprint = WebDavSettings.fingerprint(config);
    const requireCurrent = (): void => {
      if (!VipService.isVip()) { throw new Error('WebDAV 远程库需要会员权益，请先开通或恢复购买'); }
      if (!WebDavSettings.matches(context.filesDir, config.vaultName, fingerprint)) {
        throw new Error(WebDavSettings.REBIND_MESSAGE);
      }
    };
    requireCurrent();
    const credential = await WebDavCredentialStore.load(config.credentialId);
    requireCurrent();
    if (credential === undefined) { throw new Error('WebDAV 凭据不可用，请重新保存连接设置'); }
    const requester = createWebDavCaptureRequester(config, credential.user,
      credential.pwd, RemoteCaptureService.webDavId(config));
    return new RemoteCaptureEngine(context, async (method: string, route: string, body: string): Promise<RemoteResponse> => {
      requireCurrent();
      return requester(method, route, body);
    }, true, true);
  }

  private static async engine(context: common.UIAbilityContext, server: string,
    verifyMarkdownServer: boolean = false): Promise<RemoteCaptureEngine> {
    if (RemoteCaptureService.isWebDavServer(server)) { throw new Error(WebDavSettings.REBIND_MESSAGE); }
    const normalized = RemoteCapture.normalizeServer(server);
    const credential = await RemoteCredentialStore.load(normalized);
    const requester = createNativeRemoteRequester(normalized,
      credential !== undefined ? credential.user : '', credential !== undefined ? credential.pwd : '');
    if (!verifyMarkdownServer) { return new RemoteCaptureEngine(context, requester, true, true); }
    return new RemoteCaptureEngine(context, async (method: string, route: string, body: string): Promise<RemoteResponse> => {
      RemoteCaptureService.requireMarkdownServer(context, normalized);
      return requester(method, route, body);
    }, true, true);
  }

  private static webDavId(config: WebDavConfig): string {
    return 'webdav:' + config.credentialId;
  }

  private static webDavServer(config: WebDavConfig): string {
    // 非网络地址：仅作为持久操作的目标身份，不包含账号密码或真实服务器地址。
    return 'https://webdav-' + config.credentialId + '.capture.invalid';
  }

  static label(context: common.UIAbilityContext): string {
    try {
      const configs = WebDavSettings.list(context).filter((config: WebDavConfig) => config.enabled);
      if (configs.length === 1) { return 'WebDAV · ' + configs[0].vaultName; }
      return configs.length > 1 ? 'WebDAV · ' + configs.length + ' 个笔记库' : RemoteCaptureService.server();
    } catch (e) { return 'WebDAV 配置读取失败，请重新保存连接'; }
  }

  static async list(context: common.UIAbilityContext): Promise<CaptureRemoteTarget[]> {
    RemoteCaptureService.restore(context);
    return RemoteCaptureService.listForServer(context, RemoteCaptureService.server());
  }

  static async listMarkdownTargets(context: common.UIAbilityContext): Promise<MarkdownRemoteTarget[]> {
    const server = RemoteCaptureService.markdownServer(context);
    const vaults = await RemoteCaptureService.listForServer(context, server);
    return vaults.map((vault: CaptureRemoteTarget): MarkdownRemoteTarget => {
      return { id: vault.id, name: vault.name, serverUrl: vault.id.startsWith('webdav:') ? '' : server,
        webDavVault: vault.webDavVault, webDavFingerprint: vault.webDavFingerprint };
    });
  }

  private static async listForServer(context: common.UIAbilityContext, server: string): Promise<CaptureRemoteTarget[]> {
    const targets: CaptureRemoteTarget[] = [];
    const configs = WebDavSettings.list(context).filter((config: WebDavConfig) => config.enabled);
    if (VipService.isVip()) {
      for (const config of configs) {
        targets.push({ id: RemoteCaptureService.webDavId(config), name: config.vaultName + ' · WebDAV',
          webDavVault: config.vaultName, webDavFingerprint: WebDavSettings.fingerprint(config) });
      }
    }
    if (server !== '') {
      try {
        const vaults = await (await RemoteCaptureService.engine(context, server)).listVaults();
        for (const vault of vaults) {
          // 保留WebDAV前缀供目标路由，不能让外部服务器伪装该目标。
          if (!vault.id.startsWith('webdav:')) { targets.push({ id: vault.id, name: vault.name }); }
        }
      } catch (e) {
        if (targets.length === 0) { throw RemoteCaptureEngine.asError(e); }
      }
    }
    if (targets.length === 0 && server === '') {
      throw new Error(configs.length > 0 && !VipService.isVip()
        ? 'WebDAV 远程库需要会员权益，请先开通或恢复购买'
        : '请先在主页配置 WebDAV 远程库或 Ignis 服务器');
    }
    return targets;
  }

  // WebDAV 速记要写的文件，以及它在 WebDAV 上是否已存在（Templater 模板只在不存在时用）。
  // ignisVault：本地服务里挂载这个 WebDAV 库用的库 id（隐藏 Obsidian 用它打开）。非 WebDAV 目标返回 undefined。
  static async webDavQuickTarget(context: common.UIAbilityContext, text: string, vault: CaptureRemoteTarget,
    capturedAt: number, rules?: CapturePathTemplates): Promise<WebDavQuickTarget | undefined> {
    if (!vault.id.startsWith('webdav:')) { return undefined; }
    const config = RemoteCaptureService.requireWebDav(context, vault);
    const engine = await RemoteCaptureService.webDavEngine(context, config);
    const target = (await engine.listVaults()).filter((item: RemoteVault) => item.id === vault.id)[0];
    if (target === undefined) { return undefined; }
    const path = RemoteCaptureEngine.quickTarget(RemoteCaptureEngine.quickTitle(text), capturedAt,
      rules ?? CapturePathSettings.load(context), VipService.isVip(), target.name, rules !== undefined);
    const exists = await engine.fileExists(vault.id, path);
    RemoteCaptureService.requireWebDav(context, vault);
    return { path: path, exists: exists, ignisVault: config.vaultName, fingerprint: WebDavSettings.fingerprint(config) };
  }

  // 绕过本地服务，直接从 WebDAV 服务器读一个文件（卡片勾选后核对改动是否真的到了服务器）。
  static async webDavReadText(context: common.UIAbilityContext, vault: string, fingerprint: string,
    path: string): Promise<string | undefined> {
    const config = WebDavSettings.boundConfig(context.filesDir, vault, fingerprint);
    if (config === undefined) { return undefined; }
    const engine = await RemoteCaptureService.webDavEngine(context, config);
    const text = await engine.readText(RemoteCaptureService.webDavId(config), path);
    return VipService.isVip() && WebDavSettings.matches(context.filesDir, vault, fingerprint) ? text : undefined;
  }

  static matchesSavedWebDavTarget(context: common.UIAbilityContext, vault: CaptureRemoteTarget, intentId: string): boolean {
    try {
      const op = RemoteCapture.loadOperation(context, intentId);
      if (op === undefined || !op.webDavKey || op.vault !== vault.id) { return false; }
      const config = RemoteCaptureService.requireWebDav(context, vault);
      return op.serverURL === RemoteCaptureService.webDavServer(config) && op.webDavKey === WebDavSettings.connectionKey(config);
    } catch (e) {
      return false;
    }
  }

  // capturedAt：调用方已按这个时间预判过路径（如先用模板建了文件）时传入，保证落到同一个文件
  static async capture(context: common.UIAbilityContext, text: string, isTask: boolean,
    addTime: boolean, kind: string, vault: CaptureRemoteTarget, intentId: string,
    capturedAt?: number, rules?: CapturePathTemplates): Promise<RemoteCaptureOperation> {
    if (RemoteCaptureService.busy) { throw new Error('远程捕获正在保存，请稍候'); }
    if (text.trim() === '' || vault.id === '') { throw new Error('请输入内容并选择远程笔记库'); }
    RemoteCaptureService.busy = true;
    try {
      const config = vault.id.startsWith('webdav:') ? RemoteCaptureService.requireWebDav(context, vault) : undefined;
      const server = config === undefined ? RemoteCapture.normalizeServer(RemoteCaptureService.server()) :
        RemoteCaptureService.webDavServer(config);
      const webDavKey = config === undefined ? '' : WebDavSettings.connectionKey(config);
      let op = RemoteCapture.loadOperation(context, intentId);
      if (op !== undefined && (op.serverURL !== server || (op.webDavKey ?? '') !== webDavKey || op.vault !== vault.id)) {
        throw new Error('连接或目标已变更；请重新选择保存目标以开始新操作，原操作快照已保留');
      }
      const templates = (kind === 'quick' && rules !== undefined) ? rules : CapturePathSettings.load(context);
      const premium = VipService.isVip();
      const strictQuickPath = kind === 'quick' && rules !== undefined;
      if (strictQuickPath && !premium) { throw new Error('会员权益已变更，内容已保留，请重新保存'); }
      const engine = config === undefined ? await RemoteCaptureService.engine(context, server) :
        await RemoteCaptureService.webDavEngine(context, config);
      // 列表可能来自页面缓存；写入前重新核实身份，不能把本地名称当远程 id。
      const available = await engine.listVaults();
      const target = available.filter((item: RemoteVault) => item.id === vault.id)[0];
      if (target === undefined) { throw new Error('远程笔记库已不可用，请重新选择'); }
      if (op !== undefined) {
        if (op.stage === 'done') { return op; }
        const previous = op.templates;
        // Older clipping operations used the quick-note rule for the record. Compare effective rules
        // while leaving the operation's prepared paths and before/after images intact.
        const sameRules = kind === 'quick'
          ? previous.quickNotePath === templates.quickNotePath && previous.quickNoteHeading === templates.quickNoteHeading
          : previous.clipPath === templates.clipPath &&
            (previous.clipRecordPath ?? previous.quickNotePath) === (templates.clipRecordPath ?? templates.quickNotePath) &&
            (previous.clipRecordHeading ?? previous.quickNoteHeading) === (templates.clipRecordHeading ?? templates.quickNoteHeading);
        if (op.text !== text || op.isTask !== isTask || op.addTime !== addTime || op.kind !== kind ||
          op.premium !== premium || (premium && !sameRules)) {
          throw new Error('内容或保存规则已变更；请开始新操作，原操作快照已保留');
        }
      } else {
        const at = capturedAt ?? Date.now();
        op = {
          version: 1, id: intentId,
          text: text, isTask: isTask, addTime: addTime, kind: kind, capturedAt: at,
          serverURL: server, stage: 'new', vault: target.id, quickPath: '', quickHeading: '',
          clipPath: '', clipBody: '', entry: '', before: '', after: '', existed: false,
          templates: templates, premium: premium, webDavKey: webDavKey, strictQuickPath: strictQuickPath
        };
        RemoteCapture.persistOperation(context, op);
      }
      if (strictQuickPath) {
        // 旧操作兼容重试，严格禁止在此次重试中新增 Inbox 回退。
        op.strictQuickPath = true;
      }
      await engine.prepare(op, target);
      await engine.save(op);
      return op;
    } finally {
      RemoteCaptureService.busy = false;
    }
  }

  static async undo(context: common.UIAbilityContext, op: RemoteCaptureOperation): Promise<void> {
    if (RemoteCaptureService.isWebDavServer(op.serverURL) || op.vault.startsWith('webdav:') || op.webDavKey) {
      const config = WebDavSettings.list(context).find((item: WebDavConfig) => item.enabled &&
        RemoteCaptureService.webDavServer(item) === op.serverURL && RemoteCaptureService.webDavId(item) === op.vault &&
        WebDavSettings.connectionKey(item) === op.webDavKey);
      if (config === undefined) { throw new Error('WebDAV 连接已变更，不能在其他连接中撤销原记录'); }
      await (await RemoteCaptureService.webDavEngine(context, config)).undo(op);
      return;
    }
    await (await RemoteCaptureService.engine(context, op.serverURL)).undo(op);
  }

  // 「用 Vitreus 打开」：把 Markdown 传到所选远程库的根目录，返回库内最终文件名。
  // 目标身份与 capture 同一套校验（WebDAV 连接/会员/凭据、远程库仍存在）。
  static async uploadMarkdown(context: common.UIAbilityContext, vault: MarkdownRemoteTarget, name: string,
    bytes: Uint8Array): Promise<string> {
    if (vault.id === '') { throw new Error('请选择远程笔记库'); }
    if (RemoteCaptureService.busy) { throw new Error('远程库正在处理，请稍候'); }
    const content = OpenMarkdown.decodeText(bytes);
    RemoteCaptureService.busy = true;
    try {
      const config = vault.id.startsWith('webdav:') ? RemoteCaptureService.requireWebDav(context, vault) : undefined;
      if (config === undefined) { RemoteCaptureService.requireMarkdownServer(context, vault.serverUrl); }
      const engine = config === undefined ? await RemoteCaptureService.engine(context, vault.serverUrl, true) :
        await RemoteCaptureService.webDavEngine(context, config);
      const available = await engine.listVaults();
      if (available.filter((item: RemoteVault) => item.id === vault.id)[0] === undefined) {
        throw new Error('远程笔记库已不可用，请重新选择');
      }
      return await engine.uploadRootFile(vault.id, name, content);
    } finally {
      RemoteCaptureService.busy = false;
    }
  }
}
