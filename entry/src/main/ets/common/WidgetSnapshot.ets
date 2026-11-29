import common from '@ohos.app.ability.common';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';
import { WebDavSettings } from './WebDavSettings';

// 「查看笔记」卡片的渲染快照（1.5.x）：Obsidian 自己把笔记画出来，截成图片（rawfile/widget-snapshot.js）。
// 画面就是 Obsidian 的渲染结果（主题、dataview/tasks、Bases、插件视图），卡片只负责显示图片；
// 存储：filesDir/widget-snaps.json  { 库: { 文件: { at, plugins, shots: { 宽度: NoteShot } } } }
//       filesDir/widget-shots/<键>_<宽>_<时间>_<序号>.<webp|png>  图片分块（每块 480 CSS 像素高）
// 截图时机（只在用户主动触发时）：卡片配置保存、卡片上点 ↻、小窗里改了内容。都在隐藏实例里截，
// 主 App 不参与（以前主 App 在后台反复截，导致卡顿发烫）。

export class NoteShot {
  w: number = 0;
  h: number = 0;
  at: number = 0;
  type: string = 'png';
  th: number[] = [];
  files: string[] = [];
}

// 2×4 卡片用的插件代码块图（正文卡片自己显示）：按文中顺序，每块若干张图
export class BlockShot {
  lang: string = '';
  w: number = 0;
  th: number[] = [];
  files: string[] = [];
}

export class BlockSet {
  at: number = 0;
  items: BlockShot[] = [];
}

export class NoteSnapshot {
  at: number = 0;
  // 插件代码块图，键见 blockKey
  blocks: Record<string, BlockSet> = {};
  // 主 App 截这篇时实际用到的插件（隐藏实例据此只加载必要插件）；null = 还没学到
  plugins: string[] | null = null;
  shots: Record<string, NoteShot> = {};
}

export type EvalJs = (script: string) => Promise<string>;

export class WidgetSnapshot {
  private static script: string = '';

  static path(filesDir: string): string {
    return filesDir + '/widget-snaps.json';
  }

  static shotDir(filesDir: string): string {
    return filesDir + '/widget-shots';
  }

  static registryPath(filesDir: string, fingerprint: string = ''): string {
    return filesDir + '/render-registry' + (fingerprint === '' ? '' : '-' + fingerprint) + '.json';
  }

  // 注入 Obsidian 页面的快照脚本（可重复注入）
  static installScript(context: common.Context): string {
    if (WidgetSnapshot.script === '') {
      const bytes = context.resourceManager.getRawFileContentSync('widget-snapshot.js');
      WidgetSnapshot.script = new util.TextDecoder('utf-8').decodeToString(bytes);
    }
    return WidgetSnapshot.script;
  }

  static loadAll(filesDir: string): Record<string, Record<string, NoteSnapshot>> {
    try {
      const p = WidgetSnapshot.path(filesDir);
      if (!fs.accessSync(p)) { return {}; }
      const data = JSON.parse(fs.readTextSync(p)) as Record<string, Record<string, NoteSnapshot>>;
      return data !== null && typeof data === 'object' ? data : {};
    } catch (e) {
      return {};
    }
  }

  static get(filesDir: string, vault: string, file: string): NoteSnapshot | undefined {
    const byVault = WidgetSnapshot.loadAll(filesDir)[vault];
    if (byVault === undefined || byVault === null) { return undefined; }
    const snap = byVault[file];
    if (snap === undefined || snap === null || typeof snap.at !== 'number' || snap.shots === undefined ||
      snap.shots === null || typeof snap.shots !== 'object') { return undefined; }
    return snap;
  }

  // 某个宽度的截图；文件都还在才算
  // 截图在快照表里的键：浅色 = 宽度（兼容旧数据），深色 = 宽度-dark
  static shotKey(w: number, theme: string): string {
    return theme === 'dark' ? w + '-dark' : String(w);
  }

