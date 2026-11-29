import { BuilderNode, FrameNode, NodeController, UIContext } from '@kit.ArkUI';
import common from '@ohos.app.ability.common';
import { ObsidianSession } from './ObsidianSession';
import { WidgetStore } from './WidgetStore';
import { ensurePermissions, LOCATION_PERMISSIONS } from './AppPermissions';

// 卡片小窗里的 Obsidian（1.5.0）：一个常驻的 Web 组件，由主 App（EntryAbility）的窗口持有。
// 用 BuilderNode 动态创建（ArkWeb 官方的「离线 Web 组件」做法），不属于任何页面：
// 小窗页面关掉、主 App 换页都不会销毁它，下次点卡片直接挂回来（Obsidian 不用重新启动）。
// 进程被系统清掉才会没有，下次从头启动。

class MiniWebParams {
  url: string = '';
  ctrl: ObsidianSession | null = null;
}

@Builder
function miniWebBuilder(params: MiniWebParams) {
  Web({ src: params.url, controller: params.ctrl!.ctrl })
    .id('vtMini')
    .javaScriptAccess(true)
    .domStorageAccess(true)
    .fileAccess(true)
    .geolocationAccess(true)
    .onGeolocationShow((event: OnGeolocationShowEvent) => {
      // 插件脚本请求定位（例如日记模板）：此刻才向用户要系统位置权限
      const context = MiniWeb.context;
      if (event && event.geolocation && context !== null) {
        ensurePermissions(context, LOCATION_PERMISSIONS).then((ok: boolean) => {
          event.geolocation.invoke(event.origin, ok, false);
        });
      } else if (event && event.geolocation) {
        event.geolocation.invoke(event.origin, false, false);
      }
    })
    // 跟随手机深浅模式（Obsidian 主题设为「跟随系统」时生效）
    .darkMode(WebDarkMode.Auto)
    .forceDarkAccess(false)
    .width('100%')
    .height('100%')
}

const miniWebWrapped: WrappedBuilder<[MiniWebParams]> = wrapBuilder<[MiniWebParams]>(miniWebBuilder);

export class MiniWebController extends NodeController {
  makeNode(uiContext: UIContext): FrameNode | null {
    const node = MiniWeb.node;
    return node !== null ? node.getFrameNode() : null;
  }
}

export class MiniWeb {
  static node: BuilderNode<[MiniWebParams]> | null = null;
  static nodeContext: UIContext | null = null;
  static context: common.UIAbilityContext | null = null;
  // 小窗用的 Obsidian 会话：跟着 Web 组件常驻（能否复用由 ObsidianSession.canReuse 判断）
  static session: ObsidianSession = new ObsidianSession((url: string) => { MiniWeb.load(url); });
  // 页面里 NodeContainer 用的控制器（每个页面实例一个）
  static attachTo: MiniWebController | null = null;

  // 页面出现时调用：记下窗口的 UI 上下文。换了窗口（不同的 Ability）旧组件不能用，丢掉重建
  // （UIContext 对象每次取可能是新的包装，不能按对象比较；按所属 Ability 判断是否同一个窗口）
  static bind(uiContext: UIContext, context: common.UIAbilityContext): void {
    const owner = context.abilityInfo.name;
    if (MiniWeb.node !== null && MiniWeb.owner !== '' && MiniWeb.owner !== owner) {
      MiniWeb.dispose();
    }
    MiniWeb.owner = owner;
    MiniWeb.context = context;
    MiniWeb.nodeContext = uiContext;
    // 常驻的 Web 不在页面树里，收不到系统深浅色等变化（模拟器实证：切深色后小窗仍是浅色）。每次出现时补一次
    if (MiniWeb.node !== null) {
      try { MiniWeb.node.updateConfiguration(); } catch (e) { /* 旧系统没有这个接口 */ }
    }
  }

  static owner: string = '';

  // 首次需要网页时创建 Web 组件；之后换页面由 ObsidianSession 直接 loadUrl
  private static load(url: string): void {
    const ui = MiniWeb.nodeContext;
    if (ui === null) { return; }
    if (MiniWeb.node === null) {
      const params = new MiniWebParams();
      params.url = url;
      params.ctrl = MiniWeb.session;
      const node = new BuilderNode<[MiniWebParams]>(ui);
      node.build(miniWebWrapped, params);
      MiniWeb.node = node;
      if (MiniWeb.attachTo !== null) { MiniWeb.attachTo.rebuild(); }
    } else {
      try { MiniWeb.session.ctrl.loadUrl(url); } catch (e) { /* 还没挂上：下次 open 会重试 */ }
    }
  }

  // ShareAbility 里的页面（速记、分享、卡片设置、小窗）用完时调用：小窗的 Obsidian 还在就只退到后台，
  // 不关闭 ShareAbility——关闭会把常驻的 Obsidian 一起销毁，下次点卡片又要从头启动（真机 2026-11-17）
  static leaveAbility(context: common.UIAbilityContext): void {
    if (MiniWeb.node !== null && context.abilityInfo.name === MiniWeb.owner) {
      context.moveAbilityToBackground().catch(() => { context.terminateSelf(); });
    } else {
      context.terminateSelf();
    }
  }

  static dispose(): void {
    if (MiniWeb.node !== null) {
      try { MiniWeb.node.dispose(); } catch (e) { /* 已释放 */ }
    }
    MiniWeb.node = null;
    MiniWeb.session = new ObsidianSession((url: string) => { MiniWeb.load(url); });
    if (MiniWeb.context !== null) { WidgetStore.clearWarm(MiniWeb.context.filesDir); }
  }
}
