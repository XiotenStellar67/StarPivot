import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { KeepAlive } from '../common/KeepAlive';
import { Notifier, AuthStore } from 'starpivot_common';
import { ShizukuCompat } from '../common/ShizukuCompat';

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
    // [SP-FIX-SHAREPATH] 界面进程必须自己把 AuthStore 的共享路径立起来。
    //
    // 之前 init() 只在 ApiServer 里调用 —— 那是网关侧的初始化。可授权页在
    // 界面进程读 listPending()，sharedPath 一直是空串，syncFromDisk() 在
    // 第一行就 return，于是「待授权」永远显示为空：文件里明明躺着 pending，
    // 界面上一个都没有，用户点了同意也没得点。
    try {
      AuthStore.get().initRead(this.context);
    } catch (e) {
      // 读不到队列就当作空，不影响应用本身启动
    }
    // [SP-FORM] 冷启动也要认卡片参数。用户常常是「应用被划掉 → 点卡片」，
    // 这条路走的是 onCreate，不是 onNewWant —— 只处理后者等于没修。
    this.takeCardWant(want);
    // [SP-SHIZUKU-RELAY] 卓易通里的存根通过 starpivot://exec 请求宿主执行命令。
    // 冷启动和热启动都要接；这里只把请求递给页面上的确认浮层，绝不直接执行。
    ShizukuCompat.deliverWant(want);
  }

  /** 把卡片带来的 requestId 递给页面（冷启动与热启动共用） */
  private takeCardWant(want: Want): void {
    try {
      // 卡片走 fromCard，通知走 fromNotify —— 两条入口都必须认，
      // 否则「点通知进去批准不了」就是因为参数在中途被丢掉了。
      const card: string = want.parameters === undefined ? '' : String(want.parameters['fromCard']);
      const notify: string = want.parameters === undefined ? '' : String(want.parameters['fromNotify']);
      if (card !== 'auth' && notify !== 'auth-pending') {
        return;
      }
      const rid: string = want.parameters === undefined ? '' : String(want.parameters['requestId']);
      AppStorage.setOrCreate<string>('cardAuthReqId', rid);
      AppStorage.setOrCreate<number>('cardAuthAt', Date.now());
    } catch (e) {
      // 参数异常不该影响 ability 正常启动
    }
  }

  onSaveState(state: AbilityConstant.StateType, wantParams: Record<string, Object>): AbilityConstant.OnSaveResult {
    // 应用恢复时允许保存页面栈与临时数据；星枢的连接配置都在 preferences 里，这里只放行
    return AbilityConstant.OnSaveResult.ALL_AGREE;
  }
  /**
   * [SP-FORM] 卡片点进来会走这里。
   *
   * launchType 是 singleton，所以 startAbility 不会重建实例，只会回调 onNewWant。
   * 卡片把 requestId 带过来，这里通过 AppStorage 递给页面 —— 页面据此直接弹出
   * 那一条，而不是等轮询按「队列第一条」猜。
   */
  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.takeCardWant(want);
      ShizukuCompat.deliverWant(want);
    } catch (e) {
      // 参数异常不该影响 ability 正常切前台
    }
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
