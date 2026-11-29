import { webview } from '@kit.ArkWeb';
import { WebPopupSheet } from './WebPopupSheet';
import { isObsidianUri } from './ObsidianUri';

@Component
export struct LocalNotePopup {
  @Prop popupShow: boolean = false;
  @Prop @Watch('resetTitle') popupEpoch: number = 0;
  @State private popupHost: string = '';
  getController: () => webview.WebviewController = () => new webview.WebviewController();
  isCurrent: (epoch: number) => boolean = () => false;
  replaceController: (controller: webview.WebviewController) => void = () => {};
  closePopup: () => void = () => {};
  deliverObsidianUri: (uri: string) => void = () => {};

  resetTitle(): void { this.popupHost = ''; }

  build() {
    WebPopupSheet({
      show: this.popupShow,
      host: this.popupHost,
      onClose: () => { this.closePopup(); }
    }) {
      ForEach([this.popupEpoch], (ep: number) => {
        Web({ src: 'about:blank', controller: this.getController() })
          .javaScriptAccess(true)
          .darkMode(WebDarkMode.Auto)
          .domStorageAccess(true)
          .imageAccess(true)
          .mediaPlayGestureAccess(true)
          .multiWindowAccess(true)
          .allowWindowOpenMethod(true)
          .zoomAccess(false) // 同上：弹窗内同样禁缩放
          .onWindowNew((event: OnWindowNewEvent) => {
            console.info('[popup] onWindowNew chained: ' + event.targetUrl);
            if (event.targetUrl.toLowerCase().startsWith('vitreus:')) {
              event.handler.setWebController(null);
              return;
            }
            if (!this.isCurrent(ep)) {
              event.handler.setWebController(null);
              return;
            }
            if (isObsidianUri(event.targetUrl)) {
              // 登录流程以 obsidian:// 回调收尾：不开新窗，直接投递给 Obsidian 并收起弹窗
              event.handler.setWebController(null);
              this.deliverObsidianUri(event.targetUrl);
              return;
            }
            // 链式弹窗：同一层替换（popupEpoch 变化触发 ForEach 重建）
            const npc: webview.WebviewController = new webview.WebviewController();
            event.handler.setWebController(npc);
            this.popupHost = '';
             this.replaceController(npc);
          })
          .onLoadIntercept((event) => {
            if (!this.isCurrent(ep)) { return true; }
            // 重定向回调：弹窗里的页面跳到 obsidian://（OAuth 回调 / 插件协议处理）→ 投递给 Obsidian
            const url = event.data.getRequestUrl();
            if (isObsidianUri(url)) {
              this.deliverObsidianUri(url);
              return true;
            }
            return false;
          })
          .onPageEnd(() => {
            if (!this.isCurrent(ep)) { return; }
            try {
              const u: string = this.getController().getUrl();
              let host: string = u;
              if (host.indexOf('//') >= 0) {
                const rest: string = host.substring(host.indexOf('//') + 2);
                host = rest.split('/')[0];
              }
              this.popupHost = host;
            } catch (err) {
              console.info('[popup] getUrl fail: ' + JSON.stringify(err));
            }
          })
          .onWindowExit(() => {
            if (!this.isCurrent(ep)) { return; }
            // 页面 window.close()——OAuth 完成的标准收尾
            this.closePopup();
          })
          .onAppear(() => {
            console.info('[popup] overlay web mounted');
          })
          .layoutWeight(1)
      }, (ep: number) => 'pop' + ep.toString())
    }
  }
}
