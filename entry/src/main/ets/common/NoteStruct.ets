import { WebDavSettings } from './WebDavSettings';
import common from '@ohos.app.ability.common';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';

// 卡片原生绘制（1.5.0）：Obsidian 把文件渲染出来后，按浏览器排好的版记下「画了什么、画在哪」
// （rawfile/note-structure.js），卡片照着用原生文字、色块、图片画——不认块类型、不认插件，主题和插件样式原样保留。
// 存储：filesDir/widget-struct/<库+路径+卡片宽的摘要>.json；图形（图片、图标、canvas）拼成的图集：同目录 <摘要>_<时间>_p<页>.png

type EvalJs = (script: string) => Promise<string>;

// 样式：颜色 c = [浅色, 深色]（#AARRGGBB，空串 = 不画）；文字 z 字号 w 粗细 i 斜体 d 's' 删除线 'u' 下划线 f 等宽；边框 bw 四边宽
export class PaintStyle {
  c: string[] = ['', ''];
  z?: number;
  w?: number;
  i?: number;
  d?: string;
  f?: number;
  bw?: number[];
  // 边框线型：dashed 虚线 / dotted 点线（不写 = 实线）
  bs?: string;
}

// 绘制项（数组，见 note-structure.js 开头说明）：
//   [0,x,y,w,h,底色样式,边框样式,圆角]  [1,x,y,w,h,文字,样式]  [2,x,y,w,h,页,ax,ay,aw,ah,(深色页,ax,ay)]
//   [3,x,y,w,h,底色样式,边框样式,圆角,勾上,待办文字,勾样式,序号]
export type PaintOp = (number | string)[];

export class NoteStructData {
  v?: number;
  at: number = 0;
  vault: string = '';
  file: string = '';
  cw: number = 0;
  k: number = 1;
  W: number = 0;
  H: number = 0;
  bg: string[] = ['#FFFFFFFF', '#FF1E1E1E'];
  st: PaintStyle[] = [];
  o: PaintOp[] = [];
  // 图集每页的像素尺寸 [宽, 高] 与文件名
  pw: number[][] = [];
  pages: string[] = [];
}

let scriptCache: string = '';
// 数据格式版本：格式改了（App 更新）旧结果当作没有，下次打开小窗重取
export const STRUCT_VERSION = 5;

export class NoteStruct {
  // 卡片内容只在前台小窗里取（↻ 打开小窗刷新、关窗先更新再收起）。
  // 小窗收到后台后网页不出帧，插件内容画不全：模拟器实测组件视图 0 项、Base 只有表头、Tasks 查询不渲染、
  // dataviewjs 露出源码；真机 Base 卡片刷新后一片空白。后台进程还会被系统清掉，↻ 第一下就没反应。
  // 前台多 1 秒左右的小窗动画，但每次都是完整、正确的内容
  static needsForeground(filesDir: string): boolean {
    return true;
  }

  static dir(filesDir: string): string {
    return filesDir + '/widget-struct';
  }

  static key(vault: string, file: string, cw: number): string {
    const raw = vault + '\n' + file + '\n' + cw;
    let h1 = 0x811c9dc5;
    let h2 = 0;
    for (let i = 0; i < raw.length; i++) {
      const c = raw.charCodeAt(i);
      h1 = Math.imul(h1 ^ c, 0x01000193) >>> 0;
      h2 = (h2 * 31 + c) >>> 0;
    }
    return WebDavSettings.cacheFingerprint(vault) + h1.toString(16) + h2.toString(16);
  }

  // 删掉没有卡片在用、且一天以上没更新的结构和图（带变量的卡片每天换一篇，旧的那天的会留下）。keep = 还在用的 key
  static prune(filesDir: string, keep: string[]): number {
    const dir = NoteStruct.dir(filesDir);
    let names: string[] = [];
    try { names = fs.listFileSync(dir); } catch (e) { return 0; }
    const old = Date.now() - 24 * 3600 * 1000;
    let n = 0;
    for (const name of names) {
      const m = name.match(/^([0-9a-f]+)(?:_.*)?\.(json|png)$/);
      if (m === null || keep.indexOf(m[1]) >= 0) { continue; }
      try {
        if (fs.statSync(dir + '/' + name).mtime * 1000 > old) { continue; }
        fs.unlinkSync(dir + '/' + name);
        n++;
      } catch (e) { /* 下次再删 */ }
    }
    return n;
  }

