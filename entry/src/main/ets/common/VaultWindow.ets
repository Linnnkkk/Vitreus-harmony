import { AbilityConstant, common, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import url from '@ohos.url';
import { isDesktopWindowDevice } from '../components/DesktopWindowBar';

export const VAULT_WINDOW_ORIGIN: string = 'http://127.0.0.1:6791';
export const NEW_VAULT_WINDOW_URI: string = 'vitreus://new-vault-window';

export function supportsVaultWindow(): boolean {
  return deviceInfo.deviceType === 'phone' || deviceInfo.deviceType === 'tablet' || isDesktopWindowDevice();
}

export function vaultWindowLabel(): string {
  return deviceInfo.deviceType === 'phone' ? '多个窗口' : '新增笔记窗口';
}

export async function startVaultWindow(context: common.UIAbilityContext, remoteServer: string = ''): Promise<void> {
  const want: Want = { bundleName: context.abilityInfo.bundleName, abilityName: 'VaultWindowAbility' };
  if (remoteServer !== '') { want.parameters = { remoteNotesServer: remoteServer }; }
  if (deviceInfo.deviceType === 'phone' || deviceInfo.deviceType === 'tablet') {
    const sourceWindow = context.windowStage.getMainWindowSync();
    if (!sourceWindow.isInFreeWindowMode() && sourceWindow.getWindowStatus() === window.WindowStatusType.FULL_SCREEN) {
      await context.startAbility(want, { windowMode: AbilityConstant.WindowMode.WINDOW_MODE_SPLIT_SECONDARY });
      return;
    }
  }
  await context.startAbility(want);
}

export function vaultWindowUrl(vault: string): string {
  return VAULT_WINDOW_ORIGIN + '/?vtWindow=1&vault=' + encodeURIComponent(vault);
}

export function isVaultWindowUrl(target: string, vault?: string): boolean {
  try {
    const parsed = new url.URL(target);
    if (parsed.origin !== VAULT_WINDOW_ORIGIN || parsed.pathname !== '/') { return false; }
    const scopes = parsed.searchParams.getAll('vtWindow');
    if (scopes.length !== 1 || scopes[0] !== '1') { return false; }
    if (vault === undefined) { return true; }
    const vaults = parsed.searchParams.getAll('vault');
    return vault !== '' && vaults.length === 1 && vaults[0] === vault;
  } catch (_) {
    return false;
  }
}
