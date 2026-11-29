import common from '@ohos.app.ability.common';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

export interface WebDavConfig {
  enabled: boolean;
  autoOpenPending?: boolean;
  url: string;
  vaultName: string;
  credentialId: string;
}

// 仅保存非敏感配置，凭据由 WebDavCredentialStore 单独管理。
export class WebDavSettings {
  static readonly REBIND_MESSAGE: string = 'WebDAV 连接已变更，请重新选择笔记库';
  static readonly RESTART_MESSAGE: string = 'WebDAV 挂载已变更，请完全关闭 Vitreus 后重开';

  private static fingerprintKey(key: string): string {
    const md = cryptoFramework.createMd('SHA256');
    md.updateSync({ data: new util.TextEncoder().encodeInto(key) });
    const bytes = md.digestSync().data;
    let fingerprint = '';
    for (let i = 0; i < bytes.length; i++) { fingerprint += bytes[i].toString(16).padStart(2, '0'); }
    return fingerprint;
  }

  static fingerprint(config: WebDavConfig): string {
    return WebDavSettings.fingerprintKey(WebDavSettings.connectionKey(config));
  }

  static validFingerprint(value: string): boolean {
    return /^[0-9a-f]{64}$/.test(value);
  }

  static matches(filesDir: string, vault: string, fingerprint: string): boolean {
    return WebDavSettings.boundConfig(filesDir, vault, fingerprint) !== undefined;
  }

  static boundConfig(filesDir: string, vault: string, fingerprint: string): WebDavConfig | undefined {
    if (vault === '' || !WebDavSettings.validFingerprint(fingerprint)) { return undefined; }
    try {
      const config = WebDavSettings.findFromDir(filesDir, vault);
      if (config !== undefined && config.enabled && WebDavSettings.fingerprint(config) === fingerprint) { return config; }
    } catch (e) { /* A missing or unreadable identity cannot authorize access. */ }
    return undefined;
  }

  static runtimeFingerprint(vault: string, capturedKey?: string): string {
    if (capturedKey === undefined && AppStorage.get<boolean>('webDavRuntimeStarted') !== true) { return ''; }
    const key = capturedKey ?? AppStorage.get<string>('webDavRuntimeKey') ?? '';
    if (key === '') { return ''; }
    try {
      const connection = WebDavSettings.runtimeKeys(key).find((value: string) =>
        (JSON.parse(value) as string[])[1] === vault);
      return connection === undefined ? '' : WebDavSettings.fingerprintKey(connection);
    } catch (e) { return ''; }
  }

  static runtimeMatches(filesDir: string, vault: string, fingerprint: string): boolean {
    return WebDavSettings.matches(filesDir, vault, fingerprint) && WebDavSettings.runtimeFingerprint(vault) === fingerprint;
  }

  // NUL cannot appear in a real vault name. Never read legacy name-only caches for WebDAV.
  static cacheVault(vault: string, fingerprint: string): string {
    return fingerprint === '' ? vault : '\u0000webdav:' + fingerprint;
  }

  static cacheFingerprint(cacheVault: string): string {
    return cacheVault.startsWith('\u0000webdav:') ? cacheVault.substring(8) : '';
  }

