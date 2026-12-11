import { common, bundleManager } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { socket } from '@kit.NetworkKit';
import { ExecResult } from 'starpivot_common';
import { Gateway } from 'starpivot_common';
import { InstallProgress, WorkerInstaller, WorkerManifest } from './WorkerInstaller';
import {
  BackgroundStatus, Liveness, LOAD_BROKEN, LOAD_MISSING, LOAD_OK, LOAD_OVERSIZE, LOAD_UNREADABLE,
  BUNDLED_ABILITY, BUNDLED_MODULE, LIVE_BROKEN, LIVE_EXPIRED, LIVE_FRESH,
  LIVE_FROZEN, LIVE_HEARTBEAT_STALE, USE_BUNDLED_WORKER,
  MAX_RUN_SECONDS, PROBE_MIN_GAP_MS, PROBE_TIMEOUT_MS, PROBE_TOTAL_MS, ProbeSnapshot, STATUS_FILE, STATUS_MAX_BYTES, STOP_FILE, StatusLoad,
  WORKER_MODE, WORKER_MODULE, WORKER_RUNNER, isOnline, judgeLiveness, parseStatusRaw, removeQuietly,
  shouldProbe, writeTextAtomic, ROUND_FILE
} from 'starpivot_common';
import {
  BgEvent, BY_HOST, BY_SYSTEM, BY_USER, EV_ACTIVATED, EV_EXPIRED, EV_FROZEN_SUSPECT,
  EV_HEARTBEAT_STALE, EV_RECOVERED, EV_STATUS_CORRUPTED, EV_STATUS_REWOUND, EV_STOPPED,
  HISTORY_FILE, HistoryLoad, HistoryRecorder
} from './BackgroundHistory';

/**
 * BackgroundHost —— 后台常驻的总入口（主模块侧）。
 *
 * 它只做四件事：
 *   1. 读心跳（STATUS_FILE），判断工作模块是不是还活着；
 *   2. 装工作模块（委托 WorkerInstaller）；
 *   3. 用一条 detached 命令把工作模块拉起来，然后**让自己被杀掉**；
 *   4. 写停止标记，让工作模块自行退出。
 *
 * 关键一点：第 3 步的 `aa force-stop` 会把本应用一起杀掉，所以发起之后
 * 本进程活不过两秒 —— 这是设计的一部分，不是 bug。界面因此不等待心跳，
 * 只提示「即将关闭」；下次打开时靠心跳文件判断是否在线。
 */

/** 工作模块的日志落点（uid 2000 可写，主模块只读） */
const WORKER_LOG: string = '/data/local/tmp/starpivot-worker.log';

/**
 * aa test 的等待上限（秒）。
 *
 * 这个值曾经是 3 —— 而 worker 的 run() 是长期驻留的（seconds=0 表示不限时），
 * 3 秒后 aa test 判定 "user test is not completed within the specified time"，
 * 收尾时把测试进程一并结束，worker 跟着死。
 * 实测日志：`StarPivotWorker: session start seconds=0` 紧跟着 `Timeout: ...`，
 * 服务刚监听上就被收走 —— 用户看到的就是「激活了但不提供服务」。
 *
 * 给到 12 小时（MAX_RUN_SECONDS 的上限也是 12 小时），足够覆盖一个工作日。
 */
/**
 * aa test 的等待秒数。
 *
 * 踩过的坑：参考实现 quietstart 用 -w 3，我照着改成 3 —— 结果 **worker 当场死掉**，
 * XS 工具箱整个连不上。原因是我们这个 worker 的存活依赖 aa test 这条命令本身：
 * quietstart 的 worker 靠 UiTest 事件驱动、能被事件重新唤醒，而我们的 worker 是
 * 一个靠自己事件循环撑着的 HTTP 服务，aa test 一退出，承载它的进程就被收走了。
 *
 * 所以这里必须是一个"足够长"的值。它带来的副作用是 aa test 进程会长期存在，
 * 但它已经被 setsid 摘到独立会话、输出重定向进日志文件，不会在多任务里显示成
 * 可交互窗口 —— 用户在最近任务里看到的那张卡，是主应用自己的 mission，可以放心划掉，
 * 划掉它不会把 worker 带走（worker 不在主应用的任务栈里）。
 */
// [DSH-FIX-P02] 恢复为 MAX_RUN_SECONDS，避免 aa test 在 HeadlessWorker 初始化/长期驻留期间提前超时杀进程
const WORKER_WAIT: number = MAX_RUN_SECONDS;


/**
 * 一次探测会话的取消凭据 —— 同时持有 socket 句柄。
 *
 * [SP-FIX-PROBE-SESSION] 上一版这里只有 : boolean，是个**假闭环**：
 * socket 是 probeBody 的局部变量，超时回调拿不到它，只能置位一个布尔。
 * 而 sock.send() 一旦永久挂起（这正是加总超时的原始动机），
 * probeBody 永远走不到检查 borted.v 的那几行 ——
 * 于是超时能返回 UI，socket 却**可能永久泄漏**，fd 会随探测轮次累积。
 *
 * 现在把 socket 登记进会话对象，超时回调直接持有引用并主动 close。
 * closeOnce() 幂等：正常结束、异常、超时三条路径都走它，谁先到谁关，
 * 避免「超时关了一次、probeBody 收尾又关一次」。
 *
 * 注意 ArkTS 限制：{ v: boolean; sock: ... } 这类对象字面量不能作类型声明
 * （arkts-no-obj-literals-as-types，编译期 10605040），所以必须是具名 class。
 */
export class ProbeSession {
  /** 是否已中止（超时兑现） */
  v: boolean = false;
  /** 本次探测的 socket；构造后由 probeBody 登记，超时回调据此关闭 */
  sock: socket.TCPSocket | null = null;
  /** 是否已经关闭过（幂等保护） */
  closed: boolean = false;

  /** 登记 socket。若登记时已中止（超时抢先），立刻关掉，不留给 probeBody */
  attach(s: socket.TCPSocket): void {
    this.sock = s;
    if (this.v) {
      this.closeOnce();
    }
  }

  /**
   * 幂等关闭。取消订阅再 close，并把错误吞掉 ——
   * 这条路径上任何异常都不该冒泡到 UI（探测本来就在处理异常态）。
   */
  closeOnce(): void {
    if (this.closed) {
      return;
    }
    // [SP-FIX-CLOSE-ORDER] closed 必须**在拿到非空 socket 之后**才置位。
    //
    // 原写法先把 closed 置 true 再取 sock，于是出现这个隐患：
    // 若第一次调用时 sock 还是 null（比如 attach 尚未发生），closed 会永久为 true；
    // 之后 attach 进来的 socket 再调 closeOnce 会直接 return —— **永远关不掉**。
    // 当前执行路径不可达（attach 在定时器创建前同步完成），但这是「顺序恰好救了它」，
    // 不是设计上不成立。顺序调整后，任何调用次序都不会漏关。
    const s: socket.TCPSocket | null = this.sock;
    if (s === null) {
      return;
    }
    this.closed = true;
    this.sock = null;
    try {
      // off() 只是退订，**不能**取消已 pending 的 send()；
      // 真正让内核回收资源的是 close()。两步都做，避免回调在关闭期间继续写 p。
      s.off('message');
      s.off('error');
    } catch (e) {
    }
    try {
      s.close().catch((e: Error) => {
        // close 失败要能看见：否则「已发起关闭」会变成一句空话，
        // 而 fd 是否真的释放无从判断。
        console.warn('[SP-PROBE] socket close 失败：' + e.message);
      });
    } catch (e) {
      console.warn('[SP-PROBE] socket close 抛异常：' + (e as Error).message);
    }
  }
}

