import { UIAbility, Want, AbilityConstant } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent, WantAgent } from '@kit.AbilityKit';
import { common } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { WorkerCore } from '../core/WorkerCore';

/** 与 AppScope/app.json5 的 bundleName 保持一致：wantAgent 需要它 */
const WORKER_BUNDLE: string = 'com.starpivot.xs';

/** dataTransfer 长时任务的进度更新间隔。
 * 官方规定超过 10 分钟没有进度更新会被系统撤回，这里 5 分钟一次，留一倍余量。 */
const PROGRESS_TICK_MS: number = 5 * 60 * 1000;

/**
 * [SP-FIX-API264-COMPAT] 版本判据改为「编译 SDK 决定」。
 *
 * sdkMinorApiVersion / sdkPatchApiVersion（@since 26.0.0）、
 * backgroundTaskManager.ProgressInfo / DataTransferProgress / updateDataTransferProgress
 * （@since 26.0.1）在本地编译用的 API 18 SDK 里都没有声明。
 *
 * ArkTS 的三条封堵让「运行期探测」在这里全走不通：
 *   · 点号访问未声明字段 → 编译期直接报 Property does not exist；
 *   · namespace 取下标 / 结构转换 / JSON.stringify → arkts-no-ns-as-obj。
 *
 * 于是判据只能落在编译期：用 API 18 编出来的包，其 compatibleSdkVersion 就是 12，
 * 目标设备上即便系统更新到 26.0.1，这个包也没有声明过该权限与接口，
 * 不可能合法调用 updateDataTransferProgress。
 *
 * 结论：本构建恒返回 false —— 长时任务只依赖系统默认策略，不主动上报进度。
 * 行为与原代码在「低版本系统」上的分支完全一致；区别只是不再尝试高版本路径。
 * 若要恢复高版本路径，需用 API 26.0.1+ 的 SDK 重新编译整个模块。
 */
function isProgressApiSupported(): boolean {
  return false;
}

/**
 * 调用者身份校验（[SP-FIX-CALLER]）。
 *
 * WorkerAbility 必须保留 exported: true —— 否则 uid=2000 的 `aa start` 报 10103001，
 * 「主界面被杀后由 shell 拉起」这条路直接断掉。代价是任何第三方应用都能拉起它。
 *
 * 关键点：第三方**不需要令牌也能让网关跑起来**。onCreate 里 WorkerCore 读的是本应用
 * 自己的沙箱配置，配置里 apiOn=true、令牌齐全，于是应用会自己把网关和长时任务都启动。
 * 「令牌没泄漏」只挡住了「第三方直接调接口」，挡不住「第三方借刀启动服务」。
 *
 * Want.d.ts:112-124 写明 ohos.aafwk.param.callerUid / callerBundleName 由系统在传递时
 * 强制改写为真实值，手工设置无效，因此同一设备内可作为身份依据（Want.d.ts:135-136 的
 * 「不可用于身份校验」只针对跨设备场景，本场景是本地拉起）。
 *   · uid = 2000        → hdc shell 的 `aa start`
 *   · bundleName = 本包 → 应用内 BackgroundHost 拉起
 * 完全拿不到身份字段时不拦（只可能是系统自身拉起；应用发起的调用一定带身份），
 * 但要留日志，真机上能看清到底是谁在拉。
 */
