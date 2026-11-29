import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';

// 远程保存的服务器账号凭据。
// 明文只存在于进程内存；落盘走系统保险箱（AssetStoreKit），与 Cetus 的服务器密码同一做法：
// 只在本设备可用（DEVICE_FIRST_UNLOCKED），不参与任何云同步（SYNC_TYPE.THIS_DEVICE）。
const ALIAS_PREFIX = 'vitreus.remote.';
const encoder = new util.TextEncoder();

export interface RemoteCredential {
  server: string;
  user: string;
  pwd: string;
}

export class RemoteCredentialStore {
  private static cache: Map<string, RemoteCredential> = new Map<string, RemoteCredential>();
  private static epochs: Map<string, number> = new Map<string, number>();
  private static blocked: Set<string> = new Set<string>();
  private static mutations: Promise<void> = Promise.resolve();

  private static invalidate(server: string): void {
    RemoteCredentialStore.epochs.set(server, (RemoteCredentialStore.epochs.get(server) ?? 0) + 1);
    RemoteCredentialStore.cache.delete(server);
  }

  private static normalizeServer(server: string): string {
    return server.trim().replace(/\/+$/, '');
  }

  private static aliasOf(server: string): string {
    // 别名里不放明文服务器地址：字符串哈希稳定、不泄露主机名
    let hash = 5381;
    for (let i = 0; i < server.length; i++) {
      hash = ((hash << 5) + hash + server.charCodeAt(i)) | 0;
    }
    return ALIAS_PREFIX + (hash >>> 0).toString(36);
  }

  static remember(server: string, user: string, pwd: string): void {
    server = RemoteCredentialStore.normalizeServer(server);
    RemoteCredentialStore.invalidate(server);
    RemoteCredentialStore.blocked.delete(server);
    const item: RemoteCredential = { server: server, user: user, pwd: pwd };
    RemoteCredentialStore.cache.set(server, item);
  }

  static forget(server: string): Promise<boolean> {
    server = RemoteCredentialStore.normalizeServer(server);
    RemoteCredentialStore.invalidate(server);
    RemoteCredentialStore.blocked.add(server);
    const epoch = RemoteCredentialStore.epochs.get(server) ?? 0;
    const task = RemoteCredentialStore.mutations.then(async (): Promise<boolean> => {
      const query: asset.AssetMap = new Map();
      query.set(asset.Tag.ALIAS, encoder.encode(RemoteCredentialStore.aliasOf(server)));
      try {
        await asset.remove(query);
        return true;
      } catch (e) {
        if ((e as BusinessError).code === 24000002) { return true; }
        // 删除失败仍保留旧配置，允许重新向保险箱读取；不恢复已失效的缓存。
        // 更晚的清除/保存拥有新的 epoch，不能被这个失败回调解除封锁。
        if (epoch === RemoteCredentialStore.epochs.get(server)) {
          RemoteCredentialStore.blocked.delete(server);
        }
        return false;
      }
    });
    RemoteCredentialStore.mutations = task.then((): void => {});
    return task;
  }

  // 进程内取用（界面已经输入过的凭据）
  static memory(server: string): RemoteCredential | undefined {
    return RemoteCredentialStore.cache.get(RemoteCredentialStore.normalizeServer(server));
  }

  static save(server: string, user: string, pwd: string): Promise<boolean> {
    server = RemoteCredentialStore.normalizeServer(server);
    RemoteCredentialStore.invalidate(server);
    const epoch = RemoteCredentialStore.epochs.get(server) ?? 0;
    const task = RemoteCredentialStore.mutations.then(async (): Promise<boolean> => {
      const saved = await RemoteCredentialStore.write(server, user, pwd);
      if (saved && epoch === RemoteCredentialStore.epochs.get(server)) {
        RemoteCredentialStore.remember(server, user, pwd);
      }
      return saved;
    });
    RemoteCredentialStore.mutations = task.then((): void => {});
    return task;
  }

  private static async write(server: string, user: string, pwd: string): Promise<boolean> {
    if (server === '' || user.indexOf('\u0000') >= 0) {
      return false;
    }
    const alias = RemoteCredentialStore.aliasOf(server);
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, encoder.encode(alias));
    const update: asset.AssetMap = new Map();
    update.set(asset.Tag.SECRET, encoder.encode(user + '\u0000' + pwd));
    try {
      // SDK: update(query: AssetMap, attributesToUpdate: AssetMap): Promise<void>.
      // 不先 remove：更新失败时保险箱旧凭据保持不变；内存已失效，下次重新读取。
      await asset.update(query, update);
    } catch (e) {
      if ((e as BusinessError).code !== 24000002) {
        return false;
      }
      // 只有 NOT_FOUND 才创建，设备锁定/服务异常等错误绝不当作「无条目」。
      const attrs: asset.AssetMap = new Map();
      attrs.set(asset.Tag.ALIAS, encoder.encode(alias));
      attrs.set(asset.Tag.SECRET, encoder.encode(user + '\u0000' + pwd));
      attrs.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
      attrs.set(asset.Tag.SYNC_TYPE, asset.SyncType.THIS_DEVICE);
      try {
        await asset.add(attrs);
      } catch (addError) {
        return false;
      }
    }
    return true;
  }

  // 冷启动读取：先查内存，再查系统保险箱
  static async load(server: string, reportFailure: boolean = false): Promise<RemoteCredential | undefined> {
    server = RemoteCredentialStore.normalizeServer(server);
    if (RemoteCredentialStore.blocked.has(server)) { return undefined; }
    const epoch = RemoteCredentialStore.epochs.get(server) ?? 0;
    const cached = RemoteCredentialStore.cache.get(server);
    if (cached !== undefined) {
      return cached;
    }
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, encoder.encode(RemoteCredentialStore.aliasOf(server)));
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
    try {
      const rows: Array<asset.AssetMap> = await asset.query(query);
      if (epoch !== (RemoteCredentialStore.epochs.get(server) ?? 0) ||
        RemoteCredentialStore.blocked.has(server)) { return undefined; }
      if (rows.length === 0) {
        return undefined;
      }
      const secret = rows[0].get(asset.Tag.SECRET) as Uint8Array | undefined;
      if (secret === undefined) {
        if (reportFailure) { throw new Error('Invalid stored credential'); }
        return undefined;
      }
      const text = new util.TextDecoder().decodeToString(secret);
      const split = text.indexOf('\u0000');
      if (split < 0) {
        if (reportFailure) { throw new Error('Invalid stored credential'); }
        return undefined;
      }
      const item: RemoteCredential = {
        server: server,
        user: text.substring(0, split),
        pwd: text.substring(split + 1)
      };
      RemoteCredentialStore.cache.set(server, item);
      return item;
    } catch (e) {
      if (reportFailure && (e as BusinessError).code !== 24000002) {
        throw new Error('Could not read stored credential');
      }
      return undefined;
    }
  }
}
