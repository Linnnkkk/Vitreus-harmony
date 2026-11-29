// ShareAbility 内部换页（不经 startAbility）：卡片设置页保存后直接切到小窗。
// 真机/模拟器实证（2026-11-17）：ShareAbility 在前台时对自己 startAbility，系统会把整个 ShareAbility 销毁
// （连同常驻的 Obsidian），所以同一个 Ability 内换页一律走这里。
export class ShareNav {
  static openMini: ((formId: string) => void) | null = null;
}