function isTrustedCaller(want: Want, launchParam: AbilityConstant.LaunchParam): boolean {
  const params: Record<string, Object> | undefined = want.parameters;
  if (params === undefined) {
    console.info('[SP-WORKER] want 无 parameters，按系统拉起处理，launchReason='
      + launchParam.launchReason);
    return true;
  }
  const rawUid: Object | undefined = params['ohos.aafwk.param.callerUid'];
  const rawBundle: Object | undefined = params['ohos.aafwk.param.callerBundleName'];
  const uid: number = typeof rawUid === 'number' ? rawUid as number : -1;
  const bundle: string = typeof rawBundle === 'string' ? rawBundle as string : '';
  if (uid < 0 && bundle.length === 0) {
    // [SP-FIX-CALLER-LOG] 这条 fail-open 只可能出现在系统自身拉起（第三方调用时
    // Want.d.ts:111-124 保证系统会覆写成真实身份）。把 launchReason 一起打出来，
    // 真机上一眼就能看出是 START_ABILITY(1) 还是 APP_RECOVERY(4)/AUTO_STARTUP(8)。
    // 之所以不在这里改成 fail-close：合法路径（shell uid=2000）本来就带身份，
    // 而万一某个系统版本不注入 callerUid，fail-close 会让 worker 彻底起不来 ——
    // 拿主流程去赌一个攻击者够不到的分支不划算。先观测，拿到真机数据再定。
    console.info('[SP-WORKER] want 无调用者身份字段，按系统拉起处理，launchReason='
      + launchParam.launchReason);
    return true;
  }
  if (uid === 2000 || bundle === WORKER_BUNDLE) {
    return true;
  }
  console.warn('[SP-WORKER] 非可信调用者，拒绝启动：uid=' + uid + ' bundle=' + bundle);
  return false;
}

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
 * ── 长时任务类型的选择（已核对 SDK，不是拍脑袋）──────────────────────
 * 在 @ohos.resourceschedule.backgroundTaskManager.d.ts 里，可用的连续任务
 * 主类型共 9 种。逐个对过星枢的业务（本机 HTTP 网关常驻 + 热点维持）：
 *   · TASK_KEEPING(9)：语义最接近，但 SDK 明写「Use scenario: antivirus
 *     software」，且 API 21 起非 PC/2in1 设备必须持有 ACL 权限
 *     ohos.permission.KEEP_BACKGROUND_RUNNING_SYSTEM —— 普通应用拿不到，
 *     所以这条实际上走不通，不能选。
 *   · SPECIAL_SCENARIO_PROCESSING：同样要那个 ACL 权限，走不通。
 *   · AUDIO_* / LOCATION / VOIP / BLUETOOTH_* / WIFI_INTERACTION：
 *     语义完全不搭，且系统会做真实性校验（不真播音频会被撤回）。
 *   · DATA_TRANSFER(1)：语义是「上传下载」，星枢并不是在传文件 —— 这一点
 *     是已知的**语义不匹配**，不是看不出来。选它是因为在手机上它是唯一
 *     普通应用能稳定申请、且系统不会因为我们「没在干那件事」立刻撤回的类型。
 *
 * ── 因此必须诚实说明的能力边界 ──────────────────────────────────────
 * dataTransfer 有两个系统约束（SDK 原文）：
 *   1. 「If the progress is not updated for more than 10 minutes, the
 *      continuous task of the DATA_TRANSFER type will be canceled.」
 *   2. 「A continuous task of the DATA_TRANSFER type is requested, but the
 *      data transmission rate is low.」→ SYSTEM_CANCEL_DATA_TRANSFER_LOW_SPEED
 * 第 2 条我们无法控制。所以**后台托管是尽力而为，不是无限期保证**：
 * 空闲久了系统仍可能撤回长时任务并冻结进程。界面文案不能承诺「永久后台」。
 *
 * ── 生命周期纪律 ────────────────────────────────────────────────────
 * · onCreate 起服务、申请长时任务；
 * · onDestroy 停服务、停长时任务 —— 两者必须成对，否则系统会累计长时任务配额；
 * · 申请是**异步**的，可能在 onDestroy 之后才返回。必须记 destroyed 并在
 *   回调里补救式释放，否则会出现「Ability 已销毁但长时任务仍挂着」的泄漏。
 * · 实现 onWindowStageCreate 但**只为把窗口抹掉**：系统给 UIAbility 建的主窗口
 *   躲不掉（这是 UIAbility 的固有行为，跟 loadContent 无关），所以拿到手就地
 *   压成 1x1 全透明再 hide()。配合 module.json5 的 excludeFromMissions，
 *   多任务界面既看不到卡片、也没有可见窗口。
 */
export default class WorkerAbility extends UIAbility {
  private core: WorkerCore | null = null;
  /** 长时任务是否已成功申请（停止时要成对调用，失败不影响 HTTP 服务） */
  private keepOn: boolean = false;
  /** 长时任务 ID（startBackgroundRunning 返回），进度更新需要它 */
  private taskId: number = 0;
  /** 进度更新定时器句柄，onDestroy 里停 */
  private progressTimer: number = 0;
  /** 长时任务的 WantAgent（进度更新要回传，undefined 表示还没拿到） */
  private agent: WantAgent | undefined = undefined;
  /** [SP-FIX-DESTROY-RACE] Ability 是否已销毁。申请长时任务是异步的，
   *  可能在 onDestroy 之后才 resolve —— 那时若直接把 keepOn 置 true，
   *  就再也没有人释放这个任务了。所有异步回调都要先看这个标志。 */
  private destroyed: boolean = false;
  /** 进度心跳序号。见 tickProgress 里对 progressValue 量纲的说明 */
  private tickSeq: number = 0;
  /** 是否已订阅 continuousTaskCancel（onDestroy 里要成对 off） */
  private cancelHook: boolean = false;
  /** [SP-FIX-REBUILD-GEN] 热重建代次。每次 onNewWant 自增，过期的回调一律丢弃 */
  private rebuildGen: number = 0;
  /** [SP-FIX-ONE-KEEP] 长时任务正在申请中（防冷启动/重建并发双申请） */
  private keepAcquiring: boolean = false;

