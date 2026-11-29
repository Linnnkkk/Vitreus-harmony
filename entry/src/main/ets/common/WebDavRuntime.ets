import { http } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { WebDavConfig, WebDavSettings } from './WebDavSettings';
import { WebDavCredentialStore } from './WebDavCredentialStore';
import { VipService } from './VipService';

interface RuntimeVault {
  id: string;
  url: string;
  username: string;
  password: string;
}

interface RuntimeConfig {
  vaults: RuntimeVault[];
}

interface PreparedVault {
  mount: RuntimeVault;
  key: string;
}

export interface WebDavStartup {
  json: string;
  key: string;
}

interface DisableResponse {
  ok: boolean;
  localVault: string;
}

export class WebDavRuntime {
  static async prepare(context: common.UIAbilityContext): Promise<WebDavStartup> {
    let prepared: PreparedVault[] = [];
    if (VipService.isVip()) {
      let configs: WebDavConfig[] = [];
      try { configs = WebDavSettings.list(context); } catch (e) { /* Local vaults remain available. */ }
      for (const saved of configs) {
        if (!saved.enabled || !VipService.isVip()) { continue; }
        try {
          const credential = await WebDavCredentialStore.load(saved.credentialId);
          if (credential === undefined) { continue; }
          const mount: RuntimeVault = { id: saved.vaultName, url: saved.url, username: credential.user, password: credential.pwd };
          prepared.push({ mount: mount, key: WebDavSettings.connectionKey(saved) });
        } catch (e) { /* A connection with unavailable credentials stays unmounted. */ }
      }
      if (prepared.length > 0 && VipService.isVip()) {
        // An earlier connection can be edited while a later credential is loading.
        try {
          const active = new Set(WebDavSettings.list(context).filter((config: WebDavConfig) => config.enabled)
            .map((config: WebDavConfig) => WebDavSettings.connectionKey(config)));
          prepared = prepared.filter((item: PreparedVault) => active.has(item.key));
        } catch (e) { prepared = []; }
      } else { prepared = []; }
    }
    const runtime: RuntimeConfig = { vaults: prepared.map((item: PreparedVault) => item.mount) };
    return { json: JSON.stringify(runtime), key: WebDavSettings.encodeRuntimeKeys(prepared.map((item: PreparedVault) => item.key)) };
  }

  static async disable(vault: string = ''): Promise<string> {
    if (AppStorage.get<boolean>('ignisReady') !== true && AppStorage.get<boolean>('webDavRuntimeStarted') !== true) {
      WebDavRuntime.cleared('', vault);
      return '';
    }
    const request = http.createHttp();
    try {
      const query = vault === '' ? '' : '?vault=' + encodeURIComponent(vault);
      const result = await request.request('http://127.0.0.1:6791/api/vault/webdav/disable' + query, {
        method: http.RequestMethod.POST, connectTimeout: 2000, readTimeout: 3000,
        expectDataType: http.HttpDataType.STRING
      });
      if (result.responseCode !== 200) { throw new Error('远程库关闭未确认，请重试'); }
      const response = JSON.parse(result.result as string) as DisableResponse;
      if (response.ok !== true) { throw new Error('远程库关闭未确认，请重试'); }
      const local = typeof response.localVault === 'string' ? response.localVault : '';
      WebDavRuntime.cleared(local, vault);
      return local;
    } finally { request.destroy(); }
  }

  private static cleared(local: string, vault: string): void {
    const active = AppStorage.get<string>('webDavRuntimeKey') ?? '';
    const keys = vault === '' ? [] : WebDavSettings.runtimeKeys(active).filter((key: string) =>
      (JSON.parse(key) as string[])[1] !== vault);
    AppStorage.setOrCreate('webDavRuntimeKey', WebDavSettings.encodeRuntimeKeys(keys));
    const pending = AppStorage.get<string>('webDavOpenVault') ?? '';
    if (vault === '' || pending === vault) { AppStorage.setOrCreate('webDavOpenVault', ''); }
    if (keys.length === 0) {
      AppStorage.setOrCreate('webDavPreferLocal', true);
      AppStorage.setOrCreate('webDavLocalVault', local);
    }
    const revision = AppStorage.get<number>('webDavVaultListRevision') ?? 0;
    AppStorage.setOrCreate('webDavVaultListRevision', revision + 1);
  }
}
