import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';

// 命令卡片（会员）：各个库的 Obsidian 命令列表（id + 名字）。
// 命令只有 Obsidian 运行时才知道（插件注册的命令也在里面）：主界面打开着这个库、且桌面上有命令卡片时，
// 每 10 分钟顺手记一次；设置页读这里（小窗的 Obsidian 正好是这个库时直接现读）。

export class ObsidianCommand {
  id: string = '';
  name: string = '';
}

// 在 Obsidian 页面里取命令列表（JSON 字符串：[[id, name], ...]）
export const LIST_COMMANDS_JS: string = "(function(){var a=window.app;if(!(a&&a.commands&&a.workspace&&a.workspace.layoutReady))return '';" +
  "var l=a.commands.listCommands().map(function(c){return [c.id,c.name];});" +
  "l.sort(function(x,y){return x[1]<y[1]?-1:(x[1]>y[1]?1:0);});return JSON.stringify(l);})()";

export class CommandCache {
  private static path(filesDir: string, vault: string): string {
    const raw = new util.Base64Helper().encodeToStringSync(new util.TextEncoder().encodeInto(vault));
    return filesDir + '/obsidian-commands-' + raw.replace(/\//g, '_').replace(/\+/g, '-').replace(/=+$/, '') + '.json';
  }

  static parse(raw: string): ObsidianCommand[] {
    const out: ObsidianCommand[] = [];
    try {
      const list = JSON.parse(raw) as Object[];
      if (!Array.isArray(list)) { return out; }
      for (const it of list) {
        const pair = it as string[];
        if (Array.isArray(pair) && typeof pair[0] === 'string' && typeof pair[1] === 'string') {
          const c = new ObsidianCommand();
          c.id = pair[0];
          c.name = pair[1];
          out.push(c);
        }
      }
    } catch (e) { /* 不是列表 */ }
    return out;
  }

  static load(filesDir: string, vault: string): ObsidianCommand[] {
    try { return CommandCache.parse(fs.readTextSync(CommandCache.path(filesDir, vault))); } catch (e) { return []; }
  }

  static at(filesDir: string, vault: string): number {
    try { return fs.statSync(CommandCache.path(filesDir, vault)).mtime * 1000; } catch (e) { return 0; }
  }

  // raw：LIST_COMMANDS_JS 的结果
  static save(filesDir: string, vault: string, raw: string): boolean {
    if (CommandCache.parse(raw).length === 0) { return false; }
    const path = CommandCache.path(filesDir, vault);
    try {
      const f = fs.openSync(path + '.tmp', fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { fs.writeSync(f.fd, raw); } finally { fs.closeSync(f); }
      fs.renameSync(path + '.tmp', path);
      return true;
    } catch (e) { return false; }
  }
}
