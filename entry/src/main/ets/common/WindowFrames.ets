import { display, window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { isDesktopWindowDevice } from '../components/DesktopWindowBar';

// 窗口位置/大小记忆：系统不替我们记（MateBook 实测关掉重开回到默认大小）。
// 主窗口一条（'main'），笔记库窗口按库各一条（'vault:<库 id>'），存在 filesDir/window-frames.json。
// 只记浮动窗口的矩形和是否最大化；全屏、分屏、最小化不记。手机不做；平板只在自由窗口下做。

export interface WindowFrame {
  x: number;
  y: number;
  w: number;
  h: number;
  max: boolean;
}

export interface AreaRect {
  left: number;
  top: number;
  width: number;
  height: number;
}

const FILE_NAME = 'window-frames.json';
const SYSTEM_SAVE_FLAG = 'window-frames-system.flag';
const MAX_ENTRIES = 50;
const MIN_SIZE = 320;
const SAVE_DELAY_MS = 500;

// 把记住的矩形放进当前可用区域：大了缩到区域内，超出边界就推回来（换了显示器也不会跑到屏幕外）。
export function clampFrame(frame: WindowFrame, area: AreaRect): WindowFrame {
  const w = Math.min(Math.max(frame.w, MIN_SIZE), area.width);
  const h = Math.min(Math.max(frame.h, MIN_SIZE), area.height);
  const x = Math.min(Math.max(frame.x, area.left), area.left + area.width - w);
  const y = Math.min(Math.max(frame.y, area.top), area.top + area.height - h);
  return { x: x, y: y, w: w, h: h, max: frame.max };
}

function validFrame(value: Object | undefined): WindowFrame | undefined {
  if (value === undefined || value === null || typeof value !== 'object') { return undefined; }
  const f = value as Record<string, Object>;
  const nums = [f['x'], f['y'], f['w'], f['h']];
  if (!nums.every((n: Object) => typeof n === 'number' && isFinite(n as number))) { return undefined; }
  if ((f['w'] as number) < MIN_SIZE || (f['h'] as number) < MIN_SIZE) { return undefined; }
  return { x: f['x'] as number, y: f['y'] as number, w: f['w'] as number, h: f['h'] as number, max: f['max'] === true };
}

export class WindowFrames {
  static enabled(win: window.Window): boolean {
    if (isDesktopWindowDevice()) { return true; }
    try {
      return deviceInfo.deviceType === 'tablet' && win.isInFreeWindowMode();
    } catch (e) {
      return false;
    }
  }

  private static read(filesDir: string): Record<string, Object> {
    try {
      const data = JSON.parse(fs.readTextSync(filesDir + '/' + FILE_NAME)) as Record<string, Object>;
      return data !== null && typeof data === 'object' ? data : {};
    } catch (e) {
      return {};
    }
  }

  static get(filesDir: string, key: string): WindowFrame | undefined {
    return validFrame(WindowFrames.read(filesDir)[key]);
  }

  static save(filesDir: string, key: string, frame: WindowFrame): void {
    const old = WindowFrames.read(filesDir);
    // 最近保存的排在最后，超量时先丢最久没动过的
    const keys = Object.keys(old).filter((k: string) => k !== key);
    const data: Record<string, Object> = {};
    for (const k of keys.slice(Math.max(0, keys.length - MAX_ENTRIES + 1))) { data[k] = old[k]; }
    data[key] = frame;
    try {
      const f = fs.openSync(filesDir + '/' + FILE_NAME, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { fs.writeSync(f.fd, JSON.stringify(data)); } finally { fs.closeSync(f); }
    } catch (e) {
      hilog.warn(0x0000, 'WindowFrames', 'save failed: %{public}s', String(e));
    }
  }

  private static async availableArea(): Promise<AreaRect> {
    const d = display.getDefaultDisplaySync();
    try {
      const r = await d.getAvailableArea();
      if (r.width > 0 && r.height > 0) { return { left: r.left, top: r.top, width: r.width, height: r.height }; }
    } catch (e) { /* 部分设备不支持，退回整个屏幕 */ }
    return { left: 0, top: 0, width: d.width, height: d.height };
  }

  // 恢复 key 记住的位置；没有记录或窗口不是浮动状态就不动。
  static async restore(filesDir: string, win: window.Window, key: string): Promise<void> {
    if (!WindowFrames.enabled(win)) { return; }
    const frame = WindowFrames.get(filesDir, key);
    if (frame === undefined) { return; }
    try {
      if (win.getWindowStatus() !== window.WindowStatusType.FLOATING) { return; }
      const target = clampFrame(frame, await WindowFrames.availableArea());
      await win.resizeAsync(target.w, target.h);
      await win.moveWindowToAsync(target.x, target.y);
      if (frame.max) { await win.maximize(); }
    } catch (e) {
      hilog.warn(0x0000, 'WindowFrames', 'restore %{public}s failed: %{public}s', key, JSON.stringify(e));
    }
  }

  // 主窗口：交给系统记位置（setWindowRectAutoSave），下次启动窗口一出来就在原处，不会先在默认位置闪一下。
  // 系统要等开启后的那次关闭才有记录，所以开启前（升级后第一次启动）和不支持的设备仍用自己的记录挪过去。
  static async restoreMain(filesDir: string, stage: window.WindowStage, win: window.Window): Promise<void> {
    if (!WindowFrames.enabled(win)) { return; }
    const flag = filesDir + '/' + SYSTEM_SAVE_FLAG;
    let systemHasIt = false;
    try { systemHasIt = fs.accessSync(flag); } catch (e) { /* 当作没有 */ }
    try {
      const r = win.getWindowProperties().windowRect;
      hilog.info(0x0000, 'WindowFrames', 'main starts at %{public}d,%{public}d %{public}dx%{public}d, system frame %{public}s',
        r.left, r.top, r.width, r.height, systemHasIt ? 'on' : 'off');
    } catch (e) { /* 只是日志 */ }
    let enabled = false;
    try {
      await stage.setWindowRectAutoSave(true);
      enabled = true;
    } catch (e) {
      hilog.warn(0x0000, 'WindowFrames', 'system frame unavailable: %{public}s', JSON.stringify(e));
    }
    if (enabled && systemHasIt) { return; }
    await WindowFrames.restore(filesDir, win, 'main');
    if (enabled) {
      try {
        const f = fs.openSync(flag, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        fs.closeSync(f);
      } catch (e) { /* 下次再试 */ }
    }
  }

  // 窗口移动/缩放后记到 key() 名下；key() 返回空串时不记（如笔记库窗口还没选库）。返回取消函数。
  static track(filesDir: string, win: window.Window, key: () => string): () => void {
    let timer = -1;
    const persist = () => {
      timer = -1;
      const name = key();
      if (name === '' || !WindowFrames.enabled(win)) { return; }
      try {
        const status = win.getWindowStatus();
        if (status === window.WindowStatusType.MAXIMIZE) {
          const last = WindowFrames.get(filesDir, name);
          if (last !== undefined && !last.max) { WindowFrames.save(filesDir, name, { x: last.x, y: last.y, w: last.w, h: last.h, max: true }); }
          return;
        }
        if (status !== window.WindowStatusType.FLOATING) { return; }
        const r = win.getWindowProperties().windowRect;
        if (r.width < MIN_SIZE || r.height < MIN_SIZE) { return; }
        WindowFrames.save(filesDir, name, { x: r.left, y: r.top, w: r.width, h: r.height, max: false });
      } catch (e) {
        hilog.warn(0x0000, 'WindowFrames', 'track failed: %{public}s', String(e));
      }
    };
    const schedule = () => {
      if (timer !== -1) { clearTimeout(timer); }
      timer = setTimeout(persist, SAVE_DELAY_MS);
    };
    try {
      win.on('windowRectChange', schedule);
      win.on('windowStatusChange', schedule);
    } catch (e) {
      hilog.warn(0x0000, 'WindowFrames', 'listen failed: %{public}s', String(e));
    }
    return () => {
      if (timer !== -1) { clearTimeout(timer); persist(); }
      try { win.off('windowRectChange', schedule); win.off('windowStatusChange', schedule); } catch (e) { /* 窗口已销毁 */ }
    };
  }
}
