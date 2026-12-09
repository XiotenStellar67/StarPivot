import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
// entry_worker 是独立模块，源码在 entry/src/main/ets 下，用相对路径跨模块引用。
// 这样 worker 与主应用共用同一份 ApiServer / Gateway / LocalHdc 实现，
// 修 bug 只需要改一处 —— 旧的 ohosTest 也是这么做的。
import { ApiServer } from '../../../../../entry/src/main/ets/common/ApiServer';
import { ExecResult } from '../../../../../entry/src/main/ets/common/Broker';
import { Gateway } from '../../../../../entry/src/main/ets/common/Gateway';
import { LocalHdc } from '../../../../../entry/src/main/ets/common/LocalHdc';
import { HotspotKeepAlive, HotspotStats } from '../../../../../entry/src/main/ets/common/HotspotKeepAlive';
import {
  BackgroundStatus, HEARTBEAT_MS, MAX_RUN_SECONDS, STATUS_FILE, STOP_FILE, writeTextAtomic,
  ApiConfig, API_CONFIG_FILE
} from '../../../../../entry/src/main/ets/common/BackgroundSpec';

/**
 * WorkerCore —— 真正在后台干活的进程体（正式模块版）。
 *
 * ── 与旧版（entry@ohosTest 里的 HeadlessWorker）的区别 ──────────────
 * 旧版跑在测试模块里，由 `aa test -s mode worker` 拉起，并且：
 *   · 靠 `delegator.getAppContext()` 拿 Context；
 *   · 靠 `Driver.create()` 拉起 uitest 守护进程获得更高的存活优先级。
 * 这两点让 worker 必须留在测试模块里，而**测试模块不能随 .app 分发** ——
 * 于是只能运行时 `bm install` 侧载，而侧载又撞上 profile 的分发类型校验
 * （app_gallery 只允许应用市场安装 → 9568322），从市场装的版本永远装不上。
 *
 * 现在改为正式 feature 模块：
 *   · Context 由 `WorkerAbility.onCreate` 传入（`this.context`）；
 *   · 存活优先级改用系统正式机制：Ability 自己申请 dataTransfer 长时任务；
 *   · 入口从 `aa test` 换成 `aa start`（shell 可拉起任意非导出 UIAbility），
 *     与测试框架彻底解耦。
 *
 * ── 它做的三件事（与旧版一致）──────────────────────────────────────
 *   1. 读主模块写好的共享配置（端口 / 令牌 / shell 开关），把 HTTP 网关
 *      在后台重新监听起来 —— 界面被系统回收后接口仍然可用，这是本功能的核心价值；
 *   2. 每 2 秒写一次心跳（STATUS_FILE），主模块靠它判断在线；
 *   3. 轮询停止标记（STOP_FILE），读到就收尾退出。
 */

const PREFS = 'starpivot';
const TAG = 'StarPivotWorker';

/** 停止标记的轮询间隔：比心跳快一点，用户点「停止」不会等太久 */
const STOP_POLL_MS: number = 500;

export class WorkerRunResult {
  ok: boolean = false;
  status: BackgroundStatus = new BackgroundStatus();
}

/** 对外唯一的入口：由 WorkerAbility 传入自己的 Context 调用 */
export class WorkerCore {
  private inner: HeadlessWorker | null = null;

  constructor(ctx: common.Context) {
    // seconds = 0 表示不限时：正式模块由长时任务维持，不需要「限时会话」那套。
    // 保持 0 也是为了与旧版状态文件里 expiresAt=0 的语义一致，避免主模块误判到期。
    this.inner = new HeadlessWorker(ctx, 0);
  }

  /** 启动后台会话。不 await：HTTP 服务是长期驻留的，await 会把 Ability 卡在 onCreate */
  start(): void {
    const w: HeadlessWorker | null = this.inner;
    if (w === null) {
      return;
    }
    w.run().then((st: BackgroundStatus) => {
      console.info('[' + TAG + '] 会话结束：' + JSON.stringify(st));
    }).catch((e: BusinessError) => {
      console.error('[' + TAG + '] 会话异常退出：' + e.message);
    });
  }

  /** 请求停止（写停止标记，由 run() 的轮询自己收尾） */
  stop(): void {
    const w: HeadlessWorker | null = this.inner;
    if (w === null) {
      return;
    }
    try {
      w.requestStop();
    } catch (e) {
    }
  }
}

