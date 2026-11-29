import { fileIo } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';

// The file API may map native EAGAIN to either common file error code.
const WOULD_BLOCK: number = 13900034;
const TRY_AGAIN: number = 13900012;

export function acquireDesktopLock(path: string, exclusive: boolean): fileIo.File | undefined {
  const file = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE);
  try {
    file.tryLock(exclusive);
    return file;
  } catch (error) {
    fileIo.closeSync(file);
    const code = (error as BusinessError).code;
    if (code === WOULD_BLOCK || code === TRY_AGAIN) { return undefined; }
    throw new Error(`Could not lock desktop state (${code})`);
  }
}

export function desktopWindowLeasePath(filesDir: string): string {
  return filesDir + '/desktop-notes-windows.lock';
}
