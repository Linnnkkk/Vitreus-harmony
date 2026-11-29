import common from '@ohos.app.ability.common';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { startNodeServer } from 'libentry.so';
import { IGNIS_BUNDLE_VER, IgnisBundle } from './IgnisBundle';
import { BundleDeployment } from './BundleDeployment';
import { VaultRootSettings } from './VaultRootSettings';
import { QuickCapture } from './QuickCapture';
import { WebDavRuntime } from './WebDavRuntime';
import { http } from '@kit.NetworkKit';

// 速记浮层冷启动本地服务（1.5.x，Templater 模板用）。
// 主 App 的启动页（NodeTest）不动；这里只在「一切已就绪、无需用户操作」时按与 NodeTest 相同的配置启动：
// 已部署且版本一致的 bundle、已导入 Obsidian 资源、已知库位置（不弹 picker）、WebDAV 与会员状态一致。
// 任何一项不满足就返回 false，由速记页走「不用模板」的兜底，绝不用不同配置抢先启动服务
// （同一进程 Node 只能启动一次，配置错了要等用户重启 App 才能纠正）。

// 冷启动（尤其 WebDAV 库要先连服务器）可能超过 20 秒：等 45 秒，超时后再用 HTTP 确认一次
const READY_TIMEOUT_MS = 45000;
// 本进程里已经启动过 Node 但还没确认就绪时，用 HTTP 探测它是否已经在服务（最多等这么久）
const PROBE_TIMEOUT_MS = 30000;

export class CaptureNode {
  private static pending: Promise<boolean> | null = null;

  // 速记正在冷启动服务时返回那次启动（主 App 启动页要先等它，不能再启动一次）
  static inFlight(): Promise<boolean> | null {
    return CaptureNode.pending;
  }

  static ready(): boolean {
    return AppStorage.get<boolean>('ignisReady') === true;
  }

  // 最近一次没能启动的原因（给卡片刷新、小窗显示，方便定位）
  static lastError: string = '';

  static ensureRunning(context: common.UIAbilityContext): Promise<boolean> {
    if (CaptureNode.ready()) { return Promise.resolve(true); }
    if (CaptureNode.pending !== null) { return CaptureNode.pending; }
    const p = CaptureNode.start(context).catch((e: Error): boolean => {
      CaptureNode.lastError = '启动出错：' + (e.message ?? '');
      console.warn('[CaptureNode] start failed: ' + (e.message ?? ''));
      return false;
    }).finally(() => { CaptureNode.pending = null; });
    CaptureNode.pending = p;
    return p;
  }

  private static bundleReady(filesDir: string): boolean {
    try {
      if (!fs.accessSync(filesDir + '/ignis/apps/ignis-server/server/index.js')) { return false; }
      return fs.readTextSync(filesDir + '/ignis-bundle-ver.txt').trim() === IGNIS_BUNDLE_VER;
    } catch (e) {
      return false;
    }
  }

  // 本地服务是否已经在响应（不管是谁启动的）
  static async alive(): Promise<boolean> {
    const request = http.createHttp();
    try {
      const r = await request.request('http://127.0.0.1:6791/api/version', {
        method: http.RequestMethod.GET, connectTimeout: 1500, readTimeout: 3000, expectDataType: http.HttpDataType.STRING
      });
      return r.responseCode === 200;
    } catch (e) {
      return false;
    } finally {
      request.destroy();
    }
  }

  // 本进程已经启动过 Node（主 App 或之前的浮层）但没确认就绪：探测它，起来了就标记就绪。
  // 以前这里直接返回 false：只要第一次启动超时，这个进程里之后的刷新、小窗、配置页全都用不了。
  static async adoptRunning(context: common.UIAbilityContext, timeoutMs: number = PROBE_TIMEOUT_MS): Promise<boolean> {
    const started = Date.now();
    while (Date.now() - started < timeoutMs) {
      if (CaptureNode.ready()) { return true; }
      if (await CaptureNode.alive()) {
        CaptureNode.publishSandboxFallback(context);
        AppStorage.setOrCreate('ignisReady', true);
        return true;
      }
      await new Promise<void>((r) => { setTimeout(r, 500); });
    }
    return false;
  }