class HeadlessWorker {
  private ctx: common.Context;
  private status: BackgroundStatus = new BackgroundStatus();
  private api: ApiServer = new ApiServer();
  private heartbeatTimer: number = -1;
  private storageFailed: boolean = false;
  private runSeconds: number = 0;
  /** 热点保活是否已挂上（serveGateway 返回后起，shutdown 里停） */
  private hotspotStarted: boolean = false;
  /**
   * 开关的落点。默认 true：老版本写的配置文件里没有 hotspotKeep 字段，
   * 读不到就等于没关 —— 这个功能关着的代价是热点静默断连，宁可默认开。
   */
  private hotspotEnabled: boolean = true;

  constructor(ctx: common.Context, runSeconds: number) {
    this.ctx = ctx;
    this.runSeconds = runSeconds;
    this.status.startedAt = Date.now();
    this.status.expiresAt = runSeconds === 0 ? 0 : this.status.startedAt + runSeconds * 1000;
    this.status.state = 'idle';
    this.status.message = '正在初始化后台会话';
  }

  private dir(): string {
    return this.ctx.filesDir;
  }

  private statusPath(): string {
    return this.dir() + '/' + STATUS_FILE;
  }

  private stopPath(): string {
    return this.dir() + '/' + STOP_FILE;
  }

  async run(): Promise<BackgroundStatus> {
    this.status.running = true;
    console.info('[' + TAG + '] start seconds=' + this.runSeconds);
    try {
      // 上一次的停止标记必须先清掉，否则这一轮刚起来就会自己退
      this.clearStop();

      // 心跳先起来：哪怕后面托管网关失败，主模块也能看到「活着但在报错」
      // [SP-FIX-NO-UITEST] 这里原本有 6 次 Driver.create() 重试（合计约 12 秒），
      // 目的是拉起 uitest start-daemon 把进程挂进「调试会话」以躲过系统冻结。
      // 现在改由 WorkerAbility 申请 dataTransfer 长时任务达成同一目标 ——
      // 那是系统正式机制，不需要借用测试框架，也不受 testRunner 限制。
      // 顺带省掉启动时最长 12 秒的等待。
      this.heartbeatTimer = setInterval(() => {
        try {
          this.saveStatus();
        } catch (e) {
          this.storageFailed = true;
          this.reportError(e as BusinessError, '心跳写入失败');
        }
      }, HEARTBEAT_MS);
      this.saveStatus();

      await this.serveGateway();

      // ── 热点保活：serveGateway() 返回后启动 ──────────────────────────
      // 放在这个位置而不是 serveGateway 内部，是因为后者有多条 early return
      // （读不到配置 / 接口开关没开 / 令牌不足 / 端口非法 / 端口被占）——
      // 这些情况下网关不干活，可热点更不该断，保活必须照跑。
      // 保活只依赖 Gateway.exec 的 shell 通道，不依赖 listener 是否绑上，
      // 所以在这里挂一次就覆盖了全部路径。
      this.startHotspot(this.hotspotEnabled);

      // 主循环：只做三件事 —— 看停止标记、看是否到期、刷新计数
      while (!this.isExpired() && !this.storageFailed) {
        if (this.stopRequested()) {
          this.status.state = 'finished';
          this.status.message = '收到停止标记，后台会话已结束';
          break;
        }
        if (this.api.isRunning) {
          this.status.servedCount = this.api.served;
        }
        await sleep(STOP_POLL_MS);
      }
      if (!this.storageFailed && this.status.state !== 'error' && this.status.state !== 'finished') {
        this.status.state = 'finished';
        this.status.message = '本次限时后台会话已结束';
      }
    } catch (e) {
      this.reportError(e as BusinessError, '后台会话异常');
    } finally {
      // [SP-FIX-WORKER-STOP-AWAIT] 必须 await：让 api.stop() 的 close() 真正完成，
      // 端口释放后再让 run() 返回，否则主界面抢 18790 必失败。
      await this.shutdown();
    }
    return this.status;
  }

  /**
   * 按主模块保存的偏好托管网关。
   * apiOn 关着就只心跳不监听 —— 不能因为用户装了这个功能就偷偷开一个 shell 服务。
   */
  /** 统一日志：console.info + 追加到 status.message，两处都留痕 */
  private logLine(msg: string): void {
    console.info('[' + TAG + '] ' + msg);
  }