  static path(filesDir: string, vault: string, file: string, cw: number): string {
    return NoteStruct.dir(filesDir) + '/' + NoteStruct.key(vault, file, cw) + '.json';
  }

  static lastTiming: string = '';

  static script(context: common.Context): string {
    if (scriptCache !== '') { return scriptCache; }
    const bytes = context.resourceManager.getRawFileContentSync('note-structure.js');
    scriptCache = new util.TextDecoder('utf-8').decodeToString(bytes);
    return scriptCache;
  }

  static load(filesDir: string, vault: string, file: string, cw: number, anyVersion: boolean = false): NoteStructData | undefined {
    try {
      const text = fs.readTextSync(NoteStruct.path(filesDir, vault, file, cw));
      const data = JSON.parse(text) as NoteStructData;
      if (data.vault !== vault || data.file !== file || data.cw !== cw || typeof data.at !== 'number' || !Array.isArray(data.o) || (!anyVersion && data.v !== STRUCT_VERSION)) { return undefined; }
      return data;
    } catch (e) {
      return undefined;
    }
  }

  // 这篇在任一宽度下最近一次取的时间（没有 = 0）
  static newest(filesDir: string, vault: string, file: string, widths: number[]): number {
    let at = 0;
    for (const w of widths) {
      const st = NoteStruct.load(filesDir, vault, file, w);
      if (st === undefined) { return 0; }
      at = at === 0 ? st.at : Math.min(at, st.at);
    }
    return at;
  }

  static ensureDir(filesDir: string): void {
    const dir = NoteStruct.dir(filesDir);
    try { if (!fs.accessSync(dir)) { fs.mkdirSync(dir); } } catch (e) { /* 下面保存时报错 */ }
  }

