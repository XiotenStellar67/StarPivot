import { UIAbility, Want, AbilityConstant } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent, WantAgent } from '@kit.AbilityKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { WorkerCore } from '../core/WorkerCore';

/** 与 AppScope/app.json5 的 bundleName 保持一致：wantAgent 需要它 */
const WORKER_BUNDLE: string = 'com.starpivot.hdctool.xs';

/**
 * WorkerAbility —— 后台工作模块的正式入口（无窗口 UIAbility）。
 *
 * ── 为什么是 UIAbility 而不是 ExtensionAbility ──────────────────────────
 * 需要「主应用退出后仍能由 shell 拉起」，候选只有两条：
 *   · `aa test` —— 只对测试模块（entry@ohosTest）有效，这正是现在被分发类型
 *     卡死的根源；正式模块用不了。
 *   · `aa start` —— shell（uid=2000）可以拉起任意 exported 的 UIAbility，
 *     与测试框架无关，也不受 `testRunner` 限制。
 * 所以这里用**无窗口 UIAbility**：不调 loadContent、不建窗口，
 * 桌面没有图标、最近任务里没有卡片，行为上等同于后台进程。
 *
 * ── 为什么不再需要 Driver.create() ──────────────────────────────────
 * 旧 worker 靠 `Driver.create()` 拉起 `uitest start-daemon`，把进程挂进
 * 「调试会话」以获得高于普通后台进程的存活优先级。那是借用测试框架的副作用。
 * 现在改用系统**正式**机制：自己申请 dataTransfer 长时任务。
 * `backgroundTaskManager.startBackgroundRunning(context, ...)` 的第一个参数
 * 是基类 `Context`（不是 UIAbilityContext），本 Ability 的 `this.context`
 * 满足要求；`KEEP_BACKGROUND_RUNNING` 权限已在 module.json5 声明。
 *
 * 为什么 dataTransfer：主应用侧 1.2.7.31 已实测 —— 后台 45 秒仍
 * `ERR_HAS_CONTINUOUS_TASK`（跳过冻结），/v1/ping 维持 0.027~0.091s；
 * 而 multiDeviceConnection 在无真实分布式会话时约 21 秒就会被
 * `MaliciousContinuousTaskActivityCheck` 撤回并 Freeze。
 *
 * ── 生命周期纪律 ────────────────────────────────────────────────────
 * · onCreate 起服务、申请长时任务；
 * · onDestroy 停服务、停长时任务 —— 两者必须成对，否则系统会累计长时任务配额；
 * · 不实现 onWindowStageCreate（无窗口）。
 */
export default class WorkerAbility extends UIAbility {
  private core: WorkerCore | null = null;
  /** 长时任务是否已成功申请（停止时要成对调用，失败不影响 HTTP 服务） */
  private keepOn: boolean = false;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    console.info('[SP-WORKER] WorkerAbility onCreate');
    const ctx: common.Context = this.context;
    // 先把长时任务挂上：它决定这个进程能不能活过系统冻结窗口，
    // 比 HTTP 服务本身更关键。失败也要继续起服务（能服务一会儿总比不服务强）。
    this.acquireKeepAlive(ctx);
    try {
      this.core = new WorkerCore(ctx);
      this.core.start();
    } catch (e) {
      console.error('[SP-WORKER] 启动失败：' + (e as BusinessError).message);
    }
  }

  onDestroy(): void {
    console.info('[SP-WORKER] WorkerAbility onDestroy');
    try {
      if (this.core !== null) {
        this.core.stop();
        this.core = null;
      }
    } catch (e) {
    }
    if (this.keepOn) {
      // 成对释放：漏掉这一步会让系统记录的连续任务配额一直被占，
      // 累积之后后续任何长时任务申请都会失败。
      backgroundTaskManager.stopBackgroundRunning(this.context).then(() => {
        this.keepOn = false;
        console.info('[SP-WORKER] 长时任务已停止');
      }).catch((e: BusinessError) => {
        console.warn('[SP-WORKER] 停止长时任务失败：' + e.message);
      });
    }
  }

  /**
   * 申请 dataTransfer 长时任务。
   *
   * wantAgent 指向主应用入口：用户点常驻通知会回到星枢界面，
   * 而不是打开一个不存在的 worker 窗口（worker 没有窗口，指向自己会打不开）。
   */
  private acquireKeepAlive(ctx: common.Context): void {
    // 包名固定：由 AppScope/app.json5 的 bundleName 决定，与主包必须一致。
    // 这里不做动态探测 —— `Context` 上没有 abilityInfo，
    // `common.ApplicationInfo` 也不是可引用的导出类型（试过，编译报
    // "Namespace 'common' has no exported member"）。
    // 真要改包名时这条常量跟着一起改即可。
    const bundle: string = WORKER_BUNDLE;
    const info: wantAgent.WantAgentInfo = {
      wants: [
        {
          bundleName: bundle,
          abilityName: 'EntryAbility',
          // 显式指向 entry 模块：worker 自己的 Ability 没有窗口，点了会白点
          moduleName: 'entry'
        }
      ],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 20200,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    wantAgent.getWantAgent(info).then((agent: WantAgent) => {
      backgroundTaskManager.startBackgroundRunning(ctx, ['dataTransfer'], agent)
        .then(() => {
          this.keepOn = true;
          console.info('[SP-WORKER] dataTransfer 长时任务已申请');
        })
        .catch((e: BusinessError) => {
          // 申请失败不是致命：HTTP 服务照跑，只是躲不过系统冻结。
          // 状态里会体现为「疑似冻结」，用户点停止再激活可重来。
          console.warn('[SP-WORKER] 长时任务申请失败（服务仍会启动，但可能被冻结）：'
            + e.code + ' ' + e.message);
        });
    }).catch((e: BusinessError) => {
      console.warn('[SP-WORKER] getWantAgent 失败：' + e.code + ' ' + e.message);
    });
  }
}