export class LaunchResult {
  installed: boolean = false;
  /** 命令已交给设备侧 shell 调度 */
  scheduled: boolean = false;
  /** 设备侧回显，失败时贴进界面 */
  echo: string = '';
}

export class BackgroundHost {
  private ctx: common.Context;
  private installer: WorkerInstaller;
  /** 最近一次状态读取的三态结果。status() 与 statusLoad() 共用，一次轮询只读一次盘 */
  private lastLoad: StatusLoad = new StatusLoad();
  /** 最近一次 /v1/ping 探测快照（只描述事实，不下结论） */
  private probe: ProbeSnapshot = new ProbeSnapshot();
  /** 上次发起探测的时刻，用于节流 */
  private probeStartAt: number = 0;
  /** 探测在途标记：并发调用 liveness() 时不重复发请求 */
  private probeInFlight: boolean = false;
  /**
   * 事件历史（有界、追加式、单写者）。
   *
   * 判活每 1.5 秒算一次、每 2 秒被下一次覆盖 —— 算得再细也留不下。
   * 这个记录器只做一件事：把**跃变**和时间戳写进磁盘，
   * 让「它几点被冻结的」「上次是谁停的」这两个问题第一次有答案。
   */
  private hist: HistoryRecorder = new HistoryRecorder('');
  /** 上一次判活的状态值，用于识别跃变（只记变化，不记每次轮询） */
  private lastLiveState: string = '';
  /** 上一次见到的心跳时间，用于识别时间回退（重装/恢复会让时间跳回去） */
  private lastHeartbeatAt: number = 0;
  /**
   * [SP-FIX-OP-MUTEX] 激活/停止的进程级互斥。
   *
   * 用「租约 + 代次」而不是一个布尔：
   *   · 布尔一旦某个 await 永不返回（Gateway.exec、LocalHdc.acquireLock 都可能），
   *     finally 就永远不执行，此后整个进程都激活不了也停不了；
   *   · 代次让超时后晚归的旧任务不会误释放新一轮的锁。
   */
  private static opBusyAt: number = 0;
  private static opToken: number = 0;
  private static readonly OP_LEASE_MS: number = 90000;

  private static acquireOp(): number {
    const now: number = Date.now();
    if (BackgroundHost.opBusyAt > 0
      && now - BackgroundHost.opBusyAt < BackgroundHost.OP_LEASE_MS) {
      throw new Error('后台激活或停止正在进行中，请勿重复操作');
    }
    BackgroundHost.opBusyAt = now;
    BackgroundHost.opToken = BackgroundHost.opToken + 1;
    return BackgroundHost.opToken;
  }

  private static releaseOp(tok: number): void {
    if (BackgroundHost.opToken === tok) {
      BackgroundHost.opBusyAt = 0;
    }
  }

  constructor(ctx: common.Context) {
    this.ctx = ctx;
    this.installer = new WorkerInstaller(ctx);
    this.hist = new HistoryRecorder(this.dir() + '/' + HISTORY_FILE);
  }

  // [DSH-FIX-P01] 统一使用 base 级 ApplicationContext.filesDir，与 HeadlessWorker 的 delegator.getAppContext().filesDir 对齐
  private dir(): string {
    return this.ctx.getApplicationContext().filesDir;
  }

  private statusPath(): string {
    return this.dir() + '/' + STATUS_FILE;
  }

  private stopPath(): string {
    return this.dir() + '/' + STOP_FILE;
  }

  /** [SP-FIX-ROUND] 本轮实例标识文件：主模块写，worker 启动时读走并写进每份心跳 */
  private roundPath(): string {
    return this.dir() + '/' + ROUND_FILE;
  }

  /**
   * 读心跳，**三态**返回。
   *
   * [SP-FIX-TRISTATE] 旧实现把「文件不在 / JSON 坏 / 超过 64 KB / 读异常」四种情况
   * 统统 `return new BackgroundStatus()`，和「真的没在跑」是同一个对象 ——
   * 界面于是把「读不出来」显示成「未运行」，用户按「未运行」去处理，
   * 而实际原因可能是状态文件被写坏了。这里不做默认值兜底：
   *   · 文件不在          → LOAD_MISSING，status = null
   *   · 在但解析不了      → LOAD_BROKEN / LOAD_OVERSIZE，status = null，detail 说明坏在哪
   *   · 读文件本身就失败  → LOAD_UNREADABLE，status = null
   * 想拿字段必须先判 state —— 编译器会替我们挡住「顺手取默认值」。
   */
  statusLoad(): StatusLoad {
    let exists: boolean = false;
    try {
      exists = fs.accessSync(this.statusPath());
    } catch (e) {
      const bad: StatusLoad = new StatusLoad();
      bad.state = LOAD_UNREADABLE;
      bad.detail = '探测状态文件是否存在时出错：' + (e as Error).message;
      this.lastLoad = bad;
      return bad;
    }
    if (!exists) {
      const miss: StatusLoad = new StatusLoad();
      miss.state = LOAD_MISSING;
      miss.detail = '状态文件不存在：' + this.statusPath() + '（这台设备上还没激活过后台会话）';
      this.lastLoad = miss;
      return miss;
    }
    // [SP-FIX-STAT-BEFORE-READ] 先 stat 再读，且用**字节数**判上限。
    //
    // 原实现是先 readTextSync 整份读进来、再在 parseStatusRaw 里比 raw.length：
    //   · 文件若被写坏成几十 MB，内存先被吃掉，上限形同虚设；
    //   · raw.length 是**字符数**，中文会少算 —— 按 UTF-8 一个汉字 3 字节，
    //     60 KB 字符的状态文件实际近 180 KB 字节，字面上的 STATUS_MAX_BYTES 不成立。
    // 正常状态文件不到 1 KB，所以这里读到异常大小时直接拒绝解析、根本不读内容。
    let sizeBytes: number = 0;
    try {
      sizeBytes = fs.statSync(this.statusPath()).size;
    } catch (e) {
      const badStat: StatusLoad = new StatusLoad();
      badStat.state = LOAD_UNREADABLE;
      badStat.detail = '状态文件 stat 失败：' + (e as Error).message;
      this.lastLoad = badStat;
      return badStat;
    }
    if (sizeBytes > STATUS_MAX_BYTES) {
      const over: StatusLoad = new StatusLoad();
      over.state = LOAD_OVERSIZE;
      over.bytes = sizeBytes;
      over.detail = '状态文件 ' + sizeBytes + ' 字节，超过上限 ' + STATUS_MAX_BYTES
        + '（被谁写坏了？）';
      this.lastLoad = over;
      return over;
    }
    let raw: string = '';
    try {
      raw = fs.readTextSync(this.statusPath());
    } catch (e) {
      const unread: StatusLoad = new StatusLoad();
      unread.state = LOAD_UNREADABLE;
      unread.detail = '读状态文件失败：' + (e as Error).message;
      this.lastLoad = unread;
      return unread;
    }
    const parsed: StatusLoad = parseStatusRaw(raw);
    // parseStatusRaw 记的是字符数，这里统一覆写成**字节数**，与 STATUS_MAX_BYTES 同单位
    parsed.bytes = sizeBytes;
    this.lastLoad = parsed;
    return parsed;
  }

