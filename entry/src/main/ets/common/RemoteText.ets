import { fileIo as fs } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { WebDavSettings } from './WebDavSettings';
import { WebDavCredentialStore, WebDavCredential } from './WebDavCredentialStore';

// WebDAV 库的轻量文字卡片：卡片直接从服务器取这一篇 Markdown（不用 Obsidian、不用本地服务）。
// 依据：在 Vitreus 里改 WebDAV 库的笔记，本地服务每次保存都当场 PUT 到服务器（没有本地排队），
// 所以服务器上就是最新内容；别的设备改的也在服务器上。
// 取到的内容存在 filesDir/widget-text/，卡片显示它；没联网时显示上次取到的内容并标出来。
// 带 ETag 的条件请求：没变时服务器只回 304，不重复下载。

const MAX_BYTES = 512 * 1024;
const TIMEOUT_MS = 8000;

export class RemoteTextMeta {
  etag: string = '';
  // 上次成功取到（或确认没变）的时间
  at: number = 0;
  // 上次失败的原因（'' = 上次成功）：offline 没联网 / auth 账号不对 / missing 服务器上没有这篇 / error
  err: string = '';
}

export class RemoteText {
  static dir(filesDir: string): string {
    return filesDir + '/widget-text';
  }

  private static key(vault: string, file: string): string {
    // 短路径兼容旧缓存。长路径不可按共同前缀截断，否则同一深目录下的日记会共用缓存。
    const bytes = new util.TextEncoder().encodeInto(vault + '\u0000' + file);
    const base64 = new util.Base64Helper();
    if (bytes.length <= 90) {
      return base64.encodeToStringSync(bytes).replace(/\//g, '_').replace(/\+/g, '-').replace(/=+$/, '');
    }
    const hash = cryptoFramework.createMd('SHA256');
    hash.updateSync({ data: bytes });
    return 'sha256.' + base64.encodeToStringSync(hash.digestSync().data).replace(/\//g, '_').replace(/\+/g, '-').replace(/=+$/, '');
  }

  static bodyPath(filesDir: string, vault: string, file: string): string {
    return RemoteText.dir(filesDir) + '/' + RemoteText.key(vault, file) + '.md';
  }

  private static metaPath(filesDir: string, vault: string, file: string): string {
    return RemoteText.dir(filesDir) + '/' + RemoteText.key(vault, file) + '.json';
  }

  static meta(filesDir: string, vault: string, file: string): RemoteTextMeta {
    const m = new RemoteTextMeta();
    try {
      const raw = JSON.parse(fs.readTextSync(RemoteText.metaPath(filesDir, vault, file))) as Record<string, Object>;
      m.etag = typeof raw['etag'] === 'string' ? raw['etag'] as string : '';
      m.at = typeof raw['at'] === 'number' ? raw['at'] as number : 0;
      m.err = typeof raw['err'] === 'string' ? raw['err'] as string : '';
    } catch (e) { /* 还没取过 */ }
    return m;
  }

  private static saveMeta(filesDir: string, vault: string, file: string, m: RemoteTextMeta): void {
    try {
      RemoteText.ensureDir(filesDir);
      const f = fs.openSync(RemoteText.metaPath(filesDir, vault, file), fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { fs.writeSync(f.fd, JSON.stringify(m)); } finally { fs.closeSync(f); }
    } catch (e) { /* 下次再记 */ }
  }

  private static ensureDir(filesDir: string): void {
    const d = RemoteText.dir(filesDir);
    try { if (!fs.accessSync(d)) { fs.mkdirSync(d); } } catch (e) { /* 写的时候报错 */ }
  }

  // 这个库的 WebDAV 地址与账号（库名 = 地址最后一层目录名）
  private static async connection(filesDir: string, vault: string, fingerprint: string): Promise<string[] | undefined> {
    const config = WebDavSettings.boundConfig(filesDir, vault, fingerprint);
    if (config === undefined) { return undefined; }
    let cred: WebDavCredential | undefined = undefined;
    try { cred = await WebDavCredentialStore.load(config.credentialId); } catch (e) { return undefined; }
    if (cred === undefined || !WebDavSettings.matches(filesDir, vault, fingerprint)) { return undefined; }
    return [config.url, cred.user, cred.pwd];
  }

  // 从服务器取这一篇（没变就不下载）。返回 'ok' | 'same' | 失败原因
  static async fetch(filesDir: string, vault: string, file: string, trackExists: boolean, fingerprint: string): Promise<string> {
    const conn = await RemoteText.connection(filesDir, vault, fingerprint);
    if (conn === undefined || !WebDavSettings.matches(filesDir, vault, fingerprint)) { return 'error'; }
    const cacheVault = WebDavSettings.cacheVault(vault, fingerprint);
    const m = RemoteText.meta(filesDir, cacheVault, file);
    const url = WebDavSettings.requestUrl(conn[0].replace(/\/+$/, '')) + '/' + file.split('/').map((s: string) => encodeURIComponent(s)).join('/');
    const header: Record<string, string> = {};
    if (conn[1] !== '' || conn[2] !== '') {
      header['Authorization'] = 'Basic ' + new util.Base64Helper().encodeToStringSync(new util.TextEncoder().encodeInto(conn[1] + ':' + conn[2]));
    }
    // 本地有内容才带 ETag（缓存文件被清掉时要重新下载）
    if (m.etag !== '' && fs.accessSync(RemoteText.bodyPath(filesDir, cacheVault, file))) { header['If-None-Match'] = m.etag; }
    const req = http.createHttp();
    try {
      const res = await req.request(url, {
        method: http.RequestMethod.GET,
        header: header,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: TIMEOUT_MS,
        readTimeout: TIMEOUT_MS
      });
      if (!WebDavSettings.matches(filesDir, vault, fingerprint)) { return 'error'; }
      const code = res.responseCode;
      if (trackExists && (code === 304 || code === 404 || (code >= 200 && code < 300))) {
        RemoteText.saveExists(filesDir, cacheVault, file, code !== 404);
      }
      if (code === 304) {
        m.at = Date.now();
        m.err = '';
        RemoteText.saveMeta(filesDir, cacheVault, file, m);
        return 'same';
      }
      if (code === 401 || code === 403) { return RemoteText.fail(filesDir, cacheVault, file, m, 'auth'); }
      if (code === 404) { return RemoteText.fail(filesDir, cacheVault, file, m, 'missing'); }
      if (code < 200 || code >= 300) { return RemoteText.fail(filesDir, cacheVault, file, m, 'error'); }
      const buf = res.result as ArrayBuffer;
      const bytes = new Uint8Array(buf, 0, Math.min(buf.byteLength, MAX_BYTES));
      RemoteText.ensureDir(filesDir);
      const path = RemoteText.bodyPath(filesDir, cacheVault, file);
      const f = fs.openSync(path + '.tmp', fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { fs.writeSync(f.fd, bytes.buffer, { offset: bytes.byteOffset, length: bytes.byteLength }); } finally { fs.closeSync(f); }
      fs.renameSync(path + '.tmp', path);
      const hd = res.header as Record<string, Object>;
      const etag = hd['etag'] ?? hd['ETag'] ?? hd['Etag'];
      m.etag = typeof etag === 'string' ? etag : '';
      m.at = Date.now();
      m.err = '';
      RemoteText.saveMeta(filesDir, cacheVault, file, m);
      return 'ok';
    } catch (e) {
      if (!WebDavSettings.matches(filesDir, vault, fingerprint)) { return 'error'; }
      hilog.info(0x0000, 'VtWidget', 'remote text fetch failed');
      return RemoteText.fail(filesDir, cacheVault, file, m, 'offline');
    } finally {
      req.destroy();
    }
  }

  private static existsPath(filesDir: string, vault: string, file: string): string {
    return RemoteText.dir(filesDir) + '/' + RemoteText.key(vault, file) + '.exists';
  }

  // 最近一次向服务器问的结果：true 在 / false 不在 / undefined 没问过
  static existsCached(filesDir: string, vault: string, file: string): boolean | undefined {
    try {
      const v = fs.readTextSync(RemoteText.existsPath(filesDir, vault, file));
      return v === '1' ? true : (v === '0' ? false : undefined);
    } catch (e) { return undefined; }
  }

  // 问服务器这篇在不在（HEAD）；没联网 / 出错时不改记录
  static async checkExists(filesDir: string, vault: string, file: string, fingerprint: string): Promise<boolean> {
    const conn = await RemoteText.connection(filesDir, vault, fingerprint);
    if (conn === undefined || !WebDavSettings.matches(filesDir, vault, fingerprint)) { return true; }
    const url = WebDavSettings.requestUrl(conn[0].replace(/\/+$/, '')) + '/' + file.split('/').map((s: string) => encodeURIComponent(s)).join('/');
    const header: Record<string, string> = {};
    if (conn[1] !== '' || conn[2] !== '') {
      header['Authorization'] = 'Basic ' + new util.Base64Helper().encodeToStringSync(new util.TextEncoder().encodeInto(conn[1] + ':' + conn[2]));
    }
    const req = http.createHttp();
    try {
      const res = await req.request(url, { method: http.RequestMethod.HEAD, header: header,
        connectTimeout: TIMEOUT_MS, readTimeout: TIMEOUT_MS });
      const code = res.responseCode;
      if (code !== 404 && (code < 200 || code >= 300)) { return true; }
      if (!WebDavSettings.matches(filesDir, vault, fingerprint)) { return true; }
      const ok = code !== 404;
      RemoteText.saveExists(filesDir, WebDavSettings.cacheVault(vault, fingerprint), file, ok);
      return ok;
    } catch (e) {
      return true;
    } finally {
      req.destroy();
    }
  }

  private static saveExists(filesDir: string, vault: string, file: string, exists: boolean): void {
    if (RemoteText.existsCached(filesDir, vault, file) === exists) { return; }
    try {
      RemoteText.ensureDir(filesDir);
      const f = fs.openSync(RemoteText.existsPath(filesDir, vault, file), fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { fs.writeSync(f.fd, exists ? '1' : '0'); } finally { fs.closeSync(f); }
    } catch (e) { /* 下次再记 */ }
  }

  private static fail(filesDir: string, vault: string, file: string, m: RemoteTextMeta, why: string): string {
    m.err = why;
    RemoteText.saveMeta(filesDir, vault, file, m);
    return why;
  }
}
