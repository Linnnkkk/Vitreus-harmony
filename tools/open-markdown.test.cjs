// 「用 Vitreus 打开」Markdown：执行生产代码（仅 SDK/磁盘/网络被替换），并核对各入口的接线。
const test=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const vm=require('node:vm');
const {stripTypeScriptTypes}=require('node:module');
const {createHash}=require('node:crypto');
const ets=path.join(__dirname,'../entry/src/main/ets');
const read=(rel)=>fs.readFileSync(path.join(ets,rel),'utf8');

function load(files,sandbox){
  for(const rel of files){
    let src=read(rel).replace(/^import .*;\n/gm,'').replace(/export (class|function|interface|type|const)/g,'$1');
    src=stripTypeScriptTypes(src);
    const names=[...src.matchAll(/^(?:class|const) (\w+)/gm)].map(m=>m[1]);
    vm.runInContext(src+';Object.assign(globalThis,{'+names.join(',')+'});',sandbox);
  }
}

// 内存文件系统：只实现 OpenMarkdown 用到的 fileIo 子集
function makeFs(){
  const files=new Map(), handles=new Map(); let nextFd=3; const state={failWrite:false};
  const api={
    OpenMode:{READ_ONLY:0,WRITE_ONLY:1,CREATE:64,TRUNC:512},
    accessSync:p=>files.has(p),
    openSync:(p,mode=0)=>{
      if(Buffer.byteLength(path.basename(p))>255) throw new Error('ENAMETOOLONG '+p);
      if(!(mode&64)&&!files.has(p)) throw new Error('ENOENT '+p);
      if((mode&64)&&!files.has(p)) files.set(p,Buffer.alloc(0));
      if(mode&512) files.set(p,Buffer.alloc(0));
      const fd=nextFd++; handles.set(fd,p); return {fd};
    },
    readSync:(fd,buf,opt)=>{
      const data=files.get(handles.get(fd)); const off=opt.offset||0;
      const n=Math.min(opt.length??buf.byteLength,buf.byteLength,Math.max(0,data.length-off));
      new Uint8Array(buf).set(data.subarray(off,off+n)); return n;
    },
    writeSync:(fd,ab,opt)=>{
      if(state.failWrite) throw new Error('disk full');
      const n=opt&&opt.length!==undefined?opt.length:ab.byteLength;
      const p=handles.get(fd); files.set(p,Buffer.concat([files.get(p),Buffer.from(ab).subarray(0,n)])); return n;
    },
    statSync:p=>{ const k=typeof p==='number'?handles.get(p):p; if(!files.has(k)) throw new Error('ENOENT '+k); return {size:files.get(k).length}; },
    renameSync:(a,b)=>{ files.set(b,files.get(a)); files.delete(a); },
    closeSync:()=>{}, unlinkSync:p=>{files.delete(p);},
  };
  return {api,files,state};
}

function openMarkdown(){
  const mem=makeFs();
  const sandbox={console,Date,Math,JSON,Error,Uint8Array,ArrayBuffer,decodeURIComponent,encodeURIComponent,
    fs:mem.api,
    util:{TextDecoder:class{constructor(e,o){this.d=new TextDecoder(e,o);}decodeToString(b){return this.d.decode(b);}}}};
  vm.createContext(sandbox);
  load(['common/OpenMarkdown.ets'],sandbox);
  return {O:sandbox.OpenMarkdown,sandbox,mem};
}
const bytes=s=>new Uint8Array(Buffer.from(s,'utf8'));
const text=b=>Buffer.from(b).toString('utf8');

test('file name comes from the last URI segment, decoded and made safe',()=>{
  const {O}=openMarkdown();
  assert.equal(O.fileNameFromUri('file://docs/storage/Users/currentUser/Download/%E6%97%A5%E8%AE%B0.md'),'日记.md');
  assert.equal(O.fileNameFromUri('file://media/Documents/a%20b.md?x=1#frag'),'a b.md');
  assert.equal(O.fileNameFromUri('file://docs/x/note.markdown'),'note.markdown');
  assert.equal(O.fileNameFromUri('file://docs/x/README'),'README.md');
  assert.equal(O.sanitizeName('a/b:c*d?.md'),'a_b_c_d_.md');
  assert.equal(O.sanitizeName('...hidden.md'),'hidden.md');
  assert.equal(O.sanitizeName('   '),'未命名.md');
  const long=O.sanitizeName('x'.repeat(300)+'.md');
  assert.ok(long.length<=120&&long.endsWith('.md'));
});

test('duplicate names get a numbered sibling, never an overwrite',()=>{
  const {O}=openMarkdown();
  assert.equal(O.candidateName('a.md',1),'a.md');
  assert.equal(O.candidateName('a.md',2),'a (2).md');
  assert.equal(O.candidateName('a.b.md',3),'a.b (3).md');
});

test('local save: new file, identical content reused, different content renamed',()=>{
  const {O,mem}=openMarkdown();
  const vault='/vaults/PARA';
  assert.equal(O.saveToLocalVault(vault,{name:'n.md',bytes:bytes('# one')}),'n.md');
  assert.equal(text(mem.files.get(vault+'/n.md')),'# one');
  // same bytes again: reuse the existing file, create nothing
  assert.equal(O.saveToLocalVault(vault,{name:'n.md',bytes:bytes('# one')}),'n.md');
  assert.equal(mem.files.size,1);
  // different bytes under the same name: sibling, original untouched
  assert.equal(O.saveToLocalVault(vault,{name:'n.md',bytes:bytes('# two')}),'n (2).md');
  assert.equal(text(mem.files.get(vault+'/n.md')),'# one');
  assert.equal(O.saveToLocalVault(vault,{name:'n.md',bytes:bytes('# three')}),'n (3).md');
  // the second variant is recognised on a later open
  assert.equal(O.saveToLocalVault(vault,{name:'n.md',bytes:bytes('# two')}),'n (2).md');
  assert.equal(mem.files.size,3);
});

test('local save keeps bytes exactly (non-ASCII, CRLF) and leaves nothing behind on failure',()=>{
  const {O,mem}=openMarkdown();
  const data=bytes('标题\r\n正文 ✓\r\n');
  O.saveToLocalVault('/v',{name:'c.md',bytes:data});
  assert.deepEqual([...mem.files.get('/v/c.md')],[...data]);
  mem.state.failWrite=true;
  assert.throws(()=>O.saveToLocalVault('/v',{name:'d.md',bytes:bytes('x')}),/disk full/);
  assert.equal(mem.files.has('/v/d.md'),false,'a half-written file must be removed');
});

