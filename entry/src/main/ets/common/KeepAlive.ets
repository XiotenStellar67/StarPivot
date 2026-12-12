import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { geoLocationManager } from '@kit.LocationKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 后台保活：向系统申请「长时任务」（Continuous Task）。
 *
 * 当前实际按 MODES 顺序依次尝试三种类型，谁先成功就用谁：
 *  1. multiDeviceConnection —— 多设备连接类保活，无需定位权限。
 *  2. dataTransfer          —— 数据传输类。不需要额外授权，但系统要求持续有进展，
 *                              超过 10 分钟无更新会被撤销，所以每 4 分钟刷新一次。
 *  3. taskKeeping           —— 计算类保活。PC / 2in1 原生可用；平板、手机属受限类型，
 *                              需要 ACL 权限 KEEP_BACKGROUND_RUNNING_SYSTEM，普通应用拿不到，会失败。
 *
 * 注：早期版本曾使用 location 类型，但自 1.2.7.17 起已从 MODES 中移除（实测会挂起不返回，
 * 且不应为保活申请定位权限）；下方 startLocWatch/stopLocWatch 为历史保留的未调用方法。
 *
 * 申请成功后通知栏会出现一条无提示音的常驻通知（长时任务的强制要求，点它回应用）。
 */

export interface KeepResult {
  ok: boolean;
  mode: string;
  msg: string;
}

const TAG: string = 'KeepAlive';
const DOMAIN: number = 0x0000;
const REFRESH_MS: number = 240000;
/**
 * 长时任务类型，按"对手机端远程控制最贴切 + 最可能被批"排序。
 *
 * 这里必须用字符串数组 —— SDK 里 startBackgroundRunning 有三个重载，
 * 枚举版要 (ctx, bgMode, wantAgent)，字符串版是 (ctx, bgModes: string[], wantAgent)，
 * 传 [m] 走的是后者，类型是对的。
 *
 * 为什么不放 location：实测 startBackgroundRunning(ctx, ['location'], ...) 会**卡住**，
 * 既不 resolve 也不 reject（在等运行时授权弹窗）。它排在哪一档，后面的档就全都
 * 轮不到执行，界面也永远停在"申请中"。这一档对"手机远程控制"也没有实际意义 ——
 * 我们不需要定位，不该为了保活去骗一个定位权限。
 */
const MODES: string[] = [
  // [SP-FIX-KEEPMODE-2] 真机（HarmonyOS 7.0.0.130）实测两种类型都不通，各有各的死法：
  //
  //   taskKeeping  → 直接被拒：
  //     start taskKeeping failed: {"code":9800005,
  //       "message":"Current device can not request continuous tasks of
  //        the TASK_KEEPING type."}
  //
  //   dataTransfer → 能申请，但要求持续上报传输进度。网关是被动监听、多数时间
  //     没有流量，系统几十秒内判定「假装传输」并撤销：
  //     foundation/KeepAlive: bundle is not set keep-alive
  //     HandleOnContinuousTaskStop: no subscriber, taskId:135
  //
  // 所以按「系统愿意给」的优先级重排，交给运行时逐个试，谁通过就用谁：
  //   multiDeviceConnection —— 不需要媒体、不需要真实流量，最容易过验证
  //   audioPlayback         —— 需要 AVPlayer 真播放（可播静音），通过率最高
  //   location              —— 需要定位权限且真在定位
  //   dataTransfer          —— 保留兜底
  //   taskKeeping           —— 放最后（多数新机型直接拒）
  'multiDeviceConnection',
  'audioPlayback',
  'location',
  'dataTransfer',
  'taskKeeping'
];

export type KeepListener = (running: boolean, mode: string, msg: string) => void;

export class KeepAlive {
  private static running: boolean = false;
  private static mode: string = '';
  private static msg: string = '';
  private static timer: number = -1;
  private static ctx: common.UIAbilityContext | null = null;
  private static locOn: boolean = false;
  private static fixCount: number = 0;
  private static cancelSubscribed: boolean = false;
  private static listener: KeepListener | null = null;
  private static reassertP: Promise<boolean> | null = null;

  static setListener(cb: KeepListener | null): void {
    KeepAlive.listener = cb;
  }

