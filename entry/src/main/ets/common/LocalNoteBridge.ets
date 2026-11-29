import { common } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { pasteboard } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ensurePermissions, LOCATION_PERMISSIONS } from './AppPermissions';
import { FileLocationBridge } from './FileLocationBridge';

export const LOCAL_NOTE_METHODS: string[] = ['read', 'reveal', 'openSettingsFolder'];

export class LocalNoteBridge {
  private readonly fileLocation: FileLocationBridge;
  private readonly controller: webview.WebviewController;
  private readonly hostContext: () => common.UIAbilityContext;
  private readonly available: () => boolean;
  private readonly trusted: (url: string) => boolean;
  private documentEpoch: number = 0;

  constructor(fileLocation: FileLocationBridge, controller: webview.WebviewController,
    hostContext: () => common.UIAbilityContext, available: () => boolean, trusted: (url: string) => boolean) {
    this.fileLocation = fileLocation;
    this.controller = controller;
    this.hostContext = hostContext;
    this.available = available;
    this.trusted = trusted;
  }

  reveal(path: string, vault: string): void {
    this.fileLocation.reveal(path, vault);
  }

  openSettingsFolder(path: string, vault: string): void {
    this.fileLocation.openSettingsFolder(path, vault);
  }

  documentChanged(): void {
    this.documentEpoch += 1;
    this.fileLocation.documentChanged();
  }

  async requestLocation(event: OnGeolocationShowEvent): Promise<void> {
    const epoch = this.documentEpoch;
    const granted = this.available() && await ensurePermissions(this.hostContext(), LOCATION_PERMISSIONS).catch(() => false);
    event.geolocation.invoke(event.origin, granted && this.available() && epoch === this.documentEpoch, false);
  }

  async requestMedia(event: OnPermissionRequestEvent): Promise<void> {
    const epoch = this.documentEpoch;
    const resources = event.request.getAccessibleResource();
    const granted = this.available() && (resources.indexOf('TYPE_VIDEO_CAPTURE') < 0 ||
      await ensurePermissions(this.hostContext(), ['ohos.permission.CAMERA']).catch(() => false));
    if (granted && this.available() && epoch === this.documentEpoch) { event.request.grant(resources); }
    else { event.request.deny(); }
  }

  read(id: number): void {
    try {
      if (this.controller.getLastJavascriptProxyCallingFrameUrl() === this.controller.getUrl()) {
        this.readForDocument(id);
      }
    } catch (_) {}
  }

  async readForDocument(id: number): Promise<void> {
    if (!Number.isSafeInteger(id) || id <= 0 || !this.available()) { return; }
    let documentUrl: string;
    try { documentUrl = this.controller.getUrl(); } catch (_) { return; }
    const epoch = this.documentEpoch;
    const canRead = (): boolean => {
      try {
        return this.available() && epoch === this.documentEpoch && this.trusted(documentUrl) &&
          this.controller.getUrl() === documentUrl;
      } catch (_) {
        return false;
      }
    };
    if (!canRead()) { return; }
    let text: string = '';
    hilog.info(0x0000, 'VtClip', 'read request id=%{public}d', id);
    try {
      const ctx = this.hostContext();
      const granted = await ensurePermissions(ctx, ['ohos.permission.READ_PASTEBOARD']);
      // Permission UI may hide this page temporarily; pageAlive tracks destruction.
      if (!canRead()) { return; }
      if (granted) {
        const data = await pasteboard.getSystemPasteboard().getData();
        if (!canRead()) { return; }
        text = data.getPrimaryText() ?? '';
        // Do not feed a copied one-time pairing secret back to vault plugins/AI.
        if (text.indexOf('"pairingCode"') >= 0 && text.indexOf('"fingerprint"') >= 0 &&
          text.indexOf('"deviceId"') >= 0) {
          text = '';
        }
        hilog.info(0x0000, 'VtClip', 'read ok id=%{public}d len=%{public}d', id, text.length);
      } else {
        hilog.warn(0x0000, 'VtClip', 'permission not granted id=%{public}d', id);
      }
    } catch (err) {
      hilog.error(0x0000, 'VtClip', 'read failed: %{public}s', JSON.stringify(err));
    }
    if (canRead()) {
      try {
        this.controller.runJavaScript('window.__vtClipDone&&window.__vtClipDone(' + id.toString() + ',' +
          JSON.stringify(text) + ')').catch(() => {});
      } catch (_) {}
    }
  }
}

export function localClipboardScript(origin: string, legacyFallback: boolean = false): string {
  return `(function(origin,legacyFallback){
    if(location.origin!==origin||window.__vtClipRead)return;
    var next=0,pending={};
    if(legacyFallback){
      var frame=document.createElement('iframe');
      frame.name='vtclipfrm';frame.style.display='none';
      (document.body||document.documentElement).appendChild(frame);
    }
    window.__vtClipRead=function(){return new Promise(function(resolve){
      var id=++next;pending[id]=resolve;
      if(window.vtClip&&typeof window.vtClip.read==='function'){window.vtClip.read(id);}
      else if(legacyFallback){
        var link=document.createElement('a');link.href='vitreus://clip-read?id='+id;
        link.target='vtclipfrm';(document.body||document.documentElement).appendChild(link);link.click();link.remove();
      }else{delete pending[id];resolve('');return;}
      setTimeout(function(){if(pending[id]){delete pending[id];resolve('');}},20000);
    });};
    window.__vtClipDone=function(id,text){var resolve=pending[id];if(resolve){delete pending[id];resolve(text);}};
  })(${JSON.stringify(origin)},${legacyFallback});`;
}

export const DISABLE_NOTE_VIBRATION: string = "(function(){if(window.__vtNoVibe)return;window.__vtNoVibe=1;var off=function(){return false;};try{if(typeof Navigator!=='undefined'&&Navigator.prototype)Object.defineProperty(Navigator.prototype,'vibrate',{value:off,writable:true,configurable:true});}catch(e){}try{navigator.vibrate=off;}catch(e){}})();";