test('reading respects the size limit and returns the whole file across chunks',()=>{
  const {O,mem}=openMarkdown();
  const big=Buffer.alloc(150*1024,97); mem.files.set('/in/big.md',big);
  assert.equal(O.readBytes('/in/big.md').length,150*1024);
  assert.throws(()=>O.readBytes('/in/big.md',100*1024),/文件过大/);
  assert.throws(()=>O.readIncoming(''),/没有收到/);
  const incoming=O.readIncoming('/in/big.md');
  assert.equal(incoming.name,'big.md');
});

test('long CJK and emoji filenames fit imports, collision suffixes, and PDF temporary paths',()=>{
  const {O,mem}=openMarkdown();
  const md=O.sanitizeName('界'.repeat(110)+'.markdown');
  assert.equal(O.saveToLocalVault('/v',{name:md,bytes:bytes('正文')}),md);
  assert.equal(O.saveToLocalVault('/v',{name:md,bytes:bytes('另一个版本')}),O.candidateName(md,2));
  assert.ok(md.endsWith('.markdown'));
  const pdf=O.sanitizeName('😀'.repeat(110)+'.pdf',true);
  assert.doesNotMatch(pdf,/[\uD800-\uDFFF]/u,'truncation must preserve whole emoji');
  assert.ok(pdf.endsWith('.pdf'));
  for(let attempt=1;attempt<50;attempt++){
    mem.files.set('/v/'+O.candidateName(pdf,attempt),Buffer.from('existing'));
  }
  mem.files.set('/in/emoji.pdf',Buffer.from('%PDF-1.7'));
  const saved=O.copyPdfToLocalVault('/v',{name:pdf,source:'/in/emoji.pdf'});
  assert.equal(saved,O.candidateName(pdf,50));
  assert.equal(text(mem.files.get('/v/'+saved)),'%PDF-1.7');
});

test('remote upload needs valid UTF-8',()=>{
  const {O}=openMarkdown();
  assert.equal(O.decodeText(bytes('中文 ok')),'中文 ok');
  assert.throws(()=>O.decodeText(new Uint8Array([0xff,0xfe,0x00])),/UTF-8/);
});

test('open request round-trips and rejects anything malformed or stale',()=>{
  const {O}=openMarkdown(); const now=1_000_000;
  const ok=(r)=>O.parseRequest(O.encodeRequest(r),now);
  // objects come from the vm realm: compare their JSON, not their prototypes
  assert.equal(JSON.stringify(ok({kind:'local',vault:'PARA',file:'a.md',at:now})),JSON.stringify({kind:'local',vault:'PARA',file:'a.md',at:now,act:'open',query:'',pane:'',tpl:''}));
  assert.equal(ok({kind:'webdav',vault:'PARA',file:'a.md',at:now}),undefined);
  assert.equal(ok({kind:'webdav',vault:'',file:'a.md',at:now,webDavFingerprint:'a'.repeat(64)}),undefined);
  assert.equal(ok({kind:'webdav',vault:'PARA',file:'a.md',at:now,webDavFingerprint:'a'.repeat(64)}).webDavFingerprint,'a'.repeat(64));
  const serverUrl = 'https://original.example';
  const serverRequest = ok({kind:'server',vault:'v1',file:'a.md',at:now,serverUrl});
  assert.equal(serverRequest.vault,'v1');
  assert.equal(serverRequest.serverUrl,serverUrl);
  assert.equal(ok({kind:'server',vault:'v1',file:'a.md',at:now}),undefined,'server needs a connection identity');
  assert.equal(ok({kind:'local',vault:'',file:'a.md',at:now}),undefined,'local needs a vault');
  assert.equal(ok({kind:'server',vault:'',file:'a.md',at:now,serverUrl}),undefined,'server needs a vault');
  assert.equal(ok({kind:'local',vault:'v',file:'',at:now}),undefined,'file is required');
  assert.equal(ok({kind:'other',vault:'v',file:'a.md',at:now}),undefined);
  assert.equal(ok({kind:'local',vault:'v',file:'a.md',at:now-3*60*1000}),undefined,'expired');
  assert.equal(ok({kind:'local',vault:'v',file:'a.md',at:now+3*60*1000}),undefined,'from the future');
  assert.equal(O.parseRequest('not json',now),undefined);
  assert.equal(O.parseRequest('',now),undefined);
  assert.equal(O.parseRequest(undefined,now),undefined);
  assert.equal(O.parseRequest('{"kind":"local","vault":1,"file":"a.md","at":1}',now),undefined);
});

test('the open script waits for the workspace and carries the file name as a JSON string',()=>{
  const {O}=openMarkdown();
  const script=O.openScript('a "quoted" 名字</script>.md');
  assert.match(script,/window\.OBS_ACT/);
  assert.match(script,/layoutReady/);
  assert.ok(script.includes(JSON.stringify('a "quoted" 名字</script>.md')),'file is embedded only as a JSON literal');
  // runs in a fake page: not ready twice, then ready
  let calls=[],tries=0; const timers=[];
  const win={setTimeout:(f)=>timers.push(f),console,JSON};
  Object.defineProperty(win,'OBS_ACT',{get:()=>tries>=2?(a=>calls.push(a)):undefined});
  Object.defineProperty(win,'app',{get:()=>({workspace:{layoutReady:tries>=2}})});
  const ctx=vm.createContext({window:win,setTimeout:win.setTimeout,console});
  vm.runInContext(script,ctx);
  assert.equal(calls.length,0); tries=1; timers.shift()(); assert.equal(calls.length,0);
  tries=2; timers.shift()();
  assert.equal(JSON.stringify(calls),JSON.stringify([{action:'open',file:'a "quoted" 名字</script>.md'}]));
});

