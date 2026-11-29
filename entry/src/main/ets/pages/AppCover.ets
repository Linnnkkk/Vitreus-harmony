import { display } from '@kit.ArkUI';

// App 封面（1.5.0）：App 没开时从卡片进小窗，收起（或上滑回桌面）后垫在下面的一页，什么都不做。
// 多任务里看到的就是它：固定为开屏动画的最终画面（用户 2026-11-17 定）。
// 用户从桌面或多任务打开 App 时，EntryAbility 发现停在封面，就换成启动页正常启动。
@Entry
@Component
struct AppCover {
  private splashSrc: Resource = $r('app.media.splash');

  aboutToAppear(): void {
    // 与启动页同一套选图规则
    try {
      const dm = display.getDefaultDisplaySync();
      if (dm.height / dm.width > 1.6) {
        this.splashSrc = $r('app.media.splash_tall');
      } else if (dm.width / dm.height > 1.2) {
        this.splashSrc = $r('app.media.splash_wide');
      }
    } catch (e) {
      // 默认方图
    }
  }

  aboutToDisappear(): void {
    AppStorage.setOrCreate('appCoverShown', false);
  }

  pageTransition() {
    PageTransitionEnter({ duration: 0 })
    PageTransitionExit({ duration: 0 })
  }

  build() {
    Stack() {
      Image(this.splashSrc)
        .width('100%')
        .height('100%')
        .objectFit(ImageFit.Cover)
        .syncLoad(true)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#141736')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }
}
