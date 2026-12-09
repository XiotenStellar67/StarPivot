import { common, bundleManager } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { socket } from '@kit.NetworkKit';
import { ExecResult } from './Broker';
import { Gateway } from './Gateway';
import { InstallProgress, WorkerInstaller, WorkerManifest } from './WorkerInstaller';
import {
  BackgroundStatus, Liveness, LOAD_BROKEN, LOAD_MISSING, LOAD_OK, LOAD_OVERSIZE, LOAD_UNREADABLE,
  BUNDLED_ABILITY, BUNDLED_MODULE, LIVE_BROKEN, LIVE_EXPIRED, LIVE_FRESH,
  LIVE_FROZEN, LIVE_HEARTBEAT_STALE, USE_BUNDLED_WORKER,
  MAX_RUN_SECONDS, PROBE_MIN_GAP_MS, PROBE_TIMEOUT_MS, PROBE_TOTAL_MS, ProbeSnapshot, STATUS_FILE, STATUS_MAX_BYTES, STOP_FILE, StatusLoad,
  WORKER_MODE, WORKER_MODULE, WORKER_RUNNER, isOnline, judgeLiveness, parseStatusRaw, removeQuietly,
  shouldProbe, writeTextAtomic
} from './BackgroundSpec';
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
    // [SP-FIX-ISINSTALLED] 同上：版本不符时要允许用内嵌 worker 覆盖重装，
    // 否则升级主包后 worker 永远是旧的。
    result.installed = await this.installer.ensure(onProgress, true);

    // 清掉上一次的停止标记，否则新会话刚起来就自己退了
    removeQuietly(this.stopPath());

    onProgress(pickProgress('launch', 96, '调度后台会话'));
    const cmd: string = BackgroundHost.launchCommand(this.ownBundle(), clampSeconds(seconds));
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
    if (!result.scheduled) {
      // 回执没回来 ≠ 调度失败。命令是 `& echo SP_SCHEDULED` 发出去的，
      // 通道若在回执到达前被切断（旧版 force-stop 只有 2 秒，正是这种情况），
      // 调度其实已经发生。用「worker 是否在写心跳」复核一次再决定成败。
      await sleep(4000);
      const alive: boolean = this.online();
      if (!alive) {
        throw new Error('后台调度命令未回执，且模块没有起来：'
          + (r.err.length > 0 ? r.err : result.echo.slice(-200)));
      }
      result.scheduled = true;
    }
    onProgress(pickProgress('done', 100, '已调度，界面即将关闭'));
    // 用户动作单独记：by=BY_USER 且 inferred=false —— 这是当事人自报，不是推断
    this.hist.record(EV_ACTIVATED, BY_USER,
      '用户点「激活后台」' + (result.installed ? '（含安装工作模块）' : '（模块已就绪，直接调度）')
        + '，会话 ' + (seconds === 0 ? '不限时' : (seconds + ' 秒')),
      false, 0, '', 0);
    return result;
  }

  /**
   * 停止后台会话。
   * 先写标记让工作模块自己收尾（它会 api.stop() 并写 finished 状态），
   * 再兜底 force-stop 一次 —— 标记读不到或进程卡死时也能停干净。
   */
  async stop(): Promise<void> {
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
    const GRACE: number = 4;
    // seconds 参数保留在签名里是为了不改调用方；正式模块用长时任务维持，
    // 不做「限时会话」，worker 侧固定读 0（不限时）。
    const inner: string =
      'echo SP_CHILD_READY; sleep ' + GRACE + '; ' +
      'aa force-stop ' + bundle + '; echo SP_OLD_STOPPED; ' +
      'sleep 1; ' +
      'aa start -b ' + bundle + ' -a ' + BUNDLED_ABILITY + ' -m ' + BUNDLED_MODULE + '; ' +
      'echo SP_STARTED; ' +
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
    const GRACE: number = 4;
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
      'echo SP_CHILD_READY; sleep ' + GRACE + '; ' +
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