  /**
   * 读心跳，保持原签名（Index.ets 直接把它赋给 @State bgStatus）。
   *
   * 为了不破坏调用方，这里**只能**返回 BackgroundStatus；但语义改成：
   * 读不出来时返回的对象 running=false、state 写明是哪一种读失败、message 是原因。
   * 也就是说「未知」不再伪装成「空状态」—— 想知道到底是哪一种，用 statusLoad()。
   */
  status(): BackgroundStatus {
    return BackgroundHost.viewOf(this.statusLoad());
  }

  /**
   * 把 StatusLoad 转成调用方要的 BackgroundStatus。
   *
   * [SP-FIX-ONE-READ] 抽成静态方法是为了让界面**一次读盘算三个结论**：
   * Index 同时要 status / online / liveness，原来各读一遍盘，
   * 三份数据可能来自三个不同的状态版本（worker 每 2 秒覆盖写一次）。
   * 现在界面先 statusLoad() 拿一份，再用这个函数派生 status、用 isOnline 派生 online、
   * 把同一份 load 传给 liveness()。
   */
  static viewOf(r: StatusLoad): BackgroundStatus {
    if (r.ok() && r.status !== null) {
      return r.status;
    }
    const st: BackgroundStatus = new BackgroundStatus();
    st.running = false;
    st.state = r.state;
    st.message = r.detail;
    return st;
  }

  /** 心跳是否新鲜（6 秒窗口）。语义与旧版一致：只看心跳，不发网络请求 */
  online(): boolean {
    return isOnline(this.status());
  }

  /** 最近一次读取的三态结果（不重复读盘） */
  lastStatusLoad(): StatusLoad {
    return this.lastLoad;
  }

  /**
   * 判活：三态读取 + （必要时）一次本机 /v1/ping 探测。
   *
   * [SP-FIX-FREEZE] online() 只看心跳文件，而 HarmonyOS 冻结进程时心跳停在旧值 ——
   * 于是「被冻结」和「进程没了」在界面上是同一句话。这里补一条证据链，
   * 但**不是每次调用都发请求**：
   *   · 心跳新鲜（≤6 秒）→ 心跳本身就是最好的证据，直接返回，0 次网络；
   *   · running=false / 会话已到期 / port<=0 → 已经能下结论，0 次网络；
   *   · 距上次探测 < 5 秒，或上次探测还在 9 秒保鲜期内 → 复用旧快照，0 次网络；
   *   · 只有「心跳过期 + running=true + 有端口 + 距上次探测 ≥5 秒」才探一次，
   *     探测自带 1.5 秒硬超时，不会拖住 1.5 秒一次的界面轮询。
   *
   * 探测走 socket 而不是 Gateway.exec：它必须**绕过串行队列**。
   * Gateway.exec 会排到 hdcd 会话后面，通道一忙就永不到期；而这里要的
   * 恰恰是「此刻有没有人在回包」这个独立信号。
   */
  async liveness(loadIn?: StatusLoad): Promise<Liveness> {
    // [SP-FIX-ONE-READ] 允许调用方把刚读到的那一份传进来。
    // 界面每 1.5 秒要同时拿 status / online / liveness，原实现各读一次盘，
    // 三次读到的可能不是同一个状态版本（worker 正在 2 秒一次覆盖写）。
    // 传进来就能保证这一轮 UI 用的是**同一份**心跳快照。
    const load: StatusLoad = (loadIn !== undefined && loadIn !== null) ? loadIn : this.statusLoad();
    const now: number = Date.now();
    const st: BackgroundStatus | null = load.ok() ? load.status : null;
    if (shouldProbe(st, this.probe, this.probeStartAt, now) && !this.probeInFlight) {
      // 先推进探测定点，再置在途标记：并发调用会在这里看到「刚探过」而直接复用旧快照，
      // 不会又发一次请求。
      this.probeStartAt = now;
      this.probeInFlight = true;
      try {
        // 把当前心跳值一起带进去：快照要能自证「我是对哪个心跳探的」
        this.probe = await BackgroundHost.pingPort(
          st !== null ? st.port : 0, st !== null ? st.heartbeatAt : 0);
      } catch (e) {
        const fail: ProbeSnapshot = new ProbeSnapshot();
        fail.done = true;
        fail.port = st !== null ? st.port : 0;
        fail.at = Date.now();
        fail.heartbeatAt = st !== null ? st.heartbeatAt : 0;
        fail.detail = '探测异常：' + (e as Error).message;
        this.probe = fail;
      } finally {
        this.probeInFlight = false;
      }
    }
    // [SP-FIX-PROBE-STALE] 探测是 async 的，回来时磁盘上的心跳可能已经变了。
    //
    // 原实现直接用**探测前**读到的 load 调 judgeLiveness。若探测耗时接近
    // PROBE_TOTAL_MS(3500ms)，这 3.5 秒里 worker 完全可能又写了一次心跳 ——
    // 此时 probe.heartbeatAt === st.heartbeatAt 的比较是拿两份**旧的**数据互证，
    // 结论看着「新鲜」，实际描述的是 3.5 秒前的状态。
    //
    // 修法：只有真的发起过探测的那一轮才重读一次；心跳变了就按新的 load 重判
    // （新 load 通常直接命中 LIVE_FRESH，旧快照自然作废）。
    // 没发起探测的分支不重读，避免把「每 1.5 秒一次」的轮询变成两次读盘。
    // [SP-FIX-HISTORY-HOOK] 记账放在「算完但还没返回」这个位置：
    // 这是全流程里唯一同时拿到 liveness 结论与心跳事实的地方。
    // 只记跃变（state 变了才算），否则 1.5 秒一次轮询会把文件写爆。
    const judged: Liveness = judgeLiveness(load, this.probe, now);
    this.noteTransition(judged, st);

    if (this.probeStartAt === now) {
      const after: StatusLoad = this.statusLoad();
      const stAfter: BackgroundStatus | null = after.ok() ? after.status : null;
      if (stAfter !== null && st !== null && stAfter.heartbeatAt !== st.heartbeatAt) {
        // 心跳在探测期间变过 → 旧组合作废，按新 load 重判
        const rejudged: Liveness = judgeLiveness(after, this.probe, Date.now());
        this.noteTransition(rejudged, stAfter);
        return rejudged;
      }
    }
    return judged;
  }

