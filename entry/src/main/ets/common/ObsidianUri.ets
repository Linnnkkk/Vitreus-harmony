// obsidian:// 回调投递：插件 OAuth / 登录流程最后常以 obsidian://<action>?k=v 重定向回来。
// Obsidian 前端在 registerUriHook 里把 window.OBS_ACT 绑到协议分发器（1.12.7 / 1.13.7 / 1.14.4 均核对过），
// 传入 {action, ...query} 即可触发插件用 registerObsidianProtocolHandler 注册的处理函数。
// 这里复刻 Obsidian 内部的 URL 解析（obsidian://vault/<库>/<文件> 与 obsidian://<action>?query#hash）。

export function isObsidianUri(url: string): boolean {
  return url.length > 11 && url.substring(0, 11).toLowerCase() === 'obsidian://';
}

// 生成注入主页面执行的脚本，把一条 obsidian:// 地址投递给 Obsidian
export function obsidianUriScript(url: string): string {
  const arg: string = JSON.stringify(url);
  return "(function(u){try{" +
    "var action=u.slice(11),params={};" +
    "if(action.indexOf('vault/')===0){" +
    "var path=action.slice(6).split('/').map(function(segment){return decodeURIComponent(segment);});" +
    "params={action:'open',vault:path[0],file:path.slice(1).join('/')};" +
    "}else{" +
    "var hashAt=action.indexOf('#'),hash=hashAt>=0?action.slice(hashAt+1):null;" +
    "if(hashAt>=0){action=action.slice(0,hashAt);}" +
    "var queryAt=action.indexOf('?'),query=queryAt>=0?action.slice(queryAt+1):'';" +
    "if(queryAt>=0){action=action.slice(0,queryAt);}" +
    "query.split('&').forEach(function(part){" +
    "if(!part)return;var equals=part.indexOf('='),key=equals<0?part:part.slice(0,equals);" +
    "var decodedKey=decodeURIComponent(key);" +
    "if(decodedKey!=='__proto__'){params[decodedKey]=equals<0?'true':decodeURIComponent(part.slice(equals+1));}});" +
    "if(hash!==null){params.hash=hash;}" +
    "params.action=action.replace(/\\/+$/,'');}" +
    "if(typeof window.OBS_ACT==='function'){window.OBS_ACT(params);}else{console.log('[vt] OBS_ACT missing');}" +
    "}catch(err){console.log('[vt] obsidian-uri fail '+err);}})(" + arg + ");";
}
