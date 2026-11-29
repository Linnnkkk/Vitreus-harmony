// 卡片原生绘制（1.5.0）：让 Obsidian 把文件渲染出来（主题、插件、嵌入都由 Obsidian 自己处理），
// 再按浏览器排好版的结果，原样记下「画了什么、画在哪」——不判断这是什么块、不认插件，任何插件/主题都一样。
//   window.__vtStruct.run(path, cardWidth) → 结果放在 window.__vtStructOut（JSON 字符串）
// 结果：{ok, at, k:缩放, W, H, bg:[浅,深], st:[样式], o:[绘制项], pages:图集页数} / {ok:false, error}
// 绘制项（坐标是 Obsidian 里的 CSS 像素，卡片乘 k 显示）：
//   [0, x,y,w,h, 底色样式, 边框样式, 圆角]          盒子（底色、边框）
//   [1, x,y,w,h, 文字, 文字样式]                    一行里的一段文字
//   [2, x,y,w,h, 页,ax,ay,aw,ah, 深色页,ax,ay]       图形（图片、canvas、svg）：从图集里取
//   [3, x,y,w,h, 盒样式, 勾样式, 勾上?, 待办文字, 第几个同名待办]   复选框
// 样式表 st：颜色 [浅,深]（#AARRGGBB），文字样式 {z 字号, w 粗细, i 斜, d 装饰, f 等宽, c 颜色}
(function(){
if(window.__vtStruct&&window.__vtStruct.v===9)return;
var X=window.__vtStruct={v:9};
// 记住每种主题下 body/html 的内联样式：有的主题、插件在切换深浅色时用脚本改变量（只看样式表拿不到），
// 用户（或系统）切到过那个主题，我们就记下当时的样子，画另一套颜色时照用
function themeOf(){return document.body.classList.contains('theme-dark')?'dark':'light';}
function learnTheme(){try{localStorage.setItem('vt-theme-'+themeOf(),JSON.stringify({b:document.body.getAttribute('style')||'',h:document.documentElement.getAttribute('style')||''}));}catch(e){}}
learnTheme();
try{var lastTheme=themeOf();new MutationObserver(function(){var t=themeOf();if(t===lastTheme)return;lastTheme=t;setTimeout(learnTheme,400);setTimeout(learnTheme,1500);}).observe(document.body,{attributes:true,attributeFilter:['class']});}catch(e){}
var MAX_H=4000,MAX_OPS=1500,MAX_CHARS=12000,PAGE_W=1024,PAGE_H=2048,MAX_PAGES=6,MAX_GFX=60;
// 等一会。页面在后台（小窗收起后 ↻ 刷新）时浏览器把定时器降到约每 0.5–1 秒一次：等 30 毫秒变成等 1 秒，
// 一次刷新多出好几秒（真机：另一套主题 0.28 秒 → 1.18 秒）。后台改用消息循环计时，不受降频影响
function sleep(ms){if(!document.hidden)return new Promise(function(r){setTimeout(r,ms);});
  return new Promise(function(r){var end=Date.now()+ms,ch=new MessageChannel();
    ch.port1.onmessage=function(){if(Date.now()>=end){ch.port1.close();r();}else ch.port2.postMessage(0);};ch.port2.postMessage(0);});}
// 页面在出帧吗（小窗收到后台后不出帧：要逐帧补画的内容——Base 表格的行——画不出来）
function frames(){return new Promise(function(r){var ok=false;requestAnimationFrame(function(){ok=true;r(true);});sleep(300).then(function(){r(ok);});});}
function busy(){var mc=app.metadataCache;if(mc&&(mc.initialized===false||mc.inProgressTaskCount>0))return true;
  var ps=app.plugins.plugins;for(var id in ps){var p=ps[id];if(p&&p.index&&p.index.initialized===false)return true;}return false;}
// 等插件把内容画完：内容连续几次不变就算好。页面上有一直在变的东西（时钟、倒计时、动画）时等不到「不变」，
// 最多等 limit（真机计时：这一步占了整个提取的七成，原来最多等 10 秒）
async function settle(box,limit){var t0=Date.now();while(busy()&&Date.now()-t0<20000)await sleep(100);
  var last='',stable=0;t0=Date.now();
  while(Date.now()-t0<(limit||2500)){await sleep(100);var h=box.innerHTML;stable=(h===last&&!/Loading/.test(box.textContent))?stable+1:0;last=h;if(stable>=3)return;}}
// Obsidian 的模块：小窗刚打开时可能还没齐（require 拿到的对象里缺类），等齐了再用
async function obsidian(){var t0=Date.now();
  while(Date.now()-t0<8000){try{var C=window.require&&window.require('obsidian');if(C&&typeof C.Component==='function'&&C.MarkdownRenderer&&typeof C.WorkspaceLeaf==='function')return C;}catch(e){}
    await sleep(100);}
  throw new Error('Obsidian 还没准备好');}
function host(W,H){var h=document.createElement('div');
  h.style.cssText='position:fixed;left:0;top:0;width:'+W+'px;height:'+H+'px;opacity:0;z-index:-1;pointer-events:none;overflow:hidden;';
  document.body.appendChild(h);return h;}

// ── 渲染（与 Obsidian 阅读视图同样的结构与样式）──
async function renderMd(f,W){
  var t0=Date.now();while(busy()&&Date.now()-t0<20000)await sleep(100);
  var text=await app.vault.cachedRead(f);var fc=app.metadataCache.getFileCache(f);
  // 以磁盘上的为准：后台常驻的 Obsidian 被冻结时可能没收到别处（主 App、同步）的修改，缓存是旧的
  var disk=null;try{disk=await app.vault.adapter.read(f.path);}catch(e){}
  if(typeof disk==='string'&&disk!==text){text=disk.replace(/^---\r?\n[\s\S]*?\r?\n---[ \t]*(\r?\n|$)/,'');}
  else if(fc&&fc.frontmatterPosition){text=text.slice(fc.frontmatterPosition.end.offset).replace(/^\r?\n/,'');}
  var hst=host(W,MAX_H+400);
  var view=document.createElement('div');view.className='markdown-preview-view markdown-rendered';
  view.style.cssText='width:'+W+'px;';hst.appendChild(view);
  var C=await obsidian();var comp=new C.Component();comp.load();
  await C.MarkdownRenderer.render(app,text,view,f.path,comp);
  await settle(view);
  return {el:view,full:true,done:function(){comp.unload();hst.remove();}};
}
async function renderOther(f,W){
  var vr=app.viewRegistry;if(vr&&vr.getTypeByExtension&&!vr.getTypeByExtension(f.extension))return {noview:true};
  // 小窗里已经开着这个文件：直接用它（PDF、画布这类视图很占内存，不再另开一份）
  var live=null;app.workspace.iterateAllLeaves(function(l){var vf=l.view&&l.view.file;
    if(vf&&vf.path===f.path&&l.getRoot()===app.workspace.rootSplit&&l.view.contentEl&&l.view.contentEl.getBoundingClientRect().width>0)live=l;});
  // 小窗里正显示着、早已画好：不用再等（只等元数据缓存空闲）。
  // 但里面有要滚动才看得到的内容（Base 表格这类虚拟滚动只画看得见的几行）时不用它：另开一份够高的，全部画出来
  // 刚打开不到 3 秒（↻ 打开小窗后马上取）：视图可能还在画（插件组件、查询结果），等它画稳——否则卡片取成空白（实测主页组件）
  if(live&&!overflowY(live.view.contentEl)){var tb=Date.now();while(busy()&&Date.now()-tb<3000)await sleep(50);
    var lc=live.view.contentEl;if(!lc.textContent.trim()||Date.now()-(window.__vtOpenedAt||0)<3000)await settle(lc,2000);
    return {el:lc,full:false,done:function(){}};}
  // 视图先按卡片比例（4×4 卡片大约是方的）；里面有竖向滚动的区域就把视图拉高到放得下（最多 MAX_H），让它把行都画出来
  var H=Math.round(W*1.25);
  var L=(await obsidian()).WorkspaceLeaf;var hst=host(W,MAX_H);
  var leaf=new L(app);leaf.containerEl.style.cssText='width:'+W+'px;height:'+H+'px;';hst.appendChild(leaf.containerEl);
  var done=function(){try{leaf.detach();}catch(e){}hst.remove();};
  await leaf.openFile(f,{active:false});
  var box=null,t0=Date.now();
  while(Date.now()-t0<5000){var v=leaf.view;box=v&&(v.contentEl||v.containerEl);if(box&&box.textContent.trim())break;await sleep(100);}
  if(!box){done();return {error:'无法打开这个文件'};}
  await settle(box);
  var more=overflowY(box);
  if(more>0){
    // 虚拟滚动（Base 表格等）只画「屏幕上看得见」的行，视图拉高也没用（实测 87 条只画 13 行）：
    // 视图拉高后整体临时缩小到能放进屏幕，它就把行都画出来（实测 139 行）；读位置的那一刻恢复原大小，读完再缩回去
    H=Math.min(MAX_H,H+more);leaf.containerEl.style.height=H+'px';
    var sc=Math.min(1,(innerHeight-20)/H,(innerWidth-20)/W);hst.style.transformOrigin='0 0';
    var shrink=function(){hst.style.transform='scale('+sc+')';};var full=function(){hst.style.transform='';};
    shrink();await settle(box,1500);
    return {el:box,full:false,done:done,unscale:full,rescale:shrink,virt:true};
  }
  return {el:box,full:false,done:done};
}
// 视图的主滚动区（占视图八成以上高度）下面还藏着多少内容；0 = 没有。
// 只认主滚动区、而且藏得多（超过它自身高度一半，如 Base 表格）：仪表盘里固定大小、自己滚动的小面板在 Obsidian 里也只露一部分，照原样画
function overflowY(root){var vh=root.clientHeight||1,m=0;root.querySelectorAll('*').forEach(function(e){var ch=e.clientHeight;
  if(ch<vh*0.8||e.scrollHeight-ch<=ch*0.5)return;
  var cs=getComputedStyle(e);if(cs.overflowY==='auto'||cs.overflowY==='scroll')m=Math.max(m,e.scrollHeight-ch);});return m;}

// ── 颜色：任何 CSS 颜色写法 → #AARRGGBB（让浏览器自己换算）──
var cvs=document.createElement('canvas');cvs.width=cvs.height=1;var g1=cvs.getContext('2d',{willReadFrequently:true});var colorCache={};
function hex2(n){return (n<16?'0':'')+n.toString(16);}
function argb(c,alpha){var k=c+'|'+alpha;if(colorCache[k]!==undefined)return colorCache[k];
  var out='';
  if(c&&c!=='transparent'&&c!=='none'){
    // 透明度：直接画一次读 alpha；颜色：画在黑底上（不透明度低的颜色也不失真）再除回去
    g1.clearRect(0,0,1,1);g1.fillStyle='#000';g1.fillStyle=c;g1.fillRect(0,0,1,1);var a0=g1.getImageData(0,0,1,1).data[3];
    if(a0>0){g1.globalCompositeOperation='copy';g1.fillStyle='#000';g1.fillRect(0,0,1,1);g1.globalCompositeOperation='source-over';
      g1.fillStyle='#000';g1.fillStyle=c;g1.fillRect(0,0,1,1);var d=g1.getImageData(0,0,1,1).data;var f=255/a0;
      var a=Math.round(a0*alpha);
      if(a>0)out=('#'+hex2(a)+hex2(Math.min(255,Math.round(d[0]*f)))+hex2(Math.min(255,Math.round(d[1]*f)))+hex2(Math.min(255,Math.round(d[2]*f)))).toUpperCase();}}
  colorCache[k]=out;return out;}

// ── 伪元素（::before/::after，列表圆点、callout 图标等）：换成真元素，才量得到位置 ──
var PSEUDO_CSS='.vt-npb::before{content:none!important}.vt-npa::after{content:none!important}';
function cssText(cs){var t='';for(var i=0;i<cs.length;i++){var p=cs[i];if(p==='content')continue;t+=p+':'+cs.getPropertyValue(p)+';';}return t;}
function pseudoText(c){var out='',re=/"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)'/g,m;
  while((m=re.exec(c)))out+=(m[1]!==undefined?m[1]:m[2]).replace(/\\([0-9a-fA-F]{1,6})\s?/g,function(_,h){return String.fromCodePoint(parseInt(h,16));}).replace(/\\(.)/g,'$1');
  return out;}
function materialize(root){var made=[];var st=document.createElement('style');st.textContent=PSEUDO_CSS;document.head.appendChild(st);
  var all=[root].concat(Array.prototype.slice.call(root.querySelectorAll('*')));
  all.forEach(function(e){if(e.tagName==='INPUT'||e.tagName==='svg'||e.closest('svg'))return;
    ['::before','::after'].forEach(function(w){var cs=getComputedStyle(e,w);var c=cs.content;
      if(!c||c==='none'||c==='normal'||cs.display==='none')return;
      var sp=document.createElement('span');sp.setAttribute('style',cssText(cs));sp.className='vt-ps';sp.setAttribute('data-vtw',w.slice(2));
      var t=pseudoText(c);if(t)sp.textContent=t;
      made.push({p:e,s:sp,w:w});});});
  made.forEach(function(m){if(m.w==='::before'){m.p.insertBefore(m.s,m.p.firstChild);m.p.classList.add('vt-npb');}else{m.p.appendChild(m.s);m.p.classList.add('vt-npa');}});
  return function(){made.forEach(function(m){m.s.remove();m.p.classList.remove('vt-npb','vt-npa');});st.remove();};}

// ── 读排好的版 ──
function Ctx(root,k){var rb=root.getBoundingClientRect();this.ox=rb.left;this.oy=rb.top;this.rw=rb.width;
  this.rh=Math.min(MAX_H,rootHeight(root));
  this.k=k;this.o=[];this.st=[];this.stKey={};this.chars=0;this.gfx=[];this.els=[];this.opa=new Map();this.root=root;}
function rootHeight(root){var r=root.getBoundingClientRect();return Math.max(r.height,root.scrollHeight||0);}
Ctx.prototype.style=function(o){var k=JSON.stringify(o);var i=this.stKey[k];if(i===undefined){i=this.st.length;this.st.push(o);this.stKey[k]=i;}return i;};
Ctx.prototype.add=function(op,el){if(this.o.length>=MAX_OPS)return false;this.o.push(op);this.els.push(el||null);return true;};
// 叠加的不透明度（到 root 为止；离屏宿主自己的 opacity:0 不算）
Ctx.prototype.opacity=function(el){if(!el||el===this.root.parentElement||el.nodeType!==1)return 1;
  var v=this.opa.get(el);if(v!==undefined)return v;var cs=getComputedStyle(el);
  v=(el===this.root?1:this.opacity(el.parentElement))*Number(cs.opacity||1);this.opa.set(el,v);return v;};
function r1(n){return Math.round(n*10)/10;}
Ctx.prototype.rect=function(r){return [r1(r.left-this.ox),r1(r.top-this.oy),r1(r.width),r1(r.height)];};
// 横向最多到视图宽的 8 倍（左右滑动看宽表格）
Ctx.prototype.inside=function(r){var y=r.top-this.oy,x=r.left-this.ox;return r.width>0.5&&r.height>0.5&&y+r.height>0&&y<this.rh&&x+r.width>0&&x<this.rw*8;};
// 被父级 overflow 裁掉看不见的（横向滚动的代码块/表格超出的部分、可滚动视图下面的行）
// 容器的裁剪框：能横向滚动的（表格、宽代码块、Base 视图）横向不裁，卡片可以左右滑着看；纵向照旧裁
function ovRect(cs,b){var hs=cs.overflowX==='auto'||cs.overflowX==='scroll';
  return {l:hs?-1e9:b.left,r:hs?1e9:b.right,t:b.top,b:b.bottom};}
function clipOf(el,root){var r=null;for(var p=el.parentElement;p&&p!==root.parentElement;p=p.parentElement){var cs=getComputedStyle(p);
    // 根容器自己的滚动不算裁剪（与 walkTree 一致：卡片要的是整页内容）
    if(p!==root&&(cs.overflowX!=='visible'||cs.overflowY!=='visible')){var b=ovRect(cs,p.getBoundingClientRect());
      r=r?{l:Math.max(r.l,b.l),t:Math.max(r.t,b.t),r:Math.min(r.r,b.r),b:Math.min(r.b,b.b)}:b;}
    if(p===root)break;}return r;}
function visibleIn(r,c){return !c||(r.right>c.l+0.5&&r.left<c.r-0.5&&r.bottom>c.t+0.5&&r.top<c.b-0.5);}
function shown(el){if(el.checkVisibility)return el.checkVisibility({visibilityProperty:true});var cs=getComputedStyle(el);return cs.display!=='none'&&cs.visibility!=='hidden';}

function boxStyle(cx,cs,al){var bg=argb(cs.backgroundColor,al);
  var bw=[cs.borderTopWidth,cs.borderRightWidth,cs.borderBottomWidth,cs.borderLeftWidth].map(function(v,i){
    var s=[cs.borderTopStyle,cs.borderRightStyle,cs.borderBottomStyle,cs.borderLeftStyle][i];return s==='none'||s==='hidden'?0:r1(parseFloat(v)||0);});
  var bc=argb(cs.borderTopColor!==cs.borderLeftColor&&bw[0]===0?cs.borderLeftColor:cs.borderTopColor,al);
  if(!bc)bw=[0,0,0,0];
  var hasB=bw.some(function(v){return v>0;});
  if(!bg&&!hasB)return null;
  // 不同边颜色不同时取最粗那一边的颜色
  if(hasB){var mi=0;for(var i=1;i<4;i++)if(bw[i]>bw[mi])mi=i;bc=argb([cs.borderTopColor,cs.borderRightColor,cs.borderBottomColor,cs.borderLeftColor][mi],al);}
  var rad=r1(parseFloat(cs.borderTopLeftRadius)||0);
  var bst=hasB?(/dashed/.test(cs.borderTopStyle+cs.borderLeftStyle)?'dashed':(/dotted/.test(cs.borderTopStyle+cs.borderLeftStyle)?'dotted':'')):'';
  var bo={c:bc,bw:bw};if(bst)bo.bs=bst;
  return {bg:bg?cx.style({c:bg}):-1,b:hasB?cx.style(bo):-1,r:rad};}

function textStyle(cx,el,cs,al,scale){var deco=cs.textDecorationLine||'';
  // 删除线、下划线会传给里面的文字（不继承但会画到子元素上）
  for(var p=el;p&&p!==cx.root;p=p.parentElement){var c2=getComputedStyle(p);if(c2.display.indexOf('inline')<0&&p!==el)break;
    var d2=c2.textDecorationLine||'';if(d2&&d2!=='none'&&deco.indexOf(d2)<0)deco=(deco==='none'?'':deco+' ')+d2;}
  var fam=(cs.fontFamily||'').toLowerCase();
  var o={z:r1(parseFloat(cs.fontSize)*scale),w:Number(cs.fontWeight)||400,c:argb(cs.color,al)};
  if(cs.fontStyle!=='normal')o.i=1;
  if(/line-through/.test(deco))o.d='s';else if(/underline/.test(deco))o.d='u';
  if(/mono|consolas|menlo|courier|code/.test(fam))o.f=1;
  return cx.style(o);}

// 一个文字节点按行切开：每行一段，带位置。换行点用二分查找（字的上沿随行号单调增加），长代码块也快
function textLines(node){var s=node.nodeValue;var out=[];var rg=document.createRange();var n=s.length;
  rg.selectNodeContents(node);var rs=rg.getClientRects();if(!rs.length)return out;
  if(rs.length===1){out.push({t:s,r:rs[0]});return out;}
  function charRect(i){var j=i+1;var cc=s.charCodeAt(i);if(cc>=0xD800&&cc<=0xDBFF)j++;rg.setStart(node,i);rg.setEnd(node,Math.min(n,j));
    var rr=rg.getClientRects();for(var k=rr.length-1;k>=0;k--)if(rr[k].width>0||rr[k].height>0)return rr[k];return null;}
  function lineOf(i){var r=charRect(i);return r?r.top:null;}
  var i=0;var guard=0;
  while(i<n&&guard++<5000){
    // 跳过行首量不到的字（换行符、折行处的空格）
    var cr=charRect(i);while(i<n-1&&(!cr||cr.width<=0)){i++;cr=charRect(i);}if(!cr||cr.width<=0)break;var t=cr.top;
    var lo=i,hi=n-1;
    while(lo<hi){var mid=(lo+hi+1)>>1;var tm=lineOf(mid);
      // 量不到的字（\n 等）往前找一个量得到的
      var m2=mid;while(tm===null&&m2>lo){m2--;tm=lineOf(m2);}
      if(tm!==null&&Math.abs(tm-t)<2)lo=mid;else hi=mid-1;}
    rg.setStart(node,i);rg.setEnd(node,lo+1>n?n:lo+1);
    var rr=rg.getClientRects();var box=null;
    for(var k=0;k<rr.length;k++){var q=rr[k];if(q.width<=0&&q.height<=0)continue;if(Math.abs(q.top-t)>=2)continue;
      box=box?{left:Math.min(box.left,q.left),top:Math.min(box.top,q.top),right:Math.max(box.right,q.right),bottom:Math.max(box.bottom,q.bottom)}:{left:q.left,top:q.top,right:q.right,bottom:q.bottom};}
    if(box)out.push({t:s.slice(i,lo+1),r:{left:box.left,top:box.top,width:box.right-box.left,height:box.bottom-box.top,right:box.right,bottom:box.bottom}});
    i=lo+1;}
  return out;}

function walkTree(cx,el,scale,pclip){
  if(cx.o.length>=MAX_OPS||cx.chars>=MAX_CHARS)return;
  var cs=getComputedStyle(el);
  // display:contents 没有自己的框（浏览器判可见性会说「看不见」），但子元素照常显示：跳过自己，画子元素
  if(cs.display==='contents'){for(var cc=el.firstChild;cc;cc=cc.nextSibling){if(cc.nodeType===1)walkTree(cx,cc,scale,pclip);}
    if(Array.prototype.some.call(el.childNodes,function(n){return n.nodeType===3&&/\S/.test(n.nodeValue);})){/* 直接的文字：下面照常处理 */}else return;}
  if(cs.display!=='contents'&&!shown(el))return;
  var al=cx.opacity(el);if(al<0.02)return;
  var tag=el.tagName;
  // 卡片画不到的下面部分整个跳过（长笔记）
  if(cs.display!=='contents'&&el!==cx.root){var eb=el.getBoundingClientRect();if(eb.top-cx.oy>cx.rh&&eb.height>0)return;}
  // 自己的框按父级的裁剪区域；里面的内容再加上自己的 overflow（递归往下传，不每次往上查）
  var clip=pclip||null;var inner=clip;
  // 根容器自己的滚动不算裁剪（视图区只有窗口那么高，卡片要的是整页内容）
  if(el!==cx.root&&(cs.overflowX!=='visible'||cs.overflowY!=='visible')){var me=ovRect(cs,el.getBoundingClientRect());
    inner=clip?{l:Math.max(clip.l,me.l),t:Math.max(clip.t,me.t),r:Math.min(clip.r,me.r),b:Math.min(clip.b,me.b)}:me;}
  cx.clip=clip;
  // 元素自身被缩放（画布、白板里的卡片）：字号跟着缩
  var sc=scale;if(el.offsetWidth>0){var bw=el.getBoundingClientRect().width;if(bw>0&&Math.abs(bw/el.offsetWidth-1)>0.02&&cs.display.indexOf('inline')<0)sc=bw/el.offsetWidth;}
  if(tag==='INPUT'&&(el.type==='checkbox'||el.type==='radio')){if(visibleIn(el.getBoundingClientRect(),clip))checkbox(cx,el,cs,al);return;}
  if(tag==='IMG'||tag==='CANVAS'||tag==='VIDEO'||tag==='svg'||tag==='IFRAME'){graphic(cx,el);return;}
  if(tag==='PROGRESS'||tag==='METER'){if(visibleIn(el.getBoundingClientRect(),clip))progress(cx,el,cs,al);return;}
  if(tag==='STYLE'||tag==='SCRIPT'||tag==='TEMPLATE')return;
  // 盒子：底色、边框（行内元素按行各一块，如行内代码、标签、高亮）
  if(el!==cx.root||!cx.full){var bs=boxStyle(cx,cs,al);
    // 伪元素（标题前的竖条、列表圆点等）当前主题下透明也记下：另一套主题里可能有颜色
    if(!bs&&el.classList.contains('vt-ps'))bs={bg:cx.style({c:'',u:cx.o.length}),b:-1,r:r1(parseFloat(cs.borderTopLeftRadius)||0)};
    if(bs){var rs=cs.display.indexOf('inline')===0&&cs.display!=='inline-block'?el.getClientRects():[el.getBoundingClientRect()];
      for(var i=0;i<rs.length;i++){var r=rs[i];if(!cx.inside(r)||!visibleIn(r,clip))continue;
        var rr=cx.rect(r);if(clip){var l=Math.max(r.left,clip.l),t=Math.max(r.top,clip.t);rr=cx.rect({left:l,top:t,width:Math.min(r.right,clip.r)-l,height:Math.min(r.bottom,clip.b)-t});}
        cx.add([0,rr[0],rr[1],rr[2],rr[3],bs.bg,bs.b,bs.r],el);}}}
  if(cs.boxShadow&&cs.boxShadow!=='none')shadows(cx,el,cs,al,clip);
  if(tag==='INPUT'||tag==='SELECT'||tag==='TEXTAREA'){inputText(cx,el,cs,al,clip);if(cs.backgroundImage!=='none'&&/url\(/.test(cs.backgroundImage))graphic(cx,el,true);return;}
  // 背景图（主题、插件用图片做的图标/封面）
  if(cs.backgroundImage&&cs.backgroundImage!=='none'){
    if(/url\(/.test(cs.backgroundImage))graphic(cx,el,true);
    // 渐变背景（卡片底色、横幅、进度环）：交给浏览器把这块背景画成图
    else if(/gradient\(/.test(cs.backgroundImage))graphic(cx,el,'grad');}
  if(tag==='LI'&&cs.display==='list-item'&&cs.listStyleType!=='none'&&visibleIn(el.getBoundingClientRect(),clip))marker(cx,el,cs,al,scale);
  var tst=-1;
  for(var c=el.firstChild;c;c=c.nextSibling){
    if(c.nodeType===3){if(!/\S/.test(c.nodeValue)&&cs.whiteSpace.indexOf('pre')<0)continue;
      if(tst<0)tst=textStyle(cx,el,cs,al,sc);
      if(!cx.st[tst].c)continue;
      var tt=cs.textTransform;
      textLines(c).forEach(function(ln){var r=ln.r;if(!cx.inside(r)||!visibleIn(r,inner))return;
        var t=ln.t;if(cs.whiteSpace.indexOf('pre')<0)t=t.replace(/\s+/g,' ');else t=t.replace(/\n+$/,'');
        if(tt==='uppercase')t=t.toUpperCase();else if(tt==='lowercase')t=t.toLowerCase();
        if(!t.trim())return;cx.chars+=t.length;
        var rr=cx.rect(r);var op=[1,rr[0],rr[1],rr[2],rr[3],t,tst];
        // 被父级裁掉一截（窄栏里的长字、横向滚动的表格）：卡片同样只画看得见的宽度
        if(inner&&(r.right>inner.r+0.5||r.left<inner.l-0.5)){var l=Math.max(r.left,inner.l);var rc=cx.rect({left:l,top:r.top,width:Math.min(r.right,inner.r)-l,height:r.height});
          op=[1,rc[0],rr[1],rc[2],rr[3],t,tst,1,r1(r.left-l)];}
        cx.add(op,el);});}
    else if(c.nodeType===1)walkTree(cx,c,sc,inner);}
}
// 不模糊的阴影就是细线（表格线、分隔线常这样画）：按偏移画出露在外面（inset 是里面）的那一条
function shadows(cx,el,cs,al,clip){var r=el.getBoundingClientRect();if(!cx.inside(r)||!visibleIn(r,clip))return;
  cs.boxShadow.split(/,(?![^(]*\))/).forEach(function(sh,li){
    var col=(/(rgba?\([^)]*\)|oklch\([^)]*\)|color\([^)]*\)|#[0-9a-f]+)/i.exec(sh)||[])[1];if(!col)return;
    var nums=sh.replace(col,'').match(/-?[\d.]+px|\b0\b/g)||[];var v=nums.map(parseFloat);
    var dx=v[0]||0,dy=v[1]||0,blur=v[2]||0,spread=v[3]||0;if(blur>0.5)return;
    var inset=/inset/.test(sh);var c=argb(col,al);if(!c)return;var st=cx.style({c:c,sh:li});
    var x=r.left,y=r.top,w=r.width,h=r.height;var strips=[];
    if(!inset){if(spread>0)strips.push([x-spread,y-spread,w+2*spread,h+2*spread]);
      if(dx<0)strips.push([x+dx,y+dy,-dx,h]);if(dx>0)strips.push([x+w,y+dy,dx,h]);
      if(dy<0)strips.push([x+dx,y+dy,w,-dy]);if(dy>0)strips.push([x+dx,y+h,w,dy]);}
    else{if(dx>0)strips.push([x,y,dx,h]);if(dx<0)strips.push([x+w+dx,y,-dx,h]);if(dy>0)strips.push([x,y,w,dy]);if(dy<0)strips.push([x,y+h+dy,w,-dy]);
      if(spread>0)strips.push([x,y,w,spread],[x,y+h-spread,w,spread],[x,y,spread,h],[x+w-spread,y,spread,h]);}
    strips.forEach(function(b){var rr=cx.rect({left:b[0],top:b[1],width:b[2],height:b[3]});cx.add([0,rr[0],rr[1],rr[2],rr[3],st,-1,0],el);});});}
// 输入框里的字：值（日期按本地习惯显示），没有值时显示占位文字
function inputText(cx,el,cs,al,clip){if(el.type==='hidden'||el.type==='range'||el.type==='color')return;
  var r=el.getBoundingClientRect();if(!cx.inside(r)||!visibleIn(r,clip))return;
  var t='',ph=false;
  if(el.tagName==='SELECT')t=el.options[el.selectedIndex]?el.options[el.selectedIndex].text:'';
  else if(/^(date|datetime-local|month|time|week)$/.test(el.type)){var v=el.value;
    if(v)t=v.replace('T',' ').replace(/:\d\d(\.\d+)?$/,function(m){return el.type==='time'?m:'';}).replace(/^(\d{4}-\d\d-\d\d \d\d:\d\d).*/,'$1');}
  else t=el.value;
  if(!t&&el.placeholder){t=el.placeholder;ph=true;}
  if(!t)return;t=t.replace(/\s+/g,' ');
  var pcs=ph?getComputedStyle(el,'::placeholder'):cs;
  var st=cx.style({z:r1(parseFloat(cs.fontSize)),w:Number(cs.fontWeight)||400,c:argb(pcs.color||cs.color,al),inp:ph?2:1});
  var pl=parseFloat(cs.paddingLeft)+parseFloat(cs.borderLeftWidth),lh=parseFloat(cs.fontSize)*1.3;
  var x=r.left+pl,w=r.width-pl-parseFloat(cs.paddingRight);
  if(cs.textAlign==='center'||cs.textAlign==='right'||cs.textAlign==='end'){/* 近似：仍从左边起 */}
  var rr=cx.rect({left:x,top:r.top+(r.height-lh)/2,width:Math.max(4,w),height:lh});
  cx.chars+=t.length;cx.add([1,rr[0],rr[1],rr[2],rr[3],t,st],el);}

// 列表标记（浏览器自己画的 1. 2. 或 •，不在 DOM 里）
function marker(cx,li,cs,al,scale){var r=li.getBoundingClientRect();if(!cx.inside(r))return;
  var t=cs.listStyleType,txt='•';
  if(/decimal|alpha|roman/.test(t)){var n=1,ol=li.parentElement;if(ol){n=Number(ol.getAttribute('start')||1);for(var s=ol.firstElementChild;s&&s!==li;s=s.nextElementSibling)if(s.tagName==='LI')n++;}
    txt=t.indexOf('alpha')>=0?String.fromCharCode((t.indexOf('upper')>=0?64:96)+((n-1)%26+1))+'.':n+'.';}
  else if(t==='circle')txt='◦';else if(t==='square')txt='▪';
  var mcs=getComputedStyle(li,'::marker');var z=parseFloat(mcs.fontSize||cs.fontSize)*scale;
  var st=cx.style({z:r1(z),w:400,c:argb(mcs.color||cs.color,al),mk:1});
  var lh=parseFloat(cs.lineHeight)||parseFloat(cs.fontSize)*1.5;var w=z*txt.length*0.6+4;
  cx.add([1,r1(r.left-cx.ox-w-2),r1(r.top-cx.oy),r1(w),r1(lh),txt,st],li);}

// 进度条（浏览器原生控件，样式读不到）：底槽 + 按值的填充，颜色用 accent-color 或主题强调色
function progress(cx,el,cs,al){var r=el.getBoundingClientRect();if(!cx.inside(r))return;
  var mx=Number(el.max)||1,v=Math.max(0,Math.min(1,(Number(el.value)||0)/mx));
  var acc=cs.accentColor&&cs.accentColor!=='auto'?cs.accentColor:getComputedStyle(document.body).getPropertyValue('--interactive-accent')||'#7B6CD9';
  var rr=cx.rect(r);var rad=r1(r.height/2);
  var track=argb(cs.backgroundColor,al)||argb(cs.color,al*0.12);
  cx.add([0,rr[0],rr[1],rr[2],rr[3],cx.style({c:track,trk:1}),-1,rad],el);
  if(v>0)cx.add([0,rr[0],rr[1],r1(rr[2]*v),rr[3],cx.style({c:argb(acc.trim(),al),acc:1}),-1,rad],el);}

// 复选框：浏览器/主题画的框，记下框的样子和勾选状态；点它由渲染它的插件处理（见 tick）
function liText(li){var out='';(function w(n){for(var c=n.firstChild;c;c=c.nextSibling){
    if(c.nodeType===3)out+=c.nodeValue;else if(c.nodeType===1&&!/^(UL|OL|INPUT|BUTTON|STYLE|SCRIPT|svg)$/.test(c.tagName)&&!c.classList.contains('vt-ps')&&shown(c))w(c);}})(li);
  return out.replace(/\s+/g,' ').trim();}
function checkbox(cx,el,cs,al){var r=el.getBoundingClientRect();if(!cx.inside(r))return;
  var bs=boxStyle(cx,cs,al)||{bg:-1,b:cx.style({c:argb(cs.color,al)||'#FF888888',bw:[1,1,1,1]}),r:3};
  var ac=getComputedStyle(el,'::after');var mark=argb(ac&&ac.backgroundColor||'',al)||argb(cs.color,al)||'#FFFFFFFF';
  var li=el.closest('li');var tx=li?liText(li):'';
  var rr=cx.rect(r);cx.add([3,rr[0],rr[1],rr[2],rr[3],bs.bg,bs.b,bs.r,el.checked?1:0,tx,cx.style({c:mark})],el);}

// 图形：记下位置，稍后统一画进图集（同样的图标只画一次）
function graphic(cx,el,bgImage){var r=el.tagName==='svg'&&!bgImage?svgExtent(el):el.getBoundingClientRect();
  // 折行的行内元素：背景图（如外链图标）按「连成一条」摆，靠右的落在最后一行
  if(bgImage===true){var frs=el.getClientRects();if(frs.length>1&&getComputedStyle(el).display.indexOf('inline')===0)r=frs[frs.length-1];}if(!cx.inside(r)||cx.gfx.length>=MAX_GFX)return;
  if(r.width<2||r.height<2)return;var clip=clipOf(el,cx.root);if(!visibleIn(r,clip))return;
  // 被外层容器裁掉一部分的图形（比面板大的图表、横向滚动的画布）：只画露出来的那块
  var vis={left:r.left,top:r.top,right:r.right,bottom:r.bottom},crop=null;
  if(clip){vis={left:Math.max(r.left,clip.l),top:Math.max(r.top,clip.t),right:Math.min(r.right,clip.r),bottom:Math.min(r.bottom,clip.b)};
    if(vis.left>r.left+0.5||vis.top>r.top+0.5||vis.right<r.right-0.5||vis.bottom<r.bottom-0.5)
      crop=[(vis.left-r.left)/r.width,(vis.top-r.top)/r.height,(vis.right-r.left)/r.width,(vis.bottom-r.top)/r.height];}
  vis.width=vis.right-vis.left;vis.height=vis.bottom-vis.top;
  var rr=cx.rect(vis);var gi=cx.gfx.length;var op=[2,rr[0],rr[1],rr[2],rr[3],gi];
  cx.gfx.push({el:el,bg:bgImage==='grad'?'grad':!!bgImage,w:r.width,h:r.height,al:cx.opacity(el),op:op,crop:crop});
  cx.add(op,el);}
// 背景图按 background-size / background-position 摆（如外链后面的小图标），不是铺满整个元素
function bgPlace(g,nw,nh){var cs=getComputedStyle(g.el);var layers=cs.backgroundImage.split(/,(?![^(]*\))/);var li=0;
  for(var i=0;i<layers.length;i++)if(/url\(/.test(layers[i]))li=i;
  function pick(v){var a=v.split(/,(?![^(]*\))/);return (a[li]||a[a.length-1]).trim();}
  var size=pick(cs.backgroundSize),pos=pick(cs.backgroundPosition).split(/\s+/),rep=pick(cs.backgroundRepeat);
  var W=g.w,H=g.h,w=nw,h=nh;
  if(size==='cover'||size==='contain'){var s=size==='cover'?Math.max(W/nw,H/nh):Math.min(W/nw,H/nh);w=nw*s;h=nh*s;}
  else if(size!=='auto'&&size!=='auto auto'){var sz=size.split(/\s+/);
    function len(v,box){return /%$/.test(v)?parseFloat(v)/100*box:parseFloat(v);}
    var a=sz[0]==='auto'?null:len(sz[0],W),b=sz[1]===undefined||sz[1]==='auto'?null:len(sz[1],H);
    if(a!==null&&b!==null){w=a;h=b;}else if(a!==null){w=a;h=a*nh/nw;}else if(b!==null){h=b;w=b*nw/nh;}}
  if(rep!=='no-repeat'&&w>=W*0.9){return {x:0,y:0,w:W,h:H};}
  function at(v,box,sz){if(v===undefined)return (box-sz)/2;if(/%$/.test(v))return (box-sz)*parseFloat(v)/100;return parseFloat(v)||0;}
  return {x:at(pos[0],W,w),y:at(pos[1],H,h),w:w,h:h};}

// ── 图集 ──
// svg：把计算后的颜色、线宽写进去（主题色、currentColor 都定下来），当成图片画
var SVG_PROPS=['fill','stroke','stroke-width','stroke-linecap','stroke-linejoin','stroke-dasharray','opacity','fill-opacity','stroke-opacity','color','font-family','font-size','font-weight','text-anchor','dominant-baseline','visibility','display','transform-origin'];
// svg 按它实际画出来的范围（连线、箭头常画在 svg 自身框外：overflow:visible）。用 getScreenCTM 把图形坐标对到屏幕
function svgExtent(svg){var r=svg.getBoundingClientRect();var u={l:r.left,t:r.top,r:r.right,b:r.bottom};
  if(getComputedStyle(svg).overflow==='visible'||svg.getAttribute('overflow')==='visible'){
    svg.querySelectorAll('path,line,polyline,polygon,rect,circle,ellipse,text,image,use,foreignObject').forEach(function(e){var b=e.getBoundingClientRect();if(b.width<=0&&b.height<=0)return;
      var sw=parseFloat(getComputedStyle(e).strokeWidth)||0;u.l=Math.min(u.l,b.left-sw);u.t=Math.min(u.t,b.top-sw);u.r=Math.max(u.r,b.right+sw);u.b=Math.max(u.b,b.bottom+sw);});}
  return {left:u.l,top:u.t,width:u.r-u.l,height:u.b-u.t,right:u.r,bottom:u.b};}
function svgUrl(svg,win,sizeEl){win=win||window;var c=svg.cloneNode(true);var a=[svg].concat(Array.prototype.slice.call(svg.querySelectorAll('*'))),b=[c].concat(Array.prototype.slice.call(c.querySelectorAll('*')));
  for(var i=0;i<a.length;i++){var cs=win.getComputedStyle(a[i]);var s=b[i].getAttribute('style')||'';
    SVG_PROPS.forEach(function(p){var v=cs.getPropertyValue(p);if(v)s+=';'+p+':'+v;});b[i].setAttribute('style',s);}
  var ref=sizeEl||svg;var ext=svgExtent(ref);var m=ref.getScreenCTM?ref.getScreenCTM():null;
  var NS='http://www.w3.org/2000/svg';var root=document.createElementNS(NS,'svg');
  root.setAttribute('xmlns',NS);root.setAttribute('width',ext.width);root.setAttribute('height',ext.height);
  if(svg.id)root.setAttribute('id',svg.id);if(svg.getAttribute('class'))root.setAttribute('class',svg.getAttribute('class'));
  root.setAttribute('style',c.getAttribute('style')||'');root.style.overflow='visible';
  var g=document.createElementNS(NS,'g');
  if(m)g.setAttribute('transform','matrix('+[m.a,m.b,m.c,m.d,m.e-ext.left,m.f-ext.top].join(',')+')');
  while(c.firstChild)g.appendChild(c.firstChild);root.appendChild(g);
  return 'data:image/svg+xml;charset=utf-8,'+encodeURIComponent(new XMLSerializer().serializeToString(root));}
var GRAD_PROPS=['background-image','background-size','background-position','background-repeat','background-color','border-top-left-radius','border-top-right-radius','border-bottom-right-radius','border-bottom-left-radius','opacity'];
function gradUrl(cs,w,h){var st='width:'+w+'px;height:'+h+'px;';GRAD_PROPS.forEach(function(p){st+=p+':'+cs.getPropertyValue(p)+';';});
  var svg='<svg xmlns="http://www.w3.org/2000/svg" width="'+w+'" height="'+h+'"><foreignObject x="0" y="0" width="'+w+'" height="'+h+'"><div xmlns="http://www.w3.org/1999/xhtml" style="'+st.replace(/"/g,"'")+'"></div></foreignObject></svg>';
  return 'data:image/svg+xml;charset=utf-8,'+encodeURIComponent(svg);}
function load(url){return new Promise(function(res){var im=new Image();im.onload=function(){res(im);};im.onerror=function(){res(null);};im.src=url;setTimeout(function(){res(null);},4000);});}
async function source(g){var el=g.el;
  if(g.bg==='grad'){g.url=gradUrl(getComputedStyle(el),g.w,g.h);return await load(g.url);}
  if(g.bg){var m=/url\(["']?([^"')]+)["']?\)/.exec(getComputedStyle(el).backgroundImage);return m?await load(m[1]):null;}
  if(el.tagName==='IMG'){if(!el.complete)await new Promise(function(res){el.onload=el.onerror=res;setTimeout(res,4000);});return el.naturalWidth?el:null;}
  if(el.tagName==='CANVAS'||el.tagName==='VIDEO')return el;
  if(el.tagName==='svg')return await load(svgUrl(el));
  return null;}
// 简单的货架装箱：一页 2048×2048，从上往下一行行摆
function Atlas(dpr){this.dpr=dpr;this.pages=[];this.x=0;this.y=0;this.rowH=0;this.cv=null;this.g=null;}
Atlas.prototype.place=function(w,h){var W=Math.min(PAGE_W,Math.ceil(w*this.dpr)),H=Math.min(PAGE_H,Math.ceil(h*this.dpr));
  var s=Math.min(W/(w*this.dpr),H/(h*this.dpr));W=Math.max(1,Math.round(w*this.dpr*s));H=Math.max(1,Math.round(h*this.dpr*s));
  if(this.cv&&this.x+W>PAGE_W){this.x=0;this.y+=this.rowH+2;this.rowH=0;}
  if(!this.cv||this.y+H>PAGE_H){if(this.pages.length>=MAX_PAGES)return null;
    this.cv=document.createElement('canvas');this.cv.width=PAGE_W;this.cv.height=PAGE_H;this.cv.used=0;this.g=this.cv.getContext('2d');this.pages.push(this.cv);this.x=0;this.y=0;this.rowH=0;}
  var p={p:this.pages.length-1,x:this.x,y:this.y,w:W,h:H};this.cv.used=Math.max(this.cv.used,this.y+H);this.x+=W+2;this.rowH=Math.max(this.rowH,H);return p;};
async function drawGraphics(cx,atlas){var seen={};
  for(var i=0;i<cx.gfx.length;i++){var g=cx.gfx[i];var key=null;
    try{if(g.el.tagName==='svg'){g.url=svgUrl(g.el);key='s'+g.url;}else if(g.el.tagName==='IMG'&&!g.bg)key='i'+g.el.currentSrc+'|'+Math.round(g.w)+'x'+Math.round(g.h);
      if(key&&seen[key]){g.at=seen[key];continue;}
      if(g.el.tagName==='svg'){var src0=await load(g.url);if(!src0)continue;var p0=atlas.place(g.w,g.h);if(!p0)break;var c0=atlas.pages[p0.p].getContext('2d');c0.save();c0.globalAlpha=Math.min(1,g.al);c0.drawImage(src0,p0.x,p0.y,p0.w,p0.h);c0.restore();g.at=[p0.p,p0.x,p0.y,p0.w,p0.h];seen[key]=g.at;continue;}
      var src=await source(g);if(!src)continue;
      if(g.bg===true){var nw=src.naturalWidth||src.width,nh=src.naturalHeight||src.height;if(!nw||!nh)continue;
        var bp=bgPlace(g,nw,nh);g.op[1]=r1(g.op[1]+bp.x);g.op[2]=r1(g.op[2]+bp.y);g.op[3]=r1(bp.w);g.op[4]=r1(bp.h);g.w=bp.w;g.h=bp.h;}
      var p=atlas.place(g.w,g.h);if(!p)break;
      var c=atlas.pages[p.p].getContext('2d');c.save();c.globalAlpha=Math.min(1,g.al);
      if(g.el.tagName==='IMG'&&!g.bg){var cs=getComputedStyle(g.el);drawFit(c,src,src.naturalWidth,src.naturalHeight,p,cs.objectFit);}
      else c.drawImage(src,p.x,p.y,p.w,p.h);
      c.restore();
      // 跨域图片会让整页图集不能导出：画到一张小 canvas 上试一下，不行就擦掉
      try{c.getImageData(p.x,p.y,1,1);}catch(e){c.clearRect(p.x,p.y,p.w,p.h);continue;}
      g.at=[p.p,p.x,p.y,p.w,p.h];if(key)seen[key]=g.at;}catch(e){}}}
function drawFit(c,src,nw,nh,p,fit){if(!nw||!nh){c.drawImage(src,p.x,p.y,p.w,p.h);return;}
  if(fit==='cover'){var s=Math.max(p.w/nw,p.h/nh);var sw=p.w/s,sh=p.h/s;c.drawImage(src,(nw-sw)/2,(nh-sh)/2,sw,sh,p.x,p.y,p.w,p.h);}
  else if(fit==='contain'||fit==='scale-down'){var s2=Math.min(p.w/nw,p.h/nh);var dw=nw*s2,dh=nh*s2;c.drawImage(src,0,0,nw,nh,p.x+(p.w-dw)/2,p.y+(p.h-dh)/2,dw,dh);}
  else c.drawImage(src,p.x,p.y,p.w,p.h);}

// 页面底色（离屏宿主透明：往上找到第一个有底色的）
function pageBg(el,win){win=win||window;for(var n=el;n&&n.nodeType===1&&n!==n.ownerDocument.body;n=n.parentElement){var c=argb(win.getComputedStyle(n).backgroundColor,1);if(c&&c.slice(1,3)==='FF')return c;}
  // 离屏渲染没有外层面板：用 Obsidian 主题的页面底色
  var b=n?n.ownerDocument.body:document.body;var v=win.getComputedStyle(b).getPropertyValue('--background-primary').trim();
  return (v&&argb(v,1))||argb(win.getComputedStyle(b).backgroundColor,1)||'#FFFFFFFF';}

// ── 深色/浅色另一套颜色：把同一块复制进一个 iframe（同样的样式表，主题换一下），按顺序读颜色，不动用户看的画面 ──
async function otherTheme(cx,atlas){var dark=document.body.classList.contains('theme-dark');
  var fr=document.createElement('iframe');fr.style.cssText='position:fixed;left:0;top:0;width:'+Math.ceil(cx.rw)+'px;height:400px;opacity:0;pointer-events:none;z-index:-1;border:0;';
  document.body.appendChild(fr);
  try{var d=fr.contentDocument;d.open();d.write('<!DOCTYPE html><html><head></head><body></body></html>');d.close();
    var known=null;try{known=JSON.parse(localStorage.getItem('vt-theme-'+(dark?'light':'dark'))||'null');}catch(e){known=null;}
    var html=d.documentElement;html.className=document.documentElement.className;html.setAttribute('style',known?known.h:(document.documentElement.getAttribute('style')||''));
    // 样式表按「当前生效的规则」复制（脚本插入的规则、adoptedStyleSheets 都在里面），读不到的（跨域）复制原标签
    var sheets=Array.prototype.slice.call(document.styleSheets).concat(Array.prototype.slice.call(document.adoptedStyleSheets||[]));
    sheets.forEach(function(sh){var txt=null;try{txt=Array.prototype.map.call(sh.cssRules,function(r){return r.cssText;}).join('\n');}catch(e){txt=null;}
      if(sh.disabled)return;
      if(txt!==null){var st=d.createElement('style');if(sh.media&&sh.media.mediaText)st.media=sh.media.mediaText;st.textContent=txt;d.head.appendChild(st);}
      else if(sh.ownerNode)d.head.appendChild(d.importNode(sh.ownerNode,true));});
    var b=d.body;b.className=document.body.className.replace(/\btheme-(dark|light)\b/g,'')+' '+(dark?'theme-light':'theme-dark');
    b.setAttribute('style',known?known.b:(document.body.getAttribute('style')||''));b.style.overflow='hidden';
    // 祖先链（选择器可能依赖外层类名）：只复制外壳
    var chain=[];for(var p=cx.root.parentElement;p&&p!==document.body;p=p.parentElement)chain.unshift(p);
    var parent=b;chain.forEach(function(p){var s=d.importNode(p,false);s.removeAttribute('style');parent.appendChild(s);parent=s;});
    var copy=d.importNode(cx.root,true);parent.appendChild(copy);
    var t0=Date.now();while(Date.now()-t0<3000){if(Array.prototype.every.call(d.querySelectorAll('link[rel=stylesheet]'),function(l){return l.sheet;}))break;await sleep(50);}
    await sleep(30);
    var src=[cx.root].concat(Array.prototype.slice.call(cx.root.querySelectorAll('*'))),dst=[copy].concat(Array.prototype.slice.call(copy.querySelectorAll('*')));
    var map=new Map();for(var i=0;i<src.length&&i<dst.length;i++)map.set(src[i],dst[i]);
    var W=fr.contentWindow;var opa=new Map();
    function op2(e){if(!e||e.nodeType!==1)return 1;if(e===copy)return Number(W.getComputedStyle(e).opacity||1);var v=opa.get(e);if(v!==undefined)return v;
      v=op2(e.parentElement)*Number(W.getComputedStyle(e).opacity||1);opa.set(e,v);return v;}
    // 每个样式按第一个用到它的元素换算
    var pairs=[];
    // 换成真元素的伪元素：在另一套主题里直接读原伪元素的样式（真元素上内联的是当前主题的值）
    Array.prototype.forEach.call(copy.querySelectorAll('.vt-npb,.vt-npa'),function(e){e.classList.remove('vt-npb','vt-npa');});
    if(copy.classList)copy.classList.remove('vt-npb','vt-npa');
    function css2(el){if(el.classList&&el.classList.contains('vt-ps')){var pe=map.get(el.parentElement);if(!pe)return null;return {cs:W.getComputedStyle(pe,'::'+el.getAttribute('data-vtw')),a:op2(pe)};}
      var e2=map.get(el);if(!e2)return null;return {cs:W.getComputedStyle(e2),a:op2(e2)};}
    // 同一个样式在另一套主题里颜色不同（浅色一样、深色不一样）：拆成两个样式
    function want(o,idx,el,fn){var si=o[idx];if(si<0)return;var q=css2(el);if(!q)return;var c=fn(q.cs,q.a);if(c===null||c===undefined)return;
      if(pairs[si]===undefined||pairs[si]===null){pairs[si]=c;return;}
      if(pairs[si]===c)return;
      var ni=cx.st.length;cx.st.push(JSON.parse(JSON.stringify(cx.st[si])));pairs[ni]=c;o[idx]=ni;}
    cx.o.forEach(function(o,i){var el=cx.els[i];if(!el)return;
      if(o[0]===0){var s5=cx.st[o[5]]||{};
        if(s5.sh!==undefined)want(o,5,el,function(cs,a){var sh=cs.boxShadow.split(/,(?![^(]*\))/)[s5.sh]||'';var col=(/(rgba?\([^)]*\)|oklch\([^)]*\)|color\([^)]*\)|#[0-9a-f]+)/i.exec(sh)||[])[1];return col?argb(col,a):'';});
        else want(o,5,el,function(cs,a){return argb(cs.backgroundColor,a);});
        want(o,6,el,function(cs,a){var bw=[cs.borderTopWidth,cs.borderRightWidth,cs.borderBottomWidth,cs.borderLeftWidth].map(parseFloat);var mi=0;for(var j=1;j<4;j++)if(bw[j]>bw[mi])mi=j;
          return argb([cs.borderTopColor,cs.borderRightColor,cs.borderBottomColor,cs.borderLeftColor][mi],a);});}
      else if(o[0]===1){var e2=map.get(el);var sst=cx.st[o[6]]||{};if(e2&&o[6]>=0&&(cx.st[o[6]]||{}).mk&&el.tagName==='LI'){want(o,6,el,function(){return argb(W.getComputedStyle(e2,'::marker').color,op2(e2));});}
        else if(e2&&sst.inp===2&&!pairs[o[6]])pairs[o[6]]=argb(W.getComputedStyle(e2,'::placeholder').color,op2(e2));
        else want(o,6,el,function(cs,a){return argb(cs.color,a);});}
      else if(o[0]===3){want(o,5,el,function(cs,a){return argb(cs.backgroundColor,a);});
        want(o,6,el,function(cs,a){return argb(cs.borderTopColor,a)||argb(cs.color,a);});
        want(o,10,el,function(cs,a){return argb(W.getComputedStyle(map.get(el),'::after').backgroundColor,a);});}});
    var bg2=pageBg(copy,W);
    // svg（图标、图表）在另一套主题下颜色不同：另画一份
    if(atlas){var seenD={};for(var gi=0;gi<cx.gfx.length;gi++){var g=cx.gfx[gi];if(!g.at||(g.el.tagName!=='svg'&&g.bg!=='grad'))continue;var e3=map.get(g.el);if(!e3)continue;
      try{var u=g.bg==='grad'?gradUrl(W.getComputedStyle(e3),g.w,g.h):svgUrl(e3,W,g.el);if(u===g.url)continue;if(seenD[u]){g.atD=seenD[u];continue;}var im=await load(u);if(!im)continue;
        var p=atlas.place(g.w,g.h);if(!p)break;var c=atlas.pages[p.p].getContext('2d');c.save();c.globalAlpha=Math.min(1,op2(e3));c.drawImage(im,p.x,p.y,p.w,p.h);c.restore();
        g.atD=[p.p,p.x,p.y,p.w,p.h];seenD[u]=g.atD;}catch(e){}}}
    // 进度条填充用的主题强调色
    cx.st.forEach(function(s,i){if(s.trk&&!pairs[i]){var pe=null;cx.o.forEach(function(o,j){if(!pe&&o[0]===0&&o[5]===i)pe=map.get(cx.els[j]);});if(pe){var c3=W.getComputedStyle(pe);pairs[i]=argb(c3.backgroundColor,1)||argb(c3.color,0.12);}}
      if(s.acc&&!pairs[i]){var v=W.getComputedStyle(b).getPropertyValue('--interactive-accent').trim();if(v)pairs[i]=argb(v,1);}});
    return {dark:!dark,pairs:pairs,bg:bg2};
  }catch(e){return null;}finally{fr.remove();}}

// 图集里的整张图 → 只取露出来的那块（不改共用的图集坐标）
function cropAt(at,c){if(!at||!c)return at;return [at[0],at[1]+c[0]*at[3],at[2]+c[1]*at[4],(c[2]-c[0])*at[3],(c[3]-c[1])*at[4]];}
// ── 主流程 ──
async function extract(path,cardW,tok){learnTheme();
  // 页面在后台、不出帧（小窗收起后）：插件内容画不全——模拟器实测组件视图 0 项、Base 只有表头、
  // Tasks 查询不渲染、dataviewjs 露出源码。交半成品会盖掉卡片上好的内容 → 不取，由卡片在前台小窗里刷新
  if(document.hidden&&!(await frames()))return {ok:false,error:'needVisible'};
  var f=app.vault.getAbstractFileByPath(path);
  if(!f||!f.extension)return {ok:false,error:'missing'};
  // 缩放：正文字号缩到约 12.5（卡片上的常用字号），Obsidian 按「卡片宽 ÷ 缩放」的宽度排版——换行、比例与 Obsidian 一致
  var base=parseFloat(getComputedStyle(document.body).getPropertyValue('--font-text-size'))||parseFloat(getComputedStyle(document.body).fontSize)||16;
  var k=Math.min(1,12.5/base);var W=Math.round(cardW/k);
  var T0=Date.now();var r=f.extension==='md'?await renderMd(f,W):await renderOther(f,W);var T1=Date.now();
  if(r.noview)return {ok:false,error:'noview'};
  if(r.error)return {ok:false,error:r.error};
  // 这次已被作废（小窗关了 / 又开始了新的一次）：自己收拾，不碰新一次的东西
  if(tok!==X.tok){try{r.done&&r.done();}catch(e){}return {ok:false,error:'aborted'};}
  X.done=r.done;
  // 复用小窗里开着的视图时宽度不是 W：按实际宽度换算缩放
  // 读位置之前恢复原大小（见 renderOther 的虚拟滚动），同步读完马上缩回去——中间不让出线程，画好的行不会被收回
  if(r.unscale)r.unscale();
  var rw=r.el.getBoundingClientRect().width;if(rw>0&&Math.abs(rw-W)>2){k=cardW/rw;W=Math.round(rw);}
  var Tm=Date.now();var undo=materialize(r.el);X.tMat=Date.now()-Tm;
  try{
    var cx=new Ctx(r.el,k);cx.full=r.full;
    walkTree(cx,r.el,1);
    if(r.rescale)r.rescale();
    var T2=Date.now();
    var atlas=new Atlas(Math.min(3,(window.devicePixelRatio||2))*k);
    await drawGraphics(cx,atlas);
    if(tok!==X.tok)return {ok:false,error:'aborted'};
    var T3=Date.now();
    var other=await otherTheme(cx,atlas);
    if(tok!==X.tok)return {ok:false,error:'aborted'};
    var dark=document.body.classList.contains('theme-dark');
    var bg=pageBg(r.el);
    // 样式里的颜色变成 [浅, 深]
    cx.st.forEach(function(s,i){var c2=other?other.pairs[i]:undefined;var mine=s.c;
      var two=(c2!==undefined&&c2!==null)?(dark?[c2,mine]:[mine,c2]):[mine,mine];s.c=two;});
    var bgs=other&&other.bg?(dark?[other.bg,bg]:[bg,other.bg]):[bg,bg];
    // 图形换成图集坐标；没画成的去掉
    var ops=[];cx.o.forEach(function(o){
      if(o[0]===0){var sb=cx.st[o[5]],sbd=cx.st[o[6]];var has=function(st){return st&&(st.c[0]||st.c[1]);};if(!has(sb)&&!has(sbd))return;}
      if(o[0]!==2){ops.push(o);return;}var g=cx.gfx[o[5]];if(!g||!g.at)return;
      // 先浅色后深色：当前是深色时，当前主题画的那份是深色版，另一主题（iframe）画的是浅色版
      var lightAt=cropAt(g.at,g.crop),darkAt=cropAt(g.atD,g.crop);if(dark&&g.atD){var sw=lightAt;lightAt=darkAt;darkAt=sw;}
      ops.push([2,o[1],o[2],o[3],o[4]].concat(lightAt,darkAt?darkAt.slice(0,3):[]));});
    var H=0;ops.forEach(function(o){H=Math.max(H,o[2]+o[4]);});
    if(tok!==X.tok)return {ok:false,error:'aborted'};
    X.pages=atlas.pages;
    return {ok:true,ms:[T1-T0,T2-T1,X.tMat,T3-T2,Date.now()-T3],p:path,at:Date.now(),k:k,W:W,H:Math.ceil(Math.min(H,cx.rh)),bg:bgs,st:cx.st,o:ops,pages:atlas.pages.length,virt:r.virt?1:0,pw:atlas.pages.map(function(c){return [c.width,Math.max(1,c.used||c.height)];})};
  }finally{undo();}
}
X.page=function(i){var cv=X.pages&&X.pages[i];if(!cv)return '';
  // 只导出用到的高度
  var h=Math.max(1,cv.used||cv.height);var c2=document.createElement('canvas');c2.width=cv.width;c2.height=h;c2.getContext('2d').drawImage(cv,0,0);
  var u=c2.toDataURL('image/png');return 'png,'+u.slice(u.indexOf(',')+1);};

// 勾选待办（卡片上点的）：在阅读视图里找到第 q 条文字相同的待办，点它的勾选框——
// 由渲染它的插件处理（Tasks 的自定义状态循环、完成日期、重复任务，dataview 的设置），不直接改文件
async function tick(path,text,q){
  var f=app.vault.getAbstractFileByPath(path);if(!f||!f.extension)return {ok:false,error:'笔记不存在'};
  var t0=Date.now();while(busy()&&Date.now()-t0<20000)await sleep(100);
  var leaf=app.workspace.getLeaf('tab');
  try{
    await leaf.openFile(f,{active:false,state:{mode:'preview'}});
    var view=leaf.view;var box=view&&view.previewMode&&view.previewMode.containerEl;if(!box)return {ok:false,error:'无法打开阅读视图'};
    await settle(box);
    var sc=box.querySelector('.markdown-preview-view')||box;
    var seen=[],hit=null,n=0;
    // 阅读视图只渲染看得见的部分：一屏一屏往下找
    for(var y=0,guard=0;guard<400;guard++){
      var items=box.querySelectorAll('li');
      for(var i=0;i<items.length&&!hit;i++){var li=items[i];if(seen.indexOf(li)>=0)continue;seen.push(li);
        if(!li.querySelector(':scope input[type=checkbox]'))continue;
        if(liText(li)===text){if(n===q)hit=li;n++;}}
      if(hit)break;
      if(sc.scrollTop+sc.clientHeight>=sc.scrollHeight-2)break;
      y+=Math.max(200,sc.clientHeight-80);sc.scrollTop=y;await sleep(120);
    }
    if(!hit)return {ok:false,error:'这条待办已经变了'};
    var cb=hit.querySelector('input[type=checkbox]');if(!cb)return {ok:false,error:'这条待办不能勾选'};
    hit.scrollIntoView({block:'center'});await sleep(60);
    var changed=null,ref=app.vault.on('modify',function(m){changed=m.path;});
    try{cb.click();t0=Date.now();while(!changed&&Date.now()-t0<5000)await sleep(50);}finally{app.vault.offref(ref);}
    return changed?{ok:true,file:changed}:{ok:false,error:'插件没有响应这次勾选'};
  }catch(e){return {ok:false,error:String(e&&e.message||e)};}
  finally{try{leaf.detach();}catch(e){}}
}
X.tick=function(path,text,q){window.__vtTickOut='';
  tick(path,text,q||0).then(function(r){window.__vtTickOut=JSON.stringify(r);},function(e){window.__vtTickOut=JSON.stringify({ok:false,error:String(e)});});};

X.tok=0;
X.run=function(path,W){window.__vtStructOut='';var tok=++X.tok;
  if(X.done){try{X.done();}catch(e){}X.done=null;}
  extract(path,W||330,tok).catch(function(e){
    // 偶发失败（刚打开、插件还在加载）：等一下再试一次
    if(tok!==X.tok)return {ok:false,error:'aborted'};
    if(X.done){try{X.done();}catch(err){}X.done=null;}
    return sleep(800).then(function(){return extract(path,W||330,tok);});}).then(function(r){
    // 同一条待办文字出现多次：记下是第几个（勾选时按文字+序号找）
    if(r&&r.o){var seen={};r.o.forEach(function(o){if(o[0]===3){var t=o[9];o.push(seen[t]||0);seen[t]=(seen[t]||0)+1;}});}
    if(tok!==X.tok)return;
    window.__vtStructOut=JSON.stringify(r);},function(e){if(tok!==X.tok)return;window.__vtStructOut=JSON.stringify({ok:false,error:String(e&&e.stack||e)});});};
// 放弃/用完：清掉离屏视图，并作废还没跑完的那次（它跑完也不写结果）
X.release=function(){X.tok++;if(X.done){try{X.done();}catch(e){}X.done=null;}X.pages=[];
  // 还有人在等结果（别处发起、被作废的那次）：告诉它不用等了
  if(!window.__vtStructOut)window.__vtStructOut=JSON.stringify({ok:false,error:'aborted'});};
})();