// 远程库上传：用内存服务器实现 /api/fs/readFile 与 /api/fs/writeFile，执行真实的引擎代码
function remote({mismatchReadback=false,html=false,status500=false}={}){
  const files=new Map(),calls=[];
  const json=(status,obj)=>({status,body:JSON.stringify(obj),contentType:'application/json; charset=utf-8',error:''});
  const request=async(method,route,body)=>{
    calls.push(method+' '+route.split('?')[0]);
    if(html) return {status:200,body:'<html>login</html>',contentType:'text/html',error:''};
    const u=new URL(route,'http://x');
    if(method==='GET'){
      const p=u.searchParams.get('path');
      if(status500) return json(500,{error:'boom',code:'EIO'});
      return files.has(p)?{status:200,body:files.get(p),contentType:'text/plain; charset=utf-8',error:''}:json(404,{error:'nf',code:'ENOENT'});
    }
    const b=JSON.parse(body); files.set(b.path,mismatchReadback?b.content+'!':b.content); return json(200,{ok:true,mtime:1,size:b.content.length});
  };
  const sandbox={console,Date,Math,JSON,Map,Set,Error,URL,encodeURIComponent,decodeURIComponent,Uint8Array,ArrayBuffer,
    fs:{},util:{TextDecoder},AppStorage:{get:()=>undefined}};
  vm.createContext(sandbox);
  load(['common/OpenMarkdown.ets','common/CapturePathTemplate.ets','common/RemoteCapture.ets'],sandbox);
  return {engine:new sandbox.RemoteCaptureEngine({filesDir:'/x'},request),files,calls};
}

test('remote upload writes into the vault root, reuses identical content, renames different content',async()=>{
  const r=remote();
  assert.equal(await r.engine.uploadRootFile('V','n.md','# one'),'n.md');
  assert.equal(r.files.get('n.md'),'# one');
  assert.deepEqual(r.calls,['GET /api/fs/readFile','POST /api/fs/writeFile','GET /api/fs/readFile']);
  r.calls.length=0;
  assert.equal(await r.engine.uploadRootFile('V','n.md','# one'),'n.md');
  assert.deepEqual(r.calls,['GET /api/fs/readFile'],'identical content is not uploaded again');
  assert.equal(await r.engine.uploadRootFile('V','n.md','# two'),'n (2).md');
  assert.equal(r.files.get('n.md'),'# one','the existing note is never overwritten');
  assert.equal(r.files.get('n (2).md'),'# two');
});

test('remote upload fails loudly when the read-back differs, the server errors, or a login page answers',async()=>{
  await assert.rejects(()=>remote({mismatchReadback:true}).engine.uploadRootFile('V','a.md','x'),/回读不一致/);
  await assert.rejects(()=>remote({status500:true}).engine.uploadRootFile('V','a.md','x'),/HTTP 500/);
  await assert.rejects(()=>remote({html:true}).engine.uploadRootFile('V','a.md','x'),/登录网页/);
});