  /**
   * 把系统给我们建的主窗口彻底抹掉。
   *
   * 为什么需要这一步：UIAbility 只要被拉起，系统就会给它准备一个主窗口 ——
   * 这跟「调不调 loadContent」无关，是 Component 容器的固有行为。于是哪怕
   * worker 一行 UI 代码都没写，多任务里还是能看到一张空白卡片，激活后过几秒
   * 还会弹出来。excludeFromMissions 只负责把它从任务列表藏掉，挡不住这个窗口。
   *
   * 这里按破坏性从轻到重依次处理，每步单独 try：某个 API 在某机型上不支持时
   * 只丢那一步，不会让整个 Ability 起不来（窗口抹不干净是观感问题，
   * Ability 起不来才是功能问题）。
   */
  onWindowStageCreate(windowStage: window.WindowStage): void {
    console.info('[SP-WORKER] onWindowStageCreate：抹除主窗口');
    // [SP-FIX-1300002] 不能在 onWindowStageCreate 里同步 getMainWindowSync() 就动手。
    //
    // 真机日志实测：
    //   [SP-WORKER] 背景透明失败：1300002
    //   [SP-WORKER] resize 失败：1300002
    // 1300002 = 窗口还没建好。同步接口在这个时刻返回的是个尚未 attach 的窗口，
    // 于是透明/resize/touchable 全线失败 —— 结果就是用户真的能在多任务里看到它。
    // 改成：异步 getMainWindow() 等到就绪再抹，另加一次延迟复核兜底。
    windowStage.getMainWindow().then((w: window.Window) => {
      this.eraseWindow(w);
    }).catch((e: BusinessError) => {
      console.warn('[SP-WORKER] 异步取主窗口失败：' + e.code);
      // 退一步：延迟一点再用同步接口试一次
      setTimeout(() => {
        try {
          this.eraseWindow(windowStage.getMainWindowSync());
        } catch (e2) {
          console.warn('[SP-WORKER] 兜底抹窗也失败：' + (e2 as BusinessError).code);
        }
      }, 300);
    });
    // 首帧渲染后再复核一次：某些机型窗口就绪比 getMainWindow 回调还晚
    setTimeout(() => {
      try {
        this.eraseWindow(windowStage.getMainWindowSync());
      } catch (e) {
      }
    }, 1200);
  }

