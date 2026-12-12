import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * HotspotKeepAlive —— 热点保活（worker 版）
 *
 * 背景：鸿蒙个人热点在「一段时间无已连接设备」后自动关闭。
 *       MANAGE_WIFI_HOTSPOT 属 system_core 权限，自签应用拿不到，
 *       无法用 API 读写热点配置。因此本模块**只管发流量**，不碰热点开关。
 *
 * 做法（已实测）：定期向热点网桥的对端发 ICMP，让网桥上持续产生流量与 ARP 记录，
 *      系统便不会把热点判为空闲。实测 anco-wlan1 收发 +294 字节/次。
 *
 * ── 关键约束：绝不要 ping 172.17.11.1 ──────────────────────────────
 * 172.17.11.1 是宿主（本机）自己在网桥上的地址，ping 它走的是 loopback，
 * 网卡计数 +0，等于白打；只有 ping 容器侧的对端才会真正出网卡：
 *   ping 172.17.11.1   -> anco-wlan1 +0     （自己，白打）
 *   ping 172.17.11.2   -> anco-wlan1 +294   （容器，真正产生流量）
 *   ping 172.17.11.255 -> +0                （广播，不计数）
 *
 * ── 为什么 executor 是注入的 ───────────────────────────────────────
 * 参考版（D:\Work\StarPivot 旧架构）跑在主模块，能拿到 UIAbilityContext。
 * 本版必须跑在 entry_test 的无界面 worker 里 —— 主进程被划掉后只有 worker
 * 还活着，保活放在主进程等于没放。而 worker 里没有 ability 上下文，所以这里
 * 不 import 任何 AbilityKit，改由调用方注入一条「执行 shell 命令」的函数
 * （worker 侧接 Gateway.exec，走 uid=2000 的 hdcd 通道）。
 *
 * 一句话：这个类只要能执行 shell 命令就能工作，与 UI / ability 完全解耦。
 */

/** 热点网桥的宿主侧地址。仅作展示用，**绝不作为 ping 目标** */
const BRIDGE_IP: string = '172.17.11.1';
/**
 * 真正要打的对端。优先 .2（容器），失败退到 .3。
 * 数组里刻意不含 BRIDGE_IP —— 保活靠的是"过网桥"，不是"打自己"。
 */
const PEER_IPS: string[] = ['172.17.11.2', '172.17.11.3'];
/** 发包间隔：45 秒。比热点的空闲判定窗口短得多，又不会明显耗电 */
const INTERVAL_MS: number = 45000;
/** 单次 ping 的命令超时。ping -W 1 最多等 1 秒，留足余量 */
const PING_TIMEOUT_MS: number = 6000;
/** 结束标记：hdcd 通道收到它就立刻收尾，不必等空闲窗口 */
const PING_MARK: string = '@@KAEND@@';
const TAG: string = 'HotspotKA';

/** 保活状态快照：worker 每 2 秒把它抄进 status 文件，主界面读那份 */
export class HotspotStats {
  running: boolean = false;
  /** 已尝试轮数 */
  rounds: number = 0;
  /** 成功轮数（＝「已保活 N 次」里的 N） */
  okRounds: number = 0;
  /** 最后一次成功时刻 */
  lastAt: number = 0;
  /** 最后一次成功打到的对端 */
  lastPeer: string = '';
  /** 最后一次失败原因，成功后清空 */
  lastError: string = '';
  /** 固定参数，界面上不猜 */
  intervalMs: number = INTERVAL_MS;
  target: string = BRIDGE_IP;
}

export class HotspotKeepAlive {
  private static running: boolean = false;
  private static timer: number = -1;
  /** 上一轮还没跑完就不再叠加 —— ping 慢的时候 45 秒可能不够 */
  private static busy: boolean = false;
  private static rounds: number = 0;
  private static okRounds: number = 0;
  private static lastAt: number = 0;
  private static lastPeer: string = '';
  private static lastErr: string = '';

  /** 默认是空实现：没人注入 executor 时 start() 也不会崩，只会记一条失败 */
  private static exec: (cmd: string, timeout: number, endMark: string) => Promise<string> =
    async (cmd: string, timeout: number, endMark: string): Promise<string> => '';

