import common from '@ohos.app.ability.common';
import { fileIo as fs } from '@kit.CoreFileKit';

// 速记 × Templater（1.5.x）：速记要写入的文件还不存在时，先由真正的 Templater 按模板建好，
// 再照常追加这条速记。文件已存在时完全不经过 Obsidian，速度与以前一样。
//
// Templater 只能在 Obsidian 里运行：速记浮层打开时，若目标文件不存在，就在页面里起一个
// 看不见的精简 Obsidian（ignis 隐藏实例：URL 带 vtHeadless，只加载 Templater，
// 对 .obsidian/ 的写入由服务端丢弃），利用打字的时间预热；保存时立即建文件。
// 建文件时把 moment 的「现在」固定为速记时间，模板里的 tp.date.now 等与路径变量对得上。

export const TEMPLATER_ID: string = 'templater-obsidian';
const VERSION = 1;

export class TemplaterSettings {
  version: number = VERSION;
  // 库内模板文件路径，例如 Templates/日记.md；空 = 不用模板
  template: string = '';
}

export class TemplaterCapture {
  static filePath(context: common.UIAbilityContext): string {
    return context.filesDir + '/capture-templater.json';
  }

  static load(context: common.UIAbilityContext): TemplaterSettings {
    const out = new TemplaterSettings();
    try {
      const path = TemplaterCapture.filePath(context);
      if (!fs.accessSync(path)) { return out; }
      const rec = JSON.parse(fs.readTextSync(path)) as Record<string, Object>;
      if (rec['version'] === VERSION && typeof rec['template'] === 'string') {
        out.template = TemplaterCapture.normalizeTemplate(rec['template'] as string);
      }
    } catch (e) {
      // 损坏按未设置处理：速记照常直接追加
    }
    return out;
  }

