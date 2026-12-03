import common from '@ohos.app.ability.common';
import { fileIo as fs } from '@kit.CoreFileKit';
import { zlib, BusinessError } from '@kit.BasicServicesKit';

// ignis bundle 构建号：每次重打 ignis-server.zip 必须同步改这里（否则已装设备不会重新解压）
// v3=server app:// 代理修复；v4=shim 层 app:// 同源改写（双保险）；
// v80=Vitreus 隐藏实例（vtHeadless）+ 渲染登记；v81=登记插件注册的文件后缀；v82=WebDAV 文件表可强制直列（fresh=1）；v83=vtHeadless=* 与 viewRegistry 后缀登记
export const IGNIS_BUNDLE_VER: string = 'v118-0.9.0-mod.14';

// 部署内嵌 ignis：版本戳与 IGNIS_BUNDLE_VER 不一致就清目录重新解压（主 App 启动页与速记/卡片冷启动共用；
// 调用方用 BundleDeployment.run 串行化）。status 报告进度文字。
export class IgnisBundle {
  static needDeploy(filesDir: string): boolean {
    try {
      if (!fs.accessSync(filesDir + '/ignis/apps/ignis-server/server/index.js')) { return true; }
      if (!fs.accessSync(filesDir + '/ignis-bundle-ver.txt')) { return true; }
      return fs.readTextSync(filesDir + '/ignis-bundle-ver.txt').trim() !== IGNIS_BUNDLE_VER;
    } catch (e) {
      return true;
    }
  }

  static async deployFiles(context: common.Context, status: (s: string) => void): Promise<string> {
    const filesDir = context.filesDir;
    const ignisDir = filesDir + '/ignis';
    const entryScript = ignisDir + '/apps/ignis-server/server/index.js';
    if (!IgnisBundle.needDeploy(filesDir)) { return entryScript; }
    status('部署 ignis bundle ' + IGNIS_BUNDLE_VER + '（解压中）…');
    const stampPath = filesDir + '/ignis-bundle-ver.txt';
    // A same-version repair can recreate index.js before the rest of the bundle.
    // Invalidate the old stamp before changing the installed tree.
    const invalidStamp = fs.openSync(stampPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try { fs.fsyncSync(invalidStamp.fd); } finally { fs.closeSync(invalidStamp); }
    IgnisBundle.rmDir(ignisDir);
    const zipPath = filesDir + '/ignis-server.zip';
    const content: Uint8Array = await context.resourceManager.getRawFileContent('ignis-server.zip');
    const file = fs.openSync(zipPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try { fs.writeSync(file.fd, content.buffer, { offset: content.byteOffset, length: content.byteLength }); }
    finally { fs.closeSync(file); }
    fs.mkdirSync(ignisDir, true);
    await new Promise<void>((resolve, reject) => {
      zlib.decompressFile(zipPath, ignisDir, (err: BusinessError) => {
        if (err !== null && err !== undefined) { status('ignis 解压失败: ' + JSON.stringify(err)); reject(err); return; }
        resolve();
      });
    });
    // 版本戳最后写：半途被杀不会留下假戳
    try {
      const vf = fs.openSync(stampPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try { fs.writeSync(vf.fd, IGNIS_BUNDLE_VER); } finally { fs.closeSync(vf); }
    } catch (e) { /* 戳失败下次会重部署 */ }
    console.info('[IgnisBundle] deployed ' + IGNIS_BUNDLE_VER);
    return entryScript;
  }

  private static rmDir(path: string): void {
    try {
      for (const name of fs.listFileSync(path)) {
        const child = path + '/' + name;
        let isDir = false;
        try { isDir = fs.statSync(child).isDirectory(); } catch (e) { /* 当文件删 */ }
        if (isDir) { IgnisBundle.rmDir(child); } else { try { fs.unlinkSync(child); } catch (e) { /* 忽略 */ } }
      }
      fs.rmdirSync(path);
    } catch (e) { /* 不存在 */ }
  }
}
