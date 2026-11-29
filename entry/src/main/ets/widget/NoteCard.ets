// 查看笔记卡片（2x2 / 2x4 / 4x4，1.5.0）：在桌面显示一篇笔记。
// 数据由 WidgetStore.bindingFor 推送（state 含义见 WidgetStore.fillNote）。
//   会员：显示 Obsidian 渲染的截图（可上下滑动）；点卡片 → 玻璃小窗里的真 Obsidian（ShareAbility widgetView）
//   非会员：显示 Markdown 文字；点卡片 → 打开 App
//   会员没有 ↻：打开小窗就是刷新（关窗时画面更新）；非会员右上角 ↻ 重读文字（卡片扩展，不开窗口）
//   还没选笔记：点卡片 → 配置页
// 卡片不能 import，数据类型在此重复声明（与 WidgetStore.CardLine / CardTile 一致）。
class NoteLine {
  k: string = 'p';
  s: string = '';
  c?: string;
  img?: string;
  imgDark?: string;
  ratio?: number;
  // 原生绘制的图形块：在 Obsidian 里占的宽度（卡片宽的百分比）；一行并排的几张图
  pct?: number;
  row?: string[];
  rowRatio?: number[];
  rowPct?: number[];
  lv?: number;
  d?: number;
  ln?: number;
  cells?: string[];
  box?: boolean;
  sp?: string[][];
  gap?: number;
  tq?: number;
}

class NoteTile {
  img: string = '';
  imgDark: string = '';
  ratio: number = 1;
}

// 原生绘制（会员）：Obsidian 排好的版，按坐标画（与 WidgetStore.PaintItem / PaintBand 一致）
class PaintItem {
  t: number = 0;
  x: number = 0;
  y: number = 0;
  w: number = 0;
  h: number = 0;
  s?: string;
  z?: number;
  fw?: number;
  it?: boolean;
  dc?: string;
  mono?: boolean;
  c?: string;
  bg?: string;
  bc?: string;
  bw?: number[];
  bs?: string;
  r?: number;
  img?: string;
  iw?: number;
  ih?: number;
  ix?: number;
  iy?: number;
  on?: boolean;
  tq?: number;
  cl?: boolean;
  ox?: number;
}

class PaintBand {
  h: number = 0;
  items: PaintItem[] = [];
}

let noteCardStorage = new LocalStorage();

@Entry(noteCardStorage)
@Component
struct NoteCard {
  @LocalStorageProp('formId') formId: string = '';
  @LocalStorageProp('state') state: string = 'empty';
  @LocalStorageProp('title') title: string = '显示卡片';
  @LocalStorageProp('sub') sub: string = '';
  @LocalStorageProp('lines') lines: NoteLine[] = [];
  @LocalStorageProp('tiles') tiles: NoteTile[] = [];
  @LocalStorageProp('vip') vip: boolean = false;
  @LocalStorageProp('bands') bands: PaintBand[] = [];
  @LocalStorageProp('pbg') pbg: string = '';
  @LocalStorageProp('rcold') rcold: boolean = false;
  @LocalStorageProp('rvis') rvis: boolean = false;
  @LocalStorageProp('pcw') pcw: number = 0;

  private box(line: NoteLine): string {
    if (line.k === 'done') { return '☑'; }
    return line.c !== undefined && line.c !== '' ? '◐' : '☐';
  }

  private hintText(): string {
    if (this.state === 'noshot') { return '还没有画面，点右下角 ↻ 刷新'; }
    if (this.state === 'remote') { return '远程库笔记：打开 Vitreus 查看'; }
    if (this.state === 'view') { return '这类文件要在 Vitreus 里查看'; }
    if (this.state === 'missing') { return '笔记暂时读不到，可能已移动或删除'; }
    return '';
  }

  // 原生绘制：点复选框 → 小窗里由渲染它的插件/脚本去勾
  private tickPaint(it: PaintItem): void {
    if (!this.vip || it.tq === undefined) { this.open(); return; }
    postCardAction(this, {
      'action': 'router',
      'abilityName': 'ShareAbility',
      'params': { 'mode': 'widgetView', 'widgetForm': this.formId, 'taskText': it.s ?? '', 'taskQ': it.tq }
    });
  }

