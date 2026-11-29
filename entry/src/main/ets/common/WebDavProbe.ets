import { rcp } from '@kit.RemoteCommunicationKit';
import util from '@ohos.util';
import { BusinessError } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { WebDavSettings } from './WebDavSettings';

export interface WebDavProbeResult {
  ok: boolean;
  message: string;
}

// Only fixed messages leave this boundary: server bodies, URLs and credentials are never logged or displayed.
export class WebDavProbe {
  static inspect(code: number, body: string): WebDavProbeResult {
    if (code === 401) { return { ok: false, message: '认证失败，请检查账号和密码（HTTP 401）' }; }
    if (code === 403) { return { ok: false, message: '账号没有访问此目录的权限（HTTP 403）' }; }
    if (code === 404) { return { ok: false, message: '目录不存在，请检查 WebDAV 地址（HTTP 404）' }; }
    if (code === 429 || (code === 503 && /\bBlockedTemporarily\b/i.test(body))) {
      return { ok: false, message: 'WebDAV 服务限制了请求频率，请暂停访问，稍后再试（HTTP ' + code.toString() + '）' };
    }
    if (code === 503) { return { ok: false, message: 'WebDAV 服务暂不可用，请稍后再试（HTTP 503）' }; }
    if (code === 405 || code === 501) { return { ok: false, message: '服务器不支持 PROPFIND，请填写 WebDAV 目录地址' }; }
    if (code >= 300 && code < 400) { return { ok: false, message: '服务器要求跳转，请填写最终的 WebDAV 目录地址' }; }
    if (code !== 207) { return { ok: false, message: 'WebDAV 验证失败（HTTP ' + code.toString() + '），需要 207 响应' }; }
    // Depth:0 must describe exactly the requested directory. A collection in an unsuccessful propstat is not evidence.
    if (/<!DOCTYPE|<!ENTITY/i.test(body) || !/<(?:[\w.-]+:)?multistatus\b/i.test(body)) {
      return { ok: false, message: '服务器返回的不是有效 WebDAV 目录信息' };
    }
    const responses = body.match(/<(?:[\w.-]+:)?response\b[^>]*>[\s\S]*?<\/(?:[\w.-]+:)?response\s*>/gi);
    if (responses === null || responses.length !== 1) {
      return { ok: false, message: '服务器没有返回所请求目录的 Depth:0 信息' };
    }
    const props = responses[0].match(/<(?:[\w.-]+:)?propstat\b[^>]*>[\s\S]*?<\/(?:[\w.-]+:)?propstat\s*>/gi);
    if (props !== null) {
      for (let i = 0; i < props.length; i++) {
        if (/<(?:[\w.-]+:)?status\b[^>]*>\s*HTTP\/\d(?:\.\d)?\s+200\b/i.test(props[i]) &&
          /<(?:[\w.-]+:)?resourcetype\b[^>]*>\s*<(?:[\w.-]+:)?collection\b[^>]*\/?\s*>\s*(?:<\/(?:[\w.-]+:)?collection\s*>\s*)?<\/(?:[\w.-]+:)?resourcetype\s*>/i.test(props[i])) {
          return { ok: true, message: '连接成功：账号已认证，目标是可访问的 WebDAV 目录' };
        }
      }
    }
    return { ok: false, message: '目标不是可访问的目录，或服务器未提供目录属性' };
  }