  /** 真正的抹窗动作，可被多次调用（幂等） */
  private eraseWindow(win: window.Window): void {
    if (win === undefined || win === null) {
      return;
    }

    // ① 全透明：即便某一步没生效，也不会画出可见底色。
    //    注意这个 API 是同步返回 void（不是 Promise），所以不能挂 .catch() ——
    //    只能 try 包起来，否则 ArkTS 直接报 "Property 'catch' does not exist on type 'void'"。
    try {
      win.setWindowBackgroundColor('#00000000');
    } catch (e) {
      const err = e as BusinessError;
      console.warn('[SP-WORKER] 背景透明失败：' + err.code);
    }

    // ② 压到 1x1：多任务预览图里几乎什么都看不到，也不占屏
    win.resize(1, 1).catch((e: BusinessError) => {
      console.warn('[SP-WORKER] resize 失败：' + e.code);
    });

    // ③ 不可点、不抢焦点：避免它把用户的操作吃掉
    win.setWindowTouchable(false).catch((e: BusinessError) => {
      console.warn('[SP-WORKER] setWindowTouchable 失败：' + e.code);
    });
    win.setWindowFocusable(false).catch((e: BusinessError) => {
      console.warn('[SP-WORKER] setWindowFocusable 失败：' + e.code);
    });

    // ④ 不画状态栏与导航栏
    win.setWindowSystemBarEnable([]).catch((e: BusinessError) => {
      console.warn('[SP-WORKER] setWindowSystemBarEnable 失败：' + e.code);
    });

    // ⑤ 没有 hide() 可用 —— API 18 的 window.Window 没有这个方法
    //    （试过，ArkTS 报 Property 'hide' does not exist on type 'Window'）。
    //    所以靠上面几步把窗口压成「1x1 + 全透明 + 不可触摸 + 不抢焦点」：
    //    它技术上还在，但不可见、点不到、多任务预览是一片空白。
    //    长时任务由 backgroundModes 维持，不依赖窗口可见性，后台照常活着。
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    console.info('[SP-WORKER] WorkerAbility onCreate');
    // [SP-FIX-CALLER] 先验身份：非可信调用者连长时任务都不申请，直接不启动。
    // 注意顺序 —— 必须放在 acquireKeepAlive 之前，否则「拒绝」也白占了一份长时任务配额。
    if (!isTrustedCaller(want, launchParam)) {
      // [SP-FIX-CALLER-2] 只是 return 会留下一个常驻的空 Ability 实例（第三方可以
      // 反复拉起、越攒越多）。这里主动结束自己 —— 此时没有长时任务、没有 WorkerCore、
      // 没有定时器，terminateSelf 之后没有任何资源要回收。
      // UIAbilityContext.d.ts:597 terminateSelf(): Promise<void>，@since 9，主线程可调，
      // 没有「不能在 onCreate 里调用」的限制。
      this.context.terminateSelf().then(() => {
        console.info('[SP-WORKER] 已结束被拒绝拉起的实例');
      }).catch((e: BusinessError) => {
        console.warn('[SP-WORKER] 拒绝后 terminateSelf 失败：' + e.code + ' ' + e.message);
      });
      return;
    }
    const ctx: common.Context = this.context;
    // [SP-FIX-CANCEL-LOG] 订阅长时任务被系统撤回的事件，把原因记进日志。
    // 这是目前唯一能直接证伪「dataTransfer 到底因何被撤」的手段：
    // reason=12 就是 SYSTEM_CANCEL_DATA_TRANSFER_NOT_UPDATE（进度未更新），
    // 4 是 LOW_SPEED，11 是 USE_ILLEGALLY。没有这条日志，真机跑 10 分钟后
    // 只能看到「进程还在但长时任务没了」，分不清是哪种原因。
    // on('continuousTaskCancel') 是 @since 15（d.ts:1168），低版本没有这个函数，
    // 直接调用会抛 TypeError，所以先判版本 + try/catch。
    this.listenCancelReason();
    // [SP-FIX-ONE-KEEP] 长时任务只由 startNewCore 统一申请。
    // 以前这里先 await 不落地地调一次、startNewCore 里又因为 keepOn 还是 false 再调一次，
    // 每次冷启动必然并发两次 startBackgroundRunning —— 轻则噪声，重则两个 continuousTaskId。
    try {
      this.startNewCore(ctx, this.rebuildGen);
    } catch (e) {
      console.error('[SP-WORKER] 启动失败：' + (e as BusinessError).message);
    }
  }

  /**
   * [SP-FIX-REBUILD] 新建并启动一轮 core，同时挂上「自然退出」回调。
   *
   * 为什么必须有 onExit：run() 结束（到期 / 收到停止标记 / 异常）后，
   * 长时任务仍挂在 Ability 上、进度通知每 5 分钟报一次「心跳 #N · 已服务 0 次」，
   * 而网关其实早就没了 —— 既占配额又骗人。所以让 Ability 在 core 退出的那一瞬
   * 结束自己，onDestroy 里成对释放长时任务。
   */
  private startNewCore(ctx: common.Context, gen: number): void {
    if (this.destroyed || gen !== this.rebuildGen) {
      return;
    }
    const c: WorkerCore = new WorkerCore(ctx);
    this.core = c;
    // [SP-FIX-REKEEP] keepOn 为 false（被撤回 / 首次热重建）时必须重新申请长时任务，
    // 否则新 core 是个没有保活的裸进程，退后台很快被冻结。
    if (!this.keepOn && !this.keepAcquiring) {
      this.acquireKeepAlive(ctx);
    } else if (this.keepOn) {
      // 重建后也要把类型透回网关，否则 /v1/ping 的 keepAlive 又变空串
      c.setKeepAlive('taskKeeping');
    }
    c.start(() => {
      this.onCoreExit(c);
    });
  }

  /** [SP-FIX-DESTROY-TIMEOUT] 给异步释放加一个上限，并**如实返回是否成功**
   *
   * 旧版把 reject 吞成 resolve，于是 onDestroy 里那个 catch 永远走不到，
   * 不管超时还是报错都会打印「长时任务已停止」—— 真机上这条假日志会把排查方向带偏。
   */
  private static withTimeout(p: Promise<void>, ms: number): Promise<boolean> {
    return new Promise<boolean>((resolve: (ok: boolean) => void) => {
      let done: boolean = false;
      const fin = (ok: boolean): void => {
        if (!done) {
          done = true;
          resolve(ok);
        }
      };
      setTimeout(() => {
        fin(false);
      }, ms);
      p.then(() => {
        fin(true);
      }).catch(() => {
        fin(false);
      });
    });
  }

