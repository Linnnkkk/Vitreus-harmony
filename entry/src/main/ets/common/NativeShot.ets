import common from '@ohos.app.ability.common';
import { webview } from '@kit.ArkWeb';
import { image } from '@kit.ImageKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { WidgetSnapshot, NoteShot } from './WidgetSnapshot';
import { WidgetConfig, WidgetStore } from './WidgetStore';

// 卡片画面的系统截图（1.5.0）：直接截 Obsidian 当前显示的这一页（ArkWeb webPageSnapshot），
// 截到的就是用户在小窗里看到的样子——任何插件视图、Bases 横向超出的列都原样在里面。
// 比以前「复制节点和样式进 SVG 再画」快一个数量级（实测一屏 80–170ms），也不会漏样式。
// 做法：页面里把当前视图「摊开」（去掉界面外框、滚动容器随内容撑开，见 widget-snapshot.js 末尾），
// 按内容尺寸截图（超过 16000 像素就分段），缩到卡片够用的清晰度，切块存成 webp。
// 需要在 Web 组件创建前调用过 webview.WebviewController.enableWholeWebPageDrawing()（屏幕外的部分也要画出来）。

type EvalJs = (script: string) => Promise<string>;

class PrepResult {
  x: number = 0;
  y: number = 0;
  w: number = 0;
  h: number = 0;
  sh: number = 0;
  ch: number = 0;
  dpr: number = 1;
  vw: number = 0;
  vh: number = 0;
}

// 存图清晰度：每个 CSS 像素存 3 个像素（接近手机屏幕密度，2×4、4×4 大卡片上也清楚；2 像素时看得出糊）
const STORE_SCALE = 3;
// 最多截几屏（卡片上能滑着看的长度；再长的去小窗里看）
const MAX_SCREENS = 10;

export class NativeShot {
  static enabled: boolean = false;

  // 在任何 Web 组件创建之前调用一次
  // 真机实测：开了「整页绘制」后每截一屏要 1 秒（每次都画整页）；不开时滚到哪截哪，一屏约 0.1 秒。所以不开。
  static enable(): void {
    NativeShot.enabled = false;
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((r) => { setTimeout(r, ms); });
  }

  // 真机实测（Mate 70 Air）：尺寸只能用 vp 或 %，而且不能超过 Web 组件本身（否则 17100004）；
  // 所以每次截一屏，页面分段平移
  // 截当前这一屏（小窗关闭时先用它盖住 Web，后面摊开、分段截图的过程用户看不到）。
  // 注意：Web 所在的面板透明度为 0 时系统截不到图（真机实测），所以只能「盖住」不能「藏起」
  static grab(ctrl: webview.WebviewController, webId: string): Promise<image.PixelMap> {
    return NativeShot.snapshot(ctrl, webId);
  }

  private static snapshot(ctrl: webview.WebviewController, webId: string): Promise<image.PixelMap> {
    return new Promise<image.PixelMap>((resolve, reject) => {
      try {
        ctrl.webPageSnapshot({ id: webId, size: { width: '100%', height: '100%' } },
          (err: BusinessError, result: webview.SnapshotResult) => {
            if (err) { reject(new Error('系统截图失败 ' + err.code)); return; }
            if (result.imagePixelMap === undefined) {
              reject(new Error('系统截图没有返回图片 st=' + String(result.status) + ' sz=' + JSON.stringify(result.size) + ' id=' + String(result.id)));
              return;
            }
            resolve(result.imagePixelMap);
          });
      } catch (e) {
        reject(new Error('系统截图不可用'));
      }
    });
  }

