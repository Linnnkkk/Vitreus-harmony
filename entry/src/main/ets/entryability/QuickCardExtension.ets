import { FormExtensionAbility, formBindingData, formInfo } from '@kit.FormKit';
import { Configuration } from '@kit.AbilityKit';
import { Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { WidgetStore } from '../common/WidgetStore';

const DOMAIN = 0x0000;
const TAG = 'QuickCardExt';

// 桌面卡片 FormExtensionAbility：
// - 速记（QuickCard）：纯静态，点击由卡片 postCardAction 直达 ShareAbility，不经此处
// - 查看笔记 / 日记 / 新建笔记 / 搜索（1.5.0）：按 formId 登记种类，配置见 common/WidgetStore；
//   查看笔记每 30 分钟（updateDuration）在这里重读一次笔记，App 退后台/改配置时由界面进程主动刷新
export default class QuickCardExtension extends FormExtensionAbility {
  onAddForm(want: Want) {
    const formId = want.parameters?.[formInfo.FormParam.IDENTITY_KEY];
    const name = want.parameters?.[formInfo.FormParam.NAME_KEY];
    hilog.info(DOMAIN, TAG, 'onAddForm %{public}s', String(name));
    if (typeof formId !== 'string' || typeof name !== 'string') {
      const formData: Record<string, string> = {};
      return formBindingData.createFormBindingData(formData);
    }
    WidgetStore.setColorMode(this.context.config.colorMode);
    const filesDir = this.context.filesDir;
    const dim = want.parameters?.[formInfo.FormParam.DIMENSION_KEY];
    const config = WidgetStore.register(filesDir, formId, name, typeof dim === 'number' ? dim : 0);
    // 自定义库位置需要本进程先激活授权才读得到；首帧先给同步结果，激活后再补一次
    WidgetStore.refreshFromExtension(filesDir, formId);
    // 装完新包后系统会对已有卡片再调一次这里：App 进程是新的，后台没有 Obsidian → ↻ 改为打开小窗刷新
    WidgetStore.syncCold(filesDir, [formId]);
    return WidgetStore.bindingFor(filesDir, formId, config);
  }

  onUpdateForm(formId: string) {
    WidgetStore.setColorMode(this.context.config.colorMode);
    WidgetStore.refreshFromExtension(this.context.filesDir, formId);
    WidgetStore.syncCold(this.context.filesDir, [formId]);
  }

  // 卡片出现在桌面：后台常驻的 Obsidian 还在不在，决定 ↻ 静默刷新还是打开小窗刷新
  onChangeFormVisibility(newStatus: Record<string, number>) {
    const visible = Object.keys(newStatus).filter((id: string) => newStatus[id] === formInfo.VisibilityType.FORM_VISIBLE);
    hilog.info(DOMAIN, TAG, 'visibility %{public}s', JSON.stringify(newStatus));
    if (visible.length > 0) { WidgetStore.syncCold(this.context.filesDir, visible); }
  }

  // 卡片 ↻（非会员文字卡片）：message 事件，不拉起窗口，直接重读 Markdown
  onFormEvent(formId: string, message: string) {
    hilog.info(DOMAIN, TAG, 'onFormEvent: %{public}s %{public}s', formId, message);
    WidgetStore.setColorMode(this.context.config.colorMode);
    WidgetStore.refreshFromExtension(this.context.filesDir, formId);
  }

  // 系统切换深浅色：原生绘制的卡片颜色跟着换
  onConfigurationUpdate(config: Configuration) {
    if (WidgetStore.setColorMode(config.colorMode)) {
      WidgetStore.refreshNotes(this.context.filesDir);
    }
  }

  onRemoveForm(formId: string) {
    hilog.info(DOMAIN, TAG, 'onRemoveForm: %{public}s', formId);
    WidgetStore.remove(this.context.filesDir, formId);
  }
}
