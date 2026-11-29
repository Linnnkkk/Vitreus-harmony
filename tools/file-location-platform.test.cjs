const {test}=require('node:test');const assert=require('node:assert/strict');const fs=require('node:fs');const vm=require('node:vm');const path=require('node:path');
const readEts = name => fs.readFileSync(path.join(__dirname, '../entry/src/main/ets', name + '.ets'), 'utf8');
const source = readEts('common/FileLocationBridge');
const mainPage = readEts('pages/LocalWeb');
const additionalPage = readEts('pages/VaultWindowPage');
const start=source.indexOf("      // Tablets behave like a PC in every mode");const end=source.indexOf('\n    } catch (error)',start);const code=source.slice(start,end);
assert.ok(start>0&&end>start,'dispatch block not found');

async function dispatch(type){
  const calls=[];class Options{}class Picker{constructor(ctx){assert.equal(ctx,context)}async select(options){calls.push(['picker',options.defaultFilePathUri])}}
  const context={startAbility:async want=>calls.push(['manager',want])};
  const sandbox={stage:'',deviceInfo:{deviceType:type},context,directoryUri:'file://test/Download/Vault/中文目录',picker:{DocumentSelectOptions:Options,DocumentViewPicker:Picker}};
  await vm.runInNewContext('(async()=>{'+code+'})()',sandbox);
  return {calls,sandbox};
}

// Phone is its own branch; tablet (pad or PC mode) and PC share one. Both open the file manager.
for(const type of ['2in1','desktop','tablet','phone'])test('file location dispatch for '+type,async()=>{
  const r=await dispatch(type);
  assert.equal(r.calls.length,1);
  assert.equal(r.calls[0][0],'manager');
  assert.equal(r.calls[0][1].bundleName,'com.huawei.hmos.filemanager');
  assert.equal(r.calls[0][1].abilityName,'MainAbility');
  assert.equal(r.calls[0][1].parameters.fileUri,r.sandbox.directoryUri);
});

test('tablets share the PC branch, not the phone branch and not the picker',()=>{
  const pc=code.indexOf("deviceInfo.deviceType === '2in1'");const phone=code.indexOf("deviceInfo.deviceType === 'phone'");
  assert.ok(pc>=0&&phone>pc);
  assert.match(code.slice(pc,phone),/deviceType === 'tablet'/);
  assert.doesNotMatch(source,/isInFreeWindowMode|isFreeformWindow/);
});

test('an unknown device type still falls back to the document picker',async()=>{
  const r=await dispatch('wearable');
  assert.equal(r.calls.length,1);assert.deepEqual(r.calls[0],['picker',r.sandbox.directoryUri]);
});

const themeSource=fs.readFileSync(path.join(__dirname,'../entry/src/main/ets/common/ObsidianThemeFolder.ets'),'utf8');
const {stripTypeScriptTypes}=require('node:module');
const themeFolderScript=vm.runInNewContext(stripTypeScriptTypes(themeSource.replace('export function','function'))+'\nthemeFolderScript');

function themeShell({local=true,actualOrigin='http://127.0.0.1:6791'}={}) {
  const opened=[],fallback=[],notices=[];
  const app={vault:{configDir:'.config'},async openWithDefaultApp(p){assert.equal(this,app);fallback.push(p)}};
  const window={app,__currentVaultId:'中文库',
    vtClip:{openSettingsFolder:(...args)=>opened.push(args)},
    require:()=>({Notice:class {constructor(message){notices.push(message)}}})};
  vm.runInNewContext(themeFolderScript('http://127.0.0.1:6791',local),{
    location:{origin:actualOrigin},window,setTimeout:fn=>fn()
  });
  return {app,opened,fallback,notices};
}

