import { AbilityStage, appRecovery, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 模块级入口：开启「应用恢复」，让进程因崩溃 / 冻死被系统终止后能自动重启。
 * 这是 HarmonyOS 允许第三方应用做的最强自恢复；用户在上滑清除里手动杀进程，系统不允许应用自启。
 */
export default class MyAbilityStage extends AbilityStage {
  onCreate(): void {
    try {
      // [SP-FIX-RECOVERY-EXIT] 原本传 ALWAYS_RESTART(0)，它把「主动 terminateSelf」
      // 也当成需要恢复的终止 —— 点「激活后台」后主界面退出，系统立刻又拉起一个页面。
      // 真机定位：真正让 EntryAbility 复活的是长时任务通知的 wantAgent 带了
      // UPDATE_PRESENT_FLAG（已改成 []，见 WorkerAbility.acquireKeepAlive）；
      // 这里再收窄成「只有崩溃 / 冻死」才恢复，两侧一起收紧。
      const flags: number = (appRecovery.RestartFlag.RESTART_WHEN_JS_CRASH as number)
        | (appRecovery.RestartFlag.RESTART_WHEN_APP_FREEZE as number);
      appRecovery.enableAppRecovery(
        flags as appRecovery.RestartFlag,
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