  private async serveGateway(): Promise<void> {
    let on: boolean = false;
    let port: number = 18790;
    let token: string = '';
    let shell: boolean = false;
    let listenAll: boolean = false;
    let hotspot: boolean = true;
    let got: boolean = false;

    // ── 先读 base 级共享配置文件 ──────────────────────────────────────
    // preferences 是按模块隔离的（主模块写在 haps/entry/preferences/），
    // worker 在 entry_test 模块里用自己的 context 去读，拿到的是另一个目录，
    // 于是 token / port 全是空 —— 之前状态文件里那句
    // "读不到网关配置，仅维持心跳" 就是这么来的。
    // files 目录是 base 级共享，主模块和 worker 都看得见同一份。
    // 主模块可能在两处落盘：base 级 files/ 和模块级 haps/entry/files/。
    // 同 bundle 同 UID，两条路径 worker 都读得到。
    const cfgPaths: string[] = [
      this.ctx.filesDir + '/' + API_CONFIG_FILE,
      '/data/app/el2/100/base/com.starpivot.hdctool.xs/haps/entry/files/' + API_CONFIG_FILE
    ];
    let raw: string = '';
    for (const p of cfgPaths) {
      try {
        const t: string = fs.readTextSync(p);
        if (t.length > 0) {
          raw = t;
          this.logLine('读到了共享配置：' + p);
          break;
        }
      } catch (e) {
      }
    }
    try {
      if (raw.length > 0) {
        const cfg: ApiConfig = JSON.parse(raw) as ApiConfig;
        on = cfg.apiOn === true;
        port = typeof cfg.apiPort === 'number' ? cfg.apiPort : 18790;
        token = typeof cfg.token === 'string' ? cfg.token : '';
        shell = cfg.apiShell === true;
        listenAll = cfg.listenAll === true;
        // 热点保活默认开：字段缺失（老版本写的配置文件）也按开处理
        hotspot = cfg.hotspotKeep !== false;
        got = true;
        this.logLine('网关配置来自共享文件：on=' + on + ' port=' + port
          + ' tokenLen=' + token.length + ' shell=' + shell + ' listenAll=' + listenAll);
      }
    } catch (e) {
      this.logLine('共享配置读取失败：' + (e as Error).message);
    }

    // 其次才退回 preferences（同模块内自测时会命中这一路）
    if (!got) {
      try {
        const store: preferences.Preferences = await preferences.getPreferences(this.ctx, PREFS);
        on = store.getSync('apiOn', false) as boolean;
        port = store.getSync('apiPort', 18790) as number;
        token = store.getSync('token', '') as string;
        shell = store.getSync('apiShell', false) as boolean;
        listenAll = store.getSync('listenAll', false) as boolean;
        hotspot = store.getSync('hotspotKeep', true) as boolean;
        got = on || token.length > 0;
        this.logLine('网关配置来自 preferences：on=' + on + ' tokenLen=' + token.length);
      } catch (e) {
        this.logLine('preferences 也不可读：' + (e as Error).message);
      }
    }

    // ── 兜底：跨模块取 entry 的 context 读它自己的 preferences ──────────
    // preferences 按模块隔离，但同 bundle 内可以 createModuleContext('entry')
    // 拿到主模块的 context，用它 getPreferences('starpivot') 读到的才是
    // 主界面真正写进去的那一份。这条路不依赖主模块有没有写文件。
    if (!got) {
      try {
        const entryCtx: common.Context = this.ctx.createModuleContext('entry');
        const store2: preferences.Preferences =
          await preferences.getPreferences(entryCtx, PREFS);
        on = store2.getSync('apiOn', false) as boolean;
        port = store2.getSync('apiPort', 18790) as number;
        token = store2.getSync('token', '') as string;
        shell = store2.getSync('apiShell', false) as boolean;
        listenAll = store2.getSync('listenAll', false) as boolean;
        hotspot = store2.getSync('hotspotKeep', true) as boolean;
        got = on || token.length > 0;
        this.logLine('网关配置来自 entry 模块 preferences：on=' + on + ' port=' + port
          + ' tokenLen=' + token.length + ' shell=' + shell + ' listenAll=' + listenAll);
      } catch (e) {
        this.logLine('entry 模块 context 读取失败：' + (e as Error).message);
      }
    }

    // 开关在这里落位：必须在下面所有 early return 之前。
    // 那几条 return（配置读不到 / 接口开关没开 / 令牌不足 / 端口非法）都是
    // 「网关不干活」的状态，而热点保活恰恰在这些状态下最该跑 —— 所以提前把
    // 值记到成员上，由 run() 在 serveGateway() 返回后统一 startHotspot()。
    this.hotspotEnabled = hotspot;

    if (!got) {
      this.status.state = 'waiting';
      this.status.message = '读不到网关配置（共享文件 / 本模块 preferences / entry 模块 preferences 全为空），仅维持心跳';
      this.saveStatus();
      return;
    }

    if (!on) {
      this.status.state = 'waiting';
      this.status.message = '接口开关未打开，本次只在后台维持心跳';
      this.saveStatus();
      return;
    }
    if (token.length < 12) {
      this.status.state = 'waiting';
      this.status.message = '本机令牌尚未生成，先打开一次主界面再激活';
      this.saveStatus();
      return;
    }
    if (port <= 0 || port > 65535) {
      this.status.state = 'error';
      this.status.errorCode = 'BAD_PORT';
      this.status.message = '端口非法：' + port;
      this.saveStatus();
      return;
    }

    // 开关在这里落位：上面每个 early return 之前都已经读到 hotspot 了，
    // 但那些路径不会走到下面这段，所以要在分叉前把值记到成员上，
    // 由 run() 在 serveGateway() 返回后统一调用 startHotspot()。
    this.hotspotEnabled = hotspot;

    // [DSH-FIX-P03] 传入 entry 主模块上下文，避免跨模块 preferences 隔离导致密钥/connMode/PIN 丢失
    let gwCtx: common.Context = this.ctx;
    try {
      gwCtx = this.ctx.createModuleContext('entry');
    } catch (e) {
    }
    LocalHdc.workerMode = true;
    Gateway.init(gwCtx);
    this.api.setContext(gwCtx);
    this.api.setShell(shell);
    this.api.setListenAll(listenAll);
    this.api.setLogger((msg: string) => {
      console.info('[' + TAG + '] ' + msg);
    });

    try {
      await this.api.start(port, token, listenAll);
    } catch (e) {
      const err = e as BusinessError;
      this.status.state = 'error';
      this.status.errorCode = String(err.code);
      // 端口被占多半是主界面还开着同一个网关：说清楚，别让人以为功能坏了
      this.status.message = '网关监听 ' + port + ' 失败（' + err.message +
        '）；若主界面仍在前台并已开启接口，这属于正常现象';
      this.saveStatus();
      return;
    }
    this.status.port = port;
    this.status.serving = true;
    this.status.state = 'serving';
    this.status.message = '后台托管网关 ' + this.api.getListenAddress() + ':' + port;
    this.saveStatus();
  }