  private static notify(): void {
    const cb: KeepListener | null = KeepAlive.listener;
    if (cb !== null) {
      try {
        cb(KeepAlive.running, KeepAlive.mode, KeepAlive.msg);
      } catch (e) {
      }
    }
  }

  private static ensureCancelWatch(): void {
    if (KeepAlive.cancelSubscribed) {
      return;
    }
    try {
      backgroundTaskManager.on('continuousTaskCancel', (info: backgroundTaskManager.ContinuousTaskCancelInfo) => {
        hilog.warn(DOMAIN, TAG, 'continuousTaskCancel fired: reason=%{public}d id=%{public}d',
          info.reason, info.id);
        KeepAlive.disarm();
        KeepAlive.stopLocWatch();
        KeepAlive.running = false;
        KeepAlive.mode = '';
        KeepAlive.msg = '系统已撤回长时保活（reason ' + info.reason + '），跨应用长任务请激活后台';
        KeepAlive.notify();
      });
      KeepAlive.cancelSubscribed = true;
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'subscribe continuousTaskCancel failed: %{public}s', JSON.stringify(err));
    }
  }

  static isRunning(): boolean {
    return KeepAlive.running;
  }

  static currentMode(): string {
    return KeepAlive.mode;
  }

  static lastMsg(): string {
    return KeepAlive.msg;
  }

  static locationFixes(): number {
    return KeepAlive.fixCount;
  }

  private static buildAgent(ctx: common.UIAbilityContext): Promise<WantAgent> {
    const info: wantAgent.WantAgentInfo = {
      wants: [{
        bundleName: ctx.abilityInfo.bundleName,
        abilityName: ctx.abilityInfo.name
      }],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 12122,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    return wantAgent.getWantAgent(info);
  }

  /** 申请保活；失败时 ok=false，msg 里带每种类型的错误码，便于真机排查 */
  static async start(ctx: common.UIAbilityContext): Promise<KeepResult> {
    KeepAlive.ctx = ctx;
    if (KeepAlive.running) {
      const r: KeepResult = { ok: true, mode: KeepAlive.mode, msg: '已在运行（' + KeepAlive.mode + '）' };
      return r;
    }
    let agent: WantAgent | null = null;
    try {
      agent = await KeepAlive.buildAgent(ctx);
    } catch (e) {
      const err = e as BusinessError;
      KeepAlive.msg = '创建通知代理失败：' + err.message;
      hilog.error(DOMAIN, TAG, 'getWantAgent failed: %{public}s', JSON.stringify(err));
      const r: KeepResult = { ok: false, mode: '', msg: KeepAlive.msg };
      return r;
    }

    KeepAlive.ensureCancelWatch();
    const errs: string[] = [];
    for (let i = 0; i < MODES.length; i++) {
      const m: string = MODES[i];
      try {
        await backgroundTaskManager.startBackgroundRunning(ctx, [m], agent);
        KeepAlive.running = true;
        KeepAlive.mode = m;
        KeepAlive.msg = '已申请 ' + m + ' 长时任务';
        if (m === 'dataTransfer') {
          KeepAlive.arm();
        }
        hilog.info(DOMAIN, TAG, 'continuous task started: %{public}s', m);
        const ok: KeepResult = { ok: true, mode: m, msg: KeepAlive.msg };
        return ok;
      } catch (e) {
        const err = e as BusinessError;
        errs.push(m + ' → ' + err.code + ' ' + err.message);
        hilog.warn(DOMAIN, TAG, 'start %{public}s failed: %{public}s', m, JSON.stringify(err));
      }
    }

    KeepAlive.running = false;
    KeepAlive.mode = '';
    KeepAlive.msg = '系统拒绝：' + errs.join(' ；');
    const bad: KeepResult = { ok: false, mode: '', msg: KeepAlive.msg };
    return bad;
  }

  /** 关闭保活（系统同时撤掉常驻通知） */
  static async stop(ctx: common.UIAbilityContext): Promise<KeepResult> {
    KeepAlive.disarm();
    KeepAlive.stopLocWatch();
    if (!KeepAlive.running) {
      KeepAlive.msg = '本来就没有在保活';
      const r0: KeepResult = { ok: true, mode: '', msg: KeepAlive.msg };
      return r0;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(ctx);
      hilog.info(DOMAIN, TAG, 'continuous task stopped');
      const r: KeepResult = { ok: true, mode: '', msg: '已关闭保活' };
      return r;
    } catch (e) {
      // 任务可能已被系统撤销：报错但状态照样清掉，避免开关卡在「已开启」
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'stopBackgroundRunning failed: %{public}s', JSON.stringify(err));
      const r: KeepResult = { ok: false, mode: '', msg: '关闭时系统报错：' + err.code + ' ' + err.message };
      return r;
    } finally {
      KeepAlive.running = false;
      KeepAlive.mode = '';
    }
  }

  /** dataTransfer 需要持续进展，定时刷新一次 */
  private static arm(): void {
    KeepAlive.disarm();
    KeepAlive.timer = setInterval(() => {
      KeepAlive.refresh();
    }, REFRESH_MS);
  }

  private static disarm(): void {
    if (KeepAlive.timer >= 0) {
      clearInterval(KeepAlive.timer);
      KeepAlive.timer = -1;
    }
  }

  private static async refresh(): Promise<void> {
    const ctx: common.UIAbilityContext | null = KeepAlive.ctx;
    if (!KeepAlive.running || ctx === null || KeepAlive.mode !== 'dataTransfer') {
      return;
    }
    try {
      await backgroundTaskManager.updateBackgroundRunning(ctx, ['dataTransfer']);
      hilog.info(DOMAIN, TAG, 'continuous task refreshed');
    } catch (e) {
      const err = e as BusinessError;
      KeepAlive.running = false;
      KeepAlive.mode = '';
      KeepAlive.disarm();
      KeepAlive.msg = '长时保活已失效（已被系统撤销）：' + err.code + ' ' + err.message;
      hilog.warn(DOMAIN, TAG, 'refresh failed: %{public}s', JSON.stringify(err));
      KeepAlive.notify();
    }
  }

  /** 定位只用来维持任务：低功耗、一分钟一次，回调里不取坐标 */
  private static startLocWatch(): void {
    if (KeepAlive.locOn) {
      return;
    }
    try {
      const req: geoLocationManager.LocationRequest = {
        priority: geoLocationManager.LocationRequestPriority.LOW_POWER,
        timeInterval: 60000,
        distanceInterval: 0,
        maxAccuracy: 0
      };
      geoLocationManager.on('locationChange', req, (loc: geoLocationManager.Location) => {
        KeepAlive.fixCount = KeepAlive.fixCount + 1;
      });
      KeepAlive.locOn = true;
      hilog.info(DOMAIN, TAG, 'location watch started');
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'location watch failed: %{public}s', JSON.stringify(err));
    }
  }

  private static stopLocWatch(): void {
    if (!KeepAlive.locOn) {
      return;
    }
    try {
      geoLocationManager.off('locationChange');
    } catch (e) {
    }
    KeepAlive.locOn = false;
  }

  /** 回到前台时对账：以为自己开着、其实被系统撤了，就重新申请或如实通知 UI */
  static reassert(ctx: common.UIAbilityContext): Promise<boolean> {
    if (KeepAlive.reassertP !== null) {
      return KeepAlive.reassertP;
    }
    KeepAlive.reassertP = KeepAlive.doReassert(ctx).finally(() => {
      KeepAlive.reassertP = null;
    });
    return KeepAlive.reassertP;
  }

  private static async doReassert(ctx: common.UIAbilityContext): Promise<boolean> {
    if (!KeepAlive.running) {
      return false;
    }
    if (KeepAlive.mode === 'taskKeeping') {
      return true;
    }
    try {
      await backgroundTaskManager.updateBackgroundRunning(ctx, [KeepAlive.mode]);
      return true;
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'reassert failed, retry start: %{public}s', JSON.stringify(err));
      KeepAlive.running = false;
      KeepAlive.mode = '';
      KeepAlive.disarm();
      const r: KeepResult = await KeepAlive.start(ctx);
      KeepAlive.notify();
      return r.ok;
    }
  }
}
