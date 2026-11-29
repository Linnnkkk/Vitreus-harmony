// 速记小组件（1x2）：整卡点击 → postCardAction router → ShareAbility(mode=quicknote)
// 极简入口：卡片只负责识别和启动，不模拟输入界面。
let storage = new LocalStorage();

@Entry(storage)
@Component
struct QuickCard {
  @LocalStorageProp('formId') formId: string = '';
  @LocalStorageProp('quickLabel') quickLabel: string = '';
  @LocalStorageProp('quickTarget') quickTarget: string = 'Inbox.md';

  build() {
    Stack() {
      Row({ space: 6 }) {
        Column({ space: 2 }) {
          Text(this.quickLabel || '速记')
            .fontSize('16vp')
            .lineHeight('20vp')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.card_text'))
            .width('100%')
          Text(this.quickTarget)
            .fontSize('11vp')
            .lineHeight('15vp')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontColor($r('app.color.card_text'))
            .opacity(0.85)
            .width('100%')
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Text('＋')
          .fontSize('20vp')
          .fontWeight(FontWeight.Lighter)
          .fontColor($r('app.color.card_plus_fg'))
          .width(26)
          .height(26)
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.card_plus_bg'))
          .borderRadius(17)
          .flexShrink(0)
      }
      .width('100%')
      .height('100%')
      .padding({ left: 14, right: 14, top: 8, bottom: 8 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .linearGradient({
      angle: 155,
      colors: [[$r('app.color.card_bg_a'), 0], [$r('app.color.card_bg_b'), 0.58], [$r('app.color.card_bg_c'), 1]]
    })
    .onClick(() => {
      postCardAction(this, {
        'action': 'router',
        'abilityName': 'ShareAbility',
        'params': {
          'mode': 'quicknote', 'widgetForm': this.formId
        }
      });
    })
  }
}
