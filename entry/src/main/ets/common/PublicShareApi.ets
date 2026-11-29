import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';

export interface PublicShareStatus {
  enabled: boolean;
  running: boolean;
  url: string;
  error?: string;
}

interface PublicShareRequest {
  action: string;
}

export class PublicShareApi {
  static status(): Promise<PublicShareStatus | null> {
    return PublicShareApi.request(null);
  }

  static enable(): Promise<PublicShareStatus | null> {
    const body: PublicShareRequest = { action: 'enable' };
    return PublicShareApi.request(body);
  }

  static disable(): Promise<PublicShareStatus | null> {
    const body: PublicShareRequest = { action: 'disable' };
    return PublicShareApi.request(body);
  }

  private static request(body: PublicShareRequest | null): Promise<PublicShareStatus | null> {
    return new Promise<PublicShareStatus | null>((resolve) => {
      const client = http.createHttp();
      const options: http.HttpRequestOptions = {
        method: body === null ? http.RequestMethod.GET : http.RequestMethod.POST,
        connectTimeout: 3000,
        // 首次开启要在 App 内启动隧道并向 Cloudflare 申请地址，通常 10 秒左右，最长约 1 分钟
        readTimeout: body?.action === 'enable' ? 65000 : 15000,
        expectDataType: http.HttpDataType.STRING
      };
      if (body !== null) {
        options.header = { 'Content-Type': 'application/json' } as Record<string, string>;
        options.extraData = JSON.stringify(body);
      }
      client.request('http://127.0.0.1:6791/api/admin/public-share', options,
        (err: BusinessError, response: http.HttpResponse) => {
          client.destroy();
          if (err !== undefined && err !== null) {
            resolve(null);
            return;
          }
          const code = response.responseCode;
          const relayFailure = body?.action === 'enable' && (code === 502 || code === 503);
          if (code !== 200 && !relayFailure) {
            resolve(null);
            return;
          }
          try {
            resolve(JSON.parse(response.result as string) as PublicShareStatus);
          } catch (e) {
            resolve(null);
          }
        });
    });
  }
}
