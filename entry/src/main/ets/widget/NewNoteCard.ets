// 新建笔记卡片（1x2，1.5.0）：整卡点击 → EntryAbility 按卡片配置执行（common/WidgetStore.requestFor）。
// 长按 →「编辑」可选库与选项（ShareAbility 配置页）。卡片不能 import，样式与 QuickCard 保持一致。
let newNoteCardStorage = new LocalStorage();

@Entry(newNoteCardStorage)
@Component
struct NewNoteCard {
  @LocalStorageProp('formId') formId: string = '';
  @LocalStorageProp('sub') sub: string = '';

  build() {
    Row({ space: 10 }) {
      SymbolGlyph($r('sys.symbol.square_and_pencil'))
        .fontSize('22vp')
        .fontColor([$r('app.color.card_plus_fg')])
        .flexShrink(0)

      Column({ space: 1 }) {
        Text('新建笔记')
          .fontSize('17vp')  // vp：不随系统大字体放大，避免 1x2 卡片里被挤成竖排
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.card_text'))
        if (this.sub !== '') {
          Text(this.sub)
            .fontSize('11vp')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontColor($r('app.color.card_text'))
            .opacity(0.55)
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 14, top: 8, bottom: 8 })
    .alignItems(VerticalAlign.Center)
    .linearGradient({
      angle: 155,
      colors: [[$r('app.color.card_bg_a'), 0], [$r('app.color.card_bg_b'), 0.58], [$r('app.color.card_bg_c'), 1]]
    })
    .onClick(() => {
      postCardAction(this, {
        'action': 'router',
        'abilityName': 'EntryAbility',
        'params': { 'widgetForm': this.formId, 'widgetKind': 'NewNoteCard' }
      });
    })
  }
}
