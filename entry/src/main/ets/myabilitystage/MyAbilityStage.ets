import { AbilityStage, appRecovery, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 模块级入口：开启「应用恢复」，让进程因崩溃 / 冻屏被系统终止后能自动重启。
 * 这是 HarmonyOS 允许第三方应用做的最强自恢复；用户在上滑清除里手动杀进程，系统不允许应用自启。
 */
export default class MyAbilityStage extends AbilityStage {
  onCreate(): void {
    try {
      appRecovery.enableAppRecovery(
        appRecovery.RestartFlag.ALWAYS_RESTART,
        appRecovery.SaveOccasionFlag.SAVE_WHEN_ERROR,
        appRecovery.SaveModeFlag.SAVE_WITH_FILE
      );
      const want: Want = {
        bundleName: 'com.starpivot.hdctool.xs',
        abilityName: 'EntryAbility'
      };
      appRecovery.setRestartWant(want);
      hilog.info(0x0000, 'StarPivot', 'appRecovery enabled');
    } catch (e) {
      hilog.warn(0x0000, 'StarPivot', 'appRecovery enable failed: %{public}s', JSON.stringify(e));
    }
  }
}