  /**
   * 记录判活跃变。只在 state 变化时写一条，并区分「谁说的」：
   *   · 用户动作（activate/stop）由那两个方法自己记，这里不重复；
   *   · 这里的都是主模块从心跳/探测推出来的，所以 by=BY_HOST 且 inferred=true。
   * 另外单看点心跳回退：它会真实发生（重装主包、worker 覆盖安装），
   * 而症状是「时间怎么跳回去了」，没有记录就无法解释。
   */
  private noteTransition(lv: Liveness, st: BackgroundStatus | null): void {
    const hb: number = st !== null ? st.heartbeatAt : 0;
    const port: number = st !== null ? st.port : 0;
    const stt: string = st !== null ? st.state : '';
    // 心跳回退：只在新值确实更早、且两边都有效时才记，避免重启后首次读取误报
    if (hb > 0 && this.lastHeartbeatAt > 0 && hb < this.lastHeartbeatAt
      && this.lastHeartbeatAt - hb > 3000) {
      this.hist.record(EV_STATUS_REWOUND, BY_SYSTEM,
        '心跳时间从 ' + this.lastHeartbeatAt + ' 回退到 ' + hb
          + '（重装、覆盖安装或另一实例写入都会这样）', false, port, stt, hb);
    }
    if (hb > 0) {
      this.lastHeartbeatAt = hb;
    }
    if (lv.state === this.lastLiveState) {
      return;
    }
    const prev: string = this.lastLiveState;
    this.lastLiveState = lv.state;
    if (prev.length === 0) {
      // 第一次观察不算跃变，否则每次打开界面都记一条，噪音太大
      return;
    }
    let kind: string = '';
    if (lv.state === LIVE_FROZEN) {
      kind = EV_FROZEN_SUSPECT;
    } else if (lv.state === LIVE_HEARTBEAT_STALE) {
      kind = EV_HEARTBEAT_STALE;
    } else if (lv.state === LIVE_EXPIRED) {
      kind = EV_EXPIRED;
    } else if (lv.state === LIVE_BROKEN) {
      kind = EV_STATUS_CORRUPTED;
    } else if (lv.state === LIVE_FRESH && prev !== LIVE_FRESH) {
      kind = EV_RECOVERED;
    }
    if (kind.length === 0) {
      return;
    }
    this.hist.record(kind, BY_HOST,
      (prev.length > 0 ? (prev + ' → ' + lv.state) : lv.state)
        + (lv.detail.length > 0 ? ('：' + lv.detail) : ''),
      true, port, stt, hb);
  }

  /** 最近事件，供界面展示。读不出来时返回空数组，由 loadIssue 说明原因 */
  recentEvents(n: number = 12): BgEvent[] {
    return this.hist.recent(n);
  }

  /** 历史文件本身的问题（坏行数/读不出来），空串表示正常 */
  historyIssue(): string {
    return this.hist.loadIssue();
  }

  /** 最近一次探测快照（供界面展示「刚才探过什么」） */
  lastProbe(): ProbeSnapshot {
    return this.probe;
  }

  /**
   * 向本机端口发一次最小 HTTP 请求，记录「握手成功」与「HTTP 有响应」两个独立事实。
   *
   * 为什么分两个：进程被冻结时监听 socket 仍在内核里（握手成功），但事件循环停了
   * （HTTP 不回）；进程真没了则握手被拒。只记一个 ok 会把这两种状态混成一样。
   */
  private static async pingPort(port: number, heartbeatAt: number = 0): Promise<ProbeSnapshot> {
    const p: ProbeSnapshot = new ProbeSnapshot();
    p.done = true;
    p.port = port;
    // [SP-FIX-PROBE-CLOCK] at 必须记**完成时刻**，不能记开始时刻。
    //
    // 原实现 `p.at = Date.now()` 放在 connect 之前，而一次探测最坏要经历
    // connect 超时 1.5s + 收发 1.5s ≈ 3s。于是判断「快照还新鲜吗」时用的是开始时间：
    // 探测刚回来就已经「过期 3 秒」，只剩 1 秒有效期；而 PROBE_MIN_GAP_MS 是从
    // probeStartAt（开始时刻）起算的 5 秒节流 —— 中间那一段既不能复用旧快照、
    // 又不允许发起新探测，形成空窗期。若每次探测都接近 3s，这个空窗会反复出现，
    // 让 LIVE_FROZEN 很难落到 UI 上。
    // 现在 at 在函数返回前统一写完成时刻；节流仍由 probeStartAt 负责，两者分工明确。
    p.heartbeatAt = heartbeatAt;
    const t0: number = Date.now();
    const finish = (): ProbeSnapshot => {
      p.at = Date.now();
      p.costMs = p.at - t0;
      return p;
    };
    if (!(port > 0) || port > 65535) {
      p.detail = '端口不合法：' + port;
      return finish();
    }
    // [SP-FIX-PROBE-DEADLINE] 给整个探测加一道总超时。
    //
    // 各段超时之和不是上界：connect 有自己的 timeout，
    // 但下面的 sock.send() **没有任何超时参数**，一旦内核缓冲不可写就会一直挂着，
    // 于是 liveness() 永不返回、UI 的 fire-and-forget 永远等不到结果。
    // 这里用 Promise.race 兜住整体，超时即返回「未完成」快照 —— 判不出就说不清，
    // 绝不把「探测没跑完」当成「进程已死」。
    const session: ProbeSession = new ProbeSession();
    const work: Promise<ProbeSnapshot> = BackgroundHost.probeBody(p, port, t0, session);
    let timer: number = -1;
    const deadline: Promise<ProbeSnapshot> = new Promise<ProbeSnapshot>((resolve: (v: ProbeSnapshot) => void) => {
      timer = setTimeout(() => {
        session.v = true;
        // 关键：直接关 socket，不是只置布尔位。
        // send() 挂死时 probeBody 走不到任何检查点，只有这里能真正释放 fd。
        session.closeOnce();
        const to: ProbeSnapshot = new ProbeSnapshot();
        to.done = true;
        to.port = port;
        to.heartbeatAt = heartbeatAt;
        to.connected = p.connected;
        to.at = Date.now();
        to.costMs = to.at - t0;
        // 措辞收窄：close() 是异步的，这里只保证「已发起关闭」，
        // 不能宣称「已关闭」—— 原生层何时真正释放 fd 需要真机确认。
        to.detail = '探测总超时（' + PROBE_TOTAL_MS + ' ms）：连接已' +
          (p.connected ? '建立' : '未建立') + '，已发起关闭，未能得出结论';
        resolve(to);
      }, PROBE_TOTAL_MS);
    });
    const winner: ProbeSnapshot = await Promise.race([work, deadline]);
    // 清定时器：否则正常完成时那个 setTimeout 还会在 3500ms 后白跑一次
    if (timer >= 0) {
      clearTimeout(timer);
    }
    return winner;
  }

