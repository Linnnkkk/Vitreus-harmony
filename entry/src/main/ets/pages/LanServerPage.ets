// 服务器模式主页（VIP）：把手机变成家里的笔记服务器
// 与本地模式悬浮球开关的区别：这里开关持久（srvModeEnabled，冷启动自动恢复直达本页）；
// 悬浮球开关会话级，App 退出即失效。两入口共用同一 serverB（管理 API 幂等）。
// 底层：NodeTest 启动链起 Node（serverA 127.0.0.1:6791）→ 本页 fetch 管理 API 起 serverB。
// 安全：Digest 挑战应答（密码不上线）+ 失败锁定 + 随机高位端口 + 仅 Wi-Fi 开放。
import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { BackButton } from '../components/BackButton';
import { SignalRippleBackground } from '../components/AmbientBackground';
import { ServiceSwitch } from '../components/ServiceSwitch';
import { ServiceVaultPicker } from '../components/ServiceVaultPicker';
import { hapticLight, hapticSuccess } from '../common/Haptics';
import { VipService } from '../common/VipService';
import { SrvSafetyDialog } from '../common/SrvSafetyDialog';
import { LanShareApi, LanShareStatus } from '../common/LanShareApi';
import { PublicShareApi, PublicShareStatus } from '../common/PublicShareApi';
import { BackgroundLease } from '../common/BackgroundLease';
import { StartupPreferences } from '../common/StartupPreferences';

@Entry
@Component
struct LanServerPage {
  @State private running: boolean = false;
  @State private port: number = 0;
  @State private lanIp: string = '';
  @State private savedUser: string = '';
  @State private inputUser: string = '';
  @State private inputPass: string = '';
  @State private showCredForm: boolean = false;
  @State private credGlow: boolean = false; // 首次引导：凭证卡高亮提示
  @State private srvSafetyShow: boolean = false; // 凭证保存前的安全提示弹窗
  // 响应式会员状态：AppStorage 一变（购买/restore 写入）自动重绘——修"买完返回本页小字不刷新"
  @StorageProp('vipPermanent') private permWatch: boolean = false;
  @StorageProp('vipUntil') private untilWatch: number = 0;
  @State private busy: boolean = false;
  @State private pollTimer: number = -1;
  @State private tlsOn: boolean = false; // 加密连接（HTTPS 自签证书）偏好
  @State private fingerprint: string = ''; // 运行中证书指纹（供浏览器首次放行时比对）
  @State private runTls: boolean = false; // serverB 实际运行的档位（地址协议以它为准，而非偏好）

  @State private publicEnabled: boolean = false;
  @State private publicUrl: string = '';
  @State private pageVisible: boolean = false;
  private pageAlive: boolean = false;
  private pageEpoch: number = 0;
  private statusSeq: number = 0;
  private operationRevision: number = 0;
  private operationBusy: boolean = false;

  aboutToAppear() {
    this.pageAlive = true;
    this.pageVisible = true;
    PersistentStorage.persistProp('lanShareUser', '');
    PersistentStorage.persistProp('lanSharePass', '');
    PersistentStorage.persistProp('srvModeEnabled', false);
    PersistentStorage.persistProp('lanSharePort', 0); // 端口持久：重启后固定，家人书签不失效
    PersistentStorage.persistProp('lanShareTls', false);
    this.tlsOn = LanShareApi.tlsPreferred();
    this.savedUser = AppStorage.get<string>('lanShareUser') ?? '';
    this.lanIp = LanShareApi.getLanIp();
  }

  // Cold entries retain NodeTest's deployment, configuration and service restoration checks.
  private ensureServiceReady(): boolean {
    if (AppStorage.get<boolean>('ignisReady') === true) { return true; }
    AppStorage.setOrCreate('srvModeEnabled', true);
    AppStorage.setOrCreate('bootMode', 'srv');
    router.replaceUrl({ url: 'pages/NodeTest' });
    return false;
  }

  // 轻量巡检：路由器重分配 IP / serverB 异常时状态如实呈现（后台停表省电，回页幂等重启）
  private startPoll(): void {
    if (this.pollTimer !== -1) {
      return;
    }
    this.pollTimer = setInterval(() => {
      if (this.pageAlive && !this.operationBusy) {
        this.lanIp = LanShareApi.getLanIp();
        this.refreshStatus();
      }
    }, 5000);
  }