test('the system open-with entry, handoff and startup routing are wired',()=>{
  const manifest=read('../module.json5');
  // EntryAbility also declares viewData for vitreus:// deep links; the file-open entry is ShareAbility's.
  const viewAt=manifest.indexOf('ohos.want.action.viewData',manifest.indexOf('"name": "ShareAbility"'));
  const viewBlock=manifest.slice(viewAt,viewAt+900);
  // file-open entries use `type` (UTD/MIME) + linkFeature FileOpen; `utd` is the share-only field and is not matched by the file manager
  assert.match(viewBlock,/"type":\s*"general\.markdown"[\s\S]{0,120}"linkFeature":\s*"FileOpen"/);
  assert.match(viewBlock,/"type":\s*"text\/markdown"[\s\S]{0,120}"linkFeature":\s*"FileOpen"/);
  assert.doesNotMatch(viewBlock,/"utd"/,'must not use the share-only utd field for file open');
  assert.doesNotMatch(viewBlock,/plain-text|general\.text/,'only Markdown, not every text file');
  assert.match(read('entryability/ShareAbility.ets'),/want\.action === OpenMarkdown\.ACTION_VIEW/);
  assert.match(read('entryability/ShareAbility.ets'),/pages\/OpenMarkdownPage/);
  assert.match(fs.readFileSync(path.join(ets,'../resources/base/profile/main_pages.json'),'utf8'),/pages\/OpenMarkdownPage/);
  const entry=read('entryability/EntryAbility.ets');
  assert.match(entry,/acceptOpenRequest\(want\)/);
  const warmRoute=entry.slice(entry.indexOf('  onNewWant('),entry.indexOf('  private inOpenVault('));
  assert.match(warmRoute,/StartupPreferences\.cardOpenMode/);
  assert.match(warmRoute,/router\.pushUrl/);
  assert.doesNotMatch(warmRoute,/loadContent\(/);
  const splash=read('pages/Splash.ets');
  assert.ok(splash.indexOf("parseRequest(AppStorage.get<string>('openRequest'))")<splash.indexOf('StartupPreferences.restore(this.getUIContext'),'open request is checked before the remembered mode');
  assert.match(read('pages/NodeTest.ets'),/open\.kind === 'local'[\s\S]{0,400}webDavLocalVault/);
  assert.match(read('pages/NodeTest.ets'),/openLocal \? 'pages\/LocalWeb'/);
  assert.match(read('pages/LocalWeb.ets'),/deliverPendingOpen\(\);/);
  assert.match(read('pages/Index.ets'),/'vault=' \+ encodeURIComponent\(open\.vault\)/);
});

test('a local import routes through NodeTest even when the cached open vault matches',()=>{
  const entry=read('entryability/EntryAbility.ets');
  const method=entry.slice(entry.indexOf('  onNewWant('),entry.indexOf('  // 请求的目标就是'));
  const storage=new Map([['obsidianPageAlive',true],['privacyAccepted',true],['disclaimerAccepted',true]]);
  const context=vm.createContext({AppStorage:{get:key=>storage.get(key),setOrCreate:(key,value)=>storage.set(key,value)},
    OpenMarkdown:{PARAM:'open'},StartupPreferences:{cardOpenMode:()=> 'local'}});
  const ability=vm.runInContext(stripTypeScriptTypes(`new (class {${method}})()`),context);
  const pushed=[];
  let page='LocalWeb';
  const replaced=[];
  const router={getState:()=>({name:page}),pushUrl:async ({url})=>pushed.push(url),replaceUrl:async ({url})=>replaced.push(url)};
  Object.assign(ability,{acceptOpenRequest:()=>({kind:'local',vault:'A'}),inOpenVault:()=>true,
    windowStage:{getMainWindowSync:()=>({getUIContext:()=>({getRouter:()=>router})})}});
  ability.onNewWant({parameters:{open:'request'}},{});
  assert.deepEqual(pushed,['pages/NodeTest']);
  assert.equal(storage.has('openRequestTick'),false);
  page='NodeTest';
  storage.set('nodeForcedImportPage',true);
  storage.set('nodeComponentPickerActive',true);
  ability.onNewWant({parameters:{open:'request'}},{});
  storage.set('nodeComponentPickerActive',false);
  ability.onNewWant({parameters:{widgetForm:'card'}},{});
  assert.deepEqual(replaced,[]);
  assert.equal(storage.has('openRequestTick'),false);
  ability.onNewWant({parameters:{open:'request'}},{});
  assert.deepEqual(replaced,['pages/NodeTest']);
});

test('a pending import waits for the matching live vault instead of opening a same-named note', async()=>{
  const storage=new Map();
  const native=vm.createContext({console, URL, AppStorage:{get:key=>storage.get(key),setOrCreate:(key,value)=>storage.set(key,value)},VipService:{isVip:()=>false}});
  load(['common/OpenMarkdown.ets'],native);
  const src=read('pages/LocalWeb.ets');
  const method=src.slice(src.indexOf('  private async deliverPendingOpen('),src.indexOf('  onOpenRequestTick('));
  const page=vm.runInContext(stripTypeScriptTypes(`new (class {${method}})()`),native);
  const opened=[];
  const web=vm.createContext({location:{origin:'http://127.0.0.1:6791'},window:{
    __vaultConfig:{id:'B'},__currentVaultId:'B',app:{workspace:{layoutReady:true}},
    OBS_ACT:({file})=>opened.push(file),
  }});
  Object.assign(page,{openDocumentReady:true,deliveringOpen:'',webController:{
    runJavaScript:async script=>String(vm.runInContext(script,web)),
  }});
  const raw=native.OpenMarkdown.encodeRequest({kind:'local',vault:'A',file:'same.md',at:Date.now()});
  storage.set('openRequest',raw);
  await page.deliverPendingOpen();
  assert.deepEqual(opened,[]);
  assert.equal(storage.get('openRequest'),raw);
  web.window.__vaultConfig.id='A';
  web.window.__currentVaultId='A';
  await Promise.all([page.deliverPendingOpen(),page.deliverPendingOpen()]);
  assert.deepEqual(opened,['same.md']);
  assert.equal(storage.get('openRequest'),'');
});

test('a named WebDAV card never dispatches to a different or stale mount', async()=>{
  const storage=new Map();
  let mount='B';
  const fingerprint='a'.repeat(64);
  let mountedFingerprint='b'.repeat(64);
  const native=vm.createContext({console, URL, AppStorage:{get:key=>storage.get(key),setOrCreate:(key,value)=>storage.set(key,value)},
    VipService:{isVip:()=>true},WebDavSettings:{runtimeMatches:(_,vault,fp)=>vault===mount&&fp===mountedFingerprint}});
  load(['common/OpenMarkdown.ets'],native);
  const src=read('pages/LocalWeb.ets');
  const method=src.slice(src.indexOf('  private async deliverPendingOpen('),src.indexOf('  onOpenRequestTick('));
  const page=vm.runInContext(stripTypeScriptTypes(`new (class {${method}})()`),native);
  let deliveries=0;
  Object.assign(page,{openDocumentReady:true,deliveringOpen:'',getUIContext:()=>({getHostContext:()=>({})}),
    webController:{runJavaScript:async()=>{deliveries++;return 'true';}}});
  const raw=native.OpenMarkdown.encodeRequest({kind:'webdav',vault:'A',file:'same.md',at:Date.now(),webDavFingerprint:fingerprint});
  storage.set('openRequest',raw);
  await page.deliverPendingOpen();
  assert.equal(deliveries,0);
  assert.equal(storage.get('openRequest'),'');
  mount='A';
  storage.set('openRequest',raw);
  await page.deliverPendingOpen();
  assert.equal(deliveries,0);
  mountedFingerprint=fingerprint;
  storage.set('openRequest',raw);
  await page.deliverPendingOpen();
  assert.equal(deliveries,1);
});

test('command card keeps the selected command on same-vault taps and rejects out-of-order lists', async()=>{
  const src=read('pages/WidgetConfig.ets');
  const methods=src.slice(src.indexOf('  private async pickVault('),src.indexOf('  private shownCommands('));
  let releaseOld;
  const oldReady=new Promise(resolve=>{releaseOld=resolve;});
  const context=vm.createContext({hapticLight(){},WIDGET_NOTE:'note',WIDGET_DAILY:'daily',WIDGET_NEW:'new',WIDGET_COMMAND:'command',
    MiniWeb:{node:{},session:{readyFor:v=>v==='A'?oldReady:Promise.resolve(false)}},
    WebDavSettings:{cacheVault:v=>v},CommandCache:{load:(_,v)=>[v],at:()=>0},WidgetStore:{clock:()=>''}});
  const page=vm.runInContext(stripTypeScriptTypes(`new (class {${methods}})()`),context);
  Object.assign(page,{kind:'command',vip:true,vaultKey:'A',commandLoadSeq:0,cmd:'saved',cmdName:'Saved',missingVault:'',
    selectedVault(){return {name:this.vaultKey};},ctx(){return {filesDir:'/f'};}});
  const load=page.loadCommands;
  const pending=[];
  page.loadCommands=function(){const p=load.call(this);pending.push(p);return p;};
  await page.pickVault('A');
  assert.equal(page.cmd,'saved');
  await page.pickVault('B');
  assert.equal(page.cmd,'');
  await pending[1];
  assert.deepEqual(page.commands,['B']);
  releaseOld(false);
  await pending[0];
  assert.deepEqual(page.commands,['B']);
});

test('card editor keeps input on disk or desktop update failure and ignores late saves', async()=>{
  const src=read('pages/WidgetConfig.ets');
  const method=src.slice(src.indexOf('  private async persistConfig('),src.indexOf('  // 没有快照或快照比笔记旧。'));
  const config={kind:'note'};
  const calls=[];
  let state='write-error';
  let removed=false;
  let finish;
  const context=vm.createContext({WidgetStore:{
    get:()=>removed ? undefined : config,
    set:(_,id)=>{calls.push('write:'+id);if(state==='write-error')throw Error('disk');},
    update:(_,id,__,strict)=>{calls.push('update:'+id);assert.equal(strict,true);
      if(state==='remove-during-update')removed=true;
      if(state==='update-error' || removed)return Promise.reject(Error('desktop'));
      return new Promise(resolve=>{finish=resolve;});}
  }});
  const page=vm.runInContext(stripTypeScriptTypes(`new (class {${method}})()`),context);
  Object.assign(page,{formId:'A',runSeq:1,file:'draft.md'});
  assert.equal(await page.persistConfig('/f',config),false);
  assert.match(page.saveConfigError,/保存失败/);
  assert.deepEqual(calls,['write:A']);
  state='update-error';
  assert.equal(await page.persistConfig('/f',config),false);
  assert.match(page.saveConfigError,/已保存，桌面卡片未刷新/);
  assert.equal(page.file,'draft.md');
  state='remove-during-update';
  assert.equal(await page.persistConfig('/f',config),false);
  assert.match(page.saveConfigError,/卡片已被移除/);
  removed=false;
  state='pending';
  const pending=page.persistConfig('/f',config);
  Object.assign(page,{formId:'B',runSeq:2,file:'other.md',savingConfig:true,saveConfigError:'B error'});
  finish();
  assert.equal(await pending,false);
  assert.equal(page.savingConfig,true);
  assert.equal(page.saveConfigError,'B error');
});

test('display-card variables preserve the Markdown extension and preview the new path',()=>{
  const source=read('pages/WidgetConfig.ets');
  const methods=source.slice(source.indexOf('  private patternFull('),source.indexOf('  // 主按钮能否点击'));
  const context=vm.createContext({WidgetStore:{
    checkPattern:path=>path.endsWith('.md')?'':'bad extension',
    resolvePattern:(path,vault)=>path.replace('{{库名}}',vault).replace('{{今天}}','2026-11-18')
  }});
  const page=vm.runInContext(stripTypeScriptTypes(`new (class {${methods} selectedVault(){return {name:'工作'};}})()`),context);
  page.pattern='日记/{{库名}}.md';
  page.appendPatternVariable('{{今天}}');
  assert.equal(page.pattern,'日记/{{库名}}{{今天}}.md');
  assert.equal(page.patternHint(page.patternFull(page.pattern)),'今天 → 日记/工作2026-11-18.md');
  page.pattern='日记/';
  page.appendPatternVariable('{{今天}}');
  assert.equal(page.patternFull(),'日记/{{今天}}.md');
});

test('card editor distinguishes missing local templates from deferred target validation',()=>{
  const source=read('pages/WidgetConfig.ets');
  const method=source.slice(source.indexOf('  private templateError('),source.indexOf('  @Builder\n  templateSection()'));
  const checked=[];
  const context=vm.createContext({fs:{statSync:path=>{
    checked.push(path);
    if(path.endsWith('/missing.md'))throw Error('missing');
    return {isFile:()=>path.endsWith('/valid.md')};
  }}});
  const page=vm.runInContext(stripTypeScriptTypes(`new (class {${method}})()`),context);
  assert.equal(page.templateError('  ','',{path:'/vault',remote:false}),'');
  assert.match(page.templateError('../x','',undefined),/路径无效/);
  assert.equal(page.templateError('valid','valid.md',{path:'/vault',remote:false}),'');
  assert.match(page.templateError('missing','missing.md',{path:'/vault',remote:false}),/无法读取/);
  assert.match(page.templateError('directory','directory.md',{path:'/vault',remote:false}),/无法读取/);
  assert.equal(page.templateError('remote','remote.md',{path:'',remote:true}),'');
  assert.equal(page.templateError('current','current.md',undefined),'');
  assert.deepEqual(checked,['/vault/valid.md','/vault/missing.md','/vault/directory.md']);
});

function importPageMethods(sandbox){
  const source=read('pages/OpenMarkdownPage.ets');
  const methods=source.slice(source.indexOf('  private fail('),source.indexOf('  private openMainApp('));
  return vm.runInNewContext(stripTypeScriptTypes(`new (class {${methods}})()`),sandbox);
}

test('retry after importing a file only retries opening the saved destination',async()=>{
  let copies=0, leaves=0;
  const attempts=[];
  const date={now:()=>attempts.length ? 400000 : 100};
  const context={startAbility:async want=>{
    attempts.push(want.parameters.openRequest);
    if(attempts.length===1)throw Error('failed');
  }};
  const page=importPageMethods({Date:date,getContext:()=>context,MiniWeb:{leaveAbility:()=>{leaves++;}},
    OpenMarkdown:{saveToLocalVault:()=>{copies++;return 'imported (1).md';},encodeRequest:req=>({...req})}});
  Object.assign(page,{selected:()=>({kind:'local',label:'Vault',vault:'V',path:'/V'}),incoming:{pdf:false},phase:'choosing',runSeq:1,busy:false});
  await page.confirm();
  assert.equal(page.phase,'failed');
  assert.match(page.message,/已保存「imported \(1\).md」/);
  await page.retryOpen();
  assert.equal(copies,1);
  assert.equal(leaves,1);
  assert.deepEqual(attempts,[{kind:'local',vault:'V',file:'imported (1).md',at:100},
    {kind:'local',vault:'V',file:'imported (1).md',at:400000}]);
});

test('an uploaded Markdown request keeps its server identity and only opens on that server',async()=>{
  const original = 'https://original.example';
  let configured = original;
  const attempts = [];
  const context = { startAbility: async want => attempts.push(JSON.parse(want.parameters.openRequest)) };
  const remote = { id:'shared-id', name:'Same vault', serverUrl:original };
  let uploads = 0;
  const page = importPageMethods({ getContext:()=>context, MiniWeb:{ leaveAbility() {} },
    OpenMarkdown:{ encodeRequest:JSON.stringify }, RemoteCaptureService:{
      markdownServer:()=>configured,
      uploadMarkdown:async (_,target)=>{
        assert.equal(target,remote);
        uploads++;
        configured = 'https://replacement.example';
        return 'note.md';
      },
    },
  });
  Object.assign(page,{selected:()=>({kind:'server',label:'Same vault',vault:remote.id,remote}),
    incoming:{name:'note.md'},phase:'choosing',runSeq:1,busy:false});
  await page.confirm();
  assert.equal(page.savedRequest.serverUrl,original);
  assert.deepEqual(attempts,[]);
  assert.match(page.message,/已保存.*服务器连接已变更/);
  configured = original;
  await page.retryOpen();
  assert.equal(uploads,1);
  assert.equal(attempts.length,1);
  assert.equal(attempts[0].serverUrl,original);
  assert.equal(attempts[0].vault,remote.id);
});

test('superseded file-open completion cannot exit or unlock the new request',async()=>{
  let release, leaves=0;
  const context={startAbility:()=>new Promise(resolve=>{release=resolve;})};
  const page=importPageMethods({getContext:()=>context,MiniWeb:{leaveAbility:()=>{leaves++;}},
    OpenMarkdown:{encodeRequest:req=>req}});
  Object.assign(page,{phase:'failed',runSeq:1,busy:false,savedRequest:{kind:'local',vault:'Old',file:'old.md',at:10}});
  const pending=page.retryOpen();
  assert.equal(page.busy,true);
  Object.assign(page,{phase:'working',runSeq:2,busy:true,savedRequest:undefined});
  release();
  await pending;
  assert.equal(page.busy,true);
  assert.equal(page.phase,'working');
  assert.equal(leaves,0);
});

test('web clip settings save independent record rules and preserve the frozen legacy quick-note rules',()=>{
  const src=read('pages/CaptureSettings.ets');
  const methods=src.slice(src.indexOf('  private load():'),src.indexOf('  private edited('));
  const legacy={version:1,quickNotePath:'old.md',quickNoteHeading:'## old'};
  let rules={...legacy,clipPath:'clips/old.md',clipRecordPath:'records/old.md',clipRecordHeading:'## Archive'};
  let vip=true;
  let mismatchedField='';
  const context=vm.createContext({VipService:{isVip:()=>vip},
    StartupPreferences:{load:()=>({remember:true})},
    CapturePathSettings:{load:()=>({...rules}),save:(_,value)=>{
      rules={...value};
      if(mismatchedField) delete rules[mismatchedField];
      return true;
    }},
    QuickCapture:{resolveVault:()=>'/vault',vaultName:()=> 'Vault'}});
  load(['common/CapturePathTemplate.ets'],context);
  const page=vm.runInContext(stripTypeScriptTypes(`new (class {
    ${methods}
    getUIContext(){return {getHostContext(){return {};}};}
    loadVaultRoot(){}
    refreshPreviewVault(){this.previewVaultName='Vault';}
  })()`),context);
  page.previewAt=Date.now();
  page.load();
  assert.equal(page.clipPath,'clips/old.md');
  assert.equal(page.clipRecordPath,'records/old.md');
  assert.equal(page.clipRecordHeading,'## Archive');

  page.clipPath=' clips/new.md ';
  page.clipRecordPath=' records/{{站点}}.md ';
  page.clipRecordHeading=' ## Web clips ';
  page.save();
  const expected={...legacy,clipPath:'clips/new.md',clipRecordPath:'records/{{站点}}.md',clipRecordHeading:'## Web clips'};
  assert.deepEqual(rules,expected);
  assert.equal(page.clipRecordPath,expected.clipRecordPath);
  assert.equal(page.clipRecordHeading,expected.clipRecordHeading);
  assert.equal(page.saved,'网页剪藏规则已保存');
  assert.match(src,/this\.crumbs\(this\.clipRecordPath, '示例网页标题', '速记', false\)/);
  assert.equal(page.previewPath(page.clipRecordPath,'示例网页标题','速记',false),'records/速记.md');

  for(const [field,bad,error] of [
    ['clipPath',':bad',/剪藏路径/],
    ['clipRecordPath','../bad.md',/剪藏记录路径/],
    ['clipRecordHeading','plain text',/剪藏记录标题/]
  ]) {
    page[field]=bad;
    page.save();
    assert.match(page.error,error);
    assert.deepEqual(rules,expected);
    page[field]=expected[field];
  }
  page.clipRecordPath='prefix{{库名}}.md';
  page.previewVaultName='长'.repeat(120);
  page.save();
  assert.equal(page.error,'剪藏记录路径展开后无效');
  assert.deepEqual(rules,expected);

  page.reset();
  assert.deepEqual(rules,expected);
  assert.equal(page.clipPath,'');
  assert.equal(page.clipRecordPath,'');
  assert.equal(page.clipRecordHeading,'');
  assert.equal(page.previewPath(page.clipRecordPath,'示例网页标题','速记',false),'Inbox.md');
  vip=false;
  page.save();
  assert.deepEqual(rules,expected);
  assert.match(page.error,/会员功能/);
  vip=true;
  page.save();
  assert.deepEqual(rules,{...legacy,clipPath:'',clipRecordPath:'',clipRecordHeading:''});

  for(const field of ['clipRecordPath','clipRecordHeading']) {
    mismatchedField=field;
    page.clipRecordPath=' records/retry.md ';
    page.clipRecordHeading=' ## Retry ';
    page.save();
    assert.match(page.error,/保存后校验失败/);
    assert.equal(page.saved,'');
    assert.equal(page.clipRecordPath,' records/retry.md ');
    assert.equal(page.clipRecordHeading,' ## Retry ');
  }
});

test('new note uses the native command for the selected tab mode and when a template is unavailable',()=>{
  const {O}=openMarkdown();
  const request={kind:'current',vault:'',file:'',at:1,act:'new'};
  assert.match(O.requestScript(request),/file-explorer:new-file-in-current-tab/);
  assert.match(O.requestScript({...request,pane:'tab'}),/"file-explorer:new-file"/);
  const calls=[];
  const app={workspace:{layoutReady:true},plugins:{plugins:{}},vault:{getAbstractFileByPath:()=>undefined},
    commands:{executeCommandById:id=>calls.push(id)}};
  vm.runInNewContext(O.requestScript({...request,tpl:'missing.md'},true),{window:{app,OBS_ACT(){}},console});
  assert.deepEqual(calls,['file-explorer:new-file-in-current-tab']);
});

test('card execution enforces membership again at Obsidian dispatch',()=>{
  const {O}=openMarkdown();
  const local={kind:'local',vault:'vault',file:'a.md',at:1};
  assert.match(O.requestScript({...local,act:'open'}),/OBS_ACT/);
  assert.equal(O.requestScript({...local,kind:'webdav',act:'open'},false),'');
  assert.match(O.requestScript({...local,kind:'webdav',act:'open'},true),/OBS_ACT/);
  assert.equal(O.requestScript({...local,act:'command',query:'daily-notes'},false),'');
  assert.match(O.requestScript({...local,act:'command',query:'daily-notes'},true),/executeCommandById/);
  for (const act of ['daily','new','unique']) {
    assert.doesNotMatch(O.requestScript({...local,act,tpl:'Templates/secret.md'},false),/create_new_note_from_template|Templates\/secret/);
    assert.match(O.requestScript({...local,act,tpl:'Templates/secret.md'},true),/create_new_note_from_template/);
  }
  for (const file of ['pages/LocalWeb.ets','pages/Index.ets']) {
    assert.match(read(file),/OpenMarkdown\.requestScript\(request, VipService\.isVip\(\)\)/);
  }
  assert.match(read('entryability/EntryAbility.ets'),/incoming\?\.act === 'open' \? incoming : undefined\) : this\.widgetRequest\(want\)/);
});