  static normalizeUrl(value: string): string {
    const url = value.trim().replace(/\/+$/, '');
    if (!/^https?:\/\/[^/?#@\s]+(?:\/[^?#\s]*)?$/i.test(url) || /[\\\x00-\x1f\x7f]/.test(url)) {
      throw new Error('请填写有效的 HTTP(S) 地址，不要在地址中包含账号、查询参数或片段');
    }
    return url;
  }

  // 发请求用的地址：路径逐段先解码再编码。用户直接填中文目录或填浏览器复制的已编码地址都能用，
  // 已编码的部分不会被重复编码。保存的配置保持原样（connectionKey 依赖它）。
  static requestUrl(value: string): string {
    const m = /^(https?:\/\/[^/]+)(\/.*)?$/i.exec(value);
    if (m === null || m[2] === undefined) { return value; }
    return m[1] + m[2].split('/').map((segment: string): string => {
      let raw: string = segment;
      try { raw = decodeURIComponent(segment); } catch (e) { raw = segment; }
      return encodeURIComponent(raw);
    }).join('/');
  }

  static vaultNameFromUrl(value: string): string {
    const url = WebDavSettings.normalizeUrl(value);
    const path = url.replace(/^https?:\/\/[^/]+/i, '');
    const segment = path.slice(path.lastIndexOf('/') + 1);
    let name: string = '';
    try { name = decodeURIComponent(segment); } catch (e) {
      throw new Error('地址最后一层目录的编码无效，请检查地址');
    }
    if (!WebDavSettings.validateVaultName(name)) {
      throw new Error('请填写具体的库目录；最后一层目录不能以点开头或包含斜杠、控制字符');
    }
    return name;
  }

  static validateVaultName(name: string): boolean {
    return name !== '' && name.length <= 255 && name.trim() === name && !name.startsWith('.') &&
      !/[\/\\\x00-\x1f\x7f]/.test(name);
  }

  // Identifies a connection without placing account names or passwords in AppStorage.
  static connectionKey(config: WebDavConfig): string {
    return JSON.stringify([config.url, config.vaultName, config.credentialId]);
  }

  static encodeRuntimeKeys(keys: string[]): string {
    if (keys.length === 0) { return ''; }
    if (keys.length === 1) { return keys[0]; }
    return JSON.stringify({ keys: keys });
  }

  static runtimeKeys(value: string): string[] {
    if (value === '') { return []; }
    if (value.startsWith('[')) { return [value]; }
    const runtime = JSON.parse(value) as Record<string, string[]>;
    return runtime['keys'];
  }

  static needsRestart(config: WebDavConfig): boolean {
    return config.enabled && AppStorage.get<boolean>('webDavRuntimeStarted') === true &&
      WebDavSettings.runtimeFingerprint(config.vaultName) !== WebDavSettings.fingerprint(config);
  }

  static consumeAutoOpen(context: common.UIAbilityContext, vault: string): void {
    const config = WebDavSettings.findFromDir(context.filesDir, vault);
    if (config === undefined || !config.enabled || config.autoOpenPending !== true) { return; }
    config.autoOpenPending = false;
    if (!WebDavSettings.save(context, config)) { throw new Error('WebDAV 首次打开状态保存失败'); }
  }

  static filePath(context: common.UIAbilityContext): string {
    return context.filesDir + '/webdav-settings.json';
  }

  static findFromDir(filesDir: string, vault: string): WebDavConfig | undefined {
    return WebDavSettings.listFromDir(filesDir).find((config: WebDavConfig) => config.vaultName === vault);
  }

  static list(context: common.UIAbilityContext): WebDavConfig[] {
    return WebDavSettings.listFromDir(context.filesDir);
  }

  static listFromDir(filesDir: string): WebDavConfig[] {
    const path = filesDir + '/webdav-settings.json';
    if (!fs.accessSync(path)) { return []; }
    const rec = JSON.parse(fs.readTextSync(path)) as Record<string, Object>;
    const records = rec['vaults'] === undefined ? [rec] : rec['vaults'] as Record<string, Object>[];
    if (!Array.isArray(records)) { throw new Error('invalid WebDAV settings'); }
    const configs: WebDavConfig[] = [];
    for (const entry of records) {
      if (typeof entry['enabled'] !== 'boolean' || typeof entry['url'] !== 'string' ||
        typeof entry['vaultName'] !== 'string' || typeof entry['credentialId'] !== 'string' ||
        !/^[a-z0-9]+$/.test(entry['credentialId'] as string)) { throw new Error('invalid WebDAV settings'); }
      const name = entry['vaultName'] as string;
      const credentialId = entry['credentialId'] as string;
      if (!WebDavSettings.validateVaultName(name) || configs.some((config: WebDavConfig) =>
        config.vaultName === name || config.credentialId === credentialId)) { throw new Error('invalid WebDAV vault identity'); }
      configs.push({ enabled: entry['enabled'] as boolean, autoOpenPending: entry['autoOpenPending'] === true,
        url: entry['url'] as string, vaultName: name, credentialId: credentialId });
    }
    return configs;
  }

  static save(context: common.UIAbilityContext, config: WebDavConfig, previousName: string = config.vaultName): boolean {
    const configs = WebDavSettings.list(context);
    const previous = configs.findIndex((item: WebDavConfig) => item.vaultName === previousName);
    if (!WebDavSettings.validateVaultName(config.vaultName) || configs.some((item: WebDavConfig, index: number) =>
      index !== previous && (item.vaultName === config.vaultName || item.credentialId === config.credentialId))) {
      return false;
    }
    if (previous === -1) { configs.push(config); } else { configs[previous] = config; }
    return WebDavSettings.saveList(context, configs);
  }

  static saveList(context: common.UIAbilityContext, configs: WebDavConfig[]): boolean {
    const path = WebDavSettings.filePath(context);
    const tmp = path + '.tmp';
    const body = JSON.stringify({ vaults: configs });
    try {
      const file = fs.openSync(tmp, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try { fs.writeSync(file.fd, body); } finally { fs.closeSync(file); }
      if (fs.readTextSync(tmp) !== body) { return false; }
      fs.renameSync(tmp, path);
      return fs.readTextSync(path) === body;
    } catch (e) { return false; }
  }
}
