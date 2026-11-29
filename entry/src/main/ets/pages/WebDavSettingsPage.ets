import common from '@ohos.app.ability.common';
import { router } from '@kit.ArkUI';
import { MatrixRainBackground } from '../components/AmbientBackground';
import { ServiceSwitch } from '../components/ServiceSwitch';
import { BackButton } from '../components/BackButton';
import { Theme } from '../common/Theme';
import { VipService } from '../common/VipService';
import { WidgetStore } from '../common/WidgetStore';
import { WebDavSettings, WebDavConfig } from '../common/WebDavSettings';
import { WebDavCredentialStore, WebDavCredential } from '../common/WebDavCredentialStore';
import { WebDavProbe, WebDavProbeResult } from '../common/WebDavProbe';
import { WebDavRuntime } from '../common/WebDavRuntime';
import { RestartPrompt } from '../common/RestartPrompt';
import { QuickCapture, VaultEntry } from '../common/QuickCapture';

const WEBDAV_NOTES: string[] = [
  'WebDAV 远程库使用你配置的第三方服务。能否保存、打开速度和文件大小上限，取决于网盘权限、网络和服务商限制。Vitreus 无法保证每种网盘都能稳定读写。',
  '请定期备份笔记，并避免在多台设备上同时编辑同一篇笔记，以免改动被覆盖。',
  '使用坚果云时，免费版每半小时最多 600 次请求，付费版最多 1,500 次。目录每批最多返回 750 项，单个文件默认最多上传 500 MB。文件较多的大库更容易触发限制，达到上限后请稍后再试。'
];

@Entry
@Component
struct WebDavSettingsPage {
  @State private bgVisible: boolean = true;
  @State private configs: WebDavConfig[] = [];
  @State private editorOpen: boolean = false;
  @State private editingName: string = '';
  @State private customName: string = '';
  @State private listMessage: string = '';
  @State private settingsUnreadable: boolean = false;
  @State private url: string = '';
  @State private user: string = '';
  @State private pwd: string = '';
  @State private vip: boolean = false;
  @State private credentialLoading: boolean = false;
  @State private saving: boolean = false;
  @State private testing: boolean = false;
  @State private loadFailed: boolean = false;
  @State private message: string = '';
  @State private testPassed: boolean = false;
  @State private notesOpen: boolean = false;
  @State private clashName: string = '';
  private pageAlive: boolean = false;
  private editEpoch: number = 0;
  private loadEpoch: number = 0;
  private operationEpoch: number = 0;
  private originalConfig: WebDavConfig | undefined = undefined;
  private repairing: boolean = false;
  private loadedUser: string = '';
  private loadedPwd: string = '';

  aboutToAppear(): void {
    this.pageAlive = true;
    this.bgVisible = true;
    this.vip = VipService.isVip();
    this.loadConfigs();
  }

  onPageHide(): void {
    this.pageAlive = false;
    this.bgVisible = false;
    this.loadEpoch++;
    this.operationEpoch++;
    this.testPassed = false;
  }

  onPageShow(): void {
    this.pageAlive = true;
    this.bgVisible = true;
    this.vip = VipService.isVip();
    this.testing = false;
    if (!this.saving && !this.editorOpen) { this.loadConfigs(); }
    if (this.editorOpen && this.credentialLoading) { this.loadCredential(); }
  }

  aboutToDisappear(): void { this.onPageHide(); }