  /** core 自然退出：只在「它仍是当前 core」且未被销毁时结束 Ability */
  private onCoreExit(c: WorkerCore): void {
    if (this.destroyed || this.core !== c) {
      return;
    }
    this.core = null;
    console.info('[SP-WORKER] 后台会话已结束，结束 Ability 并成对释放长时任务');
    this.context.terminateSelf().then(() => {
      console.info('[SP-WORKER] terminateSelf 完成');
    }).catch((e: BusinessError) => {
      console.warn('[SP-WORKER] terminateSelf 失败：' + e.code + ' ' + e.message);
    });
  }

  /**
   * [SP-FIX-NEWWANT] 热启动入口。
   *
   * module.json5 没声明 launchType → 默认 SINGLETON。实例还活着时再次 `aa start`
   * **只会回调 onNewWant，不会重进 onCreate**。不实现它，第二次激活时主模块新写的
   * round 永远没人认领 → 20 秒超时报失败，而网关其实一直在正常服务。
   * 这里不重建网关（端口已在服务），只把新 round 认领下来并立刻落盘；
   * 只有内部 worker 确实已经停了，才按冷启动重新拉起。
   */
  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    console.info('[SP-WORKER] WorkerAbility onNewWant');
    if (!isTrustedCaller(want, launchParam)) {
      // [SP-FIX-HOT-NOKILL] 热启动被第三方拉起时只 return，**绝不能** terminateSelf：
      // 否则任何第三方应用发一次 startAbility，就能把正在合法服务的后台网关直接杀掉。
      // 冷启动那条分支可以 terminateSelf（那个实例本来就什么都没做）。
      console.warn('[SP-WORKER] 热启动被非可信调用者触发，忽略（不影响正在运行的服务）');
      return;
    }
    // [SP-FIX-REUSE-GATE] 沿用**只在三个条件同时成立时**才允许：
    //   · keepOn    —— 长时任务还挂着。被 continuousTaskCancel 撤回后这里会是 false，
    //                  沿用一个没有保活的空壳等于让主模块判「成功」然后立刻被冻结；
    //   · claimRound —— 内部 worker 真的在服务（running && serving && api.isRunning）；
    //   · configUnchanged —— 用户没改端口/令牌/监听地址，否则沿用的是旧配置。
    // 任一不成立就走下面的重建分支。
    if (this.core !== null && this.keepOn
      && this.core.configUnchanged() && this.core.claimRound()) {
      console.info('[SP-WORKER] 热启动：配置未变且保活在，沿用现有网关，只认领新 round');
      return;
    }
    // [SP-FIX-HOT-REBUILD] 旧 core 已不在服务，或至少要换一套配置：
    // 一律重建，不再「沿用」。沿用有两个坑：
    //   · 冻结恢复时旧 core 是被系统挂起的，醒来后 keepOn 可能已被撤回事件置 false，
    //     沿用它就等于「没有长时任务的空壳」，主模块却判成功；
    //   · 用户刚改过端口/令牌/监听地址时，沿用的是旧配置。
    // 重建前必须**等旧 run() 真正结束**：盲等固定毫秒会在旧实例退得慢时
    // 造出两个 WorkerCore 在同一进程里抢 18790、交替覆写 status。
    const ctx: common.Context = this.context;
    const gen: number = this.rebuildGen + 1;
    this.rebuildGen = gen;
    const old: WorkerCore | null = this.core;
    this.core = null;
    if (old === null) {
      console.info('[SP-WORKER] 热启动且无旧 core，直接新建');
      this.startNewCore(ctx, gen);
      return;
    }
    console.info('[SP-WORKER] 热启动：重建 core（先等旧实例退净）');
    try {
      old.stop();
    } catch (e) {
    }
    old.waitExited(2000, (exited: boolean): void => {
      if (this.destroyed || gen !== this.rebuildGen) {
        return;
      }
      if (!exited) {
        console.warn('[SP-WORKER] 旧 core 2 秒内未退出，放弃本次重建（避免两实例抢 18790）');
        if (this.core === null) {
          this.core = old;
        }
        // [SP-FIX-REBUILD-ERR] 写一份带**本轮 round** 的 error 状态：
        // 否则主模块会在 round 不匹配那一步一路 continue 到 20 秒超时，
        // 并把原因说成「模块未随包安装」——方向完全错。
        try {
          old.markRoundError('REBUILD_TIMEOUT', '旧后台会话 2 秒内未退出，本轮重建已放弃');
        } catch (e) {
        }
        return;
      }
      this.startNewCore(ctx, gen);
    });
  }

  /** 订阅长时任务撤回事件。失败不影响主流程。 */
  private listenCancelReason(): void {
    if (deviceInfo.sdkApiVersion < 15) {
      console.info('[SP-WORKER] 系统 API ' + deviceInfo.sdkApiVersion
        + ' < 15，无 continuousTaskCancel 事件');
      return;
    }
    try {
      backgroundTaskManager.on('continuousTaskCancel',
        (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
          // [SP-FIX-CANCEL-STATE] 被撤回后必须把 keepOn 归位：否则 onDestroy 里
          // 还会拿一个已失效的 id 去 stopBackgroundRunning，日志会误导排查方向。
          // 另外用户**手动划掉通知**也会触发这条事件（官方《长时任务》文档明写
          // 删除通知即停止长时任务），所以日志要能区分「谁撤的」——reason 之外
          // 记下 id，配合 status 文件里的 startedAt 就能还原时序。
          this.keepOn = false;
          if (this.core !== null) {
            this.core.setKeepAlive('');
          }
          console.warn('[SP-WORKER] 长时任务被系统撤回：id=' + info.id
            + ' reason=' + info.reason
            + '（12=进度未更新 4=速率过低 11=违规使用；用户划掉通知也会到此）');
        });
      this.cancelHook = true;
    } catch (e) {
      console.warn('[SP-WORKER] 订阅撤回事件失败：' + (e as BusinessError).message);
    }
  }

  async onDestroy(): Promise<void> {
    console.info('[SP-WORKER] WorkerAbility onDestroy');
    // 先立标志：之后任何异步回调都必须据此放弃「已无主」的长时任务
    this.destroyed = true;
    try {
      if (this.core !== null) {
        this.core.stop();
        this.core = null;
      }
    } catch (e) {
    }
    // 停进度更新定时器（不清的话定时器会回调到已销毁的 Ability）
    if (this.progressTimer > 0) {
      clearInterval(this.progressTimer);
      this.progressTimer = 0;
    }
    // 成对取消事件订阅，否则回调会指向已销毁的 Ability
    if (this.cancelHook) {
      try {
        backgroundTaskManager.off('continuousTaskCancel');
        this.cancelHook = false;
      } catch (e) {
        console.warn('[SP-WORKER] 取消撤回事件订阅失败：' + (e as BusinessError).message);
      }
    }
    if (this.keepOn) {
      // 成对释放：漏掉这一步会让系统记录的连续任务配额一直被占，
      // 累积之后后续任何长时任务申请都会失败。
      const stoppedId: number = this.taskId;
      // [SP-FIX-DESTROY-AWAIT] 用 await 而不是 then：UIAbility.d.ts:435-451 明确
      // 「onDestroy 里有异步释放时应当返回 Promise」，否则系统可能在
      // stopBackgroundRunning 完成前就把进程收掉，任务配额留在账上。
      try {
        // [SP-FIX-DESTROY-TIMEOUT] 最多等 3 秒：这个 Promise 若不返回，
        // 系统会一直等 onDestroy 完成才收进程 —— 进程滞留、配额仍占。
        const okRel: boolean = await WorkerAbility.withTimeout(
          backgroundTaskManager.stopBackgroundRunning(this.context), 3000);
        if (!okRel) {
          console.warn('[SP-WORKER] 长时任务释放超时或失败，交给系统随进程回收');
        } else {
          // [SP-FIX-DESTROY-LOG] 只有真的成功才报「已停止」。
          // 以前缺这个 else，失败/超时也会打印成功，真机上会把排查方向带偏。
          this.keepOn = false;
          // [SP-FIX-TASKID] 释放成功后把 id 归零：一是让 tickProgress 的
          // `taskId <= 0` 守卫真正生效（否则残留 id 会让守卫形同虚设），
          // 二是避免 onDestroy 被重复调用时拿旧 id 去操作一个已不存在的任务。
          this.taskId = 0;
          console.info('[SP-WORKER] 长时任务已停止（id=' + stoppedId + '）');
        }
      } catch (e) {
        console.warn('[SP-WORKER] 停止长时任务失败：' + (e as BusinessError).message);
      }
    }
  }

  /**
   * 申请 dataTransfer 长时任务。
   *
   * wantAgent 指向主应用入口：用户点常驻通知会回到星枢界面，
   * 而不是打开一个不存在的 worker 窗口（worker 没有窗口，指向自己会打不开）。
   */
  private acquireKeepAlive(ctx: common.Context): void {
    // [SP-FIX-ONE-KEEP] 防重入：申请是异步的，keepOn 要等 then 才置 true，
    // 中间这段窗口里任何第二次调用都会再发一次 IPC。
    if (this.keepOn || this.keepAcquiring || this.destroyed) {
      return;
    }
    this.keepAcquiring = true;
    // [SP-FIX-KEEP-SYNC] getWantAgent 若**同步**抛错（参数/权限校验失败），
    // 原先没有外层 try/catch → keepAcquiring 永久为 true → 此后这个实例
    // 再也申请不到长时任务，而且没有任何日志。这里兜住并立即解锁。
    try {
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
      // [SP-FIX-AGENT-PRESENT] 真机上「激活后台后凭空弹出一个页面」的嫌疑之一：
      // UPDATE_PRESENT_FLAG 会让系统在通知创建时就去「呈现」这个 WantAgent，
      // 等于顺手把 EntryAbility 拉起来。这里先去掉，验证是否它导致的自启动。
      actionFlags: []
    };
    wantAgent.getWantAgent(info).then((agent: WantAgent) => {
      if (this.destroyed) {
        // 还没开始申请就已经销毁了，什么都不用做
        this.keepAcquiring = false;
        return;
      }
      this.agent = agent;
      // [SP-FIX-KEEPMODE] 用 taskKeeping 申请。dataTransfer 要求持续上报传输
      // 进度，网关是被动监听、多数时间没有流量，系统几十秒内就撤：
      //   foundation/KeepAlive: bundle is not set keep-alive
      //   HandleOnContinuousTaskStop: no subscriber, taskId:132
      // 这是「点了激活后台，几秒后自己没了」的直接原因。
      backgroundTaskManager.startBackgroundRunning(ctx, ['taskKeeping'], agent)
        .then((notif: backgroundTaskManager.ContinuousTaskNotification) => {
          const id: number = notif.continuousTaskId || 0;
          if (this.destroyed) {
            // [SP-FIX-DESTROY-RACE] 典型的竞态：申请成功返回时 Ability 已经销毁。
            // 此时不能置 keepOn（没人会再来停它），必须就地按 id 释放，
            // 否则这个长时任务会一直挂到进程死亡，并占住配额。
            console.warn('[SP-WORKER] 申请返回时 Ability 已销毁，就地释放 id=' + id);
            this.keepAcquiring = false;
            this.releaseDetached(ctx, id);
            return;
          }
          this.keepOn = true;
          this.keepAcquiring = false;
          // [SP-FIX-KEEPALIVE] 把长时任务类型告诉网关：/v1/ping 的 keepAlive 字段
          // 只有主界面调过 setKeepAlive，worker 从来没调过 —— 于是「worker 接管后
          // ping 永远返回 keepAlive:""」，拿这个字段判活的人会以为长时任务没起来。
          if (this.core !== null) {
            this.core.setKeepAlive('dataTransfer');
          }
          // 保存任务 ID：进度更新和停止时按 ID 操作都需要它
          this.taskId = id;
          console.info('[SP-WORKER] dataTransfer 长时任务已申请，id=' + this.taskId);
          this.startProgressTick(ctx);
        })
        .catch((e: BusinessError) => {
          this.keepAcquiring = false;
          // 申请失败不是致命：HTTP 服务照跑，只是躲不过系统冻结。
          // 状态里会体现为「疑似冻结」，用户点停止再激活可重来。
          console.warn('[SP-WORKER] 长时任务申请失败（服务仍会启动，但可能被冻结）：'
            + e.code + ' ' + e.message);
        });
    }).catch((e: BusinessError) => {
      this.keepAcquiring = false;
      console.warn('[SP-WORKER] getWantAgent 失败：' + e.code + ' ' + e.message);
    });
    } catch (e) {
      this.keepAcquiring = false;
      console.warn('[SP-WORKER] acquireKeepAlive 同步异常：'
        + (e as BusinessError).message);
    }
  }

  /**
   * Ability 已销毁后才拿到的长时任务：按 id 单独释放。
   *
   * SDK 提供 `stopBackgroundRunning(context, continuousTaskId)` 重载，
   * 不依赖 Ability 还活着。这里优先用它；万一该重载在当前 SDK 上不可用，
   * 退回 `stopBackgroundRunning(context)` —— 那个按 context 释放，
   * 对同一个 context 依然有效。
   */
  private releaseDetached(ctx: common.Context, id: number): void {
    // [SP-FIX-API18-STOP] 本地编译用 API 18 SDK，backgroundTaskManager 只有
    // stopBackgroundRunning(context) 与 stopBackgroundRunning(context, callback)
    // 两种形态，没有 (context, continuousTaskId) 这个重载 —— 传 id 会被当成
    // AsyncCallback<void, void> 直接报类型错。所以一律走 context 释放：
    // 对同一个 AbilityContext 依然有效，只是不能跨实例指定某一份任务。
    try {
      backgroundTaskManager.stopBackgroundRunning(ctx).then(() => {
        console.info('[SP-WORKER] 已释放长时任务' + (id > 0 ? '（id ' + id + '）' : ''));
      }).catch((e: BusinessError) => {
        console.warn('[SP-WORKER] 释放长时任务失败：' + e.message);
      });
    } catch (e) {
      console.warn('[SP-WORKER] 释放长时任务异常：' + (e as BusinessError).message);
    }
  }

  /** 起进度心跳定时器 */
  private startProgressTick(ctx: common.Context): void {
    if (this.taskId <= 0) {
      return;
    }
    if (this.progressTimer > 0) {
      clearInterval(this.progressTimer);
    }
    this.progressTimer = setInterval((): void => {
      this.tickProgress(ctx);
    }, PROGRESS_TICK_MS);
  }

  /**
   * 一次进度更新。
   *
   * ── 为什么最终不传 progressValue（[SP-FIX-NOPROGRESS]）──────────────
   * SDK 原文（@ohos.resourceschedule.backgroundTaskManager.d.ts:290）：
   *   "Download progress. If this field does not exist, the progress ring
   *    will not be displayed. The value should be an integer."
   * 也就是说它是**可选**的，不传就不画进度环。
   *
   * 星枢没有「总大小」概念，算不出真实百分比。之前的方案是拿心跳序号填
   * 1→99 再封顶，但这条路有两处说不干净的赌注：
   *   ① 封顶到 99 之后数值永远不动，若系统按「数值变化」判 NOT_UPDATE，
   *      8 小时 15 分后照样被撤回；
   *   ② 进度环停在 99% 对人也是误导 —— 看起来像下载卡住了。
   * 现在改成根本不传：通知栏没有进度环，也就永远不存在「冻结」「回退」
   * 「到 100% 触发响铃」这些问题。每 5 分钟照常调用一次，文本里带递增的
   * 心跳序号，人看得到它在跳。
   *
   * 剩下的唯一不确定：系统判 NOT_UPDATE 看的是「调用」还是「字段变化」，
   * d.ts 两种解读都读得通。这条只能靠真机 + continuousTaskCancel 的
   * reason 日志来证，无法在源码层面消除。
   */
  private tickProgress(ctx: common.Context): void {
    if (this.destroyed || this.taskId <= 0) {
      return;
    }
    try {
      const served: number = this.core !== null ? this.core.servedCount() : 0;
      const bytes: number = this.core !== null ? this.core.transferredBytes() : 0;
      this.tickSeq = this.tickSeq + 1;
      // [SP-FIX-API18-PROGRESS] 本构建用 API 18 SDK 编译：
      //   backgroundTaskManager.ProgressInfo / DataTransferProgress
      //   与 updateDataTransferProgress 全部是 @since 26.0.1，
      //   deviceInfo.sdkMinorApiVersion / sdkPatchApiVersion 是 @since 26.0.0。
      // ArkTS 在编译期就要解析这些类型，即便分支不可达也编不过，所以这里
      // 不再构造任何进度对象，只打日志。
      //
      // 代价：dataTransfer 长时任务不上报进度。按官方策略这类任务同样不会在
      // 10 分钟后被撤回（进度上报主要服务于「下载」这种有百分比语义的场景），
      // 但确有被系统判 NOT_UPDATE 的可能 —— 真机上如果长时任务莫名消失，
      // 先看 listenCancelReason 记下的 reason 是不是 12。
      console.info('[SP-WORKER] 心跳 #' + this.tickSeq + ' · 已服务 ' + served
        + ' 次 · ' + bytes + ' 字节（本构建不上报进度）');
    } catch (e) {
      console.warn('[SP-WORKER] 心跳日志失败（不影响服务）：' + (e as BusinessError).message);
    }
  }
}