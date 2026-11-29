import common from '@ohos.app.ability.common';
import { window, UIContext } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';

// 卡片小窗在主 App（EntryAbility）里的进出（1.5.0）。
// 以前小窗是单独的 ShareAbility 透明窗口：退到后台后多任务里留下一块黑框（透明窗口的快照），
// 鸿蒙不允许三方应用把自己从多任务里藏起来。现在小窗是主 App 窗口里的一页：
//   进入：窗口背景改透明，把小窗页压在当前页面上（App 没在运行就直接以小窗页启动）
//   离开：小窗淡出后直接退到后台（和以前一样顺滑），退到后台以后再回到原来的页面、窗口恢复不透明
// 多任务里的画面：系统在开始上滑/退后台那一刻拍快照，透明的地方画成白色。能指定画面的 setImageForRecent
// 要 MANAGE_RECENT_SNAPSHOT（system_basic，三方应用拿不到，2026-11-17 查 SDK 确认）。
// 所以小窗背后铺半透明深色遮罩（WidgetView，用户选的），多任务里是「变暗的底 + 小窗」；收起时直接退后台（丝滑），
// 退到后台以后再换回 App 原来的页面（App 没开就换成开屏封面），窗口恢复不透明。

const DOMAIN = 0x0000;
const TAG = 'VtWidget';
// 主 App 窗口的背景色（与 EntryAbility.onWindowStageCreate 一致）
export const APP_WINDOW_BG = '#0F102B';
export const MINI_PAGE = 'pages/WidgetView';

export class MiniWindow {
  // 主 App 的 WindowStage（EntryAbility.onWindowStageCreate 记下）
  static stage: window.WindowStage | null = null;

  static setTransparent(win: window.Window, transparent: boolean): void {
    try {
      win.setWindowBackgroundColor(transparent ? '#00000000' : APP_WINDOW_BG);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'set window background failed');
    }
  }

  // 主 App 已经在运行：把小窗页压在当前页面上（小窗页已经在最上面就只换笔记，由调用方发 tick）
  static enter(stage: window.WindowStage): void {
    const win = stage.getMainWindowSync();
    if (AppStorage.get<boolean>('miniPageAlive') === true) {
      MiniWindow.setTransparent(win, true);
      return;
    }
    MiniWindow.setTransparent(win, true);
    AppStorage.setOrCreate('miniEntering', true);
    setTimeout(() => { AppStorage.setOrCreate('miniEntering', false); }, 800);
    try {
      win.getUIContext().getRouter().pushUrl({ url: MINI_PAGE }).then(() => {
        MiniWindow.setTransparent(win, true);
      }).catch((e: Error) => {
        hilog.error(DOMAIN, TAG, 'push mini page failed: %{public}s', JSON.stringify(e));
      });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'push mini page threw: %{public}s', JSON.stringify(e));
    }
  }

  // 小窗开着时用户从桌面打开 App：下面有 App 页面就退回去（返回 true）；没有就由调用方加载启动页
  static dismissForApp(stage: window.WindowStage): boolean {
    AppStorage.setOrCreate('miniPageAlive', false);
    try {
      const router = stage.getMainWindowSync().getUIContext().getRouter();
      if (Number(router.getLength()) > 1) {
        router.back();
        return true;
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'dismiss mini failed: %{public}s', JSON.stringify(e));
    }
    return false;
  }

  // 离开小窗。toBackground = 收起：先退后台（遮罩 + 小窗原样缩回图标，和以前一样丝滑），之后再换页面、恢复不透明；
  // false = 「在 App 打开」：直接换页面、恢复不透明。上滑回桌面时由 onBackground 用 afterBackground 调
  static leave(context: common.UIAbilityContext, ui: UIContext, toBackground: boolean): void {
    // 立即记为已离开：随后的 onBackground 不能再收一次（那会把 App 的页面也退掉）
    if (AppStorage.get<boolean>('miniPageAlive') !== true) { return; }
    AppStorage.setOrCreate('miniPageAlive', false);
    if (!toBackground) {
      MiniWindow.restorePage(context, ui);
      return;
    }
    context.moveAbilityToBackground().catch((e: Error) => {
      hilog.error(DOMAIN, TAG, 'move to background failed: %{public}s', JSON.stringify(e));
    }).finally(() => {
      MiniWindow.restorePage(context, ui);
    });
  }

  // 已在后台（上滑回桌面）：只换回页面
  static afterBackground(context: common.UIAbilityContext, ui: UIContext): void {
    if (AppStorage.get<boolean>('miniPageAlive') !== true) { return; }
    AppStorage.setOrCreate('miniPageAlive', false);
    MiniWindow.restorePage(context, ui);
  }

  // 回到小窗下面的页面（冷启动直接进的小窗：下面没有页面，换成「App 封面」），窗口恢复不透明
  private static restorePage(context: common.UIAbilityContext, ui: UIContext): void {
    const router = ui.getRouter();
    try {
      if (Number(router.getLength()) > 1) {
        router.back();
      } else {
        // 不直接换启动页：启动流程会在后台跑一半，下次点卡片时它的 replaceUrl 会把小窗页顶掉。
        // 用户之后从桌面/多任务打开 App 时，EntryAbility 发现是封面就换成启动页正常启动。
        AppStorage.setOrCreate('appCoverShown', true);
        router.replaceUrl({ url: 'pages/AppCover' }).catch(() => { /* 下次再说 */ });
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'leave mini page failed: %{public}s', JSON.stringify(e));
    }
    window.getLastWindow(context).then((win: window.Window) => {
      MiniWindow.setTransparent(win, false);
    }).catch(() => { /* 取不到窗口：保持现状 */ });
  }
}