  private stopPoll(): void {
    if (this.pollTimer !== -1) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  onPageShow() {
    this.pageAlive = true;
    this.pageVisible = true;
    this.busy = this.operationBusy;
    this.lanIp = LanShareApi.getLanIp();
    if (AppStorage.get<boolean>('ignisReady') !== true) { return; }
    this.startPoll();
    // 自动续开仅限"点开关→被拦去购买→买成返回"这条链（标志消费制）：
    // 原条件 VIP+有凭证+未运行 会让任何进入本页都自动开服务器（用户手动关了却自己亮=状态鬼魅）
    const pending = AppStorage.get<boolean>('vipPendingEnable') === true;
    AppStorage.setOrCreate('vipPendingEnable', false); // 消费即清，一次生效
    if (pending && VipService.isVip() && !this.running && !this.busy) {
      const user = AppStorage.get<string>('lanShareUser') ?? '';
      const pass = AppStorage.get<string>('lanSharePass') ?? '';
      if (user !== '' && pass !== '') {
        this.doEnable(user, pass);
        return;
      }
    }
    this.refreshStatus();
  }

  onPageHide() {
    this.pageAlive = false;
    this.pageVisible = false;
    this.pageEpoch++;
    this.stopPoll(); // 后台停巡检：进全屏 Web/锁屏时 UI 轮询无意义，省电
  }

  aboutToDisappear() {
    this.pageAlive = false;
    this.pageVisible = false;
    this.pageEpoch++;
    if (this.pollTimer !== -1) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  private refreshStatus(): void {
    if (!this.pageAlive || this.operationBusy) { return; }
    const seq = ++this.statusSeq;
    const revision = this.operationRevision;
    const epoch = this.pageEpoch;
    LanShareApi.status().then((st: LanShareStatus | null) => {
      if (!this.pageAlive || epoch !== this.pageEpoch || seq !== this.statusSeq ||
        revision !== this.operationRevision || this.operationBusy || st === null) { return; }
      this.applyStatus(st);
      AppStorage.setOrCreate('srvRunning', st.running);
    }).catch(() => {});
    PublicShareApi.status().then((st: PublicShareStatus | null) => {
      if (!this.pageAlive || epoch !== this.pageEpoch || seq !== this.statusSeq ||
        revision !== this.operationRevision || this.operationBusy || st === null) { return; }
      this.applyPublicStatus(st);
    }).catch(() => {});
  }

  private applyPublicStatus(st: PublicShareStatus): void {
    this.publicEnabled = st.enabled;
    this.publicUrl = st.running ? st.url : '';
  }

  private async setPublicSharing(enable: boolean): Promise<void> {
    if (!this.pageAlive || this.operationBusy || (enable && (!this.running || !VipService.isVip()))) { return; }
    const epoch = this.pageEpoch;
    this.operationBusy = true;
    this.operationRevision++;
    this.busy = true;
    try {
      const status = enable ? await PublicShareApi.enable() : await PublicShareApi.disable();
      if (!this.pageAlive || epoch !== this.pageEpoch) { return; }
      if (status === null) {
        this.getUIContext().getPromptAction().showToast({ message: '公网操作失败，请稍后重试' });
        return;
      }
      this.applyPublicStatus(status);
      if (status.error === 'relay-not-configured') {
        this.getUIContext().getPromptAction().showToast({ message: '公网访问暂不可用' });
      } else if (status.error === 'relay-unavailable') {
        this.getUIContext().getPromptAction().showToast({ message: '暂时无法建立公网连接，请稍后重试' });
      }
    } catch (error) {
      if (this.pageAlive && epoch === this.pageEpoch) {
        this.getUIContext().getPromptAction().showToast({ message: '公网操作失败，请稍后重试' });
      }
    } finally {
      this.finishOperation(epoch);
    }
  }

  private copyPublicUrl(): void {
    if (this.publicUrl === '') { return; }
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.publicUrl);
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      if (!this.pageAlive) { return; }
      hapticSuccess();
      this.getUIContext().getPromptAction().showToast({ message: '已复制公网访问地址' });
    }).catch(() => {});
  }

  private applyStatus(st: LanShareStatus): void {
    this.running = st.running;
    this.port = st.port;
    this.runTls = st.running && st.tls === true;
    this.fingerprint = this.runTls ? st.fingerprint : '';
    this.tlsOn = this.running ? this.runTls : LanShareApi.tlsPreferred();
  }

  private finishOperation(epoch: number): void {
    this.operationBusy = false;
    this.operationRevision++;
    if (!this.pageAlive) { return; }
    this.busy = false;
    if (epoch !== this.pageEpoch) {
      this.lanIp = LanShareApi.getLanIp();
      this.refreshStatus();
    }
  }

  private fullAddr(): string {
    return LanShareApi.scheme(this.runTls) + this.lanIp + ':' + this.port;
  }

  // 指纹分两行展示（32 组十六进制，一行放不下）
  private fingerprintLines(): string[] {
    const parts: string[] = this.fingerprint.split(':');
    if (parts.length < 32) {
      return [this.fingerprint];
    }
    return [parts.slice(0, 16).join(':'), parts.slice(16).join(':')];
  }

  // 加密连接开关：运行中立即以新档位重启 serverB（地址协议随之变化，需告知用户）
  private onTlsToggle(on: boolean): void {
    if (this.busy) {
      return;
    }
    hapticLight();
    if (!this.running) {
      AppStorage.setOrCreate('lanShareTls', on);
      this.tlsOn = on;
      return;
    }
    const user = AppStorage.get<string>('lanShareUser') ?? '';
    const pass = AppStorage.get<string>('lanSharePass') ?? '';
    if (user === '' || pass === '' || !VipService.isVip()) {
      this.getUIContext().getPromptAction().showToast({ message: '切换连接方式需要有效的访问凭证和会员资格' });
      return;
    }
    this.doEnable(user, pass, false, on);
  }

  // ── 开关 ──
  private onToggle(on: boolean): void {
    if (this.busy) {
      return;
    }
    if (on) {
      this.tryEnable();
    } else {
      this.doDisable();
    }
  }

  private tryEnable(): void {
    // VIP 门禁：非会员去购买页，并立续开标志（买成返回时 onPageShow 完成开服务器的原始意图）
    if (!VipService.isVip()) {
      hapticLight();
      AppStorage.setOrCreate('vipPendingEnable', true);
      router.pushUrl({ url: 'pages/VipPanelPage' });
      return;
    }
    const user = AppStorage.get<string>('lanShareUser') ?? '';
    const pass = AppStorage.get<string>('lanSharePass') ?? '';
    if (user === '' || pass === '') {
      // 首次引导：开关按下无凭证时明确告知下一步（不再静默展开表单让用户懵）
      this.getUIContext().getPromptAction().showToast({ message: '首次使用：请在下方设置访问账号密码，保存后自动开启', duration: 3000 });
      this.inputUser = this.savedUser;
      this.inputPass = '';
      this.credGlow = true;
      this.showCredForm = true;
      return;
    }
    this.doEnable(user, pass);
  }

  private async doEnable(user: string, pass: string, persistIntent: boolean = true,
    requestedTls?: boolean): Promise<void> {
    if (!this.pageAlive || this.operationBusy || !VipService.isVip()) { return; }
    this.lanIp = LanShareApi.getLanIp();
    if (this.lanIp === '') {
      this.getUIContext().getPromptAction().showToast({ message: '未检测到局域网：请连接 Wi-Fi，或开启移动热点共享给设备', duration: 2500 });
      return;
    }
    if (!this.ensureServiceReady()) { return; }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const epoch = this.pageEpoch;
    this.operationBusy = true;
    this.operationRevision++;
    this.busy = true;
    try {
      const persistPort: number = AppStorage.get<number>('lanSharePort') ?? 0;
      const st = await LanShareApi.enable(user, pass, persistPort, requestedTls);
      if (st !== null) {
        AppStorage.setOrCreate('srvRunning', st.running);
        if (st.running) {
          AppStorage.setOrCreate('lanSharePort', st.port);
          if (persistIntent) { AppStorage.setOrCreate('srvModeEnabled', true); }
          if (requestedTls !== undefined && st.tls === requestedTls) {
            AppStorage.setOrCreate('lanShareTls', requestedTls);
          }
        }
        BackgroundLease.reconcile(context);
      }
      if (!this.pageAlive || epoch !== this.pageEpoch) { return; }
      if (st !== null) { this.applyStatus(st); }
      if (st === null || !st.running || (requestedTls !== undefined && st.tls !== requestedTls)) {
        this.getUIContext().getPromptAction().showToast({
          message: requestedTls === undefined ? '开启失败，请重试' : '连接方式切换未确认，请查看服务器状态后重试',
          duration: 2000
        });
        return;
      }
      if (requestedTls !== undefined) {
        this.getUIContext().getPromptAction().showToast({
          message: requestedTls ? '已切换为内网加密，请使用 HTTPS 地址访问' : '已切换为普通连接，请使用 HTTP 地址访问',
          duration: 2600
        });
      } else {
        this.showCredForm = false;
      }
      hapticSuccess();
    } catch (e) {
      if (this.pageAlive && epoch === this.pageEpoch) {
        this.getUIContext().getPromptAction().showToast({
          message: requestedTls === undefined ? '开启失败，请重试' : '连接方式切换未确认，请查看服务器状态后重试',
          duration: 2000
        });
      }
    } finally {
      this.finishOperation(epoch);
    }
  }

  private async doDisable(): Promise<void> {
    if (!this.pageAlive || this.operationBusy) { return; }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const epoch = this.pageEpoch;
    this.operationBusy = true;
    this.operationRevision++;
    this.busy = true;
    try {
      const st = await LanShareApi.disable();
      if (st !== null) {
        AppStorage.setOrCreate('srvRunning', st.running);
        if (!st.running) { AppStorage.setOrCreate('srvModeEnabled', false); }
        BackgroundLease.reconcile(context);
      }
      if (!this.pageAlive || epoch !== this.pageEpoch) { return; }
      if (st !== null) { this.applyStatus(st); }
      if (st === null || st.running) {
        this.getUIContext().getPromptAction().showToast({ message: '关闭结果未确认，请稍后重试', duration: 2000 });
        return;
      }
      hapticLight();
    } catch (e) {
      if (this.pageAlive && epoch === this.pageEpoch) {
        this.getUIContext().getPromptAction().showToast({ message: '关闭结果未确认，请稍后重试', duration: 2000 });
      }
    } finally {
      this.finishOperation(epoch);
    }
  }

  private saveCredAndEnable(): void {
    if (this.inputUser === '' || this.inputPass.length < 4) {
      this.getUIContext().getPromptAction().showToast({ message: '账号必填，密码至少 4 位', duration: 2000 });
      return;
    }
    // 安全提示前置：每次保存凭证都弹（HTTP 明文传输的知情确认）
    this.srvSafetyShow = true;
  }

  private confirmSaveCred(): void {
    if (!this.pageAlive || this.operationBusy) { return; }
    AppStorage.setOrCreate('lanShareUser', this.inputUser);
    AppStorage.setOrCreate('lanSharePass', this.inputPass);
    this.savedUser = this.inputUser;
    this.credGlow = false; // 凭证落定，引导高亮熄灭
    // 非 VIP：凭证先存（买完会员回来自动续开），引导去购买页——2026-09-01 白嫖路径封堵
    if (!VipService.isVip()) {
      hapticLight();
      AppStorage.setOrCreate('vipPendingEnable', true);
      this.getUIContext().getPromptAction().showToast({ message: '凭证已保存，开通会员后自动开启服务器', duration: 2600 });
      router.pushUrl({ url: 'pages/VipPanelPage' });
      return;
    }
    this.doEnable(this.inputUser, this.inputPass);
  }

  private copyAddr(): void {
    if (this.lanIp === '' || this.port === 0) {
      return;
    }
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.fullAddr());
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      hapticSuccess();
      this.getUIContext().getPromptAction().showToast({ message: '已复制访问地址', duration: 2000 });
    });
  }

  private goLocal(): void {
    hapticLight();
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    if (!StartupPreferences.enterMode(context, 'local')) {
      this.getUIContext().getPromptAction().showToast({ message: '启动模式保存失败，请重试' });
      return;
    }
    // 显式重置 bootMode，否则 NodeTest ready 后按残留的 'srv' 又弹回本页
    AppStorage.setOrCreate('bootMode', 'local');
    router.pushUrl({ url: 'pages/NodeTest' });
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
      }
      .width('100%')
      .height('100%')
      .linearGradient({ angle: 160, colors: [['#1E2150', 0], ['#2A2D6E', 0.55], ['#23265C', 1]] })

      // 专属动态背景：信号波纹（服务器广播语义，区别于主页波浪/登录粒子/验证星野/终端符号雨）
      SignalRippleBackground({ visible: true })

      Scroll() {
        Column({ space: 16 }) {
          Text('服务器模式')
            .fontSize(26)
            .fontWeight(FontWeight.Bold)
            .fontColor('#FFFFFF')
            .margin({ top: 96 })

          Text('让同一局域网的设备通过浏览器访问本机笔记。')
            .fontSize(12).fontColor('#AEB8DF').lineHeight(20).width('86%')

          // ── 状态大卡 ──
          Column({ space: 10 }) {
            Row({ space: 10 }) {
              Circle({ width: 12, height: 12 })
                .fill(this.running ? '#9BE8B4' : '#5A649E')
                .shadow(this.running ? { radius: 10, color: '#9BE8B4AA' } : { radius: 0, color: 'transparent' })
              Text(this.running ? '服务器运行中' : '服务器已停止')
                .fontSize(18)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.running ? '#E2E6F8' : '#8F9BD8')
            }

            ServiceSwitch({
              isOn: this.running,
              interactive: !this.busy,
              label: '服务器',
              onChange: (value: boolean) => { this.onToggle(value); }
            })

            if (this.running) {
              Column({ space: 8 }) {
                Text('局域网设备浏览器输入')
                  .fontSize(12)
                  .fontColor('#8F9BD8')
                Text(this.lanIp !== '' && this.port > 0 ? this.fullAddr() : '获取 IP 失败（请连接 Wi-Fi 或开启移动热点）')
                  .fontSize(20)
                  .fontWeight(FontWeight.Bold)
                  .fontColor('#9BE8B4')
                  .letterSpacing(0.6)
                Button('一键复制地址')
                  .fontSize(14)
                  .fontColor('#FFFFFF')
                  .linearGradient({ angle: 90, colors: [['#7A88E8', 0], ['#5F6BD8', 1]] })
                  .linearGradient({ angle: 90, colors: [['#7A88E8', 0], ['#5F6BD8', 1]] })
                  .borderRadius(16)
                  .height(38)
                  .padding({ left: 24, right: 24 })
                  .shadow({ radius: 10, color: '#5F6BD844', offsetY: 4 })
                  .enabled(this.lanIp !== '' && this.port > 0)
                  .onClick(() => { this.copyAddr(); })
              }
              .width('100%')
              .padding({ top: 14 })
            }
          }
          .width('86%')
          .padding({ left: 22, right: 22, top: 24, bottom: 24 })
          .backgroundEffect({ radius: 5, saturation: 1.1, brightness: 1.0, color: 'rgba(255,255,255,0)', adaptiveColor: AdaptiveColor.AVERAGE })
          .linearGradient({ angle: 180, colors: [['rgba(255,255,255,0)', 0], ['rgba(255,255,255,0.03)', 0.45], ['rgba(255,255,255,0)', 1]] })
          .shadow({ radius: 22, color: 'rgba(0,0,0,0.22)', offsetY: 6 })
          .borderRadius(18)
          .border({ width: 1, color: this.running ? '#4A5498' : 'rgba(255,255,255,0.32)' })
          .alignItems(HorizontalAlign.Center)

          Column({ space: 10 }) {
            Text('公网访问')
              .fontSize(14).fontWeight(FontWeight.Medium).fontColor('#E2E6F8')
            if (this.running && this.publicEnabled) {
              Text(this.publicUrl !== '' ? this.publicUrl : '正在连接公网…')
                .fontSize(13).fontColor('#9BE8B4').width('100%')
              Row({ space: 8 }) {
                Button('复制公网地址')
                  .enabled(this.publicUrl !== '')
                  .onClick(() => { this.copyPublicUrl(); })
                Button('关闭公网访问')
                  .enabled(!this.busy)
                  .onClick(() => { this.setPublicSharing(false); })
              }
            } else {
              Text(this.running ? '通过 HTTPS 链接从外网访问本机笔记。' : '开启上方服务器后，即可通过 HTTPS 链接从外网访问本机笔记。')
                .fontSize(12).fontColor('#AEB8DF').lineHeight(20)
              Button('开启公网访问')
                .enabled(this.running && !this.busy && VipService.isVip())
                .onClick(() => { this.setPublicSharing(true); })
            }
          }
          .width('86%').padding(16).borderRadius(18)
          .backgroundColor('rgba(255,255,255,0.04)')
          .border({ width: 1, color: 'rgba(255,255,255,0.32)' })
          .alignItems(HorizontalAlign.Start)

          ServiceVaultPicker({ kind: 'srv', visible: this.pageVisible })
            .width('86%')

          // ── 加密连接（单向 TLS，自签证书）──
          Column({ space: 10 }) {
            Row() {
              Column({ space: 3 }) {
                Text('内网加密（HTTPS）')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor('#E2E6F8')
                Text(this.tlsOn ? '传输全程加密，同一 Wi-Fi 下的人无法偷看内容' : '默认关闭：家庭 Wi-Fi 足够；在公共或不信任的网络请开启')
                  .fontSize(12)
                  .fontColor('#8F9BD8')
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              ServiceSwitch({
                isOn: this.tlsOn,
                interactive: !this.busy,
                label: '内网加密（HTTPS）',
                onChange: (value: boolean) => { this.onTlsToggle(value); }
              })
            }
            .width('100%')

            if (this.tlsOn) {
              Text('浏览器首次打开可能会提示证书无效。请先在浏览器的证书详情中比对下方指纹，确认一致后再继续访问。')
                .fontSize(11)
                .fontColor('#8F9BD8')
                .lineHeight(16)
              if (this.running && this.fingerprint !== '') {
                Text('证书指纹（SHA-256，可与浏览器证书详情比对）')
                  .fontSize(11)
                  .fontColor('#6A74A8')
                  .margin({ top: 2 })
                ForEach(this.fingerprintLines(), (line: string) => {
                  Text(line)
                    .fontSize(10)
                    .fontColor('#B8C0E4')
                    .fontFamily('monospace')
                }, (line: string) => line)
              }
            }
          }
          .width('86%')
          .padding({ left: 22, right: 22, top: 16, bottom: 16 })
          .backgroundEffect({ radius: 5, saturation: 1.1, brightness: 1.0, color: 'rgba(255,255,255,0)', adaptiveColor: AdaptiveColor.AVERAGE })
          .linearGradient({ angle: 180, colors: [['rgba(255,255,255,0)', 0], ['rgba(255,255,255,0.03)', 0.45], ['rgba(255,255,255,0)', 1]] })
          .shadow({ radius: 22, color: 'rgba(0,0,0,0.22)', offsetY: 6 })
          .borderRadius(18)
          .border({ width: 1, color: this.tlsOn ? '#4A5498' : 'rgba(255,255,255,0.32)' })
          .alignItems(HorizontalAlign.Start)

          // ── 账密区 ──
          Column({ space: 10 }) {
            Text(this.credGlow ? '① 首次使用：设置访问凭证（保存后自动开启）' : '访问凭证')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.credGlow ? '#9BB4FF' : '#E2E6F8')
            if (!this.showCredForm) {
              Text(this.savedUser !== '' ? '账号：' + this.savedUser + ' · Digest 加密（密码不上线）' : '尚未设置')
                .fontSize(12)
                .fontColor('#8F9BD8')
              Button(this.savedUser !== '' ? '修改账号密码' : '设置账号密码')
                .fontSize(13)
                .fontColor('#B8C0E4')
                .backgroundColor('rgba(255,255,255,0.04)')
                .borderRadius(16)
                .border({ width: 1, color: 'rgba(255,255,255,0.32)' })
                .height(34)
                .padding({ left: 16, right: 16 })
                .onClick(() => {
                  hapticLight();
                  this.inputUser = this.savedUser;
                  this.inputPass = '';
                  this.showCredForm = true;
                })
            } else {
              TextInput({ placeholder: '账号', text: this.inputUser })
                .onChange((v: string) => { this.inputUser = v; })
                .width('100%')
                .height(44)
                .fontColor('#E2E6F8')
                .placeholderColor('#8F9BD8')
                .backgroundColor('rgba(255,255,255,0.04)')
                .borderRadius(10)
              TextInput({ placeholder: '密码（至少 4 位）', text: this.inputPass })
                .type(InputType.Password)
                .onChange((v: string) => { this.inputPass = v; })
                .width('100%')
                .height(44)
                .fontColor('#E2E6F8')
                .placeholderColor('#8F9BD8')
                .backgroundColor('rgba(255,255,255,0.04)')
                .borderRadius(10)
              Row({ space: 10 }) {
                Button('取消')
                  .fontSize(13)
                  .fontColor('#8F9BD8')
                  .backgroundColor('rgba(255,255,255,0.04)')
                  .borderRadius(16)
                  .height(34)
                  .layoutWeight(1)
                  .onClick(() => { this.showCredForm = false; })
                Button('保存' + (this.running ? '并重启服务器' : '并开启'))
                  .fontSize(13)
                  .fontColor('#FFFFFF')
                  .linearGradient({ angle: 90, colors: [['#7A88E8', 0], ['#5F6BD8', 1]] })
                  .borderRadius(16)
                  .height(34)
                  .layoutWeight(1)
                  .onClick(() => { this.saveCredAndEnable(); })
              }
              .width('100%')
            }
          }
          .width('86%')
          .padding({ left: 22, right: 22, top: 18, bottom: 18 })
          .backgroundEffect({ radius: 5, saturation: 1.1, brightness: 1.0, color: 'rgba(255,255,255,0)', adaptiveColor: AdaptiveColor.AVERAGE })
          .linearGradient({ angle: 180, colors: [['rgba(255,255,255,0)', 0], ['rgba(255,255,255,0.03)', 0.45], ['rgba(255,255,255,0)', 1]] })
          .shadow({ radius: 22, color: 'rgba(0,0,0,0.22)', offsetY: 6 })
          .borderRadius(18)
          .border({ width: this.credGlow ? 1.5 : 1, color: this.credGlow ? '#7A88E8' : 'rgba(255,255,255,0.32)' })
          .alignItems(HorizontalAlign.Start)
          Button('去本地编辑笔记')
            .fontSize(14)
            .fontColor('#B8C0E4')
            .backgroundColor('rgba(255,255,255,0.04)')
            .borderRadius(16)
            .border({ width: 1, color: 'rgba(255,255,255,0.32)' })
            .height(40)
            .padding({ left: 22, right: 22 })
            .onClick(() => { this.goLocal(); })

          // ── 信任脚注 ──
          Column({ space: 5 }) {
            Text('✓ 熄屏锁屏持续运行 · 开关持久（下次打开 App 自动恢复）')
              .fontSize(11)
              .fontColor('#6A74A8')
            Text('✓ Digest 挑战应答（密码不上线）· 失败锁定 · 随机端口')
              .fontSize(11)
              .fontColor('#6A74A8')
            Text(this.tlsOn ? '✓ 已启用 HTTPS 加密传输（自签证书，首次访问需手动放行）' : '· 内网 HTTP 传输，建议家庭可信网络使用；不信任的网络请开启加密连接')
              .fontSize(11)
              .fontColor('#6A74A8')
          }
          .width('86%')
          .margin({ top: 4, bottom: 40 })
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .scrollBar(BarState.Off)

      BackButton({ target: 'pages/ModeSelect' })

      // 凭证保存安全提示（遮罩层，样式同 Splash 免责声明）
      SrvSafetyDialog({
        show: this.srvSafetyShow,
        onConfirm: () => {
          this.srvSafetyShow = false;
          this.confirmSaveCred();
        }
      })
    }
    .width('100%')
    .height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  onBackPress(): boolean {
    if (this.srvSafetyShow) {
      this.srvSafetyShow = false;
      return true;
    }
    // Pop to the existing home so the paired position transition runs.
    // A cold-start root still needs a home fallback rather than exiting.
    if (Number(router.getLength()) > 1) {
      router.back();
    } else {
      router.replaceUrl({ url: 'pages/ModeSelect' });
    }
    return true;
  }

  pageTransition() {
    PageTransitionEnter({ type: RouteType.Push, duration: 200, curve: Curve.EaseOut })
      .translate({ x: 320 })
    PageTransitionEnter({ type: RouteType.Pop, duration: 200, curve: Curve.EaseOut })
      .translate({ x: -36 })
    PageTransitionExit({ type: RouteType.Push, duration: 160, curve: Curve.EaseIn })
      .translate({ x: -110 })
    PageTransitionExit({ type: RouteType.Pop, duration: 160, curve: Curve.EaseIn })
      .translate({ x: 320 })
  }
}
