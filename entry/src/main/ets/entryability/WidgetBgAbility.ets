import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { rpc } from '@kit.IPCKit';
import { webview } from '@kit.ArkWeb';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { VipService } from '../common/VipService';
import { CapturePathSettings } from '../common/CapturePathSettings';
import { WidgetStore, WidgetConfig } from '../common/WidgetStore';
import { NoteStruct } from '../common/NoteStruct';
import { MiniWeb } from '../common/MiniWeb';
import { ObsidianSession } from '../common/ObsidianSession';
import { BackgroundLease } from '../common/BackgroundLease';

// 卡片 ↻ 静默刷新：卡片用 postCardAction 'call' 把本 Ability 拉到后台运行，不出现任何窗口。
// 刷新用的是小窗留在后台的那个 Obsidian（同一进程里常驻的 Web 组件），在里面重新取一次卡片内容。
// Obsidian 没在后台（进程被清、从没打开过小窗）时不弹窗口，只在卡片副标题提示点开一次。
// 后台进程几秒后会被冻结，所以这里只做「已经热着」的快活（真机约 1–2 秒）。

const DOMAIN = 0x0000;
const TAG = 'VtWidget';

class CallResult implements rpc.Parcelable {
  ok: boolean = true;

  marshalling(seq: rpc.MessageSequence): boolean {
    seq.writeBoolean(this.ok);
    return true;
  }

  unmarshalling(seq: rpc.MessageSequence): boolean {
    this.ok = seq.readBoolean();
    return true;
  }
}