  static save(context: common.UIAbilityContext, template: string): boolean {
    const value = TemplaterCapture.normalizeTemplate(template);
    if (template.trim() !== '' && value === '') { return false; }
    const settings = new TemplaterSettings();
    settings.template = value;
    const body = JSON.stringify(settings);
    const path = TemplaterCapture.filePath(context);
    const tmp = path + '.tmp';
    try {
      const f = fs.openSync(tmp, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try { fs.writeSync(f.fd, body); } finally { fs.closeSync(f); }
      fs.renameSync(tmp, path);
      return TemplaterCapture.load(context).template === value;
    } catch (e) {
      return false;
    }
  }

  // 库内相对路径：去首尾空白与开头斜杠，补 .md；含 .. 或为空则无效（返回 ''）
  static normalizeTemplate(raw: string): string {
    let p = raw.trim().replace(/\\/g, '/').replace(/^\/+/, '');
    if (p === '' || p.split('/').some((seg: string) => seg === '..' || seg === '')) { return ''; }
    if (!p.toLowerCase().endsWith('.md')) { p = p + '.md'; }
    return p;
  }

  // 库里装了并启用了 Templater 吗（读社区插件列表，不依赖 Obsidian 运行）
  static pluginEnabled(vaultPath: string): boolean {
    try {
      const list = JSON.parse(fs.readTextSync(vaultPath + '/.obsidian/community-plugins.json')) as string[];
      return Array.isArray(list) && list.indexOf(TEMPLATER_ID) >= 0 &&
        fs.accessSync(vaultPath + '/.obsidian/plugins/' + TEMPLATER_ID + '/main.js');
    } catch (e) {
      return false;
    }
  }

  // Templater 设置里的模板文件夹，用于设置页列出可选模板
  static templatesFolder(vaultPath: string): string {
    try {
      const data = JSON.parse(fs.readTextSync(vaultPath + '/.obsidian/plugins/' + TEMPLATER_ID + '/data.json')) as Record<string, Object>;
      const folder = data['templates_folder'];
      return typeof folder === 'string' ? folder.replace(/^\/+|\/+$/g, '') : '';
    } catch (e) {
      return '';
    }
  }

  // 模板文件夹里的模板（库内路径，按名称排序，最多 100 个）：卡片设置里让用户直接点选
  static listTemplates(vaultPath: string): string[] {
    const folder = TemplaterCapture.templatesFolder(vaultPath);
    if (folder === '') { return []; }
    const out: string[] = [];
    const walk = (rel: string, depth: number): void => {
      if (depth > 4 || out.length >= 100) { return; }
      let names: string[] = [];
      try { names = fs.listFileSync(vaultPath + '/' + rel); } catch (e) { return; }
      for (const name of names) {
        if (name.startsWith('.')) { continue; }
        const child = rel + '/' + name;
        try {
          if (fs.statSync(vaultPath + '/' + child).isDirectory()) { walk(child, depth + 1); }
          else if (name.toLowerCase().endsWith('.md') && out.length < 100) { out.push(child); }
        } catch (e) { /* 跳过 */ }
      }
    };
    walk(folder, 0);
    return out.sort((x: string, y: string) => x.localeCompare(y));
  }

  static headlessUrl(vaultName: string): string {
    return 'http://127.0.0.1:6791/?vault=' + encodeURIComponent(vaultName) + '&vtHeadless=' + TEMPLATER_ID;
  }

  // 隐藏实例里 Templater 是否已就绪：'1' 就绪；'none' 这个库没装 Templater（远程库读不到插件列表，只能在这里判断）；'0' 还在加载
  static readyProbe(): string {
    return "(function(){var a=window.app;if(!(a&&a.workspace&&a.workspace.layoutReady&&a.plugins))return '0';" +
      "var p=a.plugins.plugins['" + TEMPLATER_ID + "'];if(p&&p.templater)return '1';" +
      "return a.plugins.manifests&&!a.plugins.manifests['" + TEMPLATER_ID + "']?'none':'0';})()";
  }

  // 按模板建文件。结果写到 window.__vtCap（JSON：{ok, existed?, error?}），由 resultProbe 轮询取回；
  // ArkWeb 的 runJavaScript 不会等 Promise。
  static createScript(target: string, template: string, capturedAt: number): string {
    const args = JSON.stringify(target) + ',' + JSON.stringify(template) + ',' + String(capturedAt);
    return "(function(target,template,at){window.__vtCap='';" +
      "function done(o){window.__vtCap=JSON.stringify(o);}" +
      "(async function(){var a=window.app,m=window.moment,orig=m.now;" +
      "try{" +
      "if(a.vault.getAbstractFileByPath(target)){done({ok:true,existed:true});return;}" +
      "var tpl=a.vault.getAbstractFileByPath(template);" +
      "if(!tpl){done({ok:false,error:'找不到模板文件：'+template});return;}" +
      "var slash=target.lastIndexOf('/'),folder=slash>0?target.substring(0,slash):'',name=target.substring(slash+1).replace(/\\.md$/i,'');" +
      "if(folder&&!a.vault.getAbstractFileByPath(folder)){await a.vault.createFolder(folder);}" +
      "var t=a.plugins.plugins['" + TEMPLATER_ID + "'].templater,f;" +
      "m.now=function(){return at;};" +
      "try{f=await t.create_new_note_from_template(tpl,folder||'/',name,false);}finally{m.now=orig;}" +
      "if(!f||f.path!==target){" +
      "if(f){done({ok:false,error:'Templater 建出的文件不是 '+target+'（'+f.path+'），请检查模板是否改了文件名或位置'});return;}" +
      "done({ok:false,error:'Templater 执行模板失败，请在 Obsidian 里检查这个模板'});return;}" +
      // 不打开编辑器时 cursor 标记不会被处理，去掉以免残留在笔记里
      "await a.vault.process(f,function(s){return s.replace(/<%\\s*tp\\.file\\.cursor\\(\\d*\\)\\s*%>/g,'');});" +
      "done({ok:true});" +
      "}catch(e){m.now=orig;done({ok:false,error:String(e&&e.message||e)});}" +
      "})();})(" + args + ");";
  }

  static resultProbe(): string {
    return "(function(){return window.__vtCap||'';})()";
  }
}