  /**
   * 挂上热点保活。
   *
   * 为什么在 worker 而不是主进程：主界面被从多任务划掉后，只有 entry_test 里的
   * 这个无界面进程还活着。保活放在主进程等于没放 —— 界面一没，热点照样断，
   * 卓易通经 172.17.11.1 的网桥连接跟着一起断。
   *
   * executor 注入 Gateway.exec：媒体/网络类命令都走 uid=2000 的 hdcd 通道，
   * worker 自己没有 ability 上下文，这是它唯一能执行的 shell。
   */
  private startHotspot(enabled: boolean): void {
    if (!enabled) {
      this.logLine('热点保活开关关闭，跳过');
      this.status.hotspotOn = false;
      return;
    }
    try {
      // [SP-FIX-KA-ISOLATE] 保活 ping 加 inFlight 检查：有 API 请求在用 hdcd 通道时跳过本轮。
      // 热点保活和正常请求共用同一条串行 hdcd 会话，若 ping 与大输出命令（如 bm dump -a -l）
      // 交错，busy=true 会让保活静默停摆，甚至把会话状态弄脏。45 秒一轮，跳一轮不影响保活。
      HotspotKeepAlive.setExecutor((cmd: string, timeout: number, endMark: string) => {
        if (this.api.inFlight > 0) {
          this.logLine('有 API 请求在途（inFlight=' + this.api.inFlight + '），跳过本轮热点保活 ping');
          return Promise.resolve('');
        }
        return this.shellExec(cmd, timeout, endMark);
      });
      HotspotKeepAlive.start();
      this.hotspotStarted = true;
      this.status.hotspotOn = true;
      this.logLine('热点保活已启动，间隔 ' + (new HotspotStats()).intervalMs + 'ms，目标 172.17.11.2/.3');
    } catch (e) {
      // 保活失败不能拖垮 worker：网关服务比保活重要
      this.hotspotStarted = false;
      this.status.hotspotOn = false;
      this.logLine('热点保活启动失败：' + (e as Error).message);
    }
  }