  static async checkUsage(url: string, user: string, pwd: string): Promise<WebDavProbeResult> {
    const started = Date.now();
    const directory = await WebDavProbe.test(url, user, pwd);
    if (!directory.ok) { return directory; }
    const seconds = ((Date.now() - started) / 1000).toFixed(1);
    const timing = '读取目录 ' + seconds + ' 秒';
    const client = rcp.createSession();
    let name = '';
    let mayExist = false;
    let blocked = false;
    let written = false;
    let cleaned = false;
    let detail = '能读取，未能确认可以保存';
    try {
      const random = cryptoFramework.createRandom().generateRandomSync(16).data;
      let token = '';
      for (let i = 0; i < random.length; i++) { token += random[i].toString(16).padStart(2, '0'); }
      name = 'Vitreus-test-' + token + '.md';
      const target = WebDavSettings.requestUrl(url) + '/' + name;
      const auth = new util.Base64Helper().encodeToStringSync(new util.TextEncoder().encode(user + ':' + pwd));
      const first = 'Vitreus WebDAV test ' + token;
      const second = first + ' updated';
      const send = async (method: string, content: string = '', condition: string = '', etag: string = ''): Promise<rcp.Response> => {
        const headers: rcp.RequestHeaders = { 'Authorization': 'Basic ' + auth, 'Cache-Control': 'no-cache' };
        if (condition !== '') { headers[condition] = etag; }
        if (method === 'PUT') { headers['Content-Type'] = 'text/markdown; charset=utf-8'; }
        const request = new rcp.Request(target, method, headers);
        request.configuration = { transfer: { autoRedirect: false, timeout: { connectMs: 3000, transferMs: 5000 } } };
        if (method === 'PUT') { request.content = content; }
        const response = await client.fetch(request);
        blocked = response.statusCode === 429 || response.statusCode === 503;
        if (blocked) { detail = '网盘暂时限制访问，请稍后再试'; }
        return response;
      };
      const strongTag = (response: rcp.Response): string => {
        for (const key of Object.keys(response.headers)) {
          if (key.toLowerCase() !== 'etag') { continue; }
          const value = response.headers[key];
          if (typeof value === 'string' && /^"[\x21\x23-\x7e\x80-\xff]*"$/.test(value)) { return value; }
          if (Array.isArray(value) && value.length === 1 && /^"[\x21\x23-\x7e\x80-\xff]*"$/.test(value[0])) { return value[0]; }
        }
        return '';
      };
      try {
        mayExist = true;
        const created = await send('PUT', first, 'If-None-Match', '*');
        const code = created.statusCode;
        if (code === 401 || code === 403 || code === 405 || code === 412 || code === 507 || code === 413) {
          mayExist = false;
          if (code === 403 || code === 405) { detail = '能读取，网盘拒绝保存'; }
          if (code === 507) { detail = '能读取，网盘空间不足'; }
        }
        if ([200, 201, 204].indexOf(code) >= 0) {
          const proof = await send('GET');
          if (proof.statusCode === 200 && proof.toString() === first) {
            const tag = strongTag(proof);
            const patched = await send('PUT', second, tag === '' ? '' : 'If-Match', tag);
            if ([200, 201, 204].indexOf(patched.statusCode) >= 0) {
              const readBack = await send('GET');
              written = readBack.statusCode === 200 && readBack.toString() === second;
            }
          }
        }
      } finally {
        if (mayExist && !blocked) {
          const proof = await send('GET');
          cleaned = proof.statusCode === 404;
          const body = proof.toString();
          if (proof.statusCode === 200 && (body === first || body === second)) {
            const tag = strongTag(proof);
            const removed = await send('DELETE', '', tag === '' ? '' : 'If-Match', tag);
            if ([200, 204, 404].indexOf(removed.statusCode) >= 0) {
              cleaned = (await send('GET')).statusCode === 404;
            }
          }
        }
      }
    } catch (e) {
      // A timed-out mutation may have completed. Report the unique filename below.
    } finally {
      client.close();
    }
    const headline = written ? '能读取和保存' : detail;
    const cleanup = cleaned && written ? '\n测试文件已清理' :
      mayExist && !cleaned ? '\n未确认清理，请检查：' + name : '';
    return { ok: written && cleaned, message: headline + ' · ' + timing + cleanup };
  }

  static async test(url: string, user: string, pwd: string): Promise<WebDavProbeResult> {
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 10000 } }
    } });
    try {
      const auth = new util.Base64Helper().encodeToStringSync(new util.TextEncoder().encode(user + ':' + pwd));
      const headers: rcp.RequestHeaders = { 'Authorization': 'Basic ' + auth, 'Depth': '0',
        'Content-Type': 'application/xml; charset=utf-8' };
      const request = new rcp.Request(WebDavSettings.requestUrl(url) + '/', 'PROPFIND', headers,
        '<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>');
      const response = await client.fetch(request);
      return WebDavProbe.inspect(response.statusCode, response.toString() ?? '');
    } catch (e) {
      const error = e as BusinessError;
      if (error.code === 2300028) { return { ok: false, message: '连接超时，请检查网络和服务器后重试' }; }
      return { ok: false, message: '连接失败，请检查网络、服务器地址和 HTTPS 证书；当前系统须支持 PROPFIND 请求' };
    } finally {
      client.close();
    }
  }
}