  private loadConfigs(): void {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.configs = WebDavSettings.list(context);
      this.settingsUnreadable = false;
    } catch (e) {
      this.configs = [];
      this.settingsUnreadable = true;
    }
  }

  private openEditor(config?: WebDavConfig): void {
    if (!this.pageAlive || this.saving || this.testing || this.editorOpen) { return; }
    if (!VipService.isVip()) {
      this.vip = false;
      router.pushUrl({ url: 'pages/VipPanelPage' });
      return;
    }
    this.vip = true;
    this.originalConfig = config;
    this.editingName = config?.vaultName ?? '';
    this.url = config?.url ?? '';
    this.customName = this.editingName;
    if (config !== undefined) {
      try {
        if (WebDavSettings.vaultNameFromUrl(config.url) === config.vaultName) { this.customName = ''; }
      } catch (e) { /* Keep the saved name visible while the address is corrected. */ }
    }
    this.repairing = this.settingsUnreadable;
    this.editorOpen = true;
    this.listMessage = '';
    this.message = '';
    this.refreshClash();
    if (config !== undefined) { this.loadCredential(); }
  }

  private closeEditor(): void {
    this.loadEpoch++;
    this.operationEpoch++;
    this.editorOpen = false;
    this.originalConfig = undefined;
    this.credentialLoading = false;
    this.loadFailed = false;
    this.testPassed = false;
    this.user = '';
    this.pwd = '';
    this.loadedUser = '';
    this.loadedPwd = '';
  }

  private confirmRepair(): void {
    const epoch = this.operationEpoch;
    AlertDialog.show({
      title: '重建远程库配置？',
      message: '当前配置无法读取。保存后会替换本机整份 WebDAV 配置，并建立一个待启用的新库。远程文件会保留。',
      alignment: DialogAlignment.Center,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '继续填写', action: () => {
        if (epoch === this.operationEpoch && this.settingsUnreadable) { this.openEditor(); }
      } }
    });
  }

  private async loadCredential(): Promise<void> {
    const epoch = ++this.loadEpoch;
    const edited = this.editEpoch;
    const credentialId = this.originalConfig?.credentialId ?? '';
    this.credentialLoading = true;
    this.loadFailed = false;
    try {
      const credential: WebDavCredential | undefined = credentialId === '' ? undefined :
        await WebDavCredentialStore.load(credentialId);
      if (!this.pageAlive || epoch !== this.loadEpoch) { return; }
      if (edited !== this.editEpoch) {
        this.message = '加载期间内容发生变化，请检查账号密码后保存';
        return;
      }
      if (credentialId !== '' && credential === undefined) {
        this.message = '已保存的凭据不存在，请重新填写账号密码并保存';
        return;
      }
      if (credential !== undefined) {
        this.user = credential.user;
        this.pwd = credential.pwd;
        this.loadedUser = credential.user;
        this.loadedPwd = credential.pwd;
        this.message = '';
      }
    } catch (e) {
      if (!this.pageAlive || epoch !== this.loadEpoch) { return; }
      this.loadFailed = true;
      this.message = '读取本机凭据失败，请点击重新读取后再保存';
    } finally {
      if (this.pageAlive && epoch === this.loadEpoch) { this.credentialLoading = false; }
    }
  }

  private edited(): void {
    // ArkUI can emit onChange while restoring bound values; controls are disabled during loading.
    if (!this.editorOpen || this.credentialLoading) { return; }
    this.editEpoch++;
    this.testPassed = false;
    this.message = '';
    this.refreshClash();
  }

  private resolvedName(): string {
    const defaultName = WebDavSettings.vaultNameFromUrl(this.url);
    if (this.customName === '') { return defaultName; }
    if (!WebDavSettings.validateVaultName(this.customName)) {
      throw new Error('库名不能超过 255 个字符、以点开头或包含首尾空白、斜杠及控制字符');
    }
    return this.customName;
  }

  private refreshClash(): void {
    this.clashName = '';
    try {
      const name = this.resolvedName();
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const hit = QuickCapture.listVaults(context).some((v: VaultEntry) => v.path.slice(v.path.lastIndexOf('/') + 1) === name);
      if (hit) { this.clashName = name; }
    } catch (e) { /* The editor can contain an incomplete address or name. */ }
  }

  private sameConnection(current: WebDavConfig | undefined, expected: WebDavConfig): boolean {
    return current !== undefined && WebDavSettings.connectionKey(current) === WebDavSettings.connectionKey(expected);
  }

  private async changeEnabled(target: WebDavConfig, value: boolean): Promise<void> {
    if (!this.pageAlive || this.saving || this.testing || this.editorOpen) { return; }
    if (!value) { await this.detach(target, false); return; }
    if (!VipService.isVip()) {
      this.vip = false;
      router.pushUrl({ url: 'pages/VipPanelPage' });
      return;
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const epoch = ++this.operationEpoch;
    this.saving = true;
    this.listMessage = '';
    try {
      const credential = await WebDavCredentialStore.load(target.credentialId);
      if (!this.pageAlive || epoch !== this.operationEpoch) { return; }
      this.vip = VipService.isVip();
      if (!this.vip) { this.listMessage = 'WebDAV 远程库是会员功能，请先开通会员'; return; }
      if (credential === undefined) { this.listMessage = '请重新保存账号密码后再开启'; return; }
      const latest = WebDavSettings.findFromDir(context.filesDir, target.vaultName);
      if (latest === undefined || !this.sameConnection(latest, target)) {
        this.loadConfigs();
        this.listMessage = '连接已变更，请重新开启';
        return;
      }
      if (latest.enabled) { this.loadConfigs(); return; }
      latest.enabled = true;
      latest.autoOpenPending = true;
      if (!WebDavSettings.save(context, latest)) { this.listMessage = '开启失败，请重试'; return; }
      this.loadConfigs();
      AppStorage.setOrCreate('webDavPreferLocal', false);
      WidgetStore.refreshWebDavCards(context.filesDir);
      this.listMessage = '「' + target.vaultName + '」已开启，重启后生效';
      this.showRestartDialog();
    } catch (e) {
      if (this.pageAlive && epoch === this.operationEpoch) { this.listMessage = '开启失败，请检查已保存配置'; }
    } finally {
      this.saving = false;
    }
  }

  private confirmRemoval(target: WebDavConfig): void {
    const epoch = this.operationEpoch;
    AlertDialog.show({
      title: '移除「' + target.vaultName + '」？',
      message: '此操作将移除本机连接并卸载远程库。WebDAV 服务器上的文件会保留。',
      alignment: DialogAlignment.Center,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '移除', action: () => {
        if (epoch === this.operationEpoch) { this.detach(target, true); }
      } }
    });
  }

  private async detach(target: WebDavConfig, remove: boolean): Promise<void> {
    if (!this.pageAlive || this.saving || this.testing || this.editorOpen) { return; }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.operationEpoch++;
    this.saving = true;
    this.listMessage = '';
    const action = remove ? '移除' : '停用';
    try {
      const current = WebDavSettings.findFromDir(context.filesDir, target.vaultName);
      if (!this.sameConnection(current, target)) {
        this.loadConfigs();
        this.listMessage = '连接已变更，请重新' + action;
        return;
      }
      // An explicit stop/removal is allowed to finish while the page is hidden.
      await WebDavRuntime.disable(target.vaultName);
      const latest = WebDavSettings.list(context);
      const index = latest.findIndex((config: WebDavConfig) => config.vaultName === target.vaultName);
      if (!this.sameConnection(latest[index], target)) {
        this.loadConfigs();
        this.listMessage = '连接已变更，请重新' + action;
        return;
      }
      if (remove) {
        latest.splice(index, 1);
      } else {
        latest[index].enabled = false;
        latest[index].autoOpenPending = false;
      }
      if (!WebDavSettings.saveList(context, latest)) {
        this.listMessage = '远程库已卸载，但' + action + '状态保存失败，请重试';
        return;
      }
      this.loadConfigs();
      WidgetStore.refreshWebDavCards(context.filesDir);
      this.listMessage = '「' + target.vaultName + '」已' + action;
    } catch (e) {
      this.listMessage = action + '未完成，请重试';
    } finally {
      this.saving = false;
    }
  }

  private requireVip(): boolean {
    this.vip = VipService.isVip();
    if (!this.vip) { this.message = 'WebDAV 远程库是会员功能，请先开通会员'; }
    return this.vip;
  }

  private vaultLabel(): string {
    try { return WebDavSettings.vaultNameFromUrl(this.url); } catch (e) { return '默认取地址最后一层目录名'; }
  }

  private validate(): boolean {
    try {
      this.resolvedName();
      if (this.user.trim() === '' || this.user.includes(':') || /[\x00-\x1f\x7f]/.test(this.user)) {
        this.message = '请填写有效账号，账号不能包含冒号或控制字符';
        return false;
      }
      if (this.pwd === '') { this.message = '请填写密码'; return false; }
      return true;
    } catch (e) {
      // Only fixed validation messages are displayed, never transport errors or server bodies.
      this.message = (e as Error).message;
      return false;
    }
  }

  private async testConnection(): Promise<void> {
    if (!this.requireVip() || !this.editorOpen || this.saving || this.testing || this.credentialLoading || this.loadFailed) { return; }
    if (!this.validate()) { return; }
    const epoch = ++this.operationEpoch;
    const edited = this.editEpoch;
    this.testing = true;
    this.testPassed = false;
    this.message = '正在测试读取和保存…';
    try {
      const result: WebDavProbeResult = await WebDavProbe.checkUsage(WebDavSettings.normalizeUrl(this.url), this.user.trim(), this.pwd);
      if (!this.pageAlive || epoch !== this.operationEpoch || edited !== this.editEpoch) { return; }
      if (!this.requireVip()) { return; }
      this.testPassed = result.ok;
      this.message = result.message;
    } catch (e) {
      if (this.pageAlive && epoch === this.operationEpoch && edited === this.editEpoch) { this.message = '连接测试失败，请重试'; }
    } finally {
      if (this.pageAlive && epoch === this.operationEpoch) { this.testing = false; }
    }
  }

  // Recheck the persisted target and name after each asynchronous phase. Only an explicitly confirmed
  // repair may replace an unreadable list, and it must stop if the list has become readable again.
  private editableConfig(context: common.UIAbilityContext, name: string, original: WebDavConfig | undefined,
    repair: boolean): WebDavConfig | undefined | null {
    let configs: WebDavConfig[];
    try {
      configs = WebDavSettings.list(context);
    } catch (e) {
      if (repair) { return undefined; }
      this.message = '无法读取已保存的配置，请返回库列表后重试';
      return null;
    }
    const current = configs.find((item: WebDavConfig) => item.vaultName === original?.vaultName);
    if (repair) {
      this.message = '配置已恢复，请返回库列表后重试';
    } else if (original !== undefined && !this.sameConnection(current, original)) {
      this.message = '此连接已变更或移除，请返回库列表重新编辑';
    } else if (configs.some((item: WebDavConfig) => item.vaultName === name && item.vaultName !== original?.vaultName)) {
      this.message = '已有名为「' + name + '」的远程库，请换一个库名';
    } else {
      return current;
    }
    return null;
  }

  private async save(): Promise<void> {
    if (!this.requireVip() || !this.editorOpen || this.saving || this.testing || this.credentialLoading || this.loadFailed) { return; }
    this.testPassed = false;
    if (!this.validate()) { return; }
    const epoch = ++this.operationEpoch;
    const edited = this.editEpoch;
    const url = WebDavSettings.normalizeUrl(this.url);
    const name = this.resolvedName();
    const user = this.user.trim();
    const pwd = this.pwd;
    const original = this.originalConfig;
    const repair = this.repairing;
    const sameCredential = original !== undefined && user === this.loadedUser && pwd === this.loadedPwd;
    const id = sameCredential && original !== undefined ? original.credentialId : Date.now().toString(36) + Math.random().toString(36).slice(2);
    const config: WebDavConfig = { enabled: false, autoOpenPending: false, url: url, vaultName: name, credentialId: id };
    const identityChanged = original !== undefined && !this.sameConnection(config, original);
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.saving = true;
    this.message = '保存前正在验证当前连接…';
    let detached = false;
    let failure = '保存失败，请重试';
    try {
      if (this.editableConfig(context, name, original, repair) === null) { return; }
      const result: WebDavProbeResult = await WebDavProbe.test(url, user, pwd);
      if (!this.pageAlive || epoch !== this.operationEpoch || edited !== this.editEpoch) { return; }
      if (!this.requireVip()) { return; }
      this.message = result.message;
      if (!result.ok || this.editableConfig(context, name, original, repair) === null) { return; }
      const stored = sameCredential ? true : await WebDavCredentialStore.save(id, user, pwd);
      if (!this.pageAlive || epoch !== this.operationEpoch || edited !== this.editEpoch) { return; }
      if (!this.requireVip()) { return; }
      if (!stored) { this.message = '凭据保存失败，配置未更新'; return; }
      let current = this.editableConfig(context, name, original, repair);
      if (current === null) { return; }
      if (identityChanged && original !== undefined && WebDavSettings.runtimeFingerprint(original.vaultName) !== '') {
        failure = '旧连接卸载未确认，配置未更新，请重试';
        this.message = '正在卸载旧连接…';
        await WebDavRuntime.disable(original.vaultName);
        detached = true;
        if (!this.pageAlive || epoch !== this.operationEpoch || edited !== this.editEpoch) { return; }
        if (!this.requireVip()) { return; }
        current = this.editableConfig(context, name, original, repair);
        if (current === null) { return; }
      }
      config.enabled = current?.enabled === true;
      config.autoOpenPending = current?.autoOpenPending === true;
      failure = '配置写入失败，请重试';
      const saved = repair ? WebDavSettings.saveList(context, [config]) :
        WebDavSettings.save(context, config, original?.vaultName ?? '');
      if (!saved) { throw new Error(failure); }
      this.loadConfigs();
      this.closeEditor();
      this.savedResult(config);
      WidgetStore.refreshWebDavCards(context.filesDir);
      this.showNotesDialog(identityChanged);
    } catch (e) {
      if (this.pageAlive && epoch === this.operationEpoch && edited === this.editEpoch) {
        this.testPassed = false;
        this.message = failure;
      }
    } finally {
      if (detached && this.editorOpen) {
        if (this.message === '正在卸载旧连接…') { this.message = '配置保存已中断'; }
        this.message += '。旧挂载已卸载，重启后会使用已保存的配置';
      }
      this.saving = false;
    }
  }

  private savedResult(config: WebDavConfig): void {
    this.listMessage = config.enabled && WebDavSettings.needsRestart(config)
      ? '「' + config.vaultName + '」已保存，重启应用后生效'
      : '「' + config.vaultName + '」已保存';
  }

  private showNotesDialog(identityChanged: boolean): void {
    AlertDialog.show({
      title: '设置已保存',
      message: (identityChanged ? '连接标识已变化。若桌面卡片此前绑定了此库，请在卡片设置里重新选择笔记库。\n\n' : '') +
        '远程库的读写权限和使用限制由网盘服务决定。接入正式笔记前，建议先点「测试连接」检查读写，并备份笔记。',
      autoCancel: true,
      alignment: DialogAlignment.Center,
      confirm: { value: '知道了', action: () => {} }
    });
  }

  private showRestartDialog(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    RestartPrompt.show(context, '重启启用远程库', '远程库已开启，重启后加载已保存的连接。', () => {}, () => {
      if (this.pageAlive) { this.listMessage = '请从系统最近任务中划掉应用，再重新打开'; }
    }, true);
  }

  @Styles
  inputStyle() {
    .width('100%').height(46).backgroundColor(Theme.CONFIG_FIELD).border({ width: 1, color: Theme.CONFIG_BORDER })
    .borderRadius(Theme.R_CONTROL).padding({ left: 14, right: 14 })
    .enabled(this.vip && !this.saving && !this.testing && !this.credentialLoading && !this.loadFailed)
  }

  @Styles
  cardStyle() {
    .width('100%').padding(18).backgroundColor(Color.Transparent).borderRadius(Theme.R_CARD)
    .border({ width: 1, color: Theme.HAIRLINE })
  }

  @Builder
  vaultCard(config: WebDavConfig) {
    Column({ space: 12 }) {
      Row({ space: 12 }) {
        Column({ space: 4 }) {
          Text(config.vaultName).fontSize(Theme.FS_BODY).fontWeight(FontWeight.Bold).fontColor(Theme.TEXT_PRIMARY)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(config.enabled ? (WebDavSettings.needsRestart(config) ? '重启后生效' : '已启用') : '已停用')
            .fontSize(Theme.FS_FOOT).fontColor(config.enabled ? Theme.SUCCESS : Theme.TEXT_SECONDARY)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        ServiceSwitch({
          isOn: config.enabled,
          interactive: !this.saving,
          label: '远程库 ' + config.vaultName,
          onChange: (value: boolean) => { this.changeEnabled(config, value); }
        })
      }.width('100%')
      Text(config.url).fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY)
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
      Row({ space: 10 }) {
        Button('编辑').height(36).backgroundColor(Theme.CHIP).fontColor(Theme.TEXT_PRIMARY)
          .enabled(!this.saving).onClick(() => { this.openEditor(config); })
        Button('移除').height(36).backgroundColor(Theme.CHIP).fontColor(Theme.WARN)
          .enabled(!this.saving).onClick(() => { this.confirmRemoval(config); })
      }
    }.cardStyle().alignItems(HorizontalAlign.Start)
  }

  @Builder
  vaultList() {
    Column({ space: 12 }) {
      Text('连接自己的笔记目录。账号密码保存在本机系统保险箱。')
        .fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY).lineHeight(20).width('100%')
      if (this.settingsUnreadable) {
        Text('读取远程库配置失败。若重试后仍无法读取，可以重建配置。')
          .fontSize(Theme.FS_CAPTION).fontColor(Theme.WARN).lineHeight(20)
        Row({ space: 10 }) {
          Button('重新读取').height(40).backgroundColor(Theme.CHIP).fontColor(Theme.TEXT_PRIMARY)
            .enabled(!this.saving).onClick(() => { this.loadConfigs(); })
          Button('重建配置').height(40).backgroundColor(Theme.CHIP).fontColor(Theme.WARN)
            .enabled(!this.saving).onClick(() => { this.confirmRepair(); })
        }
      } else {
        if (this.configs.length === 0) {
          Text('还没有远程库').fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY)
        }
        Button('添加远程库').height(42).backgroundColor(Theme.ACCENT_DEEP).fontColor(Theme.TEXT_PRIMARY)
          .enabled(!this.saving).onClick(() => { this.openEditor(); })
      }
      if (this.listMessage !== '') {
        Text(this.listMessage).fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_PRIMARY).lineHeight(20)
      }
    }.cardStyle().alignItems(HorizontalAlign.Start)
    ForEach(this.configs, (config: WebDavConfig) => { this.vaultCard(config); },
      (config: WebDavConfig) => WebDavSettings.connectionKey(config) + ':' + config.enabled + ':' + WebDavSettings.needsRestart(config))
  }

  @Builder
  editor() {
    Column({ space: 12 }) {
      Row({ space: 12 }) {
        Text(this.editingName === '' ? '添加远程库' : '编辑「' + this.editingName + '」')
          .fontSize(Theme.FS_BODY).fontWeight(FontWeight.Bold).fontColor(Theme.TEXT_PRIMARY)
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
        Button('返回库列表').height(36).backgroundColor(Theme.CHIP).fontColor(Theme.TEXT_PRIMARY)
          .enabled(!this.saving).onClick(() => {
            this.testing = false;
            this.closeEditor();
            this.loadConfigs();
          })
      }.width('100%')
      Text('WebDAV 目录地址').fontColor(Theme.TEXT_SECONDARY).fontSize(Theme.FS_CAPTION)
      TextInput({ placeholder: 'https://example.com/dav/我的笔记', text: $$this.url })
        .inputStyle().fontColor(Theme.TEXT_PRIMARY).placeholderColor(Theme.TEXT_TERTIARY).onChange(() => { this.edited(); })
      Text('请填写完整库目录地址。建议使用 HTTPS。').fontColor(Theme.TEXT_TERTIARY).fontSize(Theme.FS_FOOT)
      Text('库名（可选）').fontColor(Theme.TEXT_SECONDARY).fontSize(Theme.FS_CAPTION)
      TextInput({ placeholder: this.vaultLabel(), text: $$this.customName })
        .inputStyle().fontColor(Theme.TEXT_PRIMARY).placeholderColor(Theme.TEXT_TERTIARY).onChange(() => { this.edited(); })
      Text('留空时使用地址最后一层目录名。').fontColor(Theme.TEXT_TERTIARY).fontSize(Theme.FS_FOOT)
      if (this.clashName !== '') {
        Column({ space: 4 }) {
          Text('⚠ 本地已有同名笔记库「' + this.clashName + '」').fontSize(Theme.FS_CAPTION).fontWeight(FontWeight.Bold).fontColor(Theme.WARN)
          Text('同名时远程库无法打开，请给远程库填一个不同的库名。')
            .fontSize(Theme.FS_CAPTION).fontColor(Theme.WARN).lineHeight(20)
        }.width('100%').alignItems(HorizontalAlign.Start).padding(12).borderRadius(Theme.R_CONTROL)
          .backgroundColor('rgba(232,169,74,0.14)').border({ width: 1, color: 'rgba(242,198,109,0.45)' })
      }
      Text('账号').fontColor(Theme.TEXT_SECONDARY).fontSize(Theme.FS_CAPTION)
      TextInput({ placeholder: 'WebDAV 账号', text: $$this.user })
        .inputStyle().fontColor(Theme.TEXT_PRIMARY).placeholderColor(Theme.TEXT_TERTIARY).onChange(() => { this.edited(); })
      Text('密码 · 仅保存在本机系统保险箱').fontColor(Theme.TEXT_SECONDARY).fontSize(Theme.FS_CAPTION)
      TextInput({ placeholder: 'WebDAV 密码', text: $$this.pwd })
        .inputStyle().fontColor(Theme.TEXT_PRIMARY).placeholderColor(Theme.TEXT_TERTIARY)
        .type(InputType.Password).onChange(() => { this.edited(); })
    }.cardStyle().alignItems(HorizontalAlign.Start)
    Column({ space: 12 }) {
      if (!this.vip) {
        Text('WebDAV 远程库是会员功能，请先开通会员。')
          .fontSize(Theme.FS_CAPTION).fontColor(Theme.WARN).lineHeight(20)
      }
      if (this.message !== '') {
        Text(this.message).fontSize(Theme.FS_CAPTION).fontColor(this.testPassed ? Theme.SUCCESS : Theme.WARN).lineHeight(20)
      }
      if (this.loadFailed) {
        Button('重新读取凭据').onClick(() => { this.loadCredential(); })
          .backgroundColor(Theme.CHIP).fontColor(Theme.TEXT_PRIMARY)
      }
      Row({ space: 12 }) {
        Button(this.testing ? '测试中…' : '测试连接').layoutWeight(1).height(46)
          .backgroundColor(Theme.CHIP).fontColor(Theme.TEXT_PRIMARY)
          .enabled(this.vip && !this.saving && !this.testing && !this.credentialLoading && !this.loadFailed)
          .onClick(() => { this.testConnection(); })
        Button(this.credentialLoading ? '读取中…' : (this.saving ? '验证并保存…' : '保存设置')).layoutWeight(1).height(46)
          .backgroundColor(Theme.ACCENT_DEEP).fontColor(Theme.TEXT_PRIMARY)
          .enabled(this.vip && !this.saving && !this.testing && !this.credentialLoading && !this.loadFailed)
          .onClick(() => { this.save(); })
      }.width('100%')
      Text('测试会创建并清理一个临时文件。')
        .fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY)
    }.cardStyle().alignItems(HorizontalAlign.Start)
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {}.width('100%').height('100%').linearGradient({
        angle: 160,
        colors: [[Theme.PAGE_BG_START, 0], [Theme.PAGE_BG_MIDDLE, 0.55], [Theme.PAGE_BG_END, 1]]
      })
      MatrixRainBackground({ visible: this.bgVisible })
      Column({ space: 16 }) {
        Row() {
          Text('WebDAV 远程库').fontSize(Theme.FS_TITLE).fontWeight(FontWeight.Bold).fontColor(Theme.TEXT_PRIMARY)
        }.width('100%').padding({ left: 58 }).height(44)
        Scroll() {
          Column({ space: 14 }) {
            if (this.editorOpen) { this.editor(); } else { this.vaultList(); }
            Column({ space: 10 }) {
              Row() {
                Text('使用说明与风险提示').fontSize(Theme.FS_BODY).fontWeight(FontWeight.Bold).fontColor(Theme.TEXT_PRIMARY).layoutWeight(1)
                Text(this.notesOpen ? '−' : '+').fontSize(22).fontColor(Theme.TEXT_SECONDARY)
              }.width('100%').onClick(() => {
                this.getUIContext().animateTo({ duration: 240, curve: Curve.EaseInOut }, () => { this.notesOpen = !this.notesOpen; });
              })
              if (this.notesOpen) {
                ForEach(WEBDAV_NOTES, (note: string) => {
                  Text(note).fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY).lineHeight(21)
                }, (note: string) => note)
              }
            }.cardStyle().alignItems(HorizontalAlign.Start)
            Column({ space: 10 }) {
              Text('何时生效').fontSize(Theme.FS_BODY).fontWeight(FontWeight.Bold).fontColor(Theme.TEXT_PRIMARY)
              Text('在本地模式使用远程库。首次启用或修改已挂载的连接后，重启应用生效。停用和移除即时生效。')
                .fontSize(Theme.FS_CAPTION).fontColor(Theme.TEXT_SECONDARY).lineHeight(21)
            }.cardStyle().alignItems(HorizontalAlign.Start).margin({ bottom: 24 })
          }.width('100%')
        }.width('100%').layoutWeight(1).scrollBar(BarState.Off)
      }.width('100%').height('100%').padding({ left: '7%', right: '7%', top: 56 })
      BackButton({ target: 'pages/ModeSelect' })
    }.width('100%').height('100%').expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  // 整页保持不透明：透明度转场会透出系统白底（既有真机修复规则）。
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
