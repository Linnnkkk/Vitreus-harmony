import { deviceInfo } from '@kit.BasicServicesKit';
import { UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo } from '@kit.CoreFileKit';
import { isDesktopWindowDevice } from '../components/DesktopWindowBar';
import { acquireDesktopLock, desktopWindowLeasePath } from '../common/DesktopInstanceLock';
import { RemoteServerSettings } from '../common/RemoteServerSettings';
import { supportsVaultWindow } from '../common/VaultWindow';

export default class VaultWindowAbility extends UIAbility {
  private desktopWindowLease: fileIo.File | undefined;

  private remoteServer: string = '';

  onCreate(want: Want): void {
    const server = want.parameters?.['remoteNotesServer'];
    if (typeof server === 'string') { this.remoteServer = server; }
  }

  onWindowStageCreate(stage: window.WindowStage): void {
    if (!supportsVaultWindow()) {
      this.context.startAbility({ bundleName: this.context.abilityInfo.bundleName, abilityName: 'EntryAbility' })
        .finally(() => { this.context.terminateSelf().catch(() => {}); }).catch(() => {});
      return;
    }
    if (isDesktopWindowDevice()) {
      try {
        this.desktopWindowLease = acquireDesktopLock(desktopWindowLeasePath(this.context.filesDir), false);
      } catch (error) {
        hilog.warn(0x0000, 'VaultWindow', 'Could not track the desktop notes window');
      }
    }
    if (deviceInfo.deviceType === 'phone') {
      try {
        const mainWindow = stage.getMainWindowSync();
        mainWindow.setSpecificSystemBarEnabled('navigationIndicator', false);
        mainWindow.setWindowBackgroundColor('#0F102B');
        mainWindow.setWindowLayoutFullScreen(true);
        mainWindow.setWindowSystemBarProperties({ statusBarColor: '#00000000', statusBarContentColor: '#FFFFFF' });
      } catch (error) {
        hilog.warn(0x0000, 'VaultWindow', 'Could not configure immersive layout: %{public}s', String(error));
      }
    }
    if (this.remoteServer !== '') {
      if (RemoteServerSettings.load(this.context)?.server !== this.remoteServer) {
        this.context.terminateSelf().catch(() => {});
        return;
      }
      stage.loadContent('pages/Index', (error) => {
        if (error.code) { this.context.terminateSelf().catch(() => {}); }
      });
      return;
    }
    // This window reuses the local notes service and starts with an empty selection.
    stage.loadContent('pages/VaultWindowPage', (error) => {
      if (error.code) {
        hilog.error(0x0000, 'VaultWindow', 'Page load failed (%{public}d)', error.code);
        this.context.terminateSelf().catch(() => {});
      }
    });
  }

  onWindowStageDestroy(): void {
    if (this.desktopWindowLease !== undefined) {
      fileIo.closeSync(this.desktopWindowLease);
      this.desktopWindowLease = undefined;
    }
  }
}