export default class WidgetBgAbility extends UIAbility {
  private busy: boolean = false;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    VipService.init(this.context);
    CapturePathSettings.init(this.context);
    try {
      this.callee.on('refresh', (data: rpc.MessageSequence): rpc.Parcelable => {
        let formId = '';
        try {
          const params = JSON.parse(data.readString()) as Record<string, Object>;
          formId = typeof params['formId'] === 'string' ? params['formId'] as string : '';
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'bg refresh: bad params');
        }
        this.refresh(formId);
        return new CallResult();
      });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'bg callee register failed: %{public}s', JSON.stringify(e));
    }
  }

  onDestroy(): void {
    try { this.callee.off('refresh'); } catch (e) { /* 已注销 */ }
  }

  private busySince: number = 0;

  private async refresh(formId: string): Promise<void> {
    // 上一次还挂着（被系统冻结在半路，这次点击把进程叫醒了它会接着做完）：超过 15 秒就不等它
    if (formId === '' || (this.busy && Date.now() - this.busySince < 15000)) { return; }
    const filesDir = this.context.filesDir;
    const config = WidgetStore.get(filesDir, formId);
    if (config === undefined || config.file === '') { return; }
    if (!WidgetStore.connectionMatches(filesDir, config)) { await WidgetStore.update(filesDir, formId, config); return; }
    if (!VipService.isVip() || !WidgetStore.runtimeMatches(filesDir, config)) { return; }
    this.busy = true;
    this.busySince = Date.now();
    ObsidianSession.cardNote(formId, '正在刷新…');
    // 后台进程约 3 秒后会被系统冻结（真机实证）。局域网服务等开着时 App 持有长时任务不会被冻结；
    // 否则申请短时任务（每天有额度，用完照样做——刷新期间让网页按前台速度跑，真机约 2–4 秒能做完）
    let delayId = -1;
    if (!BackgroundLease.isActive()) {
      try {
        delayId = backgroundTaskManager.requestSuspendDelay('widget refresh', () => { delayId = -1; }).requestId;
      } catch (e) {
        ObsidianSession.log('bg refresh: suspend delay failed ' + JSON.stringify(e));
      }
    }
    const t0 = Date.now();
    let r = '没有在运行的 Obsidian';
    let used = '';
    try {
      // 依次试：主 App 的 Obsidian（刚在里面改过，内容最新）→ 小窗留在后台的 Obsidian
      const ctrls: webview.WebviewController[] = [];
      const names: string[] = [];
      // 小窗的 Obsidian 优先：真机实测后台约 3 秒做完；主 App 的在后台常被冻住（实测 18–27 秒），只在没有小窗时用
      if (MiniWeb.node !== null && await MiniWeb.session.readyFor(config.vault, config.webDavFingerprint)) { ctrls.push(MiniWeb.session.ctrl); names.push('mini'); }
      const app = ObsidianSession.appCtrl;
      if (!config.remote && app !== null && await this.ready(app, config.vault)) { ctrls.push(app); names.push('app'); }
      for (let i = 0; i < ctrls.length; i++) {
        const ctrl = ctrls[i];
        used = names[i];
        r = await this.extract(ctrl, config, WidgetStore.paintWidth(config));
        if (r === 'ok') {
          // 这张卡片先更新，再补显示同一篇的其他尺寸卡片
          await ObsidianSession.updateCards(filesDir, config.vault, config.webDavFingerprint);
          for (const w of WidgetStore.paintWidthsFor(filesDir, config.vault, config.file, config.webDavFingerprint)) {
            if (w !== WidgetStore.paintWidth(config)) { await this.extract(ctrl, config, w); }
          }
          await ObsidianSession.updateCards(filesDir, config.vault, config.webDavFingerprint);
          break;
        }
        if (r === 'aborted' || r === 'needVisible') { break; }
      }
      ObsidianSession.log('bg refresh: ' + r + ' via ' + used + ' ' + (Date.now() - t0) + 'ms');
      if (r === 'aborted') {
        // 用户正好打开了小窗（作废了这次）：不算失败，卡片恢复原样，关窗时会再更新
        await ObsidianSession.updateCards(filesDir, config.vault, config.webDavFingerprint);
      } else if (r !== 'ok') {
        // 卡片换上「↻ 走小窗」（先换，下面的提示才不会被盖掉）
        if (r === 'needVisible') { await ObsidianSession.updateCards(filesDir, config.vault, config.webDavFingerprint); }
        // 后台不能弹窗口（系统限制，201）：让卡片的 ↻ 下一次直接打开小窗刷新
        ObsidianSession.cardNote(formId, ctrls.length === 0 ? 'Obsidian 没在运行，再点一次 ↻ 打开小窗刷新' :
          r === 'needVisible' ? '后台刷新不全，再点一次 ↻ 在小窗里刷新' : '刷新失败（' + r + '），再点一次 ↻ 打开小窗刷新', true);
      }
    } finally {
      this.busy = false;
      if (delayId !== -1) {
        try { backgroundTaskManager.cancelSuspendDelay(delayId); } catch (e) { /* 已过期 */ }
      }
    }
  }

  // 这个 Obsidian 开着这个库、已就绪
  private async ready(ctrl: webview.WebviewController, vault: string): Promise<boolean> {
    const v = await ObsidianSession.run(ctrl, "(function(){var a=window.app;if(!a||!a.workspace||!a.workspace.layoutReady)return '';" +
      "return (new URLSearchParams(location.search).get('vault')||'')+'|'+(a.appId||'')+'|'+location.href;})()");
    // 主 App 的地址里不一定带 vault 参数：按库 id（appId）认
    const parts = v.split('|');
    return parts[0] === vault || parts[1] === vault;
  }

  // 后台网页的定时器会被降频（模拟器：前台 0.8 秒的事后台要 5.6 秒）：取的时候让它按前台跑
  private async extract(ctrl: webview.WebviewController, config: WidgetConfig, w: number): Promise<string> {
    try { ctrl.onActive(); } catch (e) { /* 没挂上 */ }
    try {
      return await NoteStruct.extractAndSave((js: string) => ObsidianSession.run(ctrl, js), this.context,
        this.context.filesDir, WidgetStore.cacheVault(config), config.file, w, 8000,
          () => !WidgetStore.runtimeMatches(this.context.filesDir, config)).then((r: string) => {
          ObsidianSession.log('bg extract ' + r + ' ' + NoteStruct.lastTiming);
          return r;
        });
    } finally {
      try { ctrl.onInactive(); } catch (e) { /* 没挂上 */ }
    }
  }
}