  /**
   * 探测主体：连、发、收。异常与超时都在这里收口，最终由 pingPort 的 finish/race 定稿。
   *
   * [SP-FIX-PROBE-ABORT] aborted 是共享的中止令牌。pingPort 的总超时一旦兑现，
   * 必须让这里知道并**主动关闭 socket** —— Promise.race 只是不再等这个 promise，
   * 并不会取消它；如果 sock.send() 真的挂在不可写的内核缓冲上，这个 async 函数
   * 会一直停在 await 处，socket 永远不释放。探测是每 5 秒可能发起一次的热路径，
   * 泄漏累积起来会吃光 fd。
   */
  private static async probeBody(p: ProbeSnapshot, port: number, t0: number,
                                 session: ProbeSession): Promise<ProbeSnapshot> {
    const finish = (): ProbeSnapshot => {
      p.at = Date.now();
      p.costMs = p.at - t0;
      return p;
    };
    let tcp: socket.TCPSocket | null = null;
    try {
      tcp = socket.constructTCPSocketInstance();
    } catch (e) {
      p.detail = '建 socket 失败：' + (e as Error).message;
      return finish();
    }
    const sock: socket.TCPSocket = tcp;
    // 登记到会话：超时回调据此能 close 到它。若登记时已经超时，
    // attach() 内部会立刻 closeOnce()，下面的 connect 会自然失败 —— 不会泄漏。
    session.attach(sock);
    let answered: boolean = false;
    try {
      await sock.connect({
        address: { address: '127.0.0.1', port: port, family: 1 },
        timeout: PROBE_TIMEOUT_MS
      });
      if (session.v) {
        // 超时先兑现了：结论已作废，别再往快照里写半截状态。
        // 关闭交给 closeOnce（幂等），避免与超时回调重复 close。
        session.closeOnce();
        return finish();
      }
      p.connected = true;
    } catch (e) {
      p.connected = false;
      // 措辞收窄：握手失败只说明「此刻这个端口连不上」，不等于进程已退出。
      // 端口可能是陈旧值、服务可能正在重启、也可能被别的进程占用后释放。
      p.detail = 'TCP 握手失败：' + (e as Error).message
        + '（可能原因：未在监听 / 正在重启 / 端口已失效 / 被其它进程短暂占用）';
      session.closeOnce();
      return finish();
    }
    // 回调必须在 connect 成功之后挂：TCPSocket 在 connect 时会重置监听器表，
    // 先挂的回调会被覆盖，收到的帧全部丢失（LocalHdc.makeSocket 里踩过同一个坑）。
    try {
      sock.on('message', (info: socket.SocketMessageInfo) => {
        try {
          const txt: string = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(info.message));
          if (txt.indexOf('"ok":true') >= 0 || txt.indexOf('200 OK') >= 0) {
            answered = true;
          }
        } catch (e) {
        }
      });
      sock.on('error', () => {
        // 出错就当作「没有回包」，让下面的超时逻辑统一收口
      });
    } catch (e) {
    }
    // 握手成功：发一条最小请求，最多再等 PROBE_TIMEOUT_MS
    if (session.v) {
      // connect 期间就超时了：不要再发请求，直接收尾
      session.closeOnce();
      return finish();
    }
    try {
      await sock.send({ data: 'GET /v1/ping HTTP/1.0\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n' });
      const deadline: number = Date.now() + PROBE_TIMEOUT_MS;
      while (!answered && Date.now() < deadline && !session.v) {
        await sleep(80);
      }
    } catch (e) {
      p.detail = '握手成功但发请求失败：' + (e as Error).message;
    }
    session.closeOnce();
    p.ok = answered;
    if (!answered && p.detail.length === 0) {
      // 措辞收窄：只能陈述「可连接但未按时回包」，不能断言事件循环冻结。
      p.detail = 'TCP 可连接，但 ' + PROBE_TIMEOUT_MS + ' ms 内没有 HTTP 回包'
        + '（疑似事件循环阻塞 / HTTP 服务异常 / 调度饥饿；也可能是港口被其它进程占用）';
    }
    return finish();
  }

  manifest(): Promise<WorkerManifest> {
    return this.installer.manifest();
  }

  installedHash(): string {
    return this.installer.installedHash();
  }

  isInstalled(versionCode: number = 0): Promise<boolean> {
    return this.installer.isInstalled(versionCode);
  }

  /** 只装不启：把工作模块装到设备上，界面不退出 */
  async installOnly(onProgress: (p: InstallProgress) => void): Promise<boolean> {
    // [SP-FIX-ISINSTALLED] allowSelfInstall 置 true。
    // 版本校验生效后，「系统里有 entry_test 但版本旧」会落到重装分支；
    // 若这里仍是 false，用户点「激活后台」只会收到一句「请先手动装一次 worker HAP」，
    // 而那正是 AGC 坏包（内嵌 1.2.7.26）在真机上的表现 —— 永远修不好。
    // 内嵌 rawfile 就是本包自带的同版本 worker，路径与签名都一致，可以自行覆盖安装。
    return await this.installer.ensure(onProgress, true);
  }

  /**
   * 一键激活：装模块 → 发 detached 启动命令。
   *
   * 返回后本进程大约还有 2 秒可活（设备侧 `sleep 2` 之后才 force-stop），
   * 调用方应当立刻把界面切到「即将关闭」而不是继续轮询。
   */
  async activate(seconds: number, onProgress: (p: InstallProgress) => void): Promise<LaunchResult> {
    const result: LaunchResult = new LaunchResult();
    // [SP-FIX-OP-MUTEX] 同一时刻只允许一个激活/停止在跑。
    // 两次 activate() 并发会写两次 round、下发两次 aa start：第一个 worker 可能
    // 认领第二个 round，于是「第 1 次激活」永远等不到、必然超时，界面来回刷。
    const tok: number = BackgroundHost.acquireOp();
    try {
    // [SP-FIX-ISINSTALLED] 同上：版本不符时要允许用内嵌 worker 覆盖重装，
    // 否则升级主包后 worker 永远是旧的。
    result.installed = await this.installer.ensure(onProgress, true);

    // 清掉上一次的停止标记，否则新会话刚起来就自己退了
    removeQuietly(this.stopPath());

    // [SP-FIX-PRESTART] 覆盖升级场景：旧 worker（entry_test 模块）可能还在跑，
    // 它同样轮询应用级 STOP_FILE。不先请它退出就拉起新的，会出现
    // 「新 worker 抢不到 18790」「ping 由旧进程回应」这种**假通过**。
    // [SP-FIX-PRESTART-SKIP] 随包路径**不做** PRESTART：
    // 现在 `aa start` 命中 SINGLETON 后由 worker 自己在进程内完成
    // 「停旧 core → 等它退净 → 重建」，比主模块盲等 1200ms 更准，也更快。
    // 而且 PRESTART 的 STOP_FILE 若与新会话的 clearStop() 交错，会造出
    // 「旧的在关、新的被标记杀掉」的竞态。
    // 只有旧侧载路径（aa test + entry_test）仍需要写标记请旧实例退出。
    if (!BackgroundHost.useBundled() && (this.online() || this.status().running)) {
      try {
        writeTextAtomic(this.stopPath(), '' + Date.now());
        await sleep(1200);
      } catch (e) {
      }
      removeQuietly(this.stopPath());
    }

    // [SP-FIX-ROUND] 本轮实例标识：worker 启动时读走它、写进每一份心跳。
    // 激活判据只认带着这个标识的心跳 —— 旧进程的心跳（round 为空）永远不算数。
    // [SP-FIX-ROUND-ENTROPY] 只靠 Date.now() 会在同毫秒重入或时钟回拨时撞值，
    // 加一段随机后缀把碰撞概率压到可忽略。
    const roundId: string = '' + Date.now() + '-' + Math.floor(Math.random() * 1000000);
    // [SP-FIX-ROUND] 只有随包 worker（entry_worker）认识 round 字段。
    // 切到旧路径（USE_BUNDLED_WORKER=false，走 aa test + entry_test 模块）时，
    // 那个旧 worker 不会写 round —— 若还硬要求 round 匹配，激活会永远判失败。
    const requireRound: boolean = BackgroundHost.useBundled();
    if (requireRound) {
      try {
        writeTextAtomic(this.roundPath(), roundId);
      } catch (e) {
        // [SP-FIX-ROUND-WRITEFAIL] 写不进去就 100% 不可能被本轮认领：
        // 继续下发 aa start 只会拉起一个永远不被承认的孤儿 worker，然后空等 20 秒
        // 报「未带来新心跳」，把磁盘/权限问题伪装成 worker 起不来。直接抛。
        throw new Error('写入本轮激活标识失败（' + this.roundPath() + '）：'
          + (e as Error).message);
      }
    }

    onProgress(pickProgress('launch', 96, '调度后台会话'));
    // [SP-FIX-START-RECEIPT] 根据开关选路径：随包模块用 aa start，旧侧载用 aa test。
    // 以前硬编码走 launchCommand()，USE_BUNDLED_WORKER=false 也不会切到旧路径，
    // 那个开关是空的。现在真正实现双路径。
    const cmd: string = BackgroundHost.useBundled()
      ? BackgroundHost.launchCommand(this.ownBundle(), clampSeconds(seconds))
      : BackgroundHost.launchCommandLegacy(this.ownBundle(), clampSeconds(seconds));
    // [SP-FIX-BASEHB] 基线必须在**下发命令之前**采样。
    // GRACE=0 之后 worker 可能与 Gateway.exec 并发启动，如果它先写了首份心跳，
    // exec 返回后再采基线就把这份心跳算进基线里，白等一个 2 秒的心跳周期。
    const baseHb: number = this.status().heartbeatAt;
    const r: ExecResult = await Gateway.exec(cmd, 15000, 'SP_SCHEDULED');
    result.echo = r.out.trim();
    // ── 这里曾经必假 ─────────────────────────────────────────────────
    // 旧判据是 `r.out.indexOf('SP_SCHEDULED') >= 0`，但 LocalHdc.rawExec 在
    // 命中结束标记后会把标记**连同其后的内容一起截掉**：
    //     out = out.substring(0, out.indexOf(endMark))
    // 于是 r.out 里永远不可能出现 SP_SCHEDULED，判据恒为 false ——
    // 命令明明发出去了，界面却永远报「后台调度命令未回执」。
    //
    // 现在只看通道是否正常返回（code === 0）：endMark 命中会提前正常返回，
    // 未命中则超时返回，两种情况 code 都是 0，而调度命令在 `&` 之前就已下发。
    result.scheduled = r.code === 0;
    // [SP-FIX-ASYNC-ACTIVATE] 随包路径**不在这里等确认**：
    // 真机实测，主界面 Ability 一终止，sceneboard 就以 ClearSession 清掉整个包，
    // 刚起来的 :worker 会被连坐杀掉。唯一可行顺序是「先退主界面、延时再起 worker」。
    // 所以这里下发完命令立即返回，由界面负责让出端口并退出；
    // 确认改到下次打开时读 status（那时 worker 早已在服务）。
    if (BackgroundHost.useBundled()) {
      onProgress(pickProgress('done', 100, '已提交后台调度'));
      this.hist.record(EV_ACTIVATED, BY_USER,
        '用户点「激活后台」（异步提交，界面随后退出）', false, 0, '', 0);
      return result;
    }
    // ── [SP-FIX-START-VERIFY] 确认 worker 真的起来了 ─────────────────────
    // 不能用 `this.online()` 单独判断：它只看「6 秒内有心跳」，
    // 上一个 worker 如果还没完全退出，它的旧心跳会让本轮立即判成功。
    // 正确判据是「心跳时间戳严格超过调度前记录的基线」——
    // 那是这一轮新进程写进去的，骗不了人。
    //
    // 时序也要说清楚：脚本里先 sleep GRACE 再 aa start，所以真正拉起
    // 发生在约 4 秒后；这里给 20 秒窗口（4 秒等待 + 16 秒容错）。
    //
    // [SP-FIX-DEADLINE] 原来是 12 秒（4 + 8）。评审指出偏紧：冷启动要
    // 读共享配置 → 初始化 Gateway/LocalHdc → bind 端口 → 写首份心跳，
    // 低端机或系统刚启动时很容易顶到 8 秒容错，于是「明明起来了却报失败」。
    // 代价只是失败时多等 8 秒，换来的是不再误报 —— 值得。
    // 轮询 600ms 一次，20 秒约 33 次，开销可忽略。
    // [SP-FIX-ROUND] 判据升级为三项同时成立，且要**连续两次**读到都是好的：
    //   ① st.round === roundId   —— 这份心跳是本轮实例写的，不是旧进程留的
    //   ② st.heartbeatAt > baseHb —— 严格晚于调度前基线
    //   ③ st.state !== 'error'    —— 没有落进「起来但绑端口失败」的坑
    // 为什么要两次：WorkerCore.run() 是先起心跳、后 bind 端口（心跳在 serveGateway
    // 之前）。只读一次就可能正好落在「心跳已写、bind 还没失败」的窗口里，
    // 于是把「端口被旧进程占着」误判成启动成功 —— 这正是评审 Q4 指出的假通过。
    // 隔 1 秒再确认一次，bind 成败就一定能显形。
    // [SP-FIX-ROUND] 只有随包 worker（entry_worker）认识 round 字段。
    // 切到旧路径（USE_BUNDLED_WORKER=false，走 aa test + entry_test 模块）时，
    // 那个旧 worker 不会写 round —— 若还硬要求 round 匹配，激活会永远判失败。
    // 所以这一条只在 useBundled() 为真时启用；旧路径退回原来的「心跳比基线新」判据。
    let started: boolean = false;
    let failMsg: string = '';
    // [SP-FIX-POLL-LADDER] 原来进循环先硬睡 600ms 才第一次读盘 —— 冷启动很快时
    // 这 600ms 是纯损失。改成前密后疏的阶梯：单进程通常 1~2 轮内就能读到 serving。
    const LADDER: number[] = [80, 100, 150, 200, 300, 500];
    let step: number = 0;
    const DEADLINE: number = Date.now() + 20000;
    while (Date.now() < DEADLINE) {
      const wait: number = LADDER[step < LADDER.length ? step : LADDER.length - 1];
      step = step + 1;
      await sleep(wait);
      const st: BackgroundStatus = this.status();
      if (requireRound && st.round !== roundId) {
        // 不是本轮实例写的（旧 worker / 别的会话）—— 一律不认
        continue;
      }
      // [SP-FIX-WAITING] 'waiting' 是 WorkerCore 的终态早退（读不到配置 /
      // apiOn=false / 令牌太短），它**照样每 2 秒发心跳**。只排除 'error' 的话，
      // 一个「活着但根本没监听」的 worker 会被判成激活成功。
      // [SP-FIX-FINISHED] 'finished' 也要当失败：重建放弃时旧 core 先被写进
      // state='error'，但它在 0~500ms 后读到 STOP_FILE 会覆盖成 'finished'。
      // 只拦 error/waiting 的话，主模块若错过那个窗口就会一路 continue 到 20 秒，
      // 报一个指向「模块未随包安装」的错误。
      if (st.state === 'error' || st.state === 'waiting' || st.state === 'finished') {
        failMsg = st.message;
        break;
      }
      // [SP-FIX-SERVING] 唯一可信的就绪信号是 serving ——
      // WorkerCore 只有在 api.start() 绑定端口成功之后才写 serving=true / port，
      // 而心跳在 bind 之前就已经在写了。原先靠「连续两次读到好状态」是假保证：
      // 心跳周期 2 秒，1.2 秒内读到的其实是同一份还没 bind 的快照。
      if (st.running && st.serving && st.state === 'serving'
        && st.port > 0 && st.heartbeatAt > baseHb) {
        started = true;
        break;
      }
    }
    if (failMsg.length > 0) {
      throw new Error('后台模块起来了但没站住：' + failMsg
        + '（本轮 ' + roundId + '）。最常见原因是 18790 还被上一个会话占着 —— '
        + '先在「中枢」页点一次「停止后台托管」再试。');
    }
    if (!started) {
      const now: number = this.status().heartbeatAt;
      throw new Error('后台调度后模块未带来新心跳（基线 ' + baseHb + '，当前 ' + now + '）。'
        + '可能原因：worker 模块未随包安装、aa start 被拒（可见性/权限）、'
        + '或端口被占用未能 bind。请点「查看后台日志」核对 SP_AA_RC 与 worker 日志。');
    }
    result.scheduled = true;
    onProgress(pickProgress('done', 100, '已调度，界面即将关闭'));
    // 用户动作单独记：by=BY_USER 且 inferred=false —— 这是当事人自报，不是推断
    this.hist.record(EV_ACTIVATED, BY_USER,
      '用户点「激活后台」' + (result.installed ? '（含安装工作模块）' : '（模块已就绪，直接调度）')
        + '，会话 ' + (seconds === 0 ? '不限时' : (seconds + ' 秒')),
      false, 0, '', 0);
    return result;
    } finally {
      // [SP-FIX-OP-MUTEX] 无论成功、失败还是抛错都要解锁
      BackgroundHost.releaseOp(tok);
    }
  }

  /**
   * 停止后台会话。
   * 先写标记让工作模块自己收尾（它会 api.stop() 并写 finished 状态），
   * 再兜底 force-stop 一次 —— 标记读不到或进程卡死时也能停干净。
   */
  async stop(): Promise<void> {
    // [SP-FIX-OP-MUTEX] 与 activate 共用一把锁：两边都会写 STOP_FILE / 等 1.2 秒，
    // 交错执行会让「停止标记」被对方的清理逻辑删掉，或让激活等来一个已被 kill 的会话。
    const tok: number = BackgroundHost.acquireOp();
    try {
    try {
      writeTextAtomic(this.stopPath(), '' + Date.now());
    } catch (e) {
    }
    // 给工作模块 1.2 秒读完标记并正常退出
    await sleep(1200);
    try {
      await Gateway.exec('aa force-stop ' + this.ownBundle(), 15000);
    } catch (e) {
    }
    removeQuietly(this.stopPath());
    // 「点了停止」这件事一定留痕：即使上面 force-stop 兜底失败，
    // 也能从历史里看出「是谁停的、什么时候停的」，而不是只剩一个空白状态。
    this.hist.record(EV_STOPPED, BY_USER, '用户点「停止」后台托管', false, 0, '', 0);
    } finally {
      BackgroundHost.releaseOp(tok);
    }
  }

  /** 透传安装器诊断：bm dump 的原始概览，用于判断「识别不到」的真因 */
  async diagnose(): Promise<string> {
    return this.installer.diagnose();
  }

  /** 读工作模块日志尾部，用于排查「命令发出去了但没起来」 */
  async workerLog(tailLines: number = 40): Promise<string> {
    const n: number = tailLines < 1 ? 1 : (tailLines > 200 ? 200 : tailLines);
    const r: ExecResult = await Gateway.exec('tail -n ' + n + ' ' + WORKER_LOG + ' 2>&1', 15000);
    if (r.code !== 0) {
      return '';
    }
    return r.out;
  }

  /** 清掉工作模块日志 */
  async clearWorkerLog(): Promise<void> {
    try {
      await Gateway.exec('rm -f ' + WORKER_LOG, 15000);
    } catch (e) {
    }
  }

  /**
   * 构造 detached 启动命令。
   *
   * 四个要素，缺一个就活不下来：
   *   nohup + setsid —— 脱离当前 hdc shell 会话，hdc 断开 / 会话回收都不会带走它；
   *   </dev/null &    —— 不占 stdin，shell 立刻返回；
   *   sleep 2         —— 留时间让本进程把回执收完、把 socket 关掉；
   *   aa force-stop   —— 杀掉自己，清掉旧进程（含旧网关、旧定时器）。
   *
   * 最后一行 `aa test` 才是真正的后台体：拉起 entry_test 里的无界面 worker。
   */
  /**
   * [SP-FIX-AASTART] 用正式模块的 Ability 拉起 worker（当前默认路径）。
   *
   * ── 为什么从 `aa test` 换成 `aa start` ─────────────────────────────
   * 旧路径把 worker 放在 entry@ohosTest（测试模块）里，只能用 `aa test` 拉起。
   * 而测试模块**不随 .app 分发**，于是只能运行时 `bm install` 侧载，
   * 侧载又撞上 profile 分发类型校验（app_gallery 只许应用市场安装 → 9568322），
   * 从市场装的版本永远激活不了后台。
   *
   * 新路径：worker 是正式 feature 模块 entry_worker，随应用市场安装，
   * 用 `aa start` 拉起它那个无窗口 UIAbility。
   *   · 不需要 uitest start-daemon（存活优先级改由 dataTransfer 长时任务提供）
   *   · 不需要 wait / pidof / uid 探测（那些都是为了让 uitest daemon 拿到 pid）
   *   · 不需要 bm install（模块已随包安装）
   * 命令因此短了一个数量级，出问题的环节也少了。
   *
   * 顺序仍然保留 GRACE：主界面先自己 terminateSelf 释放端口，再拉起 worker，
   * 否则新 worker 会和还没退干净的主应用抢同一个监听端口。
   */
  static launchCommand(bundle: string, seconds: number): string {
    // [SP-FIX-GRACE-REAL] 真机实测：主界面 Ability 终止时，sceneboard 会以
    // ClearSession 把整个包的进程清掉，连已经起来的 :worker 一起杀。
    // 所以 worker 必须在主界面**消失之后**才启动 —— 这里必须留延时。
    const GRACE: number = 3;
    // seconds 参数保留在签名里是为了不改调用方；正式模块用长时任务维持，
    // 不做「限时会话」，worker 侧固定读 0（不限时）。
    //
    // ── [SP-FIX-NO-SUICIDE] 这里绝不能 `aa force-stop` 主应用 ──────────
    // 旧实现是 `sleep 4; aa force-stop <bundle>; sleep 1; aa start ...`。
    // 但 activate() 就跑在主应用进程里，它要在调度后等待并确认 worker 起来了。
    // 两者时间线直接冲突：
    //     t=0     提交 detached 命令，立刻返回
    //     t=4     脚本 aa force-stop —— 把正在等待确认的主应用杀掉
    //     t=4     主应用的 this.online() 永远等不到
    //     t=5     脚本才真正 aa start
    // 结果：确认动作比真正的启动更早，判活必然失败；而且主应用被强杀，
    // 界面接收不到任何结论，用户看到「点了激活然后应用没了」。
    //
    // 现在主应用自己负责退出（activate() 返回后界面 terminateSelf），
    // 脚本只负责延时拉起 worker —— 这个延时是为了让主应用先释放端口。
    //
    // 退出码必须捕获：SP_SCHEDULED 只代表命令已下发，不代表 worker 起来了。
    const inner: string =
      'echo SP_CHILD_READY; ' + (GRACE > 0 ? ('sleep ' + GRACE + '; ') : '') +
      'aa start -b ' + bundle + ' -a ' + BUNDLED_ABILITY + ' -m ' + BUNDLED_MODULE + '; ' +
      'rc=$?; echo SP_AA_RC=' + '$rc; ' +
      'if [ $rc -eq 0 ]; then echo SP_STARTED; else echo SP_START_FAIL; fi; ' +
      'echo SP_COMMAND_FINISHED';
    return "/bin/nohup /bin/setsid /bin/sh -c '" + inner + "' </dev/null >" + WORKER_LOG +
      ' 2>&1 & echo SP_SCHEDULED';
  }

  /**
   * 旧的 `aa test` 启动实现（entry@ohosTest 测试模块）。
   *
   * [SP-FIX-AASTART] 保留但**不再默认调用**。留着的原因：
   *   · 万一真机上 `aa start` 拉起无窗口 UIAbility 有意外（比如系统拒绝
   *     给无窗口 Ability 长时任务），改一个常量就能退回旧路径，不用改代码逻辑；
   *   * 等新路径在真机上稳定跑过若干天，再删掉这段。
   * 切换方法：把 USE_BUNDLED_WORKER 改成 false。
   */
  static launchCommandLegacy(bundle: string, seconds: number): string {
    // ── 退出方式：自己退，不靠被杀 ────────────────────────────────────
    // 以前是 `sleep 2; aa force-stop <bundle>` —— 用强杀来结束自己，代价是：
    //   · 多任务里留下一个已死应用的空白卡片；
    //   · 端口只能等进程被系统回收才释放，和 worker 抢同一个端口。
    //
    // 现在分工是：
    //   t=0     外层立即回执，界面提示「即将退出」
    //   t≈1.2s  主界面自己调 terminateSelf()（正常销毁 UIAbility）
    //           进程随之退出 → 监听 socket 关闭 → 端口释放
    //   t=4s    兜底 aa force-stop（若主界面因故没退干净，这一步收尾；
    //           已经退了的话它就是空操作，不会留下额外痕迹）
    //   t=5s    aa test 拉起 worker，此时端口已经空出来了
    const GRACE: number = 0;
    // ── uitest 守护进程 ────────────────────────────────────────────
    // 这一步是从轻启身上实测挖出来的，也是「后台被系统收走」的关键。
    //
    // uitest start-daemon 是 /system/bin/uitest 提供的命令，注释就写
    // "start the test process"。它接受一个 token：
    //     <bundle>@<pid>@<uid>@<n>
    // 调用后系统会拉起一个独立进程：
    //     shell  44139  1  uitest start-daemon com.starpivot.hdctool.xs@43387@20020427@1
    // 注意 PPID=1 且属 shell uid —— 它不在应用的任务栈里，也不挂在 aa test 下面。
    // 有了它，worker 里的 Driver.create() 才能连上 apiCaller；
    // 没有它，Driver.create() 每次都卡满 5 秒然后抛 17000006 ipc connection is dead。
    //
    // 它依赖 worker 的 pid，所以顺序必须是：aa test 先跑起来 → 取 pid/uid → 再启 daemon。
    // 因此 aa test 必须后台化（&），否则 shell 会阻塞在它上面永远走不到后面那步。
    // 最后用 wait 收住，保证 setsid 会话不会提前散掉。
    const inner: string =
      'echo SP_CHILD_READY; ' + (GRACE > 0 ? ('sleep ' + GRACE + '; ') : '') +
      'aa force-stop ' + bundle + '; echo SP_OLD_STOPPED; ' +
      'sleep 1; ' +
      'aa test -b ' + bundle + ' -m ' + WORKER_MODULE +
      ' -s unittest ' + WORKER_RUNNER +
      ' -s mode ' + WORKER_MODE +
      // [DSH-FIX-P02] 记录 aa test 后台 PID 供 wait $AA 使用
      ' -s seconds ' + seconds + ' -w ' + WORKER_WAIT + ' >/dev/null 2>&1 & AA=$!; ' +
      // 等 aa test 自己走完 -w 那 8 秒。关键认知：uitest start-daemon 不是我们
      // 手动拉起来的，而是 aa test 在 -w 到期、命令收尾时自动接管的——
      // 轻启的命令里根本没有 uitest 这一行，它那个 daemon 是框架自己起的
      // （实测时间戳：aa test 01:25:43 启动，daemon 01:25:45 出现，正好 -w:3 到期）。
      // 而 -w 43200 会让 aa test 永远挂着，收尾永远不发生，daemon 也就永远不出现。
      // 之前手动 uitest start-daemon 能成功、自动却不行，就是因为压根没走到那一步。
      'wait $AA; ' +
      'echo SP_TEST_FINISHED; ' +
      // [DSH-FIX-P02] worker 声明了 process=":worker"，进程名为 <bundle>:worker
      // 兜底：万一框架没接管（不同版本行为可能不同），再手动补一次。
      'W=$(pidof ' + bundle + ':worker 2>/dev/null); [ -n "$W" ] || W=$(pidof ' + bundle + ' 2>/dev/null); ' +
      'U=$(ps -o uid -p $W 2>/dev/null | tail -1); ' +
      'if [ -n "$W" ] && [ -n "$U" ]; then ' +
      'if ps -ef 2>/dev/null | grep -q "uitest start-daemon ' + bundle + '"; then ' +
      'echo SP_UITEST_DAEMON_AUTO; ' +
      'else uitest start-daemon ' + bundle + '@$W@$U@1; echo SP_UITEST_DAEMON_MANUAL; fi; ' +
      'fi; ' +
      'echo SP_COMMAND_FINISHED';
    return "/bin/nohup /bin/setsid /bin/sh -c '" + inner + "' </dev/null >" + WORKER_LOG +
      ' 2>&1 & echo SP_SCHEDULED';
  }

  /** 当前该走哪条路径。真机验证通过后可以删掉旧路径，这个常量也就没用了 */
  static useBundled(): boolean {
    return USE_BUNDLED_WORKER;
  }

  private ownBundle(): string {
    try {
      const info: bundleManager.BundleInfo =
        bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      const n: string = info.name;
      return n !== undefined && n !== null && n.length > 0 ? n : 'com.starpivot.hdctool.xs';
    } catch (e) {
      return 'com.starpivot.hdctool.xs';
    }
  }
}

function clampSeconds(seconds: number): number {
  if (!Number.isFinite(seconds) || seconds <= 0) {
    return 0;
  }
  return Math.min(Math.floor(seconds), MAX_RUN_SECONDS);
}

function pickProgress(stage: string, percent: number, detail: string): InstallProgress {
  const p: InstallProgress = new InstallProgress();
  p.stage = stage;
  p.percent = percent;
  p.detail = detail;
  return p;
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => {
      resolve();
    }, ms);
  });
}