test('all display cards require membership and basic daily cards remain free',()=>{
  const src=read('common/WidgetStore.ets');
  const method=src.slice(src.indexOf('  static requestFor('),src.indexOf('  // ── 卡片显示数据'));
  const context=vm.createContext({WIDGET_NOTE:'note',WIDGET_COMMAND:'command',WIDGET_DAILY:'daily',WIDGET_NEW:'new',WIDGET_SEARCH:'search',WebDavSettings:{validFingerprint:fp=>/^[0-9a-f]{64}$/.test(fp)}});
  const store=vm.runInContext(stripTypeScriptTypes(`(class WidgetStore {${method}})`),context);
  const card={kind:'note',vault:'V',file:'today.md',pattern:'',remote:false};
  assert.equal(store.requestFor(card,1,false),undefined);
  assert.equal(store.requestFor({...card,pattern:'{{今天}}.md'},1,false),undefined);
  assert.equal(store.requestFor({...card,remote:true},1,false),undefined);
  assert.equal(store.requestFor({...card,remote:true},1,true),undefined,'legacy remote card requires explicit rebind');
  const fp='a'.repeat(64);
  assert.equal(store.requestFor({...card,remote:true,webDavFingerprint:fp},1,true).webDavFingerprint,fp);
  assert.equal(store.requestFor({...card,pattern:'{{今天}}.md'},1,true).file,'today.md');
  assert.equal(store.requestFor({...card,kind:'daily',template:'template.md'},1,false).tpl,'');
});

