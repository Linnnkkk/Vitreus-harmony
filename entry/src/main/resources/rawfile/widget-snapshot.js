// 桌面「查看笔记」卡片的画面（Vitreus 1.5.x）：让 Obsidian 自己把笔记画出来，截成图片给卡片显示。
// 画面完全是 Obsidian（主题、dataview/tasks、Bases、各插件自己的视图）渲染的，我们不做任何转换。
// 只在用户主动触发时运行（卡片配置保存、卡片上 ↻、小窗里改了内容），从不在后台反复截。
// 用法：__vtSnap.shootOne(文件, 宽度) → 轮询 window.__vtShotOne 取结果；__vtSnap.tile(键, 时间, 序号) 取图片。
// 截图办法：把渲染好的节点连同计算后的样式（含 ::before/::after、表单值、图片）复制进 SVG foreignObject，
// 由浏览器自己画到 canvas 上——同一个浏览器按同样的样式画，不是我们自己排版。
(function(){
if(window.__vtSnap&&window.__vtSnap.v===4)return;
// 截全：最高 12000 CSS 像素（只在用户点开小窗或 ↻ 时截，不在后台反复截）
var MAX_H=12000,TILE_H=480,DPR=3;
var S=window.__vtSnap={v:4,tiles:{}};
function sleep(ms){return new Promise(function(r){setTimeout(r,ms);});}
function clean(t){return (t||'').replace(/ /g,' ').replace(/[ \t]+/g,' ').trim();}
// 还在建索引：Obsidian 的元数据缓存（Bases、反链等依赖它；WebDAV 库在新实例里要先把文件读一遍），或插件自己的索引
function pluginsBusy(){var mc=app.metadataCache;if(mc&&(mc.initialized===false||mc.inProgressTaskCount>0))return true;var ps=app.plugins.plugins;for(var id in ps){var p=ps[id];if(p&&p.index&&p.index.initialized===false)return true;}return false;}
async function stableIn(box){var last='',stable=0,t0=Date.now();
  while(pluginsBusy()&&Date.now()-t0<20000)await sleep(100);t0=Date.now();
  while(Date.now()-t0<10000){await sleep(100);var h=box.innerHTML;stable=(h===last&&!/Loading/.test(box.textContent))?stable+1:0;last=h;if(stable>=5)return;}}
// 看不见的宿主：opacity 0（不能用 visibility:hidden，会影响取字），固定宽度，放在最底层，不挡点击。
// 主 App 里也绝不碰用户的工作区：笔记用 MarkdownRenderer 画，别的格式用自己建的独立标签页。
function makeHost(W){var host=document.createElement('div');
  host.style.cssText='position:fixed;left:0;top:0;width:'+W+'px;height:'+(MAX_H+400)+'px;opacity:0;z-index:-1;pointer-events:none;overflow:hidden;';
  document.body.appendChild(host);return host;}

// ── 渲染 ──
// Markdown：阅读视图同样的结构与样式类，不受阅读视图虚拟滚动影响（长笔记一次画全）
async function renderNote(f,W,learn){
  var t0=Date.now();while(pluginsBusy()&&Date.now()-t0<20000)await sleep(100);
  var text=await app.vault.cachedRead(f);var fc=app.metadataCache.getFileCache(f);
  if(fc&&fc.frontmatterPosition)text=text.slice(fc.frontmatterPosition.end.offset).replace(/^\r?\n/,'');
  var host=makeHost(W);
  // 和阅读视图一样带上笔记标题（卡片不再单独占一行显示标题，画面更大）
  var wrap=document.createElement('div');wrap.className='markdown-reading-view';wrap.style.cssText='width:'+W+'px;';
  var view=document.createElement('div');view.className='markdown-preview-view markdown-rendered node-insert-event';
  view.style.cssText='width:'+W+'px;height:auto;overflow:visible;padding:8px 12px 14px;';
  var title=document.createElement('div');title.className='inline-title';title.textContent=f.basename;
  title.style.cssText='margin:0 0 6px;';
  var el=document.createElement('div');
  view.appendChild(title);view.appendChild(el);wrap.appendChild(view);host.appendChild(wrap);
  var C=require('obsidian');var comp=new C.Component();comp.load();
  window.__vtLearn=learn;
  try{await C.MarkdownRenderer.render(app,text,el,f.path,comp);}finally{if(window.__vtLearn===learn)window.__vtLearn=null;}
  await stableIn(el);
  return {el:view,done:function(){comp.unload();host.remove();}};
}
// 其他格式（canvas、Bases、PDF、插件注册的后缀）：用它自己的视图
async function renderView(f,W){
  var vr=app.viewRegistry;if(vr&&vr.getTypeByExtension&&!vr.getTypeByExtension(f.extension))return {noview:true};
  var host=makeHost(W);var L=require('obsidian').WorkspaceLeaf;
  var leaf=new L(app);leaf.containerEl.style.cssText='width:'+W+'px;height:'+MAX_H+'px;';host.appendChild(leaf.containerEl);
  var done=function(){try{leaf.detach();}catch(e){}host.remove();};
  try{
    await leaf.openFile(f,{active:false});
    var box=null,t0=Date.now();
    while(Date.now()-t0<5000){var v=leaf.view;box=v&&(v.contentEl||v.containerEl);if(box&&clean(box.textContent))break;await sleep(100);}
    if(!box){done();return {error:'无法打开这个文件'};}
    await stableIn(box);
    return {el:box,done:done};
  }catch(e){done();throw e;}
}
function isCore(ext){return ['canvas','base','pdf','png','jpg','jpeg','gif','webp','svg','bmp','avif','mp3','wav','m4a','ogg','flac','webm','mp4','mov','mkv','3gp'].indexOf(ext)>=0;}

// ── 截图 ──
function cssText(cs){var t='';for(var i=0;i<cs.length;i++){var p=cs[i];t+=p+':'+cs.getPropertyValue(p)+';';}return t;}
function pseudo(src,which){
  var cs=getComputedStyle(src,which),c=cs.content;
  if(!c||c==='none'||c==='normal')return null;
  var span=document.createElement('span');span.setAttribute('style',cssText(cs));
  var m=/^"(.*)"$/.exec(c);if(m)span.textContent=m[1].replace(/\\"/g,'"');
  return span;
}
// 复制节点：内联计算后的样式、伪元素、表单当前值；图片换成 data URL；canvas 换成图片
async function cloneStyled(src){
  var dst=src.cloneNode(true);var jobs=[];
  (function walk(a,b){
    if(a.nodeType!==1)return;
    b.setAttribute('style',cssText(getComputedStyle(a)));
    var tag=a.tagName;
    if(tag==='INPUT'){if(a.type==='checkbox'||a.type==='radio'){if(a.checked)b.setAttribute('checked','');else b.removeAttribute('checked');}else b.setAttribute('value',a.value);}
    else if(tag==='TEXTAREA')b.textContent=a.value;
    else if(tag==='SELECT'){Array.prototype.forEach.call(b.options,function(o,i){if(i===a.selectedIndex)o.setAttribute('selected','');});}
    else if(tag==='CANVAS'){try{var img=document.createElement('img');img.src=a.toDataURL();img.setAttribute('style',b.getAttribute('style'));b.replaceWith(img);return;}catch(e){}}
    else if(tag==='IMG'&&a.currentSrc&&!/^data:/.test(a.currentSrc)){jobs.push(toDataUrl(a.currentSrc).then(function(u){if(u)b.setAttribute('src',u);else b.removeAttribute('src');}));b.removeAttribute('srcset');}
    var ac=a.childNodes,bc=b.childNodes;for(var i=0;i<ac.length;i++)walk(ac[i],bc[i]);
    var be=pseudo(a,'::before'),af=pseudo(a,'::after');if(be)b.insertBefore(be,b.firstChild);if(af)b.appendChild(af);
  })(src,dst);
  await Promise.all(jobs);
  return dst;
}
async function toDataUrl(url){
  try{var r=await fetch(url);if(!r.ok)return '';var bl=await r.blob();
    return await new Promise(function(res){var fr=new FileReader();fr.onload=function(){res(String(fr.result));};fr.onerror=function(){res('');};fr.readAsDataURL(bl);});}
  catch(e){return '';}
}
function background(el){for(var n=el;n&&n.nodeType===1;n=n.parentElement){var c=getComputedStyle(n).backgroundColor;if(c&&c!=='transparent'&&!/rgba\(.*,\s*0\)$/.test(c))return c;}
  return getComputedStyle(document.body).backgroundColor||'#fff';}
// 截取范围：笔记从顶上画到 scrollHeight；视图（常常铺满整个标签页，内容可能在中间，如白板）
// 取所有带字/图的元素的上下边界，跳过工具按钮之类的界面控件
var CONTROL='button,[role=button],.clickable-icon,[aria-label]:not(a):not(.internal-link)';
function contentBox(el,isNote){
  if(isNote)return {y0:0,h:Math.max(60,Math.min(MAX_H,Math.ceil(el.scrollHeight)))};
  var eb=el.getBoundingClientRect(),top=eb.top,y0=Infinity,y1=0;
  function add(r){if(r.width<1||r.height<1)return;y0=Math.min(y0,r.top-top);y1=Math.max(y1,r.bottom-top);}
  // 文字：逐个文字节点取范围
  var w=document.createTreeWalker(el,NodeFilter.SHOW_TEXT,null),n;
  while((n=w.nextNode())){if(!clean(n.nodeValue))continue;var pe=n.parentElement;if(!pe||pe.closest(CONTROL))continue;
    var rg=document.createRange();rg.selectNodeContents(n);add(rg.getBoundingClientRect());}
  // 图片、复选框等；铺满大半个视图的（背景网格、连线图层）不算内容
  Array.prototype.forEach.call(el.querySelectorAll('img,canvas,video,input[type=checkbox]'),function(m){
    if(m.closest(CONTROL))return;var r=m.getBoundingClientRect();if(r.height>eb.height*0.5)return;add(r);});
  if(y0===Infinity)return {y0:0,h:200};
  y0=Math.max(0,Math.floor(y0-24));
  return {y0:y0,h:Math.max(60,Math.min(MAX_H,Math.ceil(y1+40-y0)))};
}
async function shoot(el,W,isNote){
  var box=contentBox(el,isNote),H=box.h,Y0=box.y0,FH=Y0+H;
  var clone=await cloneStyled(el);
  clone.style.width=W+'px';clone.style.height=FH+'px';clone.style.overflow='hidden';clone.style.margin='0';
  clone.style.position='static';clone.style.opacity='1';
  var xml=new XMLSerializer().serializeToString(clone);
  var svg='<svg xmlns="http://www.w3.org/2000/svg" width="'+W+'" height="'+FH+'"><foreignObject x="0" y="0" width="'+W+'" height="'+FH+'">'+xml+'</foreignObject></svg>';
  var img=new Image();img.src='data:image/svg+xml;charset=utf-8,'+encodeURIComponent(svg);await img.decode();
  var bg=background(el),tiles=[],ths=[];
  for(var y=0;y<H;y+=TILE_H){var th=Math.min(TILE_H,H-y);
    var cv=document.createElement('canvas');cv.width=Math.round(W*DPR);cv.height=Math.round(th*DPR);
    var g=cv.getContext('2d');g.scale(DPR,DPR);g.fillStyle=bg;g.fillRect(0,0,W,th);
    g.drawImage(img,0,Y0+y,W,th,0,0,W,th);
    var url=cv.toDataURL('image/webp',0.92);if(url.indexOf('data:image/webp')!==0)url=cv.toDataURL('image/png');
    tiles.push(url);ths.push(th);}
  return {w:W,h:H,th:ths,tiles:tiles,bg:bg};
}

// 截一篇：返回 {ok, p, w, h, th, n, type, plugins, at} / {ok:false, error}；图片放在 S.tiles[key]
// 卡片分浅色、深色两套画面（跟着手机的深浅模式自动切换）：截之前临时把 Obsidian 换成对应主题，截完换回。
// 隐藏实例里换主题不会写进配置（服务端丢弃 .obsidian 写入）。theme：'light' | 'dark' | ''（不换）
async function withTheme(theme,fn){
  var isDark=document.body.classList.contains('theme-dark');
  if(theme===''||(theme==='dark')===isDark)return await fn();
  var cfg=app.vault.getConfig('theme')||'system';
  app.changeTheme(theme==='dark'?'obsidian':'moonstone');await sleep(150);
  try{return await fn();}finally{app.changeTheme(cfg);}
}
async function capture(path,W,theme){
  theme=theme||'';
  var f=app.vault.getAbstractFileByPath(path);
  if(!f||!f.extension)return {ok:false,error:'missing'};
  return await withTheme(theme,function(){return captureNow(f,path,W,theme);});
}
async function captureNow(f,path,W,theme){
  var isNote=f.extension==='md',learn=new Set(),r;
  try{
    r=isNote?await renderNote(f,W,learn):await renderView(f,W);
    if(r.noview)return {ok:false,error:'noview',plugins:null};
    if(r.error)return {ok:false,error:r.error};
    try{
      var s=await shoot(r.el,W,isNote);
      var reg=window.__vtRenderReg,owners=reg&&reg.exts&&reg.exts[f.extension];
      var plugins=isNote?Array.from(learn):(owners&&owners.length?owners.slice():(isCore(f.extension)?[]:null));
      var at=Date.now(),key=path+'|'+W+'|'+theme;
      S.tiles[key]={at:at,data:s.tiles.map(function(u){return u.slice(u.indexOf(',')+1);}),type:s.tiles.length&&s.tiles[0].indexOf('image/webp')>0?'webp':'png'};
      return {ok:true,p:path,w:W,theme:theme,dark:document.body.classList.contains('theme-dark'),h:s.h,th:s.th,n:s.tiles.length,type:S.tiles[key].type,plugins:plugins,at:at};
    }finally{r.done();}
  }catch(e){return {ok:false,error:String(e&&e.message||e)};}
}
S.capture=capture;
// 取一张图（base64，不带前缀）；at 不对说明已经被新的截图替换
S.tile=function(key,at,i){var t=S.tiles[key];return t&&t.at===at&&t.data[i]?t.data[i]:'';};
S.drop=function(key,at){var t=S.tiles[key];if(t&&t.at===at)delete S.tiles[key];};
// 隐藏实例：截一篇，结果写到 window.__vtShotOne（runJavaScript 不等 Promise，由 App 轮询）
// 一个元素截成一张图（不分段，太高就缩小；卡片原生绘制里的图形块用，没有拼接缝）
// 整个视图里有东西的范围：所有看得见的元素（含按钮、输入框），铺满大半个视图的背景层不算
function viewBox(el){var eb=el.getBoundingClientRect(),top=eb.top,y0=Infinity,y1=0;
  var all=el.querySelectorAll('*');for(var i=0;i<all.length;i++){var e=all[i];var r=e.getBoundingClientRect();
    if(r.width<2||r.height<2||r.height>eb.height*0.8)continue;
    var cs=getComputedStyle(e);if(cs.visibility==='hidden'||cs.opacity==='0')continue;
    if(e.children.length&&!(e.textContent||'').trim()&&cs.backgroundColor==='rgba(0, 0, 0, 0)'&&cs.borderTopWidth==='0px')continue;
    y0=Math.min(y0,r.top-top);y1=Math.max(y1,r.bottom-top);}
  if(y0===Infinity)return {y0:0,h:Math.max(60,eb.height)};
  y0=Math.max(0,Math.floor(y0-12));return {y0:y0,h:Math.max(60,Math.min(MAX_H,Math.ceil(y1+16-y0)))};}
S.shootEl=async function(el,maxPx,crop){var r=el.getBoundingClientRect();
  // 单张图片/画布：直接画（不走整页复制，照片多的笔记快很多）
  var only=el.matches('img,canvas')?el:null;
  if(!only){var ims=el.querySelectorAll('img,canvas');if(ims.length===1&&!(el.textContent||'').trim())only=ims[0];}
  if(only){
    if(only.tagName==='IMG'&&!only.complete){await new Promise(function(res){only.onload=only.onerror=res;setTimeout(res,4000);});}
    var nw=only.naturalWidth||only.width,nh=only.naturalHeight||only.height;
    if(nw>0&&nh>0){var lim=maxPx||1500;var k=Math.min(1,lim/Math.max(nw,nh));
      var c1=document.createElement('canvas');c1.width=Math.max(1,Math.round(nw*k));c1.height=Math.max(1,Math.round(nh*k));
      try{c1.getContext('2d').drawImage(only,0,0,c1.width,c1.height);
        var u1=c1.toDataURL('image/webp',0.85);var t1='webp';if(u1.indexOf('data:image/webp')!==0){u1=c1.toDataURL('image/png');t1='png';}
        return {w:Math.round(r.width)||nw,h:Math.round(r.width?r.width*nh/nw:nh),type:t1,b64:u1.slice(u1.indexOf(',')+1)};}catch(e){}}
  }
  var W=Math.max(40,Math.ceil(r.width)),H=Math.max(20,Math.ceil(Math.max(r.height,el.scrollHeight||0)));if(H>MAX_H)H=MAX_H;
  // 整个视图：只要有内容的那一段（去掉下面的空白）
  var Y0=0;if(crop){var cb=viewBox(el);Y0=cb.y0;H=Math.min(H-Y0,cb.h);if(H<20)H=20;}
  var FH=Y0+H;
  var clone=await cloneStyled(el);
  clone.style.width=W+'px';clone.style.height=FH+'px';clone.style.overflow='hidden';clone.style.margin='0';
  clone.style.position='static';clone.style.opacity='1';clone.style.transform='none';
  var xml=new XMLSerializer().serializeToString(clone);
  var svg='<svg xmlns="http://www.w3.org/2000/svg" width="'+W+'" height="'+FH+'"><foreignObject x="0" y="0" width="'+W+'" height="'+FH+'">'+xml+'</foreignObject></svg>';
  var img=new Image();img.src='data:image/svg+xml;charset=utf-8,'+encodeURIComponent(svg);await img.decode();
  var sc=Math.min(DPR,(maxPx||1500)/H,1200/W);
  var cv=document.createElement('canvas');cv.width=Math.max(1,Math.round(W*sc));cv.height=Math.max(1,Math.round(H*sc));
  var g=cv.getContext('2d');g.scale(sc,sc);g.fillStyle=background(el);g.fillRect(0,0,W,H);g.drawImage(img,0,Y0,W,H,0,0,W,H);
  var url=cv.toDataURL('image/webp',0.9);var type='webp';if(url.indexOf('data:image/webp')!==0){url=cv.toDataURL('image/png');type='png';}
  return {w:W,h:H,type:type,b64:url.slice(url.indexOf(',')+1)};};

S.shootOne=function(path,W,theme){window.__vtShotOne='';capture(path,W,theme).then(function(r){window.__vtShotOne=JSON.stringify(r);});};
// 2×4 卡片：正文由卡片自己显示，只截插件渲染的代码块（.block-language-*，按文中顺序），每块一组图。
// 结果 {ok, p, w, at, dark, type, blocks:[{lang, w, h, th, n, key}]}；图片放在 S.tiles[key]
async function captureBlocks(path,W){
  var f=app.vault.getAbstractFileByPath(path);
  if(!f||f.extension!=='md')return {ok:false,error:'missing'};
  var learn=new Set(),r;
  try{
    r=await renderNote(f,W,learn);
    try{
      var all=[].slice.call(r.el.querySelectorAll('[class*="block-language-"]'));
      var list=all.filter(function(b){var p=b.parentElement;return !(p&&p.closest('[class*="block-language-"]'));});
      var at=Date.now(),out=[],type='png';
      for(var i=0;i<list.length;i++){var b=list[i],m=b.className.match(/block-language-(\S+)/);
        var bw=Math.max(40,Math.ceil(b.getBoundingClientRect().width||W));
        var s=await shoot(b,bw,true);var key=path+'|'+W+'|b'+i;
        type=s.tiles.length&&s.tiles[0].indexOf('image/webp')>0?'webp':'png';
        S.tiles[key]={at:at,data:s.tiles.map(function(u){return u.slice(u.indexOf(',')+1);}),type:type};
        out.push({lang:m?m[1].toLowerCase():'',w:s.w,h:s.h,th:s.th,n:s.tiles.length,key:key});}
      return {ok:true,p:path,w:W,at:at,dark:document.body.classList.contains('theme-dark'),type:type,blocks:out,plugins:Array.from(learn)};
    }finally{r.done();}
  }catch(e){return {ok:false,error:String(e&&e.message||e)};}
}
S.shootBlocks=function(path,W){window.__vtShotOne='';captureBlocks(path,W).then(function(r){window.__vtShotOne=JSON.stringify(r);});};
// 当前是不是深色主题（小窗里只截当前主题那一套，另一套在关窗时补）
S.dark=function(){return document.body.classList.contains('theme-dark');};

})();

// 【系统截图用】按「滚一屏、截一屏」截当前视图（真机实测：页面被撑大或加 transform 后系统截图会失败，
// 开整页绘制又每屏要 1 秒，所以不改页面尺寸，只滚动视图自己的滚动容器）。
(function(){
var S=window.__vtExpand={};
var CSS='body.vt-shot .view-header,body.vt-shot .mobile-navbar,body.vt-shot .status-bar,body.vt-shot .workspace-drawer,'+
 'body.vt-shot .workspace-drawer-backdrop,body.vt-shot .mobile-toolbar,body.vt-shot .workspace-tab-header-container,'+
 'body.vt-shot .modal-container,body.vt-shot .notice-container,body.vt-shot .tooltip,body.vt-shot .menu{display:none!important;}'+
 'body.vt-shot .vt-hide{visibility:hidden!important;}body.vt-shot .vt-flow{position:static!important;}';
function sleep(ms){return new Promise(function(r){setTimeout(r,ms);});}
S.prep=async function(){
  var leaf=app.workspace.activeLeaf,view=leaf&&leaf.view;if(!view||!view.containerEl)return '';
  if(!document.getElementById('vt-shot-css')){var st=document.createElement('style');st.id='vt-shot-css';st.textContent=CSS;document.head.appendChild(st);}
  document.body.classList.add('vt-shot');
  // 悬浮的东西（插件浮动按钮等）每屏都会出现：截图期间藏起来
  // 只看 body 的直接子元素和视图里的元素（整页逐个算样式太慢）；同一遍里找最主要的滚动容器（可滚动距离最大的）
  var hidden=[],best=null,bestD=0;
  Array.prototype.forEach.call(document.body.children,function(el){if(!el.contains(view.containerEl)&&getComputedStyle(el).position==='fixed'){el.classList.add('vt-hide');hidden.push(el);}});
  var all=view.containerEl.querySelectorAll('*');
  for(var i=0;i<all.length;i++){var el=all[i];
    if(el.scrollHeight>el.clientHeight+2&&el.clientHeight>50){var cs=getComputedStyle(el);if(/(auto|scroll)/.test(cs.overflowY)){var d=el.scrollHeight-el.clientHeight;if(d>bestD){bestD=d;best=el;}}}
    else if(el.childElementCount===0||el.tagName==='BUTTON'||el.tagName==='DIV'){if(el.offsetParent===null&&getComputedStyle(el).position==='fixed'){el.classList.add('vt-hide');hidden.push(el);}}}
  S.hidden=hidden;
  S.sc=best;S.zoomed=null;
  var box=(best||view.containerEl.querySelector('.view-content')||view.containerEl);
  // 比视图宽的内容（Bases 多列）：整体缩小放进一屏宽
  if(best){var wide=best.scrollWidth;best.querySelectorAll('table,.bases-table,[class*="table"]').forEach(function(el){if(el.scrollWidth>wide)wide=el.scrollWidth;});
    // 缩放滚动容器的每个子元素（同一比例：表头、各行一致；只缩第一个子元素会只缩了表头）
    if(wide>best.clientWidth+4){var k=best.clientWidth/wide;S.zoomed=[].slice.call(best.children);S.zoomed.forEach(function(c){c.style.zoom=String(k);});}
    // 吸顶的表头/标题每屏都会重复出现：截图期间放回文档流
    best.querySelectorAll('thead,th,tr:first-child,[class*="header"],[class*="sticky"]').forEach(function(el){if(getComputedStyle(el).position==='sticky'){el.classList.add('vt-flow');hidden.push(el);}});
    S.orig=best.scrollTop;best.scrollTop=0;await sleep(80);}
  var r=box.getBoundingClientRect();
  return JSON.stringify({x:r.left,y:r.top,w:r.width,h:Math.min(r.height,window.innerHeight-r.top),
    sh:best?best.scrollHeight:r.height,ch:best?best.clientHeight:r.height,dpr:window.devicePixelRatio||1,vw:window.innerWidth,vh:window.innerHeight});
};
S.start=function(){window.__vtExp='';S.prep().then(function(r){window.__vtExp=r||'{}';},function(){window.__vtExp='{}';});};
// 滚到 y，返回实际位置（最后一屏滚不满时比 y 小）
S.to=function(y){if(!S.sc)return '0';S.sc.scrollTop=y;return String(S.sc.scrollTop);};
S.off=function(){
  (S.hidden||[]).forEach(function(e){e.classList.remove('vt-hide','vt-flow');});S.hidden=[];
  (S.zoomed||[]).forEach(function(c){c.style.zoom='';});S.zoomed=null;
  if(S.sc){S.sc.scrollTop=S.orig||0;S.sc=null;}
  document.body.classList.remove('vt-shot');
};
})();