  /** 把一条命令交给 Gateway.exec，返回 stdout+stderr 合并文本；异常一律转成空串 */
  private async shellExec(cmd: string, timeout: number, endMark: string): Promise<string> {
    try {
      const r: ExecResult = await Gateway.exec(cmd, timeout, endMark);
      const out: string = r.out !== undefined && r.out !== null ? r.out : '';
      const err: string = r.err !== undefined && r.err !== null ? r.err : '';
      return out + err;
    } catch (e) {
      return '';
    }
  }

  /**
   * [SP-FIX-WORKER-STOP-AWAIT] 必须 async + await stop()。
   *
   * 旧实现 `this.api.stop();` 是裸调用：close() 返回的 Promise 没人等，
   * run() 立刻 return 让 TestRunner 收工，进程在 close() 完成前就可能被回收，
   * 端口没真正释放 → 主界面切前台网关时必然 EADDRINUSE，然后触发一串重试。
   */
  private async shutdown(): Promise<void> {
    // 保活先停：它还在往 hdcd 发命令，通道关掉后再发只会制造噪声
    if (this.hotspotStarted) {
      try {
        HotspotKeepAlive.stop();
      } catch (e) {
      }
      this.hotspotStarted = false;
    }
    this.status.hotspotOn = false;
    try {
      if (this.api.isRunning) {
        this.status.servedCount = this.api.served;
        await this.api.stop();
      }
    } catch (e) {
      console.warn('[' + TAG + '] api.stop 失败：' + (e as Error).message);
    }
    this.status.serving = false;
    this.status.running = false;
    if (this.heartbeatTimer !== -1) {
      clearInterval(this.heartbeatTimer);
      this.heartbeatTimer = -1;
    }
    try {
      // 退出前再写一次：把 running=false 落盘，主模块立刻就能看到离线
      this.saveStatus();
    } catch (e) {
    }
    this.clearStop();
    console.info('[' + TAG + '] exit state=' + this.status.state);
  }

  private isExpired(): boolean {
    return this.status.expiresAt > 0 && Date.now() >= this.status.expiresAt;
  }

  /**
   * 外部请求停止：写停止标记。
   * run() 的主循环每 500ms 读一次（STOP_POLL_MS），读到就会自己收尾退出 ——
   * 所以这里是「请求」而不是「强杀」，不打断正在处理的请求。
   */
  requestStop(): void {
    try {
      writeTextAtomic(this.stopPath(), '' + Date.now());
    } catch (e) {
    }
  }

  private stopRequested(): boolean {
    try {
      return fs.accessSync(this.stopPath());
    } catch (e) {
      return false;
    }
  }

  private clearStop(): void {
    try {
      if (fs.accessSync(this.stopPath())) {
        fs.unlinkSync(this.stopPath());
      }
    } catch (e) {
    }
  }

  private saveStatus(): void {
    this.status.heartbeatAt = Date.now();
    this.status.channel = Gateway.active;
    // 保活统计每次落盘都刷新：主界面靠这几个字段显示「已保活 N 次 · 最后 172.17.11.2」
    try {
      const hs: HotspotStats = HotspotKeepAlive.stats();
      this.status.hotspotOn = hs.running;
      this.status.hotspotRounds = hs.rounds;
      this.status.hotspotOk = hs.okRounds;
      this.status.hotspotLastAt = hs.lastAt;
      this.status.hotspotPeer = hs.lastPeer;
    } catch (e) {
    }
    writeTextAtomic(this.statusPath(), JSON.stringify(this.status));
  }

  private reportError(error: BusinessError, message: string): void {
    this.status.errorCode = String(error.code);
    this.status.state = 'error';
    this.status.message = message + '：' + error.message;
    console.error('[' + TAG + '] code=' + this.status.errorCode + ' ' + error.message);
    try {
      this.saveStatus();
    } catch (e) {
    }
  }
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => {
      resolve();
    }, ms);
  });
}

/** 供 runner 判断一次会话是否算正常结束 */
export function succeeded(st: BackgroundStatus): boolean {
  return st.state === 'serving' || st.state === 'waiting' || st.state === 'finished';
}