  static save(filesDir: string, data: NoteStructData): boolean {
    try {
      NoteStruct.ensureDir(filesDir);
      const p = NoteStruct.path(filesDir, data.vault, data.file, data.cw);
      const f = fs.openSync(p + '.tmp', fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { fs.writeSync(f.fd, JSON.stringify(data)); } finally { fs.closeSync(f); }
      fs.renameSync(p + '.tmp', p);
      return true;
    } catch (e) {
      return false;
    }
  }

  // 在已打开的 Obsidian 里取这篇（卡片宽 cw，单位 vp）并保存。返回 'ok' 或原因（约 0.5–2 秒，离屏，不动用户看的页面）
  static async extractAndSave(evalJs: EvalJs, context: common.Context, filesDir: string, vault: string, file: string,
    cw: number, timeoutMs: number = 30000, aborted: () => boolean = () => false): Promise<string> {
    if (aborted()) { return 'aborted'; }
    const t0 = Date.now();
    NoteStruct.lastTiming = '';
    await evalJs(NoteStruct.script(context));
    if (aborted()) { return 'aborted'; }
    await evalJs('window.__vtStruct.run(' + JSON.stringify(file) + ',' + cw + ');');
    const started = Date.now();
    let raw = '';
    while (raw === '' && Date.now() - started < timeoutMs) {
      // 用户要关小窗、这次又不是非取不可：放弃（脚本里作废这一次，结果不会再写出来）
      if (aborted()) { await evalJs('window.__vtStruct&&window.__vtStruct.release()'); return 'aborted'; }
      await new Promise<void>((r) => { setTimeout(r, 120); });
      raw = await evalJs("(function(){return window.__vtStructOut||'';})()");
    }
    if (aborted()) { await evalJs('window.__vtStruct&&window.__vtStruct.release()'); return 'aborted'; }
    if (raw === '') { await evalJs('window.__vtStruct&&window.__vtStruct.release()'); return '超时'; }
    let out: Record<string, Object>;
    try { out = JSON.parse(raw) as Record<string, Object>; } catch (e) { return '结果无法解析'; }
    // 结果不是这篇的（同一个页面里别处同时发起了一次，结果互相覆盖）：不存，免得卡片显示成别的笔记
    if (out['ok'] === true && out['p'] !== undefined && String(out['p']) !== file) { return 'aborted'; }
    if (out['ok'] !== true) {
      await evalJs('window.__vtStruct&&window.__vtStruct.release()');
      return String(out['error'] ?? 'error');
    }
    const data = new NoteStructData();
    data.v = STRUCT_VERSION;
    data.at = Number(out['at'] ?? Date.now());
    data.vault = vault;
    data.file = file;
    data.cw = cw;
    data.k = Number(out['k'] ?? 1);
    data.W = Number(out['W'] ?? 0);
    data.H = Number(out['H'] ?? 0);
    data.bg = (out['bg'] ?? data.bg) as string[];
    data.st = (out['st'] ?? []) as PaintStyle[];
    data.o = (out['o'] ?? []) as PaintOp[];
    data.pw = (out['pw'] ?? []) as number[][];
    const old = NoteStruct.load(filesDir, vault, file, cw, true);
    NoteStruct.ensureDir(filesDir);
    const tJs = Date.now();
    await NoteStruct.savePages(evalJs, filesDir, data, Number(out['pages'] ?? 0));
    // 计时（排查卡顿用）：js=[排版, 遍历, 伪元素, 图形, 另一套主题] 等结果=脚本外等待 存图=取图集并写文件
    NoteStruct.lastTiming = 'w' + cw + ' js=' + JSON.stringify(out['ms'] ?? []) + ' 等结果=' + (tJs - t0) + 'ms 存图=' +
      (Date.now() - tJs) + 'ms ops=' + data.o.length + ' pages=' + String(out['pages'] ?? 0);
    await evalJs('window.__vtStruct&&window.__vtStruct.release()');
    if (aborted()) { NoteStruct.removePages(filesDir, data, old ?? new NoteStructData()); return 'aborted'; }
    if (!NoteStruct.save(filesDir, data)) { return '无法保存'; }
    if (old !== undefined) { NoteStruct.removePages(filesDir, old, data); }
    return 'ok';
  }

  private static async savePages(evalJs: EvalJs, filesDir: string, data: NoteStructData, count: number): Promise<void> {
    const base = NoteStruct.key(data.vault, data.file, data.cw);
    for (let i = 0; i < count; i++) {
      const raw = await evalJs('window.__vtStruct?window.__vtStruct.page(' + i + '):""');
      const comma = raw.indexOf(',');
      const name = base + '_' + data.at + '_p' + i + '.png';
      if (comma > 0) {
        try {
          const bytes = new util.Base64Helper().decodeSync(raw.slice(comma + 1));
          const f = fs.openSync(NoteStruct.dir(filesDir) + '/' + name, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          try { fs.writeSync(f.fd, bytes.buffer, { offset: bytes.byteOffset, length: bytes.byteLength }); } finally { fs.closeSync(f); }
          data.pages.push(name);
          continue;
        } catch (e) { /* 这一页存不了：上面的图形不画 */ }
      }
      data.pages.push('');
    }
  }

  private static removePages(filesDir: string, old: NoteStructData, now: NoteStructData): void {
    for (const name of (old.pages ?? [])) {
      if (name !== '' && now.pages.indexOf(name) < 0) {
        try { fs.unlinkSync(NoteStruct.dir(filesDir) + '/' + name); } catch (e) { /* 已删 */ }
      }
    }
  }

  // 通过插件勾选（见 note-structure.js tick）。返回 'ok' 或原因
  static async tick(evalJs: EvalJs, context: common.Context, file: string, text: string, q: number): Promise<string> {
    await evalJs(NoteStruct.script(context));
    await evalJs('window.__vtStruct.tick(' + JSON.stringify(file) + ',' + JSON.stringify(text) + ',' + q + ');');
    const started = Date.now();
    let raw = '';
    while (raw === '' && Date.now() - started < 30000) {
      await new Promise<void>((r) => { setTimeout(r, 100); });
      raw = await evalJs("(function(){return window.__vtTickOut||'';})()");
    }
    if (raw === '') { return '超时'; }
    try {
      const out = JSON.parse(raw) as Record<string, Object>;
      return out['ok'] === true ? 'ok' : String(out['error'] ?? '没勾上');
    } catch (e) {
      return '结果无法解析';
    }
  }
}
