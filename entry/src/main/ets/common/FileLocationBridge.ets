import { common } from '@kit.AbilityKit';
import { deviceInfo, BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs, picker, fileUri } from '@kit.CoreFileKit';
import { QuickCapture } from './QuickCapture';
import { ServiceVaultApi, ServiceVault } from './ServiceVaultApi';

export class FileLocationBridge {
  private readonly hostContext: () => common.UIAbilityContext;
  private readonly isCurrent: (vault: string) => boolean;
  private readonly showMessage: (message: string) => void;
  private revealBusy: boolean = false;
  private documentEpoch: number = 0;

  constructor(hostContext: () => common.UIAbilityContext, isCurrent: (vault: string) => boolean,
    showMessage: (message: string) => void) {
    this.hostContext = hostContext;
    this.isCurrent = isCurrent;
    this.showMessage = showMessage;
  }

  reveal(path: string, vault: string): void {
    this.revealFileLocation(path, vault);
  }

  openSettingsFolder(path: string, vault: string): void {
    this.revealFileLocation(path, vault, true);
  }

  documentChanged(): void { this.documentEpoch += 1; }

  private async revealFileLocation(virtualPath: string, vaultId: string, settingsFolder: boolean = false): Promise<void> {
    const epoch = this.documentEpoch;
    const current = (): boolean => epoch === this.documentEpoch && this.isCurrent(vaultId);
    if (!current() || this.revealBusy) { return; }
    this.revealBusy = true;
    const context = this.hostContext();
    let folderLabel = '设置目录';
    let stage = 'validate request';
    try {
      if (vaultId.indexOf('/') >= 0) { throw new Error('invalid vault'); }
      const relative = virtualPath.replace(/^\/+/, '').replace(/\/+$/, '');
      if (settingsFolder) {
        if (relative.endsWith('/plugins')) { folderLabel = '第三方插件目录'; }
        else if (relative.endsWith('/themes')) { folderLabel = '主题目录'; }
        else { throw new Error('invalid settings directory'); }
      }
      const parts: string[] = [vaultId];
      if (relative !== '') { parts.push(...relative.split('/')); }
      if (parts.length === 0 || parts.some((part: string): boolean =>
        part === '' || part === '.' || part === '..' || part.indexOf('\\') >= 0 || part.indexOf('\u0000') >= 0)) {
        throw new Error('invalid path');
      }
      stage = 'load vault inventory';
      const status = await ServiceVaultApi.status();
      if (!current()) { return; }
      if (status === null) { throw new Error('vault status unavailable'); }
      const vault = status.availableVaults.find((item: ServiceVault): boolean => item.id === parts[0]);
      if (vault === undefined) { throw new Error('unknown vault'); }
      if (vault.remote) {
        this.showMessage(settingsFolder ? folderLabel + '位于 WebDAV 服务器，请在服务器上打开' :
            '这是 WebDAV 远程笔记，文件保存在服务器上，没有手机本地目录');
        return;
      }
      stage = 'resolve active root';
      const root = AppStorage.get<string>('vaultRootPath') || QuickCapture.readVaultRootFile(context);
      if (root === '') { throw new Error('vault root unavailable'); }
      stage = 'check directory access';
      let target: string = root;
      for (const part of parts) {
        target += '/' + part;
        if (fs.lstatSync(target).isSymbolicLink()) { throw new Error('symbolic link is unsupported'); }
      }
      const isDirectory = fs.statSync(target).isDirectory();
      if (settingsFolder && !isDirectory) { throw new Error('settings path is not a directory'); }
      const directory = isDirectory ? target : target.substring(0, target.lastIndexOf('/'));
      const directoryUri = fileUri.getUriFromPath(directory);
      stage = 'open file manager';
      // Tablets behave like a PC in every mode (pad or PC mode); only phones are separate.
      if (deviceInfo.deviceType === '2in1' || deviceInfo.deviceType === 'desktop' || deviceInfo.deviceType === 'tablet') {
        // Desktop reveal opens the file manager; selecting a document is a different action.
        await context.startAbility({
          bundleName: 'com.huawei.hmos.filemanager',
          abilityName: 'MainAbility',
          parameters: { fileUri: directoryUri }
        });
      } else if (deviceInfo.deviceType === 'phone') {
        // Huawei file manager integration: directory navigation needs device verification.
        // Do not substitute a document-selection sheet for this action on phones.
        await context.startAbility({
          bundleName: 'com.huawei.hmos.filemanager',
          abilityName: 'MainAbility',
          parameters: { fileUri: directoryUri }
        });
      } else {
        const options = new picker.DocumentSelectOptions();
        options.defaultFilePathUri = directoryUri;
        options.maxSelectNumber = 1;
        stage = 'directory picker';
        await new picker.DocumentViewPicker(context).select(options);
      }
    } catch (error) {
      const failure = error as BusinessError;
      // Closing the picker is not an opening failure.
      if (!(stage === 'directory picker' && failure.code === 13900042) && current()) {
        console.warn('[reveal] ' + stage + ' failed, code=' + String(failure.code ?? '') + ' ' + (failure.message ?? ''));
        this.showMessage(settingsFolder ? '无法打开' + folderLabel + '，请检查该目录是否存在及访问权限' :
            '无法打开文件所在目录，请检查文件是否存在及目录访问权限');
      }
    } finally {
      this.revealBusy = false;
    }
  }
}