  static shot(filesDir: string, vault: string, file: string, w: number, theme: string = 'light'): NoteShot | undefined {
    const snap = WidgetSnapshot.get(filesDir, vault, file);
    if (snap === undefined) { return undefined; }
    const s = snap.shots[WidgetSnapshot.shotKey(w, theme)];
    if (s === undefined || s === null || !Array.isArray(s.files) || s.files.length === 0) { return undefined; }
    const dir = WidgetSnapshot.shotDir(filesDir);
    for (const f of s.files) { if (!fs.accessSync(dir + '/' + f)) { return undefined; } }
    return s;
  }

  private static key(vault: string, file: string): string {
    let h = 5381;
    const s = vault + '\n' + file;
    for (let i = 0; i < s.length; i++) { h = ((h * 33) ^ s.charCodeAt(i)) >>> 0; }
    const fingerprint = WebDavSettings.cacheFingerprint(vault);
    return fingerprint === '' ? h.toString(16) : fingerprint + h.toString(16);
  }

  private static writeAll(filesDir: string, all: Record<string, Record<string, NoteSnapshot>>): void {
    const p = WidgetSnapshot.path(filesDir);
    const f = fs.openSync(p + '.tmp', fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try { fs.writeSync(f.fd, JSON.stringify(all)); } finally { fs.closeSync(f); }
    fs.renameSync(p + '.tmp', p);
  }

  // 把页面里截好的一张图（meta 来自 capture）取回、写文件、记进快照表。
  // keepPlugins：隐藏实例只加载了部分插件，不覆盖主 App 学到的「用到的插件」。返回是否保存成功。
  static async collect(evalJs: EvalJs, filesDir: string, vault: string, meta: Record<string, Object>,
    keepPlugins: boolean, aborted: () => boolean = () => false): Promise<boolean> {
    if (aborted()) { return false; }
    if (meta['ok'] !== true) { return false; }
    const file = String(meta['p'] ?? '');
    const w = Number(meta['w'] ?? 0);
    const theme = typeof meta['theme'] === 'string' ? meta['theme'] as string : '';
    // 没指定主题（''）时按截图时实际的主题记
    const variant = theme !== '' ? theme : (meta['dark'] === true ? 'dark' : 'light');
    const slot = WidgetSnapshot.shotKey(w, variant);
    const at = Number(meta['at'] ?? 0);
    const n = Number(meta['n'] ?? 0);
    const type = meta['type'] === 'webp' ? 'webp' : 'png';
    if (file === '' || w <= 0 || at <= 0 || n <= 0) { return false; }
    const dir = WidgetSnapshot.shotDir(filesDir);
    try { if (!fs.accessSync(dir)) { fs.mkdirSync(dir); } } catch (e) { return false; }
    const base = WidgetSnapshot.key(vault, file) + '_' + slot + '_' + at;
    const files: string[] = [];
    const key = JSON.stringify(file + '|' + w + '|' + theme);
    for (let i = 0; i < n; i++) {
      const b64 = await evalJs('window.__vtSnap?window.__vtSnap.tile(' + key + ',' + at + ',' + i + '):""');
      if (b64 === '' || aborted()) { WidgetSnapshot.removeFiles(dir, files); return false; }
      const name = base + '_' + i + '.' + type;
      try {
        const bytes = new util.Base64Helper().decodeSync(b64);
        const out = fs.openSync(dir + '/' + name, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        try { fs.writeSync(out.fd, bytes.buffer, { offset: bytes.byteOffset, length: bytes.byteLength }); } finally { fs.closeSync(out); }
      } catch (e) {
        WidgetSnapshot.removeFiles(dir, files);
        return false;
      }
      files.push(name);
    }
    await evalJs('window.__vtSnap&&window.__vtSnap.drop(' + key + ',' + at + ')');
    if (aborted()) { WidgetSnapshot.removeFiles(dir, files); return false; }
    const shot = new NoteShot();
    shot.w = w;
    shot.h = Number(meta['h'] ?? 0);
    shot.at = at;
    shot.type = type;
    shot.th = Array.isArray(meta['th']) ? meta['th'] as number[] : [];
    shot.files = files;
    const all = WidgetSnapshot.loadAll(filesDir);
    const byVault: Record<string, NoteSnapshot> = all[vault] ?? {};
    const prev = byVault[file];
    const snap = new NoteSnapshot();
    const prevOk = prev !== undefined && prev !== null && prev.shots !== undefined && prev.shots !== null &&
      typeof prev.shots === 'object';
    if (prev !== undefined && prev !== null && prev.blocks !== undefined && prev.blocks !== null) { snap.blocks = prev.blocks; }
    const obsolete: string[] = [];
    if (prevOk) {
      for (const k of Object.keys(prev.shots)) {
        if (k === slot) { obsolete.push(...(prev.shots[k].files ?? [])); }
        else { snap.shots[k] = prev.shots[k]; }
      }
    }
    snap.shots[slot] = shot;
    snap.at = at;
    const learned = meta['plugins'];
    snap.plugins = !keepPlugins && Array.isArray(learned) ? learned as string[] :
      (prev !== undefined && prev !== null && Array.isArray(prev.plugins) ? prev.plugins : null);
    byVault[file] = snap;
    all[vault] = byVault;
    try { WidgetSnapshot.writeAll(filesDir, all); } catch (e) { WidgetSnapshot.removeFiles(dir, files); return false; }
    WidgetSnapshot.removeFiles(dir, obsolete);
    return true;
  }

  // 系统截图（NativeShot）存好的一张：记进快照表，替换同一槽位的旧图。
  // dropSlots：顺带作废的槽位（另一套主题的旧画面内容已过时，删掉后卡片两种模式都用这张新的）
  static record(filesDir: string, vault: string, file: string, slot: string, shot: NoteShot,
    dropSlots: string[]): boolean {
    const dir = WidgetSnapshot.shotDir(filesDir);
    const all = WidgetSnapshot.loadAll(filesDir);
    const byVault: Record<string, NoteSnapshot> = all[vault] ?? {};
    const prev = byVault[file];
    const snap = new NoteSnapshot();
    const prevOk = prev !== undefined && prev !== null && prev.shots !== undefined && prev.shots !== null &&
      typeof prev.shots === 'object';
    if (prev !== undefined && prev !== null && prev.blocks !== undefined && prev.blocks !== null) { snap.blocks = prev.blocks; }
    const obsolete: string[] = [];
    if (prevOk) {
      for (const k of Object.keys(prev.shots)) {
        if (k === slot || dropSlots.includes(k)) { obsolete.push(...(prev.shots[k].files ?? [])); }
        else { snap.shots[k] = prev.shots[k]; }
      }
    }
    snap.shots[slot] = shot;
    snap.at = shot.at;
    snap.plugins = prev !== undefined && prev !== null && Array.isArray(prev.plugins) ? prev.plugins : null;
    byVault[file] = snap;
    all[vault] = byVault;
    try { WidgetSnapshot.writeAll(filesDir, all); } catch (e) { WidgetSnapshot.removeFiles(dir, shot.files); return false; }
    WidgetSnapshot.removeFiles(dir, obsolete);
    return true;
  }

  // 删掉某篇的某个槽位（另一套主题的旧画面内容过时时用）
  static dropSlot(filesDir: string, vault: string, file: string, slot: string): void {
    const all = WidgetSnapshot.loadAll(filesDir);
    const snap = all[vault]?.[file];
    if (snap === undefined || snap === null || snap.shots === undefined || snap.shots[slot] === undefined) { return; }
    const obsolete = snap.shots[slot].files ?? [];
    const kept: Record<string, NoteShot> = {};
    for (const k of Object.keys(snap.shots)) { if (k !== slot) { kept[k] = snap.shots[k]; } }
    snap.shots = kept;
    try { WidgetSnapshot.writeAll(filesDir, all); } catch (e) { return; }
    WidgetSnapshot.removeFiles(WidgetSnapshot.shotDir(filesDir), obsolete);
  }

  static blockKey(w: number, theme: string): string {
    return 'b' + w + (theme === 'dark' ? '-dark' : '');
  }

  // 某个宽度、主题的插件代码块图；文件都还在才算
  static blocks(filesDir: string, vault: string, file: string, w: number, theme: string): BlockSet | undefined {
    const snap = WidgetSnapshot.get(filesDir, vault, file);
    const set = snap?.blocks?.[WidgetSnapshot.blockKey(w, theme)];
    if (set === undefined || set === null || !Array.isArray(set.items)) { return undefined; }
    const dir = WidgetSnapshot.shotDir(filesDir);
    for (const item of set.items) {
      for (const f of item.files ?? []) { if (!fs.accessSync(dir + '/' + f)) { return undefined; } }
    }
    return set;
  }

  // 隐藏实例 / 主 App 页面里截这篇的插件代码块图并保存（当前主题；另一主题的旧图作废）。返回 'ok' 或原因
  static async shootBlocksAndSave(evalJs: EvalJs, filesDir: string, vault: string, file: string, w: number,
    timeoutMs: number, aborted: () => boolean = () => false): Promise<string> {
    if (aborted()) { return 'aborted'; }
    await evalJs('window.__vtShotOne="";window.__vtSnap.shootBlocks(' + JSON.stringify(file) + ',' + w + ');');
    const started = Date.now();
    let raw = '';
    while (raw === '' && Date.now() - started < timeoutMs) {
      await new Promise<void>((r) => { setTimeout(r, 150); });
      if (aborted()) { return 'aborted'; }
      raw = await evalJs("(function(){return window.__vtShotOne||'';})()");
    }
    if (raw === '') { return ''; }
    let meta: Record<string, Object>;
    try { meta = JSON.parse(raw) as Record<string, Object>; } catch (e) { return 'error'; }
    if (meta['ok'] !== true) { return String(meta['error'] ?? 'error'); }
    const at = Number(meta['at'] ?? 0);
    const type = meta['type'] === 'webp' ? 'webp' : 'png';
    const theme = meta['dark'] === true ? 'dark' : 'light';
    const slot = WidgetSnapshot.blockKey(w, theme);
    const list = Array.isArray(meta['blocks']) ? meta['blocks'] as Record<string, Object>[] : [];
    const dir = WidgetSnapshot.shotDir(filesDir);
    try { if (!fs.accessSync(dir)) { fs.mkdirSync(dir); } } catch (e) { return '无法保存图片'; }
    const set = new BlockSet();
    set.at = at;
    const written: string[] = [];
    const base = WidgetSnapshot.fileBase(vault, file, slot, at);
    for (let i = 0; i < list.length; i++) {
      const b = list[i];
      const item = new BlockShot();
      item.lang = String(b['lang'] ?? '');
      item.w = Number(b['w'] ?? 0);
      item.th = Array.isArray(b['th']) ? b['th'] as number[] : [];
      const key = JSON.stringify(String(b['key'] ?? ''));
      const n = Number(b['n'] ?? 0);
      for (let j = 0; j < n; j++) {
        const b64 = await evalJs('window.__vtSnap?window.__vtSnap.tile(' + key + ',' + at + ',' + j + '):""');
        if (aborted()) { WidgetSnapshot.removeFiles(dir, written); return 'aborted'; }
        if (b64 === '') { WidgetSnapshot.removeFiles(dir, written); return '图片取回失败'; }
        const name = base + '_' + i + '_' + j + '.' + type;
        try {
          const bytes = new util.Base64Helper().decodeSync(b64);
          const out = fs.openSync(dir + '/' + name, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          try { fs.writeSync(out.fd, bytes.buffer, { offset: bytes.byteOffset, length: bytes.byteLength }); } finally { fs.closeSync(out); }
        } catch (e) {
          WidgetSnapshot.removeFiles(dir, written);
          return '无法保存图片';
        }
        written.push(name);
        item.files.push(name);
      }
      await evalJs('window.__vtSnap&&window.__vtSnap.drop(' + key + ',' + at + ')');
      set.items.push(item);
    }
    if (aborted()) { WidgetSnapshot.removeFiles(dir, written); return 'aborted'; }
    // 记进快照表：替换本槽位，作废另一主题的旧图
    const other = WidgetSnapshot.blockKey(w, theme === 'dark' ? 'light' : 'dark');
    const all = WidgetSnapshot.loadAll(filesDir);
    const byVault: Record<string, NoteSnapshot> = all[vault] ?? {};
    let snap = byVault[file];
    if (snap === undefined || snap === null || typeof snap !== 'object') {
      snap = new NoteSnapshot();
    }
    if (snap.shots === undefined || snap.shots === null) { snap.shots = {}; }
    const blocks: Record<string, BlockSet> = {};
    const prevBlocks = snap.blocks ?? {};
    const obsolete: string[] = [];
    for (const k of Object.keys(prevBlocks)) {
      if (k === slot || k === other) {
        for (const item of prevBlocks[k].items ?? []) { obsolete.push(...(item.files ?? [])); }
      } else {
        blocks[k] = prevBlocks[k];
      }
    }
    blocks[slot] = set;
    snap.blocks = blocks;
    byVault[file] = snap;
    all[vault] = byVault;
    try { WidgetSnapshot.writeAll(filesDir, all); } catch (e) { WidgetSnapshot.removeFiles(dir, written); return '无法保存图片'; }
    WidgetSnapshot.removeFiles(dir, obsolete);
    return 'ok';
  }

  static fileBase(vault: string, file: string, slot: string, at: number): string {
    return WidgetSnapshot.key(vault, file) + '_' + slot + '_' + at;
  }

  static removeFiles(dir: string, files: string[]): void {
    for (const f of files) { try { fs.unlinkSync(dir + '/' + f); } catch (e) { /* 已删 */ } }
  }

  // 隐藏实例：截一篇的若干宽度并保存。'ok' / 'noview'（没有视图能打开这个文件）/ 'missing' / 其他错误文字 / ''（超时）
  // themes：要截的主题（'light' / 'dark'），每个宽度都各截一套
  static async shootAndSave(evalJs: EvalJs, filesDir: string, vault: string, file: string, widths: number[],
    timeoutMs: number, themes: string[] = ['light', 'dark'], aborted: () => boolean = () => false): Promise<string> {
    const jobs: string[] = [];
    for (const w of widths) { for (const t of themes) { jobs.push(w + '|' + t); } }
    for (const job of jobs) {
      if (aborted()) { return 'aborted'; }
      const w = Number(job.split('|')[0]);
      const t = job.split('|')[1];
      await evalJs('window.__vtShotOne="";window.__vtSnap.shootOne(' + JSON.stringify(file) + ',' + w + ',' +
        JSON.stringify(t) + ');');
      const started = Date.now();
      let raw = '';
      while (raw === '' && Date.now() - started < timeoutMs) {
        await new Promise<void>((r) => { setTimeout(r, 150); });
        if (aborted()) { return 'aborted'; }
      raw = await evalJs("(function(){return window.__vtShotOne||'';})()");
      }
      if (raw === '') { return ''; }
      let meta: Record<string, Object>;
      try { meta = JSON.parse(raw) as Record<string, Object>; } catch (e) { return ''; }
      if (meta['ok'] !== true) {
        const err = String(meta['error'] ?? '');
        return err !== '' ? err : 'error';
      }
      if (!await WidgetSnapshot.collect(evalJs, filesDir, vault, meta, true, aborted)) { return '图片保存失败'; }
    }
    return 'ok';
  }

  // WebDAV 库：起隐藏实例前先让本地服务向 WebDAV 服务器列一次，拿到最新的文件状态。
  // 服务刚冷启动时用的是上次留下的镜像，不刷新的话会读到旧内容，改动还会被当成冲突另存。
  static async freshen(vault: string): Promise<void> {
    const request = http.createHttp();
    try {
      await request.request('http://127.0.0.1:6791/api/fs/tree?fresh=1&vault=' + encodeURIComponent(vault), {
        method: http.RequestMethod.GET, connectTimeout: 3000, readTimeout: 30000,
        expectDataType: http.HttpDataType.STRING
      });
    } catch (e) {
      // 列不到也照常继续（离线时用已有内容）
    } finally {
      request.destroy();
    }
  }

  // 小窗里可以交互（勾选、展开查询结果等）：除了显示要的插件，还要加载所有登记过渲染能力的插件
  // （接管复选框的插件不一定在「显示用到的插件」里）；不知道时加载全部（'*'）
  static interactionPlugins(filesDir: string, vault: string, vaultPath: string, file: string): string[] {
    const shown = WidgetSnapshot.necessaryPlugins(filesDir, vault, vaultPath, file);
    if (shown.indexOf('*') >= 0) { return ['*']; }
    const all = WidgetSnapshot.necessaryPlugins(filesDir, vault, vaultPath, '');
    if (all.indexOf('*') >= 0) { return ['*']; }
    for (const id of all) { if (shown.indexOf(id) < 0) { shown.push(id); } }
    return shown;
  }

  // 主 App 插件全开时记录的「代码块语言 → 插件」与通用后处理器插件
  static saveRegistry(filesDir: string, registry: Object, fingerprint: string = ''): void {
    try {
      const p = WidgetSnapshot.registryPath(filesDir, fingerprint);
      const f = fs.openSync(p + '.tmp', fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { fs.writeSync(f.fd, JSON.stringify(registry)); } finally { fs.closeSync(f); }
      fs.renameSync(p + '.tmp', p);
    } catch (e) {
      // 下次再存
    }
  }

  // 隐藏实例渲染这篇笔记要加载哪些插件：
  // 1) 主 App 渲染过它 → 当时实际用到的插件（精确，含嵌入笔记）；
  // 2) 没渲染过 → 所有登记过渲染能力的插件（代码块 + 通用后处理器 + 注册了文件后缀的，宁多不漏）；
  // 3) 连登记都没有（主 App 还没跑过新版） → 库里启用的全部社区插件。
  // 返回 ['*'] = 加载库里启用的全部插件（不知道该加载谁时）。
  static necessaryPlugins(filesDir: string, vault: string, vaultPath: string, file: string): string[] {
    const fingerprint = WebDavSettings.cacheFingerprint(vault);
    const snap = file === '' ? undefined : WidgetSnapshot.get(filesDir, vault, file);
    if (snap !== undefined && snap.plugins !== null && Array.isArray(snap.plugins)) { return snap.plugins; }
    const dot = file.lastIndexOf('.');
    const ext = dot > file.lastIndexOf('/') ? file.substring(dot + 1).toLowerCase() : '';
    try {
      const reg = JSON.parse(fs.readTextSync(WidgetSnapshot.registryPath(filesDir, fingerprint))) as Record<string, Record<string, Object>>;
      // 非 Markdown：只需要认领这个后缀的插件；登记表里没有就全加载（可能是 Obsidian 自带格式，也可能是没登记到的插件）
      if (file !== '' && ext !== 'md') {
        const noExts: Record<string, Object> = {};
        const owners = (reg['exts'] ?? noExts)[ext] as string[] | undefined;
        return owners !== undefined && Array.isArray(owners) && owners.length > 0 ? owners : ['*'];
      }
      const ids: string[] = [];
      const emptyBlocks: Record<string, Object> = {};
      const emptyPost: Record<string, Object> = {};
      const blocks = reg['blocks'] ?? emptyBlocks;
      for (const lang of Object.keys(blocks)) {
        for (const id of blocks[lang] as string[]) { if (ids.indexOf(id) < 0) { ids.push(id); } }
      }
      for (const id of Object.keys(reg['post'] ?? emptyPost)) { if (ids.indexOf(id) < 0) { ids.push(id); } }
      // 注册了文件后缀的插件（非 Markdown 文件由它们的视图渲染）
      const exts = reg['exts'] ?? emptyPost;
      for (const ext of Object.keys(exts)) {
        for (const id of exts[ext] as string[]) { if (ids.indexOf(id) < 0) { ids.push(id); } }
      }
      return ids;
    } catch (e) {
      // 没有登记
    }
    if (fingerprint !== '' || (file !== '' && ext !== 'md')) { return ['*']; }
    try {
      const list = JSON.parse(fs.readTextSync(vaultPath + '/.obsidian/community-plugins.json')) as string[];
      return Array.isArray(list) ? list : [];
    } catch (e) {
      return [];
    }
  }
}