  @Builder
  paintItem(it: PaintItem) {
    if (it.t === 0) {
      Column()
        .width(it.w)
        .height(it.h)
        .position({ x: it.x, y: it.y })
        .backgroundColor(it.bg ?? Color.Transparent)
        .borderWidth({ top: (it.bw ?? [0, 0, 0, 0])[0], right: (it.bw ?? [0, 0, 0, 0])[1],
          bottom: (it.bw ?? [0, 0, 0, 0])[2], left: (it.bw ?? [0, 0, 0, 0])[3] })
        .borderColor(it.bc ?? Color.Transparent)
        .borderStyle(it.bs === 'dashed' ? BorderStyle.Dashed : (it.bs === 'dotted' ? BorderStyle.Dotted : BorderStyle.Solid))
        .borderRadius(it.r ?? 0)
    } else if (it.t === 1 && it.cl === true) {
      // 被父级裁掉一截的字：只露出看得见的部分
      Stack({ alignContent: Alignment.TopStart }) {
        Text(it.s ?? '')
          .fontSize(it.z ?? 12)
          .fontWeight(it.fw ?? 400)
          .fontStyle(it.it === true ? FontStyle.Italic : FontStyle.Normal)
          .fontFamily(it.mono === true ? 'monospace' : 'HarmonyOS Sans')
          .fontColor(it.c ?? Color.Black)
          .maxLines(1)
          .height(it.h)
          .position({ x: it.ox ?? 0, y: 0 })
      }
      .width(it.w)
      .height(it.h)
      .clip(true)
      .position({ x: it.x, y: it.y })
    } else if (it.t === 1) {
      Text(it.s ?? '')
        .fontSize(it.z ?? 12)
        .fontWeight(it.fw ?? 400)
        .fontStyle(it.it === true ? FontStyle.Italic : FontStyle.Normal)
        .decoration({ type: it.dc === 's' ? TextDecorationType.LineThrough :
          (it.dc === 'u' ? TextDecorationType.Underline : TextDecorationType.None), color: it.c ?? Color.Black })
        .fontFamily(it.mono === true ? 'monospace' : 'HarmonyOS Sans')
        .fontColor(it.c ?? Color.Black)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Clip })
        .width(it.w * 1.12 + 2)
        .height(it.h)
        .position({ x: it.x, y: it.y })
    } else if (it.t === 2) {
      Stack() {
        Image(it.img ?? '')
          .width(it.iw ?? 0)
          .height(it.ih ?? 0)
          .objectFit(ImageFit.Fill)
          .position({ x: -(it.ix ?? 0), y: -(it.iy ?? 0) })
      }
      .width(it.w)
      .height(it.h)
      .clip(true)
      .position({ x: it.x, y: it.y })
    } else if (it.t === 3) {
      Stack() {
        if (it.on === true) {
          Text('✓')
            .fontSize(Math.max(6, it.h * 0.8))
            .fontWeight(FontWeight.Bold)
            .fontColor(it.c ?? Color.White)
        }
      }
      .width(it.w)
      .height(it.h)
      .backgroundColor(it.bg ?? Color.Transparent)
      .borderWidth((it.bw ?? [1, 1, 1, 1])[0])
      .borderColor(it.bc ?? Color.Transparent)
      .borderRadius(it.r ?? 0)
      .position({ x: it.x, y: it.y })
      // 热区放大，手指好点
      .responseRegion({ x: -8, y: -8, width: it.w + 16, height: it.h + 16 })
      .onClick(() => { this.tickPaint(it); })
    }
  }

  // 原生绘制：点待办的勾选框 → 打开小窗，由 Obsidian 里渲染它的插件去勾（自定义状态、完成日期都照插件规则）
  private toggle(line: NoteLine): void {
    if (!this.vip || line.tq === undefined) { this.open(); return; }
    postCardAction(this, {
      'action': 'router',
      'abilityName': 'ShareAbility',
      'params': { 'mode': 'widgetView', 'widgetForm': this.formId, 'taskText': line.s, 'taskQ': line.tq }
    });
  }

  @Builder
  cellRow(line: NoteLine) {
    Row() {
      ForEach(line.cells ?? [], (c: string) => {
        Text(c)
          .layoutWeight(1)
          .fontSize('11vp')
          .lineHeight('15vp')
          .fontWeight(line.k === 'th' ? FontWeight.Medium : FontWeight.Normal)
          .fontColor($r('app.color.card_text'))
          .opacity(line.k === 'th' ? 0.7 : 0.9)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .padding({ right: 4 })
      })
    }
    .width('100%')
    .padding({ top: 3, bottom: 3, left: 4 })
    .backgroundColor(line.k === 'th' ? '#14808080' : Color.Transparent)
    .borderRadius(line.k === 'th' ? 4 : 0)
    .border({ width: { bottom: line.k === 'th' ? 0 : 0.5 }, color: '#33808080' })
  }

  private spanColor(f: string): ResourceStr {
    if (f.includes('m')) { return '#C99A00'; }
    return f.includes('l') || f.includes('t') ? $r('app.color.card_link') : $r('app.color.card_text');
  }

  @Builder
  richText(line: NoteLine, size: string, weight: FontWeight) {
    Text() {
      ForEach(line.sp ?? [], (p: string[]) => {
        Span(p[0] ?? '')
          .fontSize(size)
          .fontWeight((p[1] ?? '').includes('b') ? FontWeight.Bold : weight)
          .fontStyle((p[1] ?? '').includes('i') ? FontStyle.Italic : FontStyle.Normal)
          .decoration({ type: (p[1] ?? '').includes('s') ? TextDecorationType.LineThrough : TextDecorationType.None })
          .fontFamily((p[1] ?? '').includes('c') ? 'monospace' : 'HarmonyOS Sans')
          .fontColor(this.spanColor(p[1] ?? ''))
      })
    }
    .width('100%')
    .lineHeight('17vp')
    .fontColor($r('app.color.card_text'))
    .opacity(0.9)
  }

  @Builder
  lineView(line: NoteLine) {
    Column() {
      this.lineBody(line)
    }
    .width('100%')
    .margin({ top: line.gap ?? 0 })
    .padding({ left: line.box === true ? 8 : 0 })
    .border(line.box === true ? { width: { left: 2 }, color: $r('app.color.card_plus_fg') } : { width: 0 })
  }

  @Builder
  lineBody(line: NoteLine) {
    if ((line.k === 'p' || line.k === 'h' || line.k === 'li' || line.k === 'quote') && line.sp !== undefined) {
      Column() {
        this.richText(line, line.k === 'h' ? ((line.lv ?? 1) <= 1 ? '15vp' : ((line.lv ?? 1) === 2 ? '14vp' : '13vp')) : '12vp',
          line.k === 'h' ? FontWeight.Bold : FontWeight.Normal)
      }
      .width('100%')
      .padding({ left: (line.d ?? 0) * 12 })
    } else if (line.k === 'th' || line.k === 'tr') {
      this.cellRow(line)
    } else if (line.k === 'code') {
      Text(line.s)
        .width('100%')
        .fontSize('10.5vp')
        .lineHeight('14vp')
        .fontFamily('monospace')
        .fontColor($r('app.color.card_text'))
        .opacity(0.85)
        .padding(6)
        .borderRadius(6)
        .backgroundColor('#14808080')
    } else if (line.k === 'co') {
      Text(line.s)
        .width('100%')
        .fontSize('12vp')
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.card_text'))
        .opacity(0.8)
        .padding({ left: 7, top: 2 })
        .border({ width: { left: 2 }, color: $r('app.color.card_plus_fg') })
    } else if ((line.k === 'todo' || line.k === 'done') && line.tq !== undefined) {
      Row({ space: 6 }) {
        Text(this.box(line))
          .fontSize('14vp')
          .fontColor($r('app.color.card_text'))
          .opacity(line.k === 'done' ? 0.5 : 0.9)
          .onClick(() => { this.toggle(line); })
        Text(line.s)
          .layoutWeight(1)
          .fontSize('12vp')
          .lineHeight('17vp')
          .fontColor($r('app.color.card_text'))
          .opacity(line.k === 'done' ? 0.5 : 0.9)
          .decoration({ type: line.k === 'done' ? TextDecorationType.LineThrough : TextDecorationType.None })
      }
      .width('100%')
      .padding({ left: (line.d ?? 0) * 12 })
    } else if (line.k === 'img' && line.row !== undefined) {
      // 原生绘制：并排的几张图（宽度按 Obsidian 里的比例）
      Row({ space: 4 }) {
        ForEach(line.row, (src: string, i: number) => {
          Image(src)
            .width(((line.rowPct ?? [])[i] ?? 30) + '%')
            .aspectRatio((line.rowRatio ?? [])[i] ?? 1)
            .objectFit(ImageFit.Cover)
            .borderRadius(4)
        })
      }
      .width('100%')
    } else if (line.k === 'img' && line.pct !== undefined) {
      Row() {
        Image(line.img ?? '')
          .width(line.pct + '%')
          .aspectRatio(line.ratio ?? 1)
          .objectFit(ImageFit.Contain)
          .borderRadius(4)
      }
      .width('100%')
    } else if (line.k === 'img') {
      // 2×4：插件代码块（Obsidian 渲染的图，浅色/深色两套按系统模式显示）
      Stack() {
        Image(line.img ?? '')
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Fill)
        Image(line.imgDark ?? line.img ?? '')
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Fill)
          .opacity($r('app.float.vt_card_dark_opacity'))
      }
      .width('100%')
      .aspectRatio(line.ratio ?? 1)
      .borderRadius(6)
      .clip(true)
    } else if (line.k === 'gap') {
      Blank().height(5)
    } else if (line.k === 'quote') {
      Row() {
        Text(line.s)
          .fontSize('12vp')
          .lineHeight('17vp')
          .fontColor($r('app.color.card_text'))
          .opacity(0.72)
      }
      .width('100%')
      .padding({ left: 7 })
      .border({ width: { left: 2 }, color: $r('app.color.card_plus_fg') })
    } else {
      Text(line.k === 'todo' || line.k === 'done' ? this.box(line) + ' ' + line.s : line.s)
        .width('100%')
        .fontSize(line.k === 'h' ? ((line.lv ?? 1) <= 1 ? '15vp' : ((line.lv ?? 1) === 2 ? '14vp' : '13vp')) : '12vp')
        .lineHeight(line.k === 'h' ? '20vp' : '17vp')
        .padding({ left: (line.d ?? 0) * 12 })
        .fontWeight(line.k === 'h' ? FontWeight.Bold : FontWeight.Normal)
        .fontColor($r('app.color.card_text'))
        .opacity(line.k === 'done' ? 0.5 : 0.9)
        .decoration({ type: line.k === 'done' ? TextDecorationType.LineThrough : TextDecorationType.None })
        .margin({ top: line.k === 'h' ? 2 : 0 })
    }
  }

  // 会员 ↻：call 把 App 拉到后台，用后台常驻的 Obsidian 静默刷新，不出现任何窗口。
  // 上次发现后台没有 Obsidian（rcold）：直接打开小窗刷新、刷完自动收起（后台拉不起窗口，只能由卡片点）
  // rvis：卡片内容只在前台小窗里取（见 NoteStruct.needsForeground），↻ 直接打开小窗刷新、刷完自动收起
  private refreshPaint(): void {
    if (this.rcold || this.rvis) {
      postCardAction(this, {
        'action': 'router',
        'abilityName': 'ShareAbility',
        'params': { 'mode': 'widgetView', 'widgetForm': this.formId, 'vtRefresh': 'true' }
      });
      return;
    }
    postCardAction(this, {
      'action': 'call',
      'abilityName': 'WidgetBgAbility',
      'params': { 'method': 'refresh', 'formId': this.formId }
    });
  }

  private refresh(): void {
    // 文字卡片（会员选的轻量卡片）的 ↻：message 事件交给卡片扩展重读 Markdown，不拉起任何窗口（Obsidian 渲染的卡片走 refreshPaint）
    postCardAction(this, {
      'action': 'message',
      'params': { 'op': 'refresh' }
    });
  }

  private open(): void {
    // 带变量的笔记今天还没建：点一下重新检查（建好后就显示内容）
    if (this.state === 'nofile') { this.refresh(); return; }
    if (this.state === 'rebind' || this.state === 'empty' || this.state === 'locked' || this.state === 'lockedTarget') {
      postCardAction(this, {
        'action': 'router',
        'abilityName': 'ShareAbility',
        'params': { 'mode': 'widgetConfig', 'widgetForm': this.formId }
      });
      return;
    }
    if (this.vip) {
      // 小窗由 ShareAbility 承载（透明窗口，系统开合动画只有小窗本身；Obsidian 常驻复用）
      postCardAction(this, {
        'action': 'router',
        'abilityName': 'ShareAbility',
        'params': { 'mode': 'widgetView', 'widgetForm': this.formId }
      });
      return;
    }
    postCardAction(this, {
      'action': 'router',
      'abilityName': 'EntryAbility',
      'params': { 'widgetForm': this.formId, 'widgetKind': 'NoteCard' }
    });
  }

  // 右上角 ↻：小圆钮，热区 40x40
  @Builder
  paintRefreshButton() {
    Row() {
      Text('↻')
        .fontSize('14vp')
        .fontColor(Color.White)
        .textAlign(TextAlign.Center)
        .width(26)
        .height(26)
        .borderRadius(13)
        .backgroundColor('#66000000')
    }
    .width(44)
    .height(44)
    .justifyContent(FlexAlign.End)
    .alignItems(VerticalAlign.Bottom)
    .padding({ bottom: 6, right: 6 })
    // 右下角（不挡标题）
    .position({ x: '100%', y: '100%' })
    .translate({ x: -44, y: -44 })
    .onClick(() => { this.refreshPaint(); })
  }

  @Builder
  refreshButton(onImage: boolean) {
    Row() {
      Text('↻')
        .fontSize('14vp')
        .fontColor(onImage ? Color.White : $r('app.color.card_text'))
        .textAlign(TextAlign.Center)
        .width(26)
        .height(26)
        .borderRadius(13)
        .backgroundColor(onImage ? '#66000000' : Color.Transparent)
    }
    .width(40)
    .height(40)
    .justifyContent(FlexAlign.End)
    .alignItems(VerticalAlign.Bottom)
    .padding({ bottom: 6, right: 6 })
    // 右下角（和 Obsidian 渲染的卡片一致）
    .position({ x: '100%', y: '100%' })
    .translate({ x: -40, y: -40 })
    .onClick(() => { this.refresh(); })
  }

  // 画好的版：上下滑。w < 0 = 卡片宽
  @Builder
  paintList(w: number) {
    List() {
      ForEach(this.bands, (band: PaintBand) => {
        ListItem() {
          Stack({ alignContent: Alignment.TopStart }) {
            ForEach(band.items, (it: PaintItem) => {
              this.paintItem(it)
            })
          }
          .width('100%')
          .height(band.h)
        }
        .width('100%')
      })
    }
    .width(w < 0 ? '100%' : w)
    .height('100%')
    .edgeEffect(EdgeEffect.None)
    .scrollBar(BarState.Off)
    .backgroundColor(this.pbg !== '' ? this.pbg : Color.Transparent)
  }

  build() {
    Stack({ alignContent: Alignment.TopEnd }) {
      if (this.state === 'paint') {
        // 会员：Obsidian 排好的版（字、色块、图标、图片按原位置），上下滑动；内容比卡片宽时还能左右滑
        if (this.pcw > 0) {
          List() {
            ListItem() {
              this.paintList(this.pcw)
            }
            .height('100%')
          }
          .listDirection(Axis.Horizontal)
          .width('100%')
          .height('100%')
          .edgeEffect(EdgeEffect.None)
          .scrollBar(BarState.Off)
          .backgroundColor(this.pbg !== '' ? this.pbg : Color.Transparent)
        } else {
          this.paintList(-1)
        }

        if (this.sub !== '') {
          Text(this.sub)
            .fontSize('10vp')
            .fontColor(Color.White)
            .maxLines(1)
            .constraintSize({ maxWidth: '80%' })
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(8)
            .backgroundColor('#66000000')
            .position({ x: 6, y: '100%' })
            .translate({ y: -24 })
        }
        this.paintRefreshButton()
      } else if (this.state === 'img') {
        // 会员：整张卡片都是 Obsidian 的画面（标题也在画面里），上下滑动；浅色/深色两套按系统模式显示
        List() {
          ForEach(this.tiles, (tile: NoteTile) => {
            ListItem() {
              Stack() {
                Image(tile.img)
                  .width('100%')
                  .height('100%')
                  .objectFit(ImageFit.Fill)
                Image(tile.imgDark)
                  .width('100%')
                  .height('100%')
                  .objectFit(ImageFit.Fill)
                  .opacity($r('app.float.vt_card_dark_opacity'))
              }
              .width('100%')
              .aspectRatio(tile.ratio)
            }
            .width('100%')
          }, (tile: NoteTile) => tile.img + tile.imgDark)
        }
        .width('100%')
        .height('100%')
        .edgeEffect(EdgeEffect.None)

        if (this.sub !== '') {
          Text(this.sub)
            .fontSize('10vp')
            .fontColor(Color.White)
            .maxLines(1)
            .constraintSize({ maxWidth: '80%' })
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(8)
            .backgroundColor('#66000000')
            .position({ x: 6, y: '100%' })
            .translate({ y: -24 })
        }
      } else if (this.state === 'locked' || this.state === 'lockedTarget') {
        // 非会员：和 Obsidian 官方卡片一样，只是打开这篇笔记的按钮（点一下进 App）
        Column({ space: 8 }) {
          Image($r('app.media.foreground'))
            .width(30)
            .height(30)
            .borderRadius(9)
            .opacity(0.88)
            .objectFit(ImageFit.Contain)
          Text(this.title)
            .fontSize('15vp')
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.card_text'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.Center)
            .padding({ left: 10, right: 10 })
          Text('会员功能 · 点击了解')
            .fontSize('11vp')
            .fontColor($r('app.color.card_text'))
            .opacity(0.5)
            .maxLines(1)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
      } else if (this.state === 'nofile') {
        // 带变量的笔记（如 {{今天}}）：今天对应的文件还没建
        Column({ space: 6 }) {
          Text(this.title)
            .fontSize('15vp')
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.card_text'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.Center)
            .padding({ left: 10, right: 10 })
          Text('未创建文件')
            .fontSize('12vp')
            .fontColor($r('app.color.card_text'))
            .opacity(0.6)
          if (this.sub !== '') {
            Text(this.sub)
              .fontSize('10vp')
              .fontColor($r('app.color.card_text'))
              .opacity(0.45)
              .maxLines(1)
          }
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)

        this.refreshButton(false)
      } else if (this.state === 'empty' || this.state === 'rebind') {
        Column({ space: 8 }) {
          Image($r('app.media.foreground'))
            .width(30)
            .height(30)
            .borderRadius(9)
            .opacity(0.88)
            .objectFit(ImageFit.Contain)
          Text('显示卡片')
            .fontSize('15vp')
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.card_text'))
          Text(this.state === 'rebind' ? 'WebDAV 连接已变更，点击重新选择' : '点击选择要显示的笔记')
            .textAlign(TextAlign.Center)
            .padding({ left: 8, right: 8 })
            .fontSize('12vp')
            .fontColor($r('app.color.card_text'))
            .opacity(0.6)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
      } else {
        // 文字卡片（非会员，或还没有画面）
        Column() {
          Row({ space: 6 }) {
            Text(this.title)
              .fontSize('14vp')
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.card_text'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
            if (this.sub !== '') {
              Text(this.sub)
                .fontSize('10vp')
                .fontColor($r('app.color.card_text'))
                .opacity(0.5)
                .maxLines(1)
                .constraintSize({ maxWidth: '45%' })
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
          }
          .width('100%')
          .margin({ bottom: 4 })

          List({ space: 2 }) {
            if (this.lines.length === 0 && this.state === 'ok') {
              ListItem() {
                Text('（空白笔记）')
                  .fontSize('12vp')
                  .fontColor($r('app.color.card_text'))
                  .opacity(0.5)
              }
            }
            ForEach(this.lines, (line: NoteLine) => {
              ListItem() {
                this.lineView(line)
              }
              .width('100%')
            })
          }
          .width('100%')
          .layoutWeight(1)

          if (this.hintText() !== '') {
            Text(this.hintText())
              .fontSize('12vp')
              .fontColor($r('app.color.card_text'))
              .opacity(0.6)
              .maxLines(2)
              .margin({ top: 4 })
          }
        }
        .width('100%')
        .height('100%')
        .padding({ left: 10, right: 10, top: 9, bottom: 8 })

        // 文字卡片都有 ↻（卡片扩展重读文件，不开窗口）
        this.refreshButton(false)
      }
    }
    .width('100%')
    .height('100%')
    .linearGradient({
      angle: 155,
      colors: [[$r('app.color.card_bg_a'), 0], [$r('app.color.card_bg_b'), 0.58], [$r('app.color.card_bg_c'), 1]]
    })
    .onClick(() => { this.open(); })
  }
}