test('both settings buttons forward the active vault and the configured directories',async()=>{
  const {app,opened,fallback}=themeShell();
  await app.openWithDefaultApp('.config/themes');
  await app.openWithDefaultApp('.config/plugins');
  await app.openWithDefaultApp('Archive/plugins');
  assert.deepEqual(opened,[['.config/themes','中文库'],['.config/plugins','中文库']]);
  assert.deepEqual(fallback,['Archive/plugins']);
  assert.match(source, /openSettingsFolder\(path: string, vault: string\): void \{\s*this\.revealFileLocation\(path, vault, true\)/);
});

test('both local WebViews connect the file manager bridge and install the settings hooks', () => {
  for (const page of [mainPage, additionalPage]) {
    assert.match(page, /object: this\.clipBridge, name: 'vtClip', methodList: LOCAL_NOTE_METHODS/);
    assert.match(page, /new LocalNoteBridge\(this\.fileLocation,/);
    assert.match(page, /themeFolderScript\(VAULT_WINDOW_ORIGIN, true\)/);
    assert.match(page, /localClipboardScript\(VAULT_WINDOW_ORIGIN/);
    assert.match(page, /registerJavaScriptProxy\(this\.pdfExport, 'vtPdf', \['export'\]\)/);
    assert.match(page, /this\.pdfExport\.onPageEnd\(\)/);
    assert.match(page, /this\.clipBridge\.documentChanged\(\)/);
    assert.match(page, /\.onWindowNew\(\(event: OnWindowNewEvent\)/);
    assert.match(page, /LocalNotePopup\(\{/);
    assert.match(page, /this\.clipBridge\.requestMedia\(event\)/);
    assert.match(page, /this\.clipBridge\.requestLocation\(event\)/);
    assert.match(page, /DISABLE_NOTE_VIBRATION/);
  }
  const bridge = readEts('common/LocalNoteBridge');
  assert.match(bridge, /LOCAL_NOTE_METHODS: string\[\] = \['read', 'reveal', 'openSettingsFolder'\]/);
  assert.match(bridge, /this\.fileLocation\.reveal\(path, vault\)/);
  assert.match(bridge, /this\.fileLocation\.openSettingsFolder\(path, vault\)/);
  assert.match(additionalPage, /isVaultWindowUrl\(event\.url\)[\s\S]*?themeFolderScript\(VAULT_WINDOW_ORIGIN, true\)/);
  assert.match(additionalPage, /isVaultWindowUrl\(this\.controller\.getUrl\(\), vault\)/);
});

const windowUrlSource = readEts('common/VaultWindow');
const scopedUrl = vm.runInNewContext(stripTypeScriptTypes(windowUrlSource.slice(windowUrlSource.indexOf(
  'export function isVaultWindowUrl')).replace('export function', 'function')) + '\nisVaultWindowUrl', {
  VAULT_WINDOW_ORIGIN: 'http://127.0.0.1:6791', url: { URL },
});

function additionalWindow() {
  const opened = [];
  const notices = [];
  const scope = 'http://127.0.0.1:6791/?vtWindow=1&vault=';
  let currentUrl = scope + encodeURIComponent('工作库');
  const context = { startAbility: async want => opened.push(want.parameters.fileUri) };
  const Bridge = vm.runInNewContext(stripTypeScriptTypes(source.replace(/^import .*;\n/gm, '')
    .replace('export class', 'class')) + '\nFileLocationBridge', {
    deviceInfo: { deviceType: 'desktop' }, AppStorage: { get: () => '/vaults' },
    fileUri: { getUriFromPath: path => 'file://' + path },
    fs: { lstatSync: () => ({ isSymbolicLink: () => false }),
      statSync: path => ({ isDirectory: () => !path.endsWith('.md') }) },
    ServiceVaultApi: { status: async () => ({ availableVaults: [
      { id: '工作库', remote: false }, { id: '主窗口库', remote: false }, { id: '远程库', remote: true },
    ] }) },
  });
  const bridge = new Bridge(() => context, vault => scopedUrl(currentUrl, vault), message => notices.push(message));
  return { bridge, opened, notices, navigate: vault => { currentUrl = scope + encodeURIComponent(vault); } };
}

test('a secondary window opens file, theme and plugin folders for its own vault', async () => {
  const { bridge, opened } = additionalWindow();
  await bridge.revealFileLocation('笔记/记录.md', '工作库');
  await bridge.revealFileLocation('.obsidian/plugins', '工作库', true);
  await bridge.revealFileLocation('.obsidian/themes', '工作库', true);
  assert.deepEqual(opened, ['file:///vaults/工作库/笔记', 'file:///vaults/工作库/.obsidian/plugins',
    'file:///vaults/工作库/.obsidian/themes']);
});

test('a secondary window rejects another vault and drops a stale request on vault switch', async () => {
  const { bridge, opened, notices, navigate } = additionalWindow();
  await bridge.revealFileLocation('记录.md', '主窗口库');
  const stale = bridge.revealFileLocation('记录.md', '工作库');
  navigate('远程库');
  await stale;
  await bridge.revealFileLocation('.obsidian/plugins', '远程库', true);
  assert.deepEqual(opened, []);
  assert.match(notices[0], /第三方插件目录位于 WebDAV 服务器/);
});

test('reloading the same secondary window URL drops a pending native file action', async () => {
  const { bridge, opened } = additionalWindow();
  const pending = bridge.revealFileLocation('记录.md', '工作库');
  bridge.documentChanged();
  await pending;
  assert.deepEqual(opened, []);
  await bridge.revealFileLocation('记录.md', '工作库');
  assert.deepEqual(opened, ['file:///vaults/工作库']);
});

test('remote themes report their server location and other origins keep their shell',async()=>{
  const remote=themeShell({local:false});
  await remote.app.openWithDefaultApp('.config/themes');
  assert.deepEqual(remote.opened,[]);
  await remote.app.openWithDefaultApp('.config/plugins');
  assert.deepEqual(remote.opened,[]);
  assert.match(remote.notices[0],/主题目录位于远程服务器/);
  assert.match(remote.notices[1],/第三方插件目录位于远程服务器/);
  const untrusted=themeShell({actualOrigin:'https://example.test'});
  await untrusted.app.openWithDefaultApp('.config/themes');
  assert.deepEqual(untrusted.opened,[]);
  assert.deepEqual(untrusted.fallback,['.config/themes']);
});
