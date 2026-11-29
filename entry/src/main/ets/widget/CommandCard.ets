// 命令按钮卡片（1x2，会员）：点一下打开 Vitreus，在 Obsidian 里执行设定的命令（common/WidgetStore.requestFor）。
// 还没设命令或不是会员：点了去设置页。长按 →「编辑」换命令。卡片不能 import，样式与其他 1x2 卡片一致。
let commandCardStorage = new LocalStorage();

@Entry(commandCardStorage)
@Component
struct CommandCard {
  @LocalStorageProp('formId') formId: string = '';
  @LocalStorageProp('label') label: string = '自定义命令';
  @LocalStorageProp('sub') sub: string = '点击设置命令';
  @LocalStorageProp('ready') ready: boolean = false;

  build() {
    Row({ space: 10 }) {
      Text('⌘')
        .fontSize('22vp')
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.card_plus_fg'))
        .flexShrink(0)

      Column({ space: 1 }) {
        Text(this.label)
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
      if (!this.ready) {
        postCardAction(this, {
          'action': 'router',
          'abilityName': 'ShareAbility',
          'params': { 'mode': 'widgetConfig', 'widgetForm': this.formId }
        });
        return;
      }
      postCardAction(this, {
        'action': 'router',
        'abilityName': 'EntryAbility',
        'params': { 'widgetForm': this.formId, 'widgetKind': 'CommandCard' }
      });
    })
  }
}
