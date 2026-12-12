import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { KeepAlive } from '../common/KeepAlive';
import { Notifier } from 'starpivot_common';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x0000, 'testTag', '%{public}s', 'Ability onCreate');
    // [SP-FIX-NOTIFY] 通知权限只有带界面的进程能申请，worker 里调会直接失败。
    // 所以在这里要一次：以后 worker 在后台收到外部调用时，才有办法把
    // 「有人等你授权」推到通知栏 —— 否则用户得自己想起来回来看。
    // 用户拒绝也不影响任何功能，只是没有提醒。
    Notifier.requestPermission(this.context).then((on: boolean) => {
      hilog.info(0x0000, 'testTag', '[SP-NOTIFY] 通知权限: %{public}s', on ? '已开启' : '未开启');
    }).catch(() => {
      // 权限申请失败按「没有提醒」处理
    });
  }

  onSaveState(state: AbilityConstant.StateType, wantParams: Record<string, Object>): AbilityConstant.OnSaveResult {
    // 应用恢复时允许保存页面栈与临时数据；星枢的连接配置都在 preferences 里，这里只放行
    return AbilityConstant.OnSaveResult.ALL_AGREE;
  }
  onDestroy(): void {
    hilog.info(0x0000, 'testTag', '%{public}s', 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // Main window is created, set main page for this ability
    hilog.info(0x0000, 'testTag', '%{public}s', 'Ability onWindowStageCreate');

    try {
      const mainWin: window.Window = windowStage.getMainWindowSync();
      // [DSH-FIX-P06] 兜底异步 Promise rejection
      mainWin.setWindowKeepScreenOn(true).catch(() => {});
    } catch (e) {
    }

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(0x0000, 'testTag', 'Failed to load the content. Cause: %{public}s', JSON.stringify(err) ?? '');
        return;
      }
      hilog.info(0x0000, 'testTag', 'Succeeded in loading the content.');
    });

    // 沉浸式：窗口铺满整屏，两条系统栏全透明，让页面自己的背景一直铺到屏幕物理边缘
    try {
      const win = windowStage.getMainWindowSync();
      win.setWindowBackgroundColor('#26262A');
      win.setWindowLayoutFullScreen(true).then(() => {
        hilog.info(0x0000, 'testTag', 'window layout full screen ok');
      }).catch((e: Error) => {
        hilog.warn(0x0000, 'testTag', 'setWindowLayoutFullScreen failed: %{public}s', JSON.stringify(e));
      });
      // [DSH-FIX-P06] 兜底异步 Promise rejection
      win.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        statusBarContentColor: '#F2F2F4',
        navigationBarColor: '#00000000',
        navigationBarContentColor: '#F2F2F4'
      }).catch(() => {});
    } catch (e) {
      hilog.warn(0x0000, 'testTag', 'window style setup failed: %{public}s', JSON.stringify(e));
    }
  }

  onWindowStageDestroy(): void {
    // Main window is destroyed, release UI related resources
    hilog.info(0x0000, 'testTag', '%{public}s', 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    // Ability has brought to foreground
    hilog.info(0x0000, 'testTag', '%{public}s', 'Ability onForeground');
    // 回到前台对一次账：保活若被系统撤掉，这里会重新申请
    try {
      if (KeepAlive.isRunning()) {
        KeepAlive.reassert(this.context);
      }
    } catch (e) {
    }
  }

  onBackground(): void {
    // Ability has back to background
    hilog.info(0x0000, 'testTag', '%{public}s', 'Ability onBackground');
  }
}