  private static async start(context: common.UIAbilityContext): Promise<boolean> {
    const filesDir = context.filesDir;
    CaptureNode.lastError = '';
    if (AppStorage.get<boolean>('reimportPending') === true) {
      CaptureNode.lastError = '正在更换 Obsidian 组件包，请打开 Vitreus 完成';
      return false;
    }
    // 同一进程 Node 只能启动一次：已经启动过就等它就绪
    if (AppStorage.get<boolean>('webDavRuntimeStarted') === true) {
      const ok = await CaptureNode.adoptRunning(context);
      if (!ok) { CaptureNode.lastError = '本地服务已在启动但没有响应'; }
      return ok;
    }
    if (!fs.accessSync(filesDir + '/obsidian-assets/index.html')) {
      CaptureNode.lastError = '还没有导入 Obsidian 组件，请先打开 Vitreus';
      return false;
    }
    // 刚装/刚升级、还没打开过主 App：内嵌 ignis 还没解压（或是旧版本）→ 在这里解压（与启动页同一逻辑、串行）
    if (!CaptureNode.bundleReady(filesDir)) {
      try {
        await BundleDeployment.run(() => IgnisBundle.deployFiles(context, (msg: string) => { console.info('[CaptureNode] ' + msg); }));
      } catch (e) {
        CaptureNode.lastError = '内置服务解压失败';
        return false;
      }
      if (!CaptureNode.bundleReady(filesDir)) { CaptureNode.lastError = '内置服务解压失败'; return false; }
    }
    // 库位置：自定义位置按授权激活；默认位置只用已记下的路径（不弹 picker）
    const rootConfig = VaultRootSettings.load(context);
    const configuredRoot = rootConfig.uri !== '' ? await VaultRootSettings.activate(rootConfig.uri) : '';
    if (rootConfig.uri !== '' && configuredRoot === '') {
      CaptureNode.lastError = '无法访问已选笔记库目录，请在设置中重新授权';
      return false;
    }
    const vaultRoot = configuredRoot !== '' ? configuredRoot : QuickCapture.readVaultRootFile(context);
    if (vaultRoot === '') { CaptureNode.lastError = '还不知道笔记库位置，请先打开 Vitreus'; return false; }
    // 只有会员才挂载 WebDAV。到期时仍可启动本地库，已保存的连接不变。
    const runtime = await WebDavRuntime.prepare(context);
    // 等待期间主 App 可能已启动 Node
    if (CaptureNode.ready()) { return true; }
    if (AppStorage.get<boolean>('webDavRuntimeStarted') === true) { return await CaptureNode.adoptRunning(context); }
    VaultRootSettings.resetAiGrantsIfRootChanged(filesDir, rootConfig.uri);
    const statusPath = filesDir + '/node-status.txt';
    try { fs.unlinkSync(statusPath); } catch (e) { /* 没有就算了 */ }
    AppStorage.setOrCreate('nodeVaultConfigUri', rootConfig.uri);
    startNodeServer(filesDir + '/ignis/apps/ignis-server/server/index.js', statusPath, vaultRoot, runtime.json, configuredRoot !== '');
    AppStorage.setOrCreate('webDavRuntimeStarted', true);
    AppStorage.setOrCreate('webDavRuntimeKey', runtime.key);
    let ok = await CaptureNode.waitReady(statusPath, configuredRoot);
    // 状态文件没等到（慢或没写）：服务可能其实已经起来了，用 HTTP 再确认
    if (!ok && !(configuredRoot !== '' && CaptureNode.rootFailed(statusPath))) {
      ok = await CaptureNode.adoptRunning(context, 10000);
    }
    if (!ok) { CaptureNode.lastError = '本地服务启动超时'; return false; }
    if (configuredRoot === '') {
      CaptureNode.publishSandboxFallback(context);
    } else {
      QuickCapture.saveVaultRoot(context, configuredRoot);
      AppStorage.setOrCreate('customVaultActiveUri', rootConfig.uri);
      AppStorage.setOrCreate('customVaultActiveRoot', configuredRoot);
    }
    AppStorage.setOrCreate('ignisReady', true);
    return true;
  }

  private static publishSandboxFallback(context: common.UIAbilityContext): void {
    const statusPath = context.filesDir + '/node-status.txt';
    let raw = '';
    try {
      raw = new util.TextDecoder('utf-8').decodeToString(new Uint8Array(CaptureNode.readTail(statusPath)));
    } catch (e) {
      return;
    }
    if (raw.includes('[cpp] vault root -> sandbox (')) {
      const sandboxRoot = context.filesDir + '/vaults';
      if (sandboxRoot !== AppStorage.get<string>('vaultRootPath')) {
        QuickCapture.saveVaultRoot(context, sandboxRoot);
      }
    }
  }

  private static rootFailed(statusPath: string): boolean {
    try {
      return new util.TextDecoder('utf-8').decodeToString(new Uint8Array(CaptureNode.readTail(statusPath)))
        .includes('vault root ERROR:');
    } catch (e) {
      return false;
    }
  }

  // 与 NodeTest 相同的就绪判断：状态文件出现 Server running / listening；自定义库位置还要有原生探针确认
  private static waitReady(statusPath: string, customRoot: string): Promise<boolean> {
    return new Promise<boolean>((resolve) => {
      const started = Date.now();
      const timer = setInterval(() => {
        let raw = '';
        try {
          if (fs.accessSync(statusPath)) {
            raw = new util.TextDecoder('utf-8').decodeToString(new Uint8Array(CaptureNode.readTail(statusPath)));
          }
        } catch (e) {
          raw = '';
        }
        const failed = customRoot !== '' && raw.includes('vault root ERROR:');
        const running = raw.includes('Server running') || raw.includes('listening');
        if (failed || running || Date.now() - started > READY_TIMEOUT_MS) {
          clearInterval(timer);
          resolve(running && !failed && (customRoot === '' || raw.includes('vault root -> ' + customRoot + ' (native probe OK)')));
        }
      }, 200);
    });
  }

  private static readTail(path: string): ArrayBuffer {
    const win = 65536;
    const size = fs.statSync(path).size;
    const len = size > win ? win : size;
    const buf = new ArrayBuffer(len);
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      fs.readSync(file.fd, buf, { offset: size > win ? size - win : 0, length: len });
    } finally {
      fs.closeSync(file);
    }
    return buf;
  }
}