test('membership changes update configured command cards without adding work to normal note refreshes',()=>{
  const src=read('common/WidgetStore.ets');
  const method=src.slice(src.indexOf('  static refreshNotes('),src.lastIndexOf('\n}'));
  const cards={note:{kind:'note',file:'x.md'},cmd:{kind:'command',cmd:'daily-notes'},empty:{kind:'command',cmd:''}};
  const updates=[];
  const context=vm.createContext({cards,updates,WIDGET_NOTE:'note',WIDGET_COMMAND:'command', WIDGET_QUICK:'quick'});
  const store=vm.runInContext(stripTypeScriptTypes(`(class WidgetStore {${method}
    static loadAll(){return cards;} static normalize(c){return c;} static update(_,id){updates.push(id);}})`),context);
  store.refreshNotes('/f');
  assert.deepEqual(updates.splice(0),['note']);
  store.refreshNotes('/f',true);
  assert.deepEqual(updates,['note','cmd']);
  assert.match(read('entryability/EntryAbility.ets'),/this\.lastWidgetVip = vip;\s*try \{ WidgetStore\.refreshNotes\(this\.context\.filesDir, true\)/);
});

test('WebDAV variable text refresh uses one GET and preserves known existence on failures', async()=>{
  const {api,files}=makeFs();
  api.mkdirSync=p=>files.set(p,Buffer.alloc(0));
  api.readTextSync=p=>{if(!files.has(p)) throw new Error('missing');return text(files.get(p));};
  const calls=[];
  let status=404;
  let waitForResponse;
  files.set('/f/webdav-settings.json',Buffer.from(JSON.stringify({enabled:true,vaultName:'W',url:'https://dav.test',credentialId:'id'})));
  const context=vm.createContext({fs:api,ArrayBuffer,Uint8Array,hilog:{info(){}},WebDavCredentialStore:{load:async()=>({user:'user',pwd:'secret'})},
    util:{TextEncoder:class{encodeInto(s){return bytes(s);}},Base64Helper:class{encodeToStringSync(b){return Buffer.from(b).toString('base64');}}},
    http:{RequestMethod:{GET:'GET',HEAD:'HEAD'},HttpDataType:{ARRAY_BUFFER:'arraybuffer'},createHttp:()=>({
      async request(url,opts){calls.push([url,opts.method,opts.header['If-None-Match']]);if(waitForResponse) await waitForResponse; if(status===0) throw new Error('offline');
        return {responseCode:status,result:bytes('content').buffer,header:{etag:'"v1"'}};},destroy(){}})},
    cryptoFramework:{createMd(name){const digest=createHash(name);return {updateSync({data}){digest.update(data);},digestSync(){return {data:digest.digest()};}};}},
    WIDGET_NOTE:'note'});
  load(['common/WebDavSettings.ets','common/RemoteText.ets'],context);
  const folder='深目录'.repeat(30)+'/';
  assert.notEqual(context.RemoteText.bodyPath('/f','W',folder+'2026-11-18.md'),
    context.RemoteText.bodyPath('/f','W',folder+'2026-11-19.md'));
  const src=read('common/WidgetStore.ets');
  const update=src.slice(src.indexOf('  static update('),src.indexOf('  // 带变量的卡片每天换一篇'));
  const updateText=src.slice(src.indexOf('  private static updateText('),src.indexOf('  private static updateNow('));
  vm.runInContext(stripTypeScriptTypes(`class WidgetStore {${update}${updateText} static scheduleMidnight(){} static pruneDaily(){}
    static connectionMatches(dir,c){return WebDavSettings.matches(dir,c.vault,c.webDavFingerprint);}
     static vipActive(){return true;} static isTextCard(c){return c.text;} static updateNow(){return Promise.resolve();}}`),context);
  const store=vm.runInContext('WidgetStore',context);
  const A=context.WebDavSettings.findFromDir('/f','W');
  const fpA=context.WebDavSettings.fingerprint(A);
  const vaultA=context.WebDavSettings.cacheVault('W',fpA);
  const cfg={kind:'note',pattern:'daily/{{今天}}.md',remote:true,text:true,vault:'W',file:'daily/a.md',webDavFingerprint:fpA};
  const refresh=()=>store.update('/f','id',cfg);
  const exists=()=>context.RemoteText.existsCached('/f',vaultA,cfg.file);
  await refresh(); assert.equal(exists(),false);
  status=0; await refresh(); assert.equal(exists(),false);
  status=200; await refresh(); assert.equal(exists(),true);
  status=304; await refresh(); assert.equal(exists(),true); assert.equal(calls[3][2],'"v1"');
  status=401; await refresh(); assert.equal(exists(),true);
  cfg.text=false; status=404; await refresh(); assert.equal(exists(),false);
  assert.deepEqual(calls.map(c=>c[1]),['GET','GET','GET','GET','GET','HEAD']);
  const B={...A,url:'https://dav-b.test/same'};
  const fpB=context.WebDavSettings.fingerprint(B);
  assert.notEqual(fpB,fpA);
  assert.notEqual(context.WebDavSettings.fingerprint({...A,credentialId:'new'}),fpA);
  const vaultB=context.WebDavSettings.cacheVault('W',fpB);
  files.set('/f/webdav-settings.json',Buffer.from(JSON.stringify(B)));
  cfg.text=true;
  await refresh();
  assert.equal(calls.length,6,'an old card never fetches from the new same-named connection');
  assert.equal(context.RemoteText.existsCached('/f',vaultB,cfg.file),undefined);
  cfg.webDavFingerprint=fpB;
  status=200;
  await refresh();
  assert.deepEqual(calls[6],['https://dav-b.test/same/daily/a.md','GET',undefined],
    'a rebound card neither reads the prior body nor reuses its ETag');
  const keyB=context.WebDavSettings.connectionKey(B);
  let activeKey=keyB;
  context.AppStorage={get:k=>k==='webDavRuntimeStarted'?true:activeKey};
  assert.equal(context.WebDavSettings.runtimeMatches('/f','W',fpB),true);
  activeKey=context.WebDavSettings.connectionKey(A);
  assert.equal(context.WebDavSettings.runtimeMatches('/f','W',fpB),false,'saved B plus mounted A cannot authorize browser work');
  let response;
  waitForResponse=new Promise(resolve=>{response=resolve;});
  const lateFile='daily/late.md';
  const late=context.RemoteText.fetch('/f','W',lateFile,true,fpB);
  while (calls.length<8) { await new Promise(resolve=>setImmediate(resolve)); }
  files.set('/f/webdav-settings.json',Buffer.from(JSON.stringify(A)));
  response();
  assert.equal(await late,'error');
  assert.equal(files.has(context.RemoteText.bodyPath('/f',vaultB,lateFile)),false);
  assert.equal(context.RemoteText.existsCached('/f',vaultB,lateFile),undefined);

});

const pdfBytes=(n)=>{ const b=Buffer.alloc(n,0x61); Buffer.from('%PDF-1.7\n').copy(b); return b; };

test('PDF is recognised by extension or by its %PDF- header, Markdown never is',()=>{
  const {O,mem}=openMarkdown();
  assert.equal(O.isPdfUri('file://docs/x/%E6%8A%A5%E5%91%8A.PDF'),true);
  assert.equal(O.isPdfUri('file://docs/x/note.md'),false);
  assert.equal(O.isPdfUri('file://docs/x/note.markdown'),false);
  mem.files.set('/in/noext',pdfBytes(100)); assert.equal(O.isPdfUri('/in/noext'),true);
  mem.files.set('/in/plain',Buffer.from('hello world')); assert.equal(O.isPdfUri('/in/plain'),false);
  assert.equal(O.isPdfUri('/in/missing'),false);
  assert.equal(O.sanitizeName('a/b.pdf',true),'a_b.pdf');
  assert.equal(O.sanitizeName('scan',true),'scan.pdf');
  assert.equal(O.sanitizeName('   ',true),'未命名.pdf');
  assert.equal(O.sanitizeName('a.pdf'),'a.pdf.md','the Markdown path is unchanged');
});

test('a PDF is not read into memory when it arrives',()=>{
  const {O,mem}=openMarkdown();
  mem.files.set('/in/Big Report.pdf',pdfBytes(200*1024));
  const incoming=O.readIncoming('/in/Big%20Report.pdf');
  assert.equal(incoming.pdf,true);
  assert.equal(incoming.name,'Big Report.pdf');
  assert.equal(incoming.bytes.length,0);
  assert.equal(incoming.source,'/in/Big%20Report.pdf');
});

test('PDF copy streams all bytes, reuses identical files, renames different ones, never overwrites',()=>{
  const {O,mem}=openMarkdown();
  const a=pdfBytes(150*1024+17); mem.files.set('/in/a.pdf',a);
  const inc={name:'a.pdf',bytes:new Uint8Array(0),pdf:true,source:'/in/a.pdf'};
  assert.equal(O.copyPdfToLocalVault('/v',inc),'a.pdf');
  assert.deepEqual([...mem.files.get('/v/a.pdf')],[...a]);
  assert.equal([...mem.files.keys()].some(k=>k.endsWith('.part')),false,'no temp file left');
  assert.equal(O.copyPdfToLocalVault('/v',inc),'a.pdf','identical content is reused');
  const b=pdfBytes(150*1024+17); b[5000]=0x62; mem.files.set('/in/a2.pdf',b);
  const inc2={name:'a.pdf',bytes:new Uint8Array(0),pdf:true,source:'/in/a2.pdf'};
  assert.equal(O.copyPdfToLocalVault('/v',inc2),'a (2).pdf');
  assert.deepEqual([...mem.files.get('/v/a.pdf')],[...a],'original untouched');
  assert.equal(O.copyPdfToLocalVault('/v',inc2),'a (2).pdf','the second variant is recognised later');
});

test('PDF copy cleans up on failure and refuses oversized files',()=>{
  const {O,mem}=openMarkdown();
  mem.files.set('/in/c.pdf',pdfBytes(1000));
  const inc={name:'c.pdf',bytes:new Uint8Array(0),pdf:true,source:'/in/c.pdf'};
  mem.state.failWrite=true;
  assert.throws(()=>O.copyPdfToLocalVault('/v',inc),/disk full/);
  assert.equal([...mem.files.keys()].some(k=>k.startsWith('/v/')),false,'a half-written file must be removed');
  mem.state.failWrite=false;
  mem.files.set('/in/huge.pdf',{length:600*1024*1024,subarray:()=>Buffer.alloc(0)});
  const huge={name:'huge.pdf',bytes:new Uint8Array(0),pdf:true,source:'/in/huge.pdf'};
  assert.throws(()=>O.copyPdfToLocalVault('/v',huge),/过大/);
});

test('the system open-with list also offers Vitreus for PDF, and PDFs only go to local vaults',()=>{
  const manifest=read('../module.json5');
  assert.match(manifest,/"type": "com\.adobe\.pdf"/);
  assert.match(manifest,/"type": "application\/pdf"/);
  const page=read('pages/OpenMarkdownPage.ets');
  assert.match(page,/copyPdfToLocalVault/);
  assert.match(page,/pdfOnlyLocal \? \[\] : await RemoteCaptureService\.listMarkdownTargets\(context\)/);
});
