import { notificationManager } from '@kit.NotificationKit';
import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';

/**
 * [SP-FIX-NOTIFY] 待授权提醒。
 *
 * 之前的问题：外部应用来调用 → 判定 need-approval → 网关回 403 入队，
 * 然后就没有然后了。用户正在别的界面干活，压根不知道有人在等授权，
 * 往往是过了半天回到星枢才发现弹窗已经过期。
 *
 * 所以入队那一刻推开一条系统通知。点通知回到星枢，授权页直接是待办状态。
 *
 * 两条硬约束：
 *   1. **必须能静默失败**。worker 跑在后台，通知权限可能没给（甚至是用户
 *      明确关掉的），这时 publish 会抛 1600004 之类。通知发不出去不该影响
 *      网关正常工作 —— 授权逻辑本身跟通知没有任何依赖关系。
 *   2. **同一请求只提醒一次**。调用方会反复重试（每次都是同一个 requestId），
 *      如果每次都推一条，通知栏会被刷爆。用 requestId 作通知 id：
 *      publish 同 id 是覆盖，不是新增。
 */
export class Notifier {
  /** 通知 id 基数。用 requestId 的哈希做偏移，避免和长时任务通知撞号 */
  private static readonly BASE_ID: number = 880000;
  /** 距上次推送不足这个间隔就跳过，防止调用方高频重试刷屏 */
  private static lastAt: number = 0;
  private static readonly MIN_GAP_MS: number = 4000;
  /** 主应用有没有替我们要到过通知权限（worker 侧要不到，只能借主进程的结果） */
  private static granted: boolean = false;

  /**
   * 请求通知权限。只有主应用（有 UI）能弹这个框，
   * worker 里调用会因为「没有前台界面」失败 —— 那是预期的，别当错误处理。
   */
  static async requestPermission(ctx: common.UIAbilityContext): Promise<boolean> {
    try {
      const on: boolean = await notificationManager.isNotificationEnabled();
      if (on) {
        Notifier.granted = true;
        return true;
      }
      await notificationManager.requestEnableNotification(ctx);
      const now: boolean = await notificationManager.isNotificationEnabled();
      Notifier.granted = now;
      return now;
    } catch (e) {
      const err = e as BusinessError;
      console.info('[SP-NOTIFY] 申请通知权限失败（可忽略）：' + err.code);
      return false;
    }
  }

  /** 当前有没有通知权限（不发起申请，只查询） */
  static async hasPermission(): Promise<boolean> {
    try {
      const on: boolean = await notificationManager.isNotificationEnabled();
      return on;
    } catch (e) {
      return false;
    }
  }

  /**
   * 推送「有人在等授权」。
   * @param ctx     上下文（worker 里是 UIAbilityContext，也能用）
   * @param reqId   请求 id，用作通知 id —— 同 id 覆盖，天然去重
   * @param capLabel 能力名，让用户知道批的是什么
   * @param callerName 谁在调
   * @param path    它想访问的接口
   */
  static async pendingApproval(ctx: common.Context, reqId: string, capLabel: string,
                               callerName: string, path: string): Promise<void> {
    const now: number = Date.now();
    if (now - Notifier.lastAt < Notifier.MIN_GAP_MS) {
      return;
    }
    Notifier.lastAt = now;

    try {
      // 点通知回到星枢：用 wantAgent 拉起主入口。
      // 这里用显式 Want（bundle + ability），不依赖 skills 匹配 ——
      // worker 进程里拿不到主应用 module.json 的 skills 信息。
      const want: wantAgent.WantAgentInfo = {
        wants: [{
          bundleName: 'com.starpivot.xs',
          abilityName: 'EntryAbility',
          parameters: { fromNotify: 'auth-pending', requestId: reqId }
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      let agent: WantAgent | undefined = undefined;
      try {
        agent = await wantAgent.getWantAgent(want);
      } catch (e) {
        agent = undefined;
      }

      const request: notificationManager.NotificationRequest = {
        id: Notifier.BASE_ID + (Notifier.hash(reqId) % 10000),
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: '星枢：有应用正在等待授权',
            text: callerName + ' 想使用「' + capLabel + '」，点开确认',
            additionalText: path
          }
        },
        // 用「设备提醒」级别：有声音/振动，用户在做别的事也能注意到
        notificationSlotType: notificationManager.SlotType.CONTENT_INFORMATION,
        wantAgent: agent,
        // 关掉「一旦用户清掉就再也回不来」的坑：这条通知可以重复创建
        tapDismissed: true
      };
      await notificationManager.publish(request);
      console.info('[SP-NOTIFY] 已提醒待授权：' + callerName + ' / ' + capLabel);
    } catch (e) {
      const err = e as BusinessError;
      // 1600004 = 通知开关没开；1600008 = 没有权限。都只是「提醒失败」，不影响授权本身
      console.info('[SP-NOTIFY] 通知未送达：' + err.code + ' ' + err.message);
    }
  }

  /** 撤掉某条待授权通知（用户批准/拒绝/过期后调用） */
  static async clear(ctx: common.Context, reqId: string): Promise<void> {
    try {
      await notificationManager.cancel(Notifier.BASE_ID + (Notifier.hash(reqId) % 10000));
    } catch (e) {
      // 没有这条通知就算了
    }
  }

  /** 稳定的字符串哈希：同一个 requestId 每次算出同一个通知 id */
  private static hash(s: string): number {
    let h: number = 0;
    for (let i = 0; i < s.length; i++) {
      h = (h * 31 + s.charCodeAt(i)) % 1000000007;
    }
    return h < 0 ? -h : h;
  }
}