  /** worker 侧注入：把命令丢给 Gateway.exec，返回合并后的输出 */
  static setExecutor(fn: (cmd: string, timeout: number, endMark: string) => Promise<string>): void {
    HotspotKeepAlive.exec = fn;
  }

  static isRunning(): boolean {
    return HotspotKeepAlive.running;
  }

  static stats(): HotspotStats {
    const s: HotspotStats = new HotspotStats();
    s.running = HotspotKeepAlive.running;
    s.rounds = HotspotKeepAlive.rounds;
    s.okRounds = HotspotKeepAlive.okRounds;
    s.lastAt = HotspotKeepAlive.lastAt;
    s.lastPeer = HotspotKeepAlive.lastPeer;
    s.lastError = HotspotKeepAlive.lastErr;
    return s;
  }

  static start(): void {
    if (HotspotKeepAlive.running) {
      return;
    }
    HotspotKeepAlive.running = true;
    // 先打一轮：worker 刚起来时热点可能已经在倒计时了，别等 45 秒
    HotspotKeepAlive.tick();
    HotspotKeepAlive.timer = setInterval(() => {
      HotspotKeepAlive.tick();
    }, INTERVAL_MS);
    hilog.info(0x0000, TAG, 'started, interval=%{public}dms', INTERVAL_MS);
  }

  static stop(): void {
    if (HotspotKeepAlive.timer >= 0) {
      clearInterval(HotspotKeepAlive.timer);
      HotspotKeepAlive.timer = -1;
    }
    HotspotKeepAlive.running = false;
    hilog.info(0x0000, TAG, 'stopped, ok=%{public}d/%{public}d',
      HotspotKeepAlive.okRounds, HotspotKeepAlive.rounds);
  }

  /**
   * 打一个对端。
   *
   * 命令末尾用 `echo KA_$?` 把 ping 的退出码带回来 —— 不能只看"命令有没有回显"，
   * 那只能证明 shell 通了，证明不了 ICMP 通。`$?` 为 0 才是真拿到回复。
   */
  private static async pingOnce(ip: string): Promise<boolean> {
    if (ip === BRIDGE_IP) {
      // 防御：调用方将来手滑把 BRIDGE_IP 塞进目标列表时直接拦住
      return false;
    }
    try {
      // [SP-FIX-KA-ECHO] 真机实证：设备侧 shell 会把命令**回显**回来，而哨兵若写在
      // 命令里（原来的 `echo <PING_MARK>`），回显那一份会先被 indexOf 命中 →
      // out 变成命令本身，`KA_0` 永远匹配不到 → okRounds 恒为 0，热点照样被系统关掉。
      // 这里不再自己拼哨兵：把 endMark 传空，由 Gateway.exec 自动补一个
      // **在命令文本里拆成两段**的随机哨兵，回显撞不上，`KA_$?` 才能留在 out 里。
      const out: string = await HotspotKeepAlive.exec(
        'ping -c 1 -W 1 ' + ip + ' >/dev/null 2>&1; echo KA_$?',
        PING_TIMEOUT_MS, '');
      return out.indexOf('KA_0') >= 0;
    } catch (e) {
      // ping 失败不是异常路径：通道抖动、热点还没起来都属正常，返回 false 就行
      return false;
    }
  }

  private static async tick(): Promise<void> {
    if (HotspotKeepAlive.busy) {
      return;
    }
    HotspotKeepAlive.busy = true;
    HotspotKeepAlive.rounds++;
    try {
      for (let i = 0; i < PEER_IPS.length; i++) {
        const ip: string = PEER_IPS[i];
        const ok: boolean = await HotspotKeepAlive.pingOnce(ip);
        if (ok) {
          HotspotKeepAlive.okRounds++;
          HotspotKeepAlive.lastAt = Date.now();
          HotspotKeepAlive.lastPeer = ip;
          HotspotKeepAlive.lastErr = '';
          return;
        }
      }
      HotspotKeepAlive.lastErr = '热点网桥对端均不可达（热点可能没开）';
    } catch (e) {
      HotspotKeepAlive.lastErr = (e as Error).message;
      hilog.warn(0x0000, TAG, 'tick failed: %{public}s', HotspotKeepAlive.lastErr);
    } finally {
      HotspotKeepAlive.busy = false;
    }
  }
}
