// 外部深链：vitreus:// 与 obsidian://（浏览器、其他 App、插件在系统浏览器里登录后的回跳）。
// 打开笔记（open?vault=&file= 或 vault/<库>/<文件>）交给启动流程的打开请求，才能冷启动、换库；
// 其余动作（new / daily / search / 插件回调…）原样交给当前库的 Obsidian 处理，与官方桌面版一致。
// 只写 scheme（vitreus://）= 仅拉起 App。

export interface DeepLink {
  // 'none' 仅拉起 | 'open' 打开笔记 | 'deliver' 投递给当前库的 Obsidian
  kind: string;
  vault: string;
  file: string;
  // deliver：规范成 obsidian:// 的地址
  uri: string;
}

const MAX_URI_LENGTH = 8192;

export function isDeepLink(uri: string): boolean {
  return /^(vitreus|obsidian):\/\//i.test(uri);
}

function decode(value: string): string {
  try { return decodeURIComponent(value.replace(/\+/g, '%20')); } catch (e) { return ''; }
}

export function parseDeepLink(uri: string): DeepLink | undefined {
  if (!isDeepLink(uri) || uri.length > MAX_URI_LENGTH || /[\u0000-\u001f\u007f]/.test(uri)) { return undefined; }
  const rest = uri.substring(uri.indexOf('://') + 3);
  const none: DeepLink = { kind: 'none', vault: '', file: '', uri: '' };
  if (rest === '' || rest === '/') { return none; }
  if (rest.indexOf('vault/') === 0) {
    const path = rest.substring(6).split('#')[0].split('?')[0].split('/').map((part: string) => decode(part));
    if (path.length < 2 || path[0] === '' || path.slice(1).join('/') === '') { return none; }
    return { kind: 'open', vault: path[0], file: path.slice(1).join('/'), uri: '' };
  }
  const action = rest.split(/[?#]/)[0].replace(/\/+$/, '').toLowerCase();
  if (action === 'open') {
    const queryAt = rest.indexOf('?');
    const query = queryAt < 0 ? '' : rest.substring(queryAt + 1).split('#')[0];
    let vault = '';
    let file = '';
    for (const part of query.split('&')) {
      const equals = part.indexOf('=');
      if (equals < 0) { continue; }
      const key = decode(part.substring(0, equals));
      if (key === 'vault') { vault = decode(part.substring(equals + 1)); }
      if (key === 'file') { file = decode(part.substring(equals + 1)); }
    }
    // 只给库名、不给笔记：目前仅拉起 App（换库只随打开笔记一起做）。
    return file === '' ? none : { kind: 'open', vault: vault, file: file, uri: '' };
  }
  return { kind: 'deliver', vault: '', file: '', uri: 'obsidian://' + rest };
}