  // 截当前显示的这篇（主题 = 页面当前主题），保存并更新卡片。返回耗时说明
  // aborted：返回 true 时中止（用户在空闲截图时碰了屏幕）
  static async shoot(context: common.UIAbilityContext, ctrl: webview.WebviewController, webId: string,
    evalJs: EvalJs, config: WidgetConfig, aborted?: () => boolean): Promise<string> {
    if (!WidgetStore.runtimeMatches(context.filesDir, config)) { throw new Error('aborted'); }
    const cacheVault = WidgetStore.cacheVault(config);
    const stopped = (): boolean => (aborted !== undefined && aborted()) || !WidgetStore.runtimeMatches(context.filesDir, config);
    const t0 = Date.now();
    await evalJs(WidgetSnapshot.installScript(context));
    const theme = (await evalJs("document.body.classList.contains('theme-dark')?'dark':'light'")) === 'dark' ? 'dark' : 'light';
    await evalJs('window.__vtExpand.start()');
    let raw = '';
    const started = Date.now();
    while (raw === '' && Date.now() - started < 6000) {
      await NativeShot.sleep(60);
      raw = await evalJs("window.__vtExp||''");
    }
    const tiles: image.PixelMap[] = [];
    // 每截好一屏就开始编码（和下一屏的截图同时进行），不用等全部截完再一张张编码
    const encoders: image.ImagePacker[] = [];
    const encoded: Promise<ArrayBuffer>[] = [];
    const files: string[] = [];
    const dir = WidgetSnapshot.shotDir(context.filesDir);
    try {
      if (raw === '' || raw === '{}') { throw new Error('页面没有准备好截图'); }
      const box = JSON.parse(raw) as PrepResult;
      const vh = box.vh > 0 ? box.vh : 1;
      const step = Math.max(1, Math.floor(box.ch));
      const total = Math.min(Math.max(box.sh, box.h), MAX_SCREENS * step);
      const t1 = Date.now();
      let outW = 0;
      for (let y = 0; y < total; y += step) {
        if (stopped()) { throw new Error('aborted'); }
        const actual = y === 0 ? 0 : Number(await evalJs('window.__vtExpand.to(' + y + ')'));
        await NativeShot.sleep(y === 0 ? 20 : 45);
        const pm = await NativeShot.snapshot(ctrl, webId);
        const info = pm.getImageInfoSync();
        const p = info.size.height / vh;
        // 这一屏里属于本段的部分：最后一屏滚不满时，上面一截已经截过了
        const skip = Math.max(0, y - actual);
        const segH = Math.min(box.h - skip, total - y);
        const rx = Math.max(0, Math.round(box.x * p));
        const ry = Math.max(0, Math.round((box.y + skip) * p));
        const rw = Math.min(info.size.width - rx, Math.round(box.w * p));
        const rh = Math.min(info.size.height - ry, Math.round(segH * p));
        if (rw <= 0 || rh <= 0) { pm.release(); break; }
        pm.cropSync({ x: rx, y: ry, size: { width: rw, height: rh } });
        const scale = STORE_SCALE / p;
        if (scale < 1) { pm.scaleSync(scale, scale); }
        outW = pm.getImageInfoSync().size.width;
        tiles.push(pm);
        const packer = image.createImagePacker();
        encoders.push(packer);
        encoded.push(packer.packToData(pm, { format: 'image/jpeg', quality: 92 }));
      }
      const t2 = Date.now();
      // 编码保存
      try { if (!fs.accessSync(dir)) { fs.mkdirSync(dir); } } catch (e) { throw new Error('无法保存图片'); }
      const at = Date.now();
      const width = WidgetStore.shotWidth(config);
      const slot = WidgetSnapshot.shotKey(width, theme);
      const base = WidgetSnapshot.fileBase(cacheVault, config.file, slot, at);
      const shot = new NoteShot();
      const datas = await Promise.all(encoded);
      if (stopped()) { throw new Error('aborted'); }
      {
        for (let i = 0; i < tiles.length; i++) {
          const data = datas[i];
          const name = base + '_' + i + '.jpg';
          const out = fs.openSync(dir + '/' + name, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          try { fs.writeSync(out.fd, data); } finally { fs.closeSync(out); }
          files.push(name);
          shot.th.push(tiles[i].getImageInfoSync().size.height);
        }
      }
      shot.w = outW;
      shot.h = shot.th.reduce((a: number, b: number) => a + b, 0);
      shot.at = at;
      shot.type = 'jpg';
      shot.files = files;
      // 另一套主题的旧画面内容已经过时：作废，卡片两种模式先都用这张（下次在另一种模式下打开时补上）
      const other = WidgetSnapshot.shotKey(width, theme === 'dark' ? 'light' : 'dark');
      if (!WidgetSnapshot.record(context.filesDir, cacheVault, config.file, slot, shot, [other])) {
        throw new Error('无法保存图片');
      }
      const t3 = Date.now();
      return '准备 ' + (t1 - t0) + 'ms · 截图 ' + (t2 - t1) + 'ms · 保存 ' + (t3 - t2) + 'ms · ' + tiles.length + ' 块';
    } catch (e) {
      WidgetSnapshot.removeFiles(dir, files);
      throw e as Error;
    } finally {
      // 中途出错时还在编码的要等它结束再释放图片
      try { await Promise.all(encoded); } catch (e) { /* 已失败 */ }
      for (const p of encoders) { try { p.release(); } catch (e) { /* 已释放 */ } }
      for (const t of tiles) { try { t.release(); } catch (e) { /* 已释放 */ } }
      await evalJs('window.__vtExpand&&window.__vtExpand.off()');
    }
  }
}
