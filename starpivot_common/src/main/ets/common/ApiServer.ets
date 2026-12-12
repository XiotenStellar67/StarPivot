import { socket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { display } from '@kit.ArkUI';
import { bundleManager, common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { ExecResult, HealthInfo, ProcessItem } from './Broker';
import { Gateway } from './Gateway';
// 令牌强度判据与共享库其它契约同源，避免 ApiServer 自己写一套
import { isStrongToken, TOKEN_WEAK_MSG } from './BackgroundSpec';
// [SP-AUTH] 调用授权：令牌回答「知道口令吗」，授权回答「你是谁、能干什么」
import { Notifier } from './Notifier';
import { FormRefresh } from './FormRefresh';
import { AuthStore, AuditItem, Grant, JudgeResult, PendingReq, CapMeta, capOfPath, capMeta,
  callerKey, callerLabel, allCaps, classifiedCount } from './AuthGrants';

/**
 * 星zuku 本地 API 网关。
 * 三方应用 POST 到 http://127.0.0.1:<port>/v1/xxx，
 * 头部 X-StarPivot-Token 必须与 App 内展示的令牌一致。
 */

interface ReqBody {  cmd?: string;
  path?: string;
  content?: string;
  bundle?: string;
  key?: string;
  pid?: number;
  x?: number;
  y?: number;
  x1?: number;
  y1?: number;
  x2?: number;
  y2?: number;
  duration?: number;
  width?: number;
  height?: number;
  text?: string;
  replace?: boolean;
  count?: number;
  type?: string;
  domain?: string;
  name?: string;
  mode?: string;
  delay?: number;
  gap?: number;
  off?: boolean;
  id?: string;
  url?: string;
  /** [DSH-UNLOCK-PIN] 解锁 PIN，可不传（回落本机保存值） */
  pin?: string;
}

/**
 * [SP-FIX-SRV-CLOSE] TCPSocketServer.close() 在 API 20+ 才出现，
 * 而工程的 compatibleSdkVersion 是 12，直接写 old.close() 会编译不过。
 * 这里用结构类型取它：运行时存在就调用，不存在就走 catch，两条路都不崩。
 */
interface SrvClosable {
  close?: () => Promise<void>;
}

/** [SP-FIX-START-LOCK] 避免额外 import BusinessError，按结构取 code/message */
interface ErrLike {
  code?: number;
  message?: string;
}

export class ApiServer {
  /** 单例：供 QueueBridge 等本地模块复用同一套路由逻辑 */
  private static inst: ApiServer | null = null;

  static get(): ApiServer {
    if (ApiServer.inst === null) {
      ApiServer.inst = new ApiServer();
    }
    return ApiServer.inst;
  }

  /** 本地路由入口，不经过 TCP */
  async routeLocal(method: string, path: string, body: string): Promise<string> {
    return await this.route(method, path, body, this.token);
  }

  private srv: socket.TCPSocketServer | null = null;
  private token: string = '';
  private port: number = 0;
  private readonly textEncoder: util.TextEncoder = new util.TextEncoder();
  private logger: (msg: string) => void = (msg: string) => {
  };
  /** 请求串行队列，保证同一时刻只跑一条命令 */
  private queue: Promise<void> = Promise.resolve();
  /** [SP-FIX-BOUNDED-QUEUE] 排队 + 在途请求计数，防止雪崩堆积 */
  private pending: number = 0;
  isRunning: boolean = false;
  /**
   * [SP-FIX-START-LOCK] 用 Promise 串行锁替代 boolean 重入闸。
   *
   * 旧实现 `if (this.starting) { return; }` 是**静默假成功**：并发进来的第二个调用
   * 直接 return，调用方以为网关起来了（于是把 apiOn 置 true），实际根本没监听。
   * 现在复用在途任务，调用方拿到的是真实的成功/失败结果。
   */
  private startingTask: Promise<void> | null = null;
  private closingTask: Promise<void> | null = null;
  /** 最近一次启动失败的端口与时刻，用于冷却期拦截连环重试 */
  private lastFailPort: number = 0;
  private lastFailAt: number = 0;
  private lastFailMsg: string = '';
  /** 本进程刚刚关闭过的端口与时刻：据此判断 EADDRINUSE 是「自己还没放干净」还是「被别人占着」 */
  private lastStoppedPort: number = 0;
  private lastStoppedAt: number = 0;
  /**
   * [SP-FIX-STOP-EPOCH] 停止代际。
   * startInternal() 在 listen() 重试循环里时 this.srv 还是 null，此时并发 stop() 会直接
   * `if (old === null) return` 放过去 —— 结果 stop() 说"停了"，startInternal 随后绑上端口，
   * 进程里留了个孤儿监听（退出/交接后台时抢占 18790）。
   * 用单调递增的 epoch：stop() 一进来就 ++，startInternal 记下自己开工时的值，
   * 绑成功后校验，不一致就立刻 close 并抛错。
   */
  private stopEpoch: number = 0;
  /** 已服务的请求数（含失败），后台页与心跳用它报「这次会话干了多少活」 */
  served: number = 0;
  /** [SP-FIX-DT-PROGRESS] 累计传输字节（请求体 + 响应体）。
   *  dataTransfer 长时任务要求 10 分钟内至少更新一次进度，
   *  这个值就是「真实传输了多少」的依据，不靠时间推算。 */
  transferredBytes: number = 0;
  /** [SP-FIX-KA-ISOLATE] 当前在途（已进入队列开始执行）的请求数，供热点保活判断能否安全 ping */
  inFlight: number = 0;
  /** /v1/shell 开关，默认关：这条端点等于把 shell 借给任何拿到令牌的本机应用 */
  private shellOn: boolean = false;
  /** 监听地址开关，默认关（仅 127.0.0.1）；打开后监听 0.0.0.0 供容器/局域网访问 */
  private listenAll: boolean = false;
  private ctx: common.Context | null = null;
  private keepAliveMode: string = '';
  /**
   * [SP-FIX-HANDOVER] 跨进程接管端口的模式。
   *
   * 主界面把 18790 让给后台 worker 时，内核侧的释放与 worker 的 listen 之间
   * 有几十到几百毫秒的抖动，而且 worker 是新进程 → hadOwnSrv 恒为 false →
   * 原来的 maxInUseRetries=0 让它在第一次 EADDRINUSE 就放弃。
   * 打开这个标志后给它几次短重试，专门吞掉交接抖动。
   */
  private handover: boolean = false;

  setHandover(on: boolean): void {
    this.handover = on;
  }

  setContext(ctx: common.Context): void {
    this.ctx = ctx;
    // [SP-AUTH] 授权表在拿到上下文后才可读（preferences 需要 Context）。
    // 失败不抛：读不出按「全部需批准」处理，比「默认放行」安全。
    AuthStore.get().init(ctx).catch(() => {
    });
  }

  setShell(on: boolean): void {
    this.shellOn = on;
  }

  setListenAll(on: boolean): void {
    this.listenAll = on;
  }

  isListenAll(): boolean {
    return this.listenAll;
  }

  getListenAddress(): string {
    return this.listenAll ? '0.0.0.0' : '127.0.0.1';
  }

  /** 后台保活当前生效的长时任务类型，没开就是空串；只用于 /v1/ping 回报状态 */
  setKeepAlive(mode: string): void {
    this.keepAliveMode = mode;
  }

  isShellOn(): boolean {
    return this.shellOn;
  }

  setLogger(fn: (msg: string) => void): void {
    this.logger = fn;
  }

  getPort(): number {
    return this.port;
  }

  getToken(): string {
    return this.token;
  }

  /** 对外报的版本号也从包信息读，别在协议里写死 1.2.0 */
  private ver(): string {
    try {
      return bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).versionName;
    } catch (e) {
      return '1.2.7.33';
    }
  }

  async start(port: number, token: string, listenAll?: boolean): Promise<void> {
    // [SP-FIX-TOKEN] fail-closed：弱令牌绝不允许对外监听。
    //
    // 这里是整个网关唯一必须经过的启动闸门（前台 start 与 worker start 都走它），
    // 所以把强度校验放在这里，等于给「任何路径拿到的任何令牌」都过一遍筛子：
    //   · 空令牌 / 短令牌 / 历史硬编码兜底值 → 直接抛错，socket 根本不 bind；
    //   · listenAll(0.0.0.0) 因此天然要求强令牌 —— 不需要再单独判一次，
    //     少一个判据就少一处会漂移的地方。
    // 历史上这条路径是「先 bind 再逐请求比对」，一旦令牌是公开常量，
    // 等于零鉴权。
    if (!isStrongToken(token)) {
      this.logger('拒绝启动：' + TOKEN_WEAK_MSG + '（len=' + token.length + '）');
      throw new Error(TOKEN_WEAK_MSG);
    }
    // [SP-FIX-EPOCH-V2] 入口即采代际。
    // 若在等待在途任务期间外部调了 stop()，本次调用必须一并中止 ——
    // 旧实现 catch 吞掉「已中止」后继续发起新 startInternal，等于把刚停掉的网关复活。
    const callEpoch: number = this.stopEpoch;
    if (this.isRunning && this.port === port && this.token === token
      && (listenAll === undefined || this.listenAll === listenAll)) {
      return;
    }
    // [SP-FIX-EPOCH-V2] while 而非 if：3 路以上并发也能全部排队
    while (this.startingTask !== null) {
      this.logger('网关正在启动中，等待在途任务完成');
      try {
        await this.startingTask;
      } catch (e) {
        // 在途任务失败不影响我们自己的尝试，但**必须**复查代际
      }
      if (this.stopEpoch !== callEpoch) {
        throw new Error('网关启动过程中收到停止请求，已中止');
      }
      if (this.isRunning && this.port === port && this.token === token
        && (listenAll === undefined || this.listenAll === listenAll)) {
        return;
      }
      if (this.isRunning) {
        this.logger('在途启动任务的参数与本次不同，重新启动');
      }
    }
    if (this.lastFailPort === port && Date.now() - this.lastFailAt < 4000) {
      throw new Error('端口 ' + port + ' 刚刚启动失败，4 秒内不重复尝试'
        + '（' + this.lastFailMsg + '）');
    }
    const task: Promise<void> = this.startInternal(port, token, listenAll, callEpoch);
    this.startingTask = task;
    try {
      await task;
    } finally {
      if (this.startingTask === task) {
        this.startingTask = null;
      }
    }
  }

  /**
   * [SP-FIX-EPOCH-V2] myEpoch 由调用方传入（入口即采），不再在这里 `await stop()` 之后取。
   *
   * 旧实现的致命顺序：
   *   hadOwnSrv = ...        ← 算早了，closingTask 在途时 srv 已 null 且 lastStoppedAt 未更新
   *   await this.stop();     ← 这期间可能又来一次 stop()
   *   myEpoch = stopEpoch;   ← 采晚了，把那次 stop() 的信号吞掉
   * 现在：先 closeServer()（不递增代际、不反向等 startingTask，杜绝环等），
   * 再判代际，最后才算 hadOwnSrv。
   */
  private async startInternal(port: number, token: string,
                              listenAll: boolean | undefined, myEpoch: number): Promise<void> {
    if (listenAll !== undefined) {
      this.listenAll = listenAll;
    } else if (this.ctx !== null) {
      try {
        const store = preferences.getPreferencesSync(this.ctx, { name: 'starpivot' });
        this.listenAll = store.getSync('listenAll', this.listenAll) as boolean;
      } catch (e) {
      }
    }
    const bindAddr: string = this.listenAll ? '0.0.0.0' : '127.0.0.1';
    const hadLiveSamePort: boolean = this.srv !== null && this.port === port;
    await this.closeServer();
    if (this.stopEpoch !== myEpoch) {
      throw new Error('网关启动过程中收到停止请求，已中止');
    }
    // [SP-FIX-EPOCH-V2] hadOwnSrv 必须在 closeServer() 完成之后算：
    // 此时 lastStoppedAt 已经刷新，能正确识别「本进程刚放掉的端口」。
    const hadOwnSrv: boolean = hadLiveSamePort
      || (this.lastStoppedPort === port && Date.now() - this.lastStoppedAt < 2000);

    let boundSrv: socket.TCPSocketServer | null = null;
    let lastErrMsg: string = '未知原因';
    const maxInUseRetries: number = hadOwnSrv ? 3 : (this.handover ? 6 : 0);
    for (let i = 0; i < 8; i++) {
      if (this.stopEpoch !== myEpoch) {
        throw new Error('网关启动过程中收到停止请求，已中止');
      }
      // [SP-FIX-START-LOCK] 每次失败都 close() 并**重建实例**：
      // SDK 明确 bind 失败后同一实例状态不确定，原地重试 listen 不可靠。
      const s: socket.TCPSocketServer = socket.constructTCPSocketServerInstance();
      try {
        await s.listen({ address: bindAddr, port: port });
        boundSrv = s;
        break;
      } catch (e) {
        try {
          const sc0: SrvClosable = s as SrvClosable;
          if (sc0.close !== undefined) {
            await sc0.close();
          }
        } catch (ce) {
        }
        if (this.stopEpoch !== myEpoch) {
          throw new Error('网关启动过程中收到停止请求，已中止');
        }
        const errObj: ErrLike = e as ErrLike;
        const errCode: number = errObj !== null && typeof errObj.code === 'number' ? errObj.code : 0;
        const msg0: string = errObj !== null && errObj.message !== undefined
          ? errObj.message : String(e);
        lastErrMsg = errCode !== 0 ? (String(errCode) + ' ' + msg0) : msg0;
        this.logger('端口 ' + port + ' 暂不可用（第 ' + (i + 1) + ' 次）：' + lastErrMsg);
        // [SP-FIX-START-LOCK] 判定要同时看数值码和文本：EADDRINUSE 的数值码是 2303198，
        // 但某些固件只回文本，两种都判才不会白转 8 轮。
        const isInUse: boolean = errCode === 2303198
          || msg0.toLowerCase().indexOf('in use') >= 0
          || msg0.indexOf('被占用') >= 0;
        if (isInUse && i >= maxInUseRetries) {
          break;
        }
        await new Promise<void>((resolve: () => void) => { setTimeout(resolve, 250); });
      }
    }
    if (boundSrv === null) {
      this.lastFailAt = Date.now();
      this.lastFailPort = port;
      this.lastFailMsg = lastErrMsg;
      throw new Error('端口 ' + port + ' 启动失败：' + this.lastFailMsg
        + '（若后台托管已在该端口运行，请先停止后台托管）');
    }
    // [SP-FIX-STOP-EPOCH] 绑上了，但期间有人调过 stop() → 立刻释放并报错，
    // 绝不留孤儿监听
    if (this.stopEpoch !== myEpoch) {
      try {
        const scStop: SrvClosable = boundSrv as SrvClosable;
        if (scStop.close !== undefined) {
          await scStop.close();
        }
      } catch (e) {
      }
      this.logger('启动过程中收到停止请求，已释放端口 ' + port);
      throw new Error('网关启动过程中收到停止请求，已中止');
    }
    boundSrv.on('connect', (client: socket.TCPSocketConnection) => {
      this.serve(client);
    });
    this.srv = boundSrv;
    this.port = port;
    this.token = token;
    this.isRunning = true;
    this.lastFailAt = 0;
    this.lastFailPort = 0;
    this.lastFailMsg = '';
    this.logger('API 网关已监听 ' + bindAddr + ':' + port);
  }

  /**
   * [SP-FIX-EPOCH-V2] 外部停止：先递增代际 → **等在途 startInternal 彻底中止并释放** → 再关已绑定套接字。
   *
   * 旧实现的漏洞：`if (old === null) return` 让 stop() 在 startInternal 正处于
   * listen 重试循环（此时 srv 还是 null）时立刻返回，调用方以为停了，
   * 而 startInternal 随后绑上端口留在进程里 —— 退出/交接后台时抢占 18790。
   */
  async stop(): Promise<void> {
    this.stopEpoch++;
    if (this.startingTask !== null) {
      try {
        await this.startingTask;
      } catch (e) {
        // 在途启动被本次 stop 中止是预期路径
      }
    }
    await this.closeServer();
  }

  /**
   * [SP-FIX-EPOCH-V2] 内部纯关闭：不递增 stopEpoch、不反向等待 startingTask，彻底无环等。
   * 供 stop() 与 startInternal() 共用。
   */
  private async closeServer(): Promise<void> {
    if (this.closingTask !== null) {
      await this.closingTask;
      return;
    }
    const old: socket.TCPSocketServer | null = this.srv;
    const oldPort: number = this.port;
    this.srv = null;
    this.isRunning = false;
    if (old === null) {
      return;
    }
    const job: Promise<void> = (async (): Promise<void> => {
      try {
        old.off('connect');
      } catch (e) {
      }
      // ── 真正释放端口 ──────────────────────────────────────────
      // 旧代码注释说「TCPSocketServer 没有 close()」，只摘 connect 监听就当停掉了。
      // 那是 API 12 时代的结论；API 20+ 已提供 close()，本机是 API 26。
      // 不调 close() 的后果：端口继续被这个实例持有，下一次 start 必然 listen 失败。
      try {
        const closable: SrvClosable = old as SrvClosable;
        if (closable.close !== undefined) {
          await closable.close();
        }
      } catch (e) {
        this.logger('关闭监听失败：' + (e as Error).message);
      }
      this.lastStoppedPort = oldPort;
      this.lastStoppedAt = Date.now();
      this.logger('API 网关已停止');
    })();
    this.closingTask = job;
    try {
      await job;
    } finally {
      if (this.closingTask === job) {
        this.closingTask = null;
      }
    }
  }

  private serve(client: socket.TCPSocketConnection): void {
    this.served++;
    // [SP-FIX-HTTP] Byte-buffered HTTP parser: avoids UTF-8 byte vs UTF-16 char Content-Length mismatch
    let buf: Uint8Array = new Uint8Array(4096);
    let bufLen: number = 0;
    let headEnd: number = -1;
    let method: string = 'GET';
    let path: string = '/';
    let contentLength: number = 0;
    let reqToken: string = '';
    // [SP-AUTH] 调用方身份线索（弱身份，见 AuthGrants.callerKey 的说明）
    let reqCaller: string = '';
    let reqUa: string = '';
    let done: boolean = false;
    const dec: util.TextDecoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
    // 兜底关连接：半截请求（只发 header 不发 body）或空连的客户端不能一直占着 fd
    const idleTimer: number = setTimeout(() => {
      if (!done) {
        done = true;
        try {
          // [DSH-FIX-P06] close() 返回 Promise，加 .catch 避免未捕获 rejection
          client.close().catch(() => {});
        } catch (e) {
        }
        // [SP-FIX-LEAK] 兜底关连接时也摘掉监听器
        try { client.off('message'); client.off('close'); client.off('error'); } catch (e) {}
      }
    }, 15000);
    client.on('close', () => {
      done = true;
      clearTimeout(idleTimer);
      // [SP-FIX-LEAK] 连接关闭后摘掉监听器，防止长会话累积 socket 监听器
      try { client.off('message'); client.off('error'); } catch (e) {}
    });
    client.on('error', () => {
      done = true;
      clearTimeout(idleTimer);
      // [SP-FIX-LEAK] 出错同样摘掉监听器并兜底关连接
      try { client.off('message'); client.off('close'); client.off('error'); } catch (e) {}
      try { client.close().catch(() => {}); } catch (e) {}
    });
    client.on('message', (info: socket.SocketMessageInfo) => {
      if (done) {
        return;
      }
      const chunk: Uint8Array = new Uint8Array(info.message);
      // 上限保护：本机恶意客户端灌大包时不至于把进程内存吃穿
      if (bufLen + chunk.length > 3 * 1024 * 1024) {
        done = true;
        clearTimeout(idleTimer);
        // [SP-FIX-LEAK-V3] 超限回包前先摘监听器，避免关闭时残留引用
        try { client.off('message'); } catch (e) { }
        this.reply(client, 413, '{"ok":false,"code":413,"error":"request too large"}');
        return;
      }
      if (bufLen + chunk.length > buf.length) {
        let cap: number = buf.length;
        while (cap < bufLen + chunk.length) {
          cap = cap * 2;
        }
        const grown: Uint8Array = new Uint8Array(cap);
        if (bufLen > 0) {
          grown.set(buf.subarray(0, bufLen), 0);
        }
        buf = grown;
      }
      buf.set(chunk, bufLen);
      bufLen += chunk.length;
      this.transferredBytes += chunk.length;
      if (headEnd < 0) {
        for (let i = 0; i + 3 < bufLen; i++) {
          if (buf[i] === 0x0D && buf[i + 1] === 0x0A &&
            buf[i + 2] === 0x0D && buf[i + 3] === 0x0A) {
            headEnd = i;
            break;
          }
        }
        if (headEnd < 0) {
          if (bufLen > 64 * 1024) {
            done = true;
            clearTimeout(idleTimer);
            // [SP-FIX-LEAK-V3] 先摘监听器再关，避免 fd 泄漏
            try { client.off('message'); } catch (e) { }
            try { client.off('close'); } catch (e) { }
            try { client.off('error'); } catch (e) { }
            try {
              client.close().catch(() => { });
            } catch (e) {
            }
          }
          return;
        }
        const headText: string = dec.decodeToString(buf.subarray(0, headEnd));
        const lines: string[] = headText.split('\r\n');
        for (let i = 0; i < lines.length; i++) {
          const line: string = lines[i];
          const p: number = line.indexOf(':');
          if (p <= 0) {
            continue;
          }
          const name: string = line.substring(0, p).trim().toLowerCase();
          const value: string = line.substring(p + 1).trim();
          if (name === 'content-length') {
            const n: number = parseInt(value, 10);
            // parseInt 失败会给 NaN，直接参与比较和切片会静默错位
            contentLength = (isNaN(n) || n < 0) ? 0 : n;
          } else if (name === 'x-starpivot-token') {
            reqToken = value;
          } else if (name === 'x-starpivot-caller') {
            // [SP-AUTH] 调用方声明的名字。只用于让用户在授权弹窗里认出「是谁」，
            // 不参与任何权限判定强度 —— 同机应用可以任意声明，界面上已如实标注为弱身份。
            reqCaller = value;
          } else if (name === 'user-agent') {
            reqUa = value;
          }
        }
        const firstLine: string[] = lines[0].split(' ');
        method = firstLine.length > 0 ? firstLine[0] : 'GET';
        const rawPath: string = firstLine.length > 1 ? firstLine[1] : '/';
        const qIdx: number = rawPath.indexOf('?');
        path = qIdx >= 0 ? rawPath.substring(0, qIdx) : rawPath;
        if (headEnd + 4 + contentLength > 3 * 1024 * 1024) {
          done = true;
          clearTimeout(idleTimer);
          try { client.off('message'); } catch (e) { }
          this.reply(client, 413, '{"ok":false,"code":413,"error":"request too large"}');
          return;
        }
      }

      if (bufLen - (headEnd + 4) < contentLength) {
        return;
      }
      done = true;
      clearTimeout(idleTimer);
      // [SP-FIX-LEAK-V2] 请求体收齐后立刻摘掉 message 监听器：
      // 后续回包走 reply()，不需要再收数据；留着会让连接对象在 close 前多挂一个引用，
      // 也是 CLOSE_WAIT 堆积的成因之一。
      try { client.off('message'); } catch (e) { }
      let body: string = '';
      if (contentLength > 0) {
        try {
          body = dec.decodeToString(buf.subarray(headEnd + 4, headEnd + 4 + contentLength));
        } catch (e) {
          body = '';
        }
      }
      // [SP-AUTH] 对端端口：作为未声明调用方的区分后缀，避免两个匿名应用共用一份授权。
      // TCPSocketConnection 上没有可靠的 getRemoteAddress，拿不到就给 0，
      // callerKey 会退化成 "unknown"，界面明示「无法区分匿名调用方」。
      this.dispatch(client, method, path, body, reqToken, reqCaller, reqUa);
    });
  }

  private reqTimeout(path: string): number {
    // ── 分档原则：按 Gateway 里该端点**最坏串行耗时**给，不是按"看起来复杂"给。 ──
    // 给太大 → 通道僵死时队列被占死，超时熔断迟迟不触发；
    // 给太小 → 合法慢操作被误杀，还会触发 Gateway.reset 把好会话也砍掉。

    // 极重：几十秒起步的批量操作
    if (path === '/v1/app/list') {
      return 95000;
    }
    if (path === '/v1/app/install') {
      return 65000;
    }
    if (path === '/v1/device/memory') {
      // [SP-FIX-TIMEOUT-TIGHT] 已改为 free -m，内层 20s、实测 0.3s；50s 只会让僵死时白占队列
      return 25000;
    }
    // 重：单次命令 30s 量级，或「命令 + 大文件 base64」两段串行
    if (path === '/v1/ui/dump' || path === '/v1/file/base64' || path === '/v1/app/start') {
      return 60000;
    }
    // 中重：单次 20–30s 或两段 15s 串行
    if (path === '/v1/screen/capture' || path === '/v1/shell' || path === '/v1/file/read' ||
      path === '/v1/app/detail' || path === '/v1/log/hilog' || path === '/v1/log/events' ||
      path === '/v1/log/crash' || path === '/v1/log/crashDetail' || path === '/v1/device/top' ||
      path === '/v1/device/cpu' || path === '/v1/net/traffic' || path === '/v1/process/detail' ||
      path === '/v1/app/shared' || path === '/v1/app/patch' || path === '/v1/net/http' ||
      path === '/v1/screen/unlock' || path === '/v1/file/list' || path === '/v1/device/cluster' ||
      // [SP-FIX-TIMEOUT-INVERT] cleanBundle / uninstall 内层就是 30000ms，
      // 放进 25000 档会造成「外层 < 内层」倒挂：大应用清缓存/卸载超过 25s 会被提前 504
      // 并强杀会话。迁回 35000 档。
      path === '/v1/app/clean' || path === '/v1/app/uninstall') {
      return 35000;
    }
    // 中：内层 10–20s，外层给 25s 留一次重连余量
    if (path === '/v1/process/kill' || path === '/v1/app/stop' || path === '/v1/screen/wake' ||
      path === '/v1/device' || path === '/v1/device/udid' ||
      path === '/v1/device/params' || path === '/v1/device/storage' ||
      path === '/v1/device/cpufreq' || path === '/v1/net/iface' || path === '/v1/net/sockets' ||
      path === '/v1/process/list' || path === '/v1/file/write') {
      return 25000;
    }
    // 轻但内层 10s 的写操作：18s 足够，给太大会让僵死时白占队列
    if (path === '/v1/file/remove') {
      return 18000;
    }
    // 轻：几乎瞬回，给 18s 就够；给太大会让通道僵死时白占队列
    return 18000;
  }

  /**
   * [SP-AUTH] 授权闸门。返回非空串 = 应当拒绝并回这个 body；返回空串 = 放行。
   *
   * 三条判据，任何一条不满足都不放行（fail-closed）：
   *   1. 总开关关闭 → disabled；
   *   2. 端点未分类 → 视为需要最高权限，不放行（防「新端点忘了分类就默认全开」）；
   *   3. 无有效授权 / 该分组要求逐次确认 → 登记待确认并回 403 让调用方稍后重试。
   */
  private authGate(caller: string, ua: string, method: string, path: string, body: string): string {
    const store: AuthStore = AuthStore.get();
    if (!store.isEnabled()) {
      return '{"ok":false,"code":403,"stage":"auth","error":"调用授权已关闭：请在星枢「接入」页的授权总开关里逐项放行",'
        + '"endpoint":' + JSON.stringify(path) + '}';
    }
    const key: string = callerKey(caller, ua, 0);
    const name: string = callerLabel(caller, ua, 0);
    const cap: string = capOfPath(path);
    const hint: string = this.bodyHint(body);
    const r: JudgeResult = store.judge(key, cap, method, path, hint, name);
    if (r.verdict === 'allow') {
      return '';
    }
    // 未授权：登记一条待确认，让用户能看见「谁、想干什么」
    const req: PendingReq = store.enqueue(key, name, r.cap, method, path, hint);
    const each: boolean = r.reason === 'confirm-each';
    const m: CapMeta | null = capMeta(r.cap);
    const capLabel: string = m === null ? r.cap : m.label;
    // [SP-FIX-NOTIFY] 入队即提醒。放在网关里而不是界面里，是因为网关多半跑在
    // worker 进程：用户根本没打开星枢，界面没有机会轮询到这条请求。
    // 这一句是唯一能把「有人在等你批准」推到用户眼前的动作。
    if (this.ctx !== null) {
      Notifier.pendingApproval(this.ctx, req.id, capLabel, name, path).catch(() => {
        // 通知失败不影响 403 的返回
      });
      // 桌面卡片同步推一次：通知是「响一下」，卡片是「一直挂在那儿」。
      // 卡片进程和网关不是同一个进程，靠 FormRefresh 里那份 formId 清单对接。
      const pend: number = store.listPending().length;
      FormRefresh.push(this.ctx, pend, capLabel, name).catch(() => {
        // 卡片刷不刷新不影响授权判定
      });
    }
    return '{"ok":false,"code":403,"stage":"auth","error":'
      + JSON.stringify(each
        ? ('该能力（' + capLabel + '）每次调用都需要你在星枢里手动确认，请在弹窗中点「允许本次」后重试')
        : ('需要授权：请在星枢的授权弹窗里批准「' + capLabel + '」后重试'))
      + ',"cap":' + JSON.stringify(r.cap)
      + ',"capLabel":' + JSON.stringify(capLabel)
      + ',"each":' + (each ? 'true' : 'false')
      + ',"requestId":' + JSON.stringify(req.id)
      + ',"caller":' + JSON.stringify(name)
      + ',"endpoint":' + JSON.stringify(path)
      + ',"retryAfterMs":1500}';
  }

  /** 请求体摘要：给授权弹窗看的「它想干什么」，截断 + 去换行，避免把整段脚本糊到界面上 */
  private bodyHint(body: string): string {
    if (body.length === 0) {
      return '';
    }
    const one: string = body.replace(/\s+/g, ' ').trim();
    return one.length > 180 ? (one.substring(0, 180) + '…') : one;
  }

  private dispatch(client: socket.TCPSocketConnection, method: string, path: string,
                   body: string, token: string, caller: string, ua: string): void {
    this.logger('请求 ' + method + ' ' + path);
    // [SP-FIX-FAST-PING] 纯本地端点永远绕过串行队列：capabilities 不碰 hdcd；ping 无论是否已连 hdcd 都瞬回，不被慢请求堵死
    if (path === '/v1/capabilities' && token === this.token) {
      this.reply(client, 200, this.localCapabilities());
      return;
    }
    if (method !== 'OPTIONS' && path === '/v1/ping') {
      // [SP-FIX-PING-EXPOSE] 只监听 127.0.0.1 时，能连上来的只可能是本机进程，
      // version/port/broker/keepAlive 是本机工具链的成文契约（README、接口文档、
      // 一堆诊断脚本都靠 broker 判活），照旧全量返回。
      // 一旦用户开了「局域网/容器访问」(listenAll=true)，未认证的探测就来自同网段
      // 任意设备 —— 这时只回服务名，其余字段要么带令牌、要么不给。
      // 这样既不破坏本机契约，也不把版本/端口/后台状态白送给局域网。
      if (!this.listenAll || token === this.token) {
        const alive: boolean = Gateway.isQuickAlive();
        this.reply(client, 200, '{"ok":true,"service":"starpivot","version":"' + this.ver() +
          '","port":' + this.port + ',"broker":' + (alive ? 'true' : 'false') + ',"keepAlive":"' + this.keepAliveMode + '"}');
      } else {
        this.reply(client, 200, '{"ok":true,"service":"starpivot"}');
      }
      return;
    }
    if (this.pending >= 4) {
      this.logger('队列已满 (' + this.pending + ')，快速拒绝: ' + method + ' ' + path);
      this.reply(client, 503, '{"ok":false,"code":503,"error":"gateway busy: pending queue full"}');
      return;
    }
    // [SP-AUTH] ── 调用授权闸门 ──────────────────────────────────────────────
    //
    // 位置很关键：放在令牌校验之后（路由里做）、进队列之前。
    //   · 不放在 serve() 里：那里还没有解析出 path，判不了分组；
    //   · 不放进 route()：那样未授权请求会占住串行队列等用户点头，
    //     把整条通道堵死 60 秒（#2 的教训：一次卡住全员超时）；
    //   · 不阻塞等待：这里只做「判 + 登记 + 立刻回 403」，用户批准后调用方重试，
    //     重试命中已授权放行。弹窗是给人看的，HTTP 那边不等。
    //
    // routingTokenSelf 判定：token 不匹配的请求直接走原路径交给 route() 回 401，
    // 不在这里泄漏「该端点需要什么分组」。
    if (method !== 'OPTIONS' && token === this.token && path !== '/v1/capabilities' &&
      path !== '/v1/ping') {
      const authGate: string = this.authGate(caller, ua, method, path, body);
      if (authGate.length > 0) {
        this.reply(client, 403, authGate);
        return;
      }
    }
    this.pending++;
    const maxMs: number = this.reqTimeout(path);
    // 全部请求排队串行：底层 hdcd 会话只有一条，并发会让回包错位、甚至卡死整条通道
    const job: () => Promise<void> = async (): Promise<void> => {
      // [SP-FIX-KA-ISOLATE] 进入队列开始执行才计 inFlight（排队中的不算，排队的不占 hdcd 通道）
      this.inFlight++;
      // 超时熔断：按端点真实耗时设上限，避免误杀合法慢操作（如 appList/capture/install）
      let timer: number = -1;
      const timeout: Promise<string> = new Promise<string>((resolve) => {
        timer = setTimeout(() => resolve('{"ok":false,"code":504,"error":"gateway timeout"}'), maxMs);
      });
      try {
        // [SP-FIX-RESET-SEQ] 记录本请求发起时刻的 resetSeq：超时 reset 时带回去校验，
        // 避免"本请求超时 → reset"把下一个已经开跑的请求的新会话误杀。
        const seq: number = Gateway.getResetSeq();
        const routeP: Promise<string> = this.route(method, path, body, token);
        // [DSH-FIX-P06] 防止超时后 routeP 仍在后台执行并 reject 时触发未捕获 Promise rejection
        routeP.catch(() => {});
        let payload: string;
        // [SP-FIX-ABORT] 超时即强制丢弃僵死的 hdcd 会话，让下一次请求拿到全新会话
        let timedOut: boolean = false;
        const wrappedTimeout: Promise<string> = timeout.then((v: string) => {
          timedOut = true;
          Gateway.reset(seq);
          return v;
        });
        payload = await Promise.race<string>([routeP, wrappedTimeout]);
        clearTimeout(timer);
        if (timedOut) {
          this.logger('请求超时，已 reset 网关会话: ' + method + ' ' + path);
        }
        // [SP-FIX-HTTP-CODE] 状态码必须与 body 里的 code 一致。
        // 旧实现漏了 "code":502 这一档：截屏失败时 body 是 {"ok":false,"code":502,...}
        // 但回给客户端的是 HTTP 200 —— 调用方 curl 拿到的就是 200，等于把失败伪装成成功。
        // [SP-FIX-CODE-ANCHOR] 只认 body **开头**那一段，不做全文搜索。
        //
        // 旧实现用 payload.indexOf('"code":401') 之类的全文查找决定状态码，
        // 有两个真实误判：
        //   ① 任何业务字符串里出现 '"code":400' 都会被当成 400 ——
        //      错误体里拼设备回显是既有做法（WorkerInstaller 里就拼），
        //      设备回显里带这五个字符完全可能；
        //   ② 未列出的码一律 200 —— 409/422 这类「状态冲突/数据问题」
        //      恰恰最需要区分，却根本走不到。
        // 现在只在 body 以规范的失败体开头时解析，其余一律 200；
        // 解析不出合法码时给 500 而不是 200（失败不能伪装成成功）。
        let code: number = 200;
        if (payload.length >= 20 && payload.indexOf('{"ok":false,"code":') === 0) {
          const n: number = Number.parseInt(payload.substring(19, 22), 10);
          code = Number.isFinite(n) ? n : 500;
        }
        this.reply(client, code, payload);
      } catch (e) {
        clearTimeout(timer);
        this.logger('路由异常: ' + JSON.stringify(e));
        // 格式与其他失败体统一（带 code + stage），这样「哪个端点炸的」在日志里能看出来
        this.reply(client, 500,
          '{"ok":false,"code":500,"stage":"route","error":"internal error","path":'
            + JSON.stringify(path) + '}');
      } finally {
        this.inFlight--;
        this.pending--;
      }
    };
    this.queue = this.queue.then(job, job);
  }

  private reply(client: socket.TCPSocketConnection, code: number, payload: string): void {
    // [SP-FIX-REPLY] Build the whole HTTP response as BYTES, then send in 16KB ArrayBuffer chunks.
    const bodyBytes: Uint8Array = payload.length > 0 ? this.textEncoder.encodeInto(payload) : new Uint8Array(0);
    const reason: string = code === 200 ? 'OK'
      : (code === 400 ? 'Bad Request'
        : (code === 401 ? 'Unauthorized'
          : (code === 413 ? 'Payload Too Large'
            : (code === 502 ? 'Bad Gateway'
              : (code === 503 ? 'Service Unavailable'
                : (code === 504 ? 'Gateway Timeout' : 'Error'))))));
    const headStr: string = 'HTTP/1.1 ' + code + ' ' + reason + '\r\n' +
      'Content-Type: application/json; charset=utf-8\r\n' +
      'Access-Control-Allow-Origin: *\r\n' +
      'Access-Control-Allow-Headers: *\r\n' +
      'Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n' +
      'Content-Length: ' + bodyBytes.length + '\r\n' +
      'Connection: close\r\n\r\n';
    const headBytes: Uint8Array = this.textEncoder.encodeInto(headStr);
    const all: Uint8Array = new Uint8Array(headBytes.length + bodyBytes.length);
    this.transferredBytes += headBytes.length + bodyBytes.length;
    all.set(headBytes, 0);
    all.set(bodyBytes, headBytes.length);
    const CHUNK: number = 16 * 1024;
    const sendChunks = async (): Promise<void> => {
      for (let off = 0; off < all.length; off += CHUNK) {
        const end: number = Math.min(off + CHUNK, all.length);
        // TCPSendOptions.data expects string | ArrayBuffer (not Uint8Array)
        const sliceBuf: ArrayBuffer = all.buffer.slice(all.byteOffset + off, all.byteOffset + end);
        await client.send({ data: sliceBuf });
      }
    };
    // [SP-FIX-LEAK-V2] 关连接必须「先摘监听器再 close」。
    //
    // 实测（40 分钟压测，18 分钟后全部端点 25 秒超时）：
    //   netstat 显示 12+ 个 CLOSE_WAIT、5 个 FIN_WAIT2、3 个 ESTABLISHED 卡住不放。
    //   CLOSE_WAIT 的含义是「对端已 FIN，本端还没 close」——典型 fd 泄漏。
    //
    // 原实现只调 client.close()，没摘 on('message')/on('close')/on('error')。
    // close() 在某些时序下不会真正释放，且残留监听器让连接对象保持可达，
    // 累积到一定数量后 socket 资源耗尽，所有新请求都卡在 send 上直到 25 秒超时。
    //
    // 修复：close 前统一 off 掉三个监听器，并在 close 后再补一次兜底。
    const closeOnce = (): void => {
      try { client.off('message'); } catch (e) { }
      try { client.off('close'); } catch (e) { }
      try { client.off('error'); } catch (e) { }
      try {
        client.close().catch(() => { });
      } catch (e) { }
    };
    sendChunks().then(() => {
      closeOnce();
    }).catch(() => {
      closeOnce();
    });
  }

  /** 纯本地能力清单（不碰 hdcd，供探活/绕过队列使用） */
  private localCapabilities(): string {
    const shellCap: string = this.shellOn ? '"shell",' : '';
    return '{"ok":true,"caps":["device","device.udid","device.storage","device.top",' + shellCap
      + '"screen.capture","screen.tap","screen.swipe","screen.key","screen.text","ui.dump",'
      + '"net.sockets","process.list","process.kill","file.list","file.read","file.base64","file.write","file.remove",'
      + '"app.list","app.detail","app.start","app.stop","app.install","app.uninstall","app.clean",'
      + '"log.events","log.hilog","screen.wake","screen.unlock",'
      + '"log.crash","log.crashDetail","device.memory","device.cpu","net.iface","net.traffic","process.detail",'
      + '"device.cpufreq","device.cluster","app.shared","app.patch","net.http"]}';
  }

  private async route(method: string, path: string, body: string, token: string): Promise<string> {
    if (method === 'OPTIONS') {
      return '{"ok":true}';
    }
    if (path !== '/v1/ping' && token !== this.token) {
      return '{"ok":false,"code":401,"error":"unauthorized: X-StarPivot-Token 不匹配"}';
    }
    let req: ReqBody = {};
    if (body.length > 0) {
      try {
        req = JSON.parse(body) as ReqBody;
      } catch (e) {
        return '{"ok":false,"code":400,"error":"body 不是合法 JSON"}';
      }
    }

    if (path === '/v1/ping') {
      const h: HealthInfo | null = await Gateway.health(true);
      const online: boolean = h !== null;
      return '{"ok":true,"service":"starpivot","version":"' + this.ver() + '","port":' + this.port +
        ',"broker":' + (online ? 'true' : 'false') + ',"keepAlive":"' + this.keepAliveMode + '"}';
    }
    if (path === '/v1/capabilities') {
      return this.localCapabilities();
    }
    // [SP-AUTH] ── 授权管理端点 ────────────────────────────────────────────
    //
    // 这些端点自己也要过 authGate（分组 auth_admin，逐次确认），
    // 所以「谁都能撤销别人的授权」不成立。唯一例外是 /v1/auth/self：
    // 它只回自己的授权状态，属于 INFO 分组，让调用方能自查「我到底被允许了啥」。
    if (path === '/v1/auth/self') {
      return this.authSelfJson();
    }
    if (path === '/v1/auth/pending') {
      return this.authPendingJson();
    }
    if (path === '/v1/auth/list') {
      return this.authListJson();
    }
    if (path === '/v1/auth/audit') {
      return this.authAuditJson();
    }
    if (path === '/v1/auth/approve') {
      const id: string = req.id === undefined ? '' : req.id;
      const ttlSec: number = req.delay === undefined ? 0 : req.delay;
      const label: string = req.type === undefined ? '仅此一次' : req.type;
      const r: string = await this.authApprove(id, ttlSec, label);
      return r;
    }
    if (path === '/v1/auth/deny') {
      const id: string = req.id === undefined ? '' : req.id;
      return await this.authDeny(id);
    }
    if (path === '/v1/auth/revoke') {
      const c: string = req.name === undefined ? '' : req.name;
      const cp: string = req.key === undefined ? '' : req.key;
      await AuthStore.get().revoke(c, cp);
      return '{"ok":true,"revoked":' + JSON.stringify(c + '/' + cp) + '}';
    }
    if (path === '/v1/auth/revokeAll') {
      await AuthStore.get().revokeAll();
      return '{"ok":true,"revoked":"all"}';
    }
    if (path === '/v1/device') {
      const r: ExecResult = await Gateway.deviceInfo();
      return this.execJson(r);
    }
    if (path === '/v1/shell') {
      if (!this.shellOn) {
        return '{"ok":false,"code":403,"error":"shell 端点未开启：请在 App 的「中枢」页打开「/v1/shell」"}';
      }
      const cmd: string = req.cmd === undefined ? '' : req.cmd;
      if (cmd.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 cmd"}';
      }
      // 审计：谁在什么时候执行了什么，只记前 120 字符，避免日志被长命令撑爆
      this.logger('shell 调用: ' + cmd.substring(0, 120));
      const r: ExecResult = await Gateway.execMarked(cmd, 30000);
      return this.execJson(r);
    }
    if (path === '/v1/screen/capture') {
      // 可选 width / height：默认 720 宽，高度按屏幕比例；失败时把设备侧真实原因带回来
      const w: number = req.width === undefined ? 720 : req.width;
      const h: number = req.height === undefined ? 0 : req.height;
      const b64: string = await Gateway.capture(w, h);
      if (b64.length === 0) {
        const why: string = Gateway.lastCaptureError.length > 0 ? Gateway.lastCaptureError : '截屏失败';
        return '{"ok":false,"code":502,"error":' + JSON.stringify(why) + '}';
      }
      return '{"ok":true,"mime":"image/jpeg","base64":' + JSON.stringify(b64) + '}';
    }
    if (path === '/v1/screen/tap') {
      const r: ExecResult = await Gateway.tap(req.x === undefined ? 0 : req.x, req.y === undefined ? 0 : req.y);
      return this.execJson(r);
    }
    if (path === '/v1/screen/swipe') {
      const r: ExecResult = await Gateway.swipe(
        req.x1 === undefined ? 0 : req.x1, req.y1 === undefined ? 0 : req.y1,
        req.x2 === undefined ? 0 : req.x2, req.y2 === undefined ? 0 : req.y2,
        req.duration === undefined ? 300 : req.duration);
      return this.execJson(r);
    }
    if (path === '/v1/screen/key') {
      const k: string = req.key === undefined ? 'Back' : req.key;
      const r: ExecResult = await Gateway.keyEvent(k);
      return this.execJson(r);
    }
    if (path === '/v1/screen/text') {
      const t: string = req.text === undefined ? '' : req.text;
      if (t.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 text"}';
      }
      const r: ExecResult = await Gateway.inputText(t);
      return this.execJson(r);
    }
    if (path === '/v1/ui/dump') {
      const r: ExecResult = await Gateway.dumpUi();
      if (r.code !== 0) {
        return this.execJson(r);
      }
      return '{"ok":true,"size":' + String(r.out.length) + ',"json":' + JSON.stringify(r.out) + '}';
    }
    if (path === '/v1/net/sockets') {
      const r: ExecResult = await Gateway.sockets();
      if (r.code !== 0) {
        return this.execJson(r);
      }
      return this.socketsJson(r.out);
    }
    if (path === '/v1/process/list') {
      const r: ExecResult = await Gateway.processText();
      if (r.code !== 0) {
        return this.execJson(r);
      }
      const items: ProcessItem[] = Gateway.parseProcess(r.out);
      return '{"ok":true,"count":' + items.length + ',"items":' + JSON.stringify(items) + '}';
    }
    if (path === '/v1/process/kill') {
      if (typeof req.pid !== 'number' || !Number.isInteger(req.pid) || req.pid <= 0) {
        return '{"ok":false,"code":400,"error":"pid 必须为正整数"}';
      }
      const r: ExecResult = await Gateway.killProcess(req.pid);
      return this.execJson(r);
    }
    if (path === '/v1/file/list') {
      const r: ExecResult = await Gateway.listDir(typeof req.path === 'string' && req.path.length > 0 ? req.path : '/data/local/tmp');
      return this.execJson(r);
    }
    if (path === '/v1/file/read') {
      const p: string = typeof req.path === 'string' ? req.path : '';
      if (p.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 path"}';
      }
      const r: ExecResult = await Gateway.readFileLimited(p, 524288);
      return this.execJson(r);
    }
    if (path === '/v1/file/base64') {
      const p: string = typeof req.path === 'string' ? req.path : '';
      if (p.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 path"}';
      }
      // [SP-FIX-BASE64-BUDGET] 必须传预算。不传时 pullBase64 内部是 60s/90s × 2 次重试，
      // 而外层 reqTimeout 只给 60s —— 一旦卡顿就会 504，且 resetIfIdle 拿不到 LocalHdc 锁，
      // 单条 hdcd 队列继续被占死。留 5 秒余量给回包。
      const b64: string = await Gateway.pullBase64(p, 0, 55000);
      return '{"ok":' + (b64.length > 0 ? 'true' : 'false') + ',"size":' + String(b64.length)
        + ',"base64":' + JSON.stringify(b64) + '}';
    }
    if (path === '/v1/file/write') {
      const p: string = typeof req.path === 'string' ? req.path : '';
      if (p.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 path"}';
      }
      const r: ExecResult = await Gateway.writeFile(p, typeof req.content === 'string' ? req.content : '');
      return this.execJson(r);
    }
    if (path === '/v1/file/remove') {
      const p: string = typeof req.path === 'string' ? req.path : '';
      if (p.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 path"}';
      }
      const r: ExecResult = await Gateway.removeFile(p);
      return this.execJson(r);
    }
    if (path === '/v1/app/uninstall') {
      const b: string = typeof req.bundle === 'string' ? req.bundle : '';
      if (b.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 bundle"}';
      }
      const r: ExecResult = await Gateway.uninstall(b);
      return this.execJson(r);
    }
    if (path === '/v1/app/start') {
      const b: string = typeof req.bundle === 'string' ? req.bundle : '';
      if (b.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 bundle"}';
      }
      const r: ExecResult = await Gateway.startApp(b);
      return this.execJson(r);
    }
    if (path === '/v1/app/list') {
      const r: ExecResult = await Gateway.appList();
      return this.execJson(r);
    }
    if (path === '/v1/app/detail') {
      const b: string = req.bundle === undefined ? '' : req.bundle;
      if (b.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 bundle"}';
      }
      const r: ExecResult = await Gateway.appDetail(b);
      if (r.code !== 0) {
        return this.execJson(r);
      }
      return '{"ok":true,"bundle":' + JSON.stringify(b) + ',"size":' + String(r.out.length) +
        ',"json":' + JSON.stringify(r.out) + '}';
    }
    if (path === '/v1/app/install') {
      const p: string = req.path === undefined ? '' : req.path;
      if (p.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 path（设备上已签名 HAP 的路径）"}';
      }
      const r: ExecResult = await Gateway.install(p, req.replace === true);
      return this.execJson(r);
    }
    if (path === '/v1/app/stop') {
      const b: string = req.bundle === undefined ? '' : req.bundle;
      if (b.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 bundle"}';
      }
      const r: ExecResult = await Gateway.forceStop(b);
      return this.execJson(r);
    }
    if (path === '/v1/device/params') {
      const r: ExecResult = await Gateway.sysParams();
      return this.execJson(r);
    }
    if (path === '/v1/device/storage') {
      const r: ExecResult = await Gateway.storage();
      return this.execJson(r);
    }
    if (path === '/v1/device/top') {
      const r: ExecResult = await Gateway.topSnapshot();
      return this.execJson(r);
    }
    if (path === '/v1/device/udid') {
      const r: ExecResult = await Gateway.udid();
      return this.execJson(r);
    }
    if (path === '/v1/app/clean') {
      const b: string = req.bundle === undefined ? '' : req.bundle;
      if (b.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 bundle"}';
      }
      const m: string = req.mode === undefined ? 'cache' : req.mode;
      const r: ExecResult = await Gateway.cleanBundle(b, m);
      return this.execJson(r);
    }
    if (path === '/v1/log/events') {
      const t: string = req.type === undefined ? '' : req.type;
      const d: string = req.domain === undefined ? '' : req.domain;
      const n: string = req.name === undefined ? '' : req.name;
      const c: number = req.count === undefined ? 20 : req.count;
      const r: ExecResult = await Gateway.sysEvents(t, d, n, c);
      return this.execJson(r);
    }
    if (path === '/v1/log/hilog') {
      const c: number = req.count === undefined ? 200 : req.count;
      const r: ExecResult = await Gateway.hilogTail(c);
      return this.execJson(r);
    }
    if (path === '/v1/screen/wake') {
      const r: ExecResult = await Gateway.wake();
      return this.execJson(r);
    }
    if (path === '/v1/screen/unlock') {
      // [DSH-UNLOCK-PIN] 允许入参传入 PIN：优先用 req.pin，没传才回落到本机保存值。
      // 上游原实现只读本机保存值，导致无界面的后台 worker / 第三方调用方无法解锁。
      // 安全考虑：PIN 经 HTTP 传输，调用方需自行保证通道可信（默认监听 127.0.0.1）。
      const bodyPin: string = req.pin === undefined ? '' : req.pin;
      const pin: string = bodyPin.length > 0 ? bodyPin : Gateway.localPin();
      if (pin.length === 0) {
        return '{"ok":false,"code":400,"error":"未提供 PIN：请在 body 传 pin，或先在 App 的「中枢」页保存解锁 PIN"}';
      }
      const delay: number = req.delay === undefined ? 800 : req.delay;
      const gap: number = req.gap === undefined ? 300 : req.gap;
      const off: boolean = req.off === undefined ? false : req.off;
      let sw: number = 1260;
      let sh: number = 2720;
      try {
        const d = display.getDefaultDisplaySync();
        if (d.width > 0 && d.height > 0) {
          sw = d.width;
          sh = d.height;
        }
      } catch (e) {
      }
      const r: ExecResult = await Gateway.unlock(pin, delay, gap, sw, sh, off);
      return this.execJson(r);
    }
    if (path === '/v1/log/crash') {
      const r: ExecResult = await Gateway.crashList();
      return this.execJson(r);
    }
    if (path === '/v1/log/crashDetail') {
      const id: string = req.id === undefined ? '' : req.id;
      const r: ExecResult = await Gateway.crashDetail(id);
      return this.execJson(r);
    }
    if (path === '/v1/device/memory') {
      const r: ExecResult = await Gateway.memDump();
      return this.execJson(r);
    }
    if (path === '/v1/device/cpu') {
      const r: ExecResult = await Gateway.cpuDump();
      return this.execJson(r);
    }
    if (path === '/v1/device/cpufreq') {
      const r: ExecResult = await Gateway.cpuFreq();
      return this.execJson(r);
    }
    if (path === '/v1/device/cluster') {
      const r: ExecResult = await Gateway.sysCluster();
      return this.execJson(r);
    }
    if (path === '/v1/app/shared') {
      const r: ExecResult = await Gateway.sharedLibs();
      return this.execJson(r);
    }
    if (path === '/v1/app/patch') {
      const b: string = req.bundle === undefined ? '' : req.bundle;
      if (b.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 bundle"}';
      }
      const r: ExecResult = await Gateway.quickFix(b);
      return this.execJson(r);
    }
    if (path === '/v1/net/http') {
      const u: string = req.url === undefined ? '' : req.url;
      if (u.length === 0) {
        return '{"ok":false,"code":400,"error":"缺少 url"}';
      }
      const r: ExecResult = await Gateway.httpFetch(u);
      return this.execJson(r);
    }
    if (path === '/v1/net/iface') {
      const r: ExecResult = await Gateway.ifaces();
      return this.execJson(r);
    }
    if (path === '/v1/net/traffic') {
      const r: ExecResult = await Gateway.netTraffic();
      return this.execJson(r);
    }
    if (path === '/v1/process/detail') {
      const pid: number = req.pid === undefined ? 0 : req.pid;
      if (pid <= 0) {
        return '{"ok":false,"code":400,"error":"缺少 pid"}';
      }
      const r: ExecResult = await Gateway.procDetail(pid);
      return this.execJson(r);
    }
    return '{"ok":false,"code":404,"error":"unknown endpoint"}';
  }

  // [SP-AUTH] ── 授权端点用到的几个序列化助手 ──────────────────────────────

  /** 分组清单 + 本次会话的授权概况，调用方启动时拉一次就知道自己能干什么 */
  private authSelfJson(): string {
    const store: AuthStore = AuthStore.get();
    const parts: string[] = [];
    const caps: CapMeta[] = allCaps();
    for (let i = 0; i < caps.length; i++) {
      const m: CapMeta = caps[i];
      parts.push('{"cap":' + JSON.stringify(m.id) + ',"label":' + JSON.stringify(m.label) +
        ',"risk":' + String(m.risk) + ',"each":' + (m.confirmEach ? 'true' : 'false') + '}');
    }
    return '{"ok":true,"enabled":' + (store.isEnabled() ? 'true' : 'false') +
      ',"classified":' + String(classifiedCount()) +
      ',"caps":[' + parts.join(',') + ']}';
  }

  private authPendingJson(): string {
    const list: PendingReq[] = AuthStore.get().listPending();
    const parts: string[] = [];
    for (let i = 0; i < list.length; i++) {
      const p: PendingReq = list[i];
      parts.push('{"id":' + JSON.stringify(p.id) + ',"caller":' + JSON.stringify(p.callerName) +
        ',"cap":' + JSON.stringify(p.cap) + ',"method":' + JSON.stringify(p.method) +
        ',"path":' + JSON.stringify(p.path) + ',"bodyHint":' + JSON.stringify(p.bodyHint) +
        ',"createdAt":' + String(p.createdAt) + ',"expireAt":' + String(p.expireAt) + '}');
    }
    return '{"ok":true,"count":' + String(parts.length) + ',"pending":[' + parts.join(',') + ']}';
  }

  private authListJson(): string {
    const list: Grant[] = AuthStore.get().listGrants();
    const parts: string[] = [];
    for (let i = 0; i < list.length; i++) {
      const g: Grant = list[i];
      parts.push('{"caller":' + JSON.stringify(g.callerName) + ',"key":' + JSON.stringify(g.caller) +
        ',"cap":' + JSON.stringify(g.cap) + ',"expireAt":' + String(g.expireAt) +
        ',"ttl":' + JSON.stringify(g.ttlLabel) + '}');
    }
    return '{"ok":true,"count":' + String(parts.length) + ',"grants":[' + parts.join(',') + ']}';
  }

  private authAuditJson(): string {
    const list: AuditItem[] = AuthStore.get().listAudit();
    const parts: string[] = [];
    const from: number = list.length > 50 ? list.length - 50 : 0;
    for (let i = from; i < list.length; i++) {
      const a: AuditItem = list[i];
      parts.push('{"at":' + String(a.at) + ',"caller":' + JSON.stringify(a.callerName) +
        ',"cap":' + JSON.stringify(a.cap) + ',"path":' + JSON.stringify(a.path) +
        ',"result":' + JSON.stringify(a.result) + ',"note":' + JSON.stringify(a.note) + '}');
    }
    return '{"ok":true,"count":' + String(parts.length) + ',"audit":[' + parts.join(',') + ']}';
  }

  private async authApprove(id: string, ttlSeconds: number, label: string): Promise<string> {
    const store: AuthStore = AuthStore.get();
    const req: PendingReq | null = store.pickPending(id, '', '');
    if (req === null) {
      return '{"ok":false,"code":404,"error":"没有这条待确认请求（可能已过期或已被处理）"}';
    }
    await store.approve(req, ttlSeconds, label);
    return '{"ok":true,"approved":' + JSON.stringify(req.id) + ',"ttl":' + String(ttlSeconds) + '}';
  }

  private async authDeny(id: string): Promise<string> {
    const store: AuthStore = AuthStore.get();
    const req: PendingReq | null = store.pickPending(id, '', '');
    if (req === null) {
      return '{"ok":false,"code":404,"error":"没有这条待确认请求（可能已过期或已被处理）"}';
    }
    await store.deny(req, '用户拒绝');
    return '{"ok":true,"denied":' + JSON.stringify(req.id) + '}';
  }

  /** netstat -an 的行式输出 → 结构化套接字列表 */
  private socketsJson(text: string): string {
    const lines: string[] = text.split('\n');
    const items: string[] = [];
    const listeners: string[] = [];
    for (let i = 0; i < lines.length; i++) {
      const line: string = lines[i].trim();
      if (line.length === 0) {
        continue;
      }
      const raw: string[] = line.split(' ');
      const t: string[] = [];
      for (let k = 0; k < raw.length; k++) {
        if (raw[k].length > 0) {
          t.push(raw[k]);
        }
      }
      if (t.length < 5) {
        continue;
      }
      const proto: string = t[0];
      if (proto !== 'tcp' && proto !== 'tcp6' && proto !== 'udp' && proto !== 'udp6') {
        continue;
      }
      const local: string = t[3];
      const remote: string = t[4];
      const state: string = t.length > 5 ? t[5] : '';
      const c: number = local.lastIndexOf(':');
      const port: number = c >= 0 ? Number.parseInt(local.substring(c + 1), 10) : 0;
      const obj: string = '{"proto":' + JSON.stringify(proto) + ',"local":' + JSON.stringify(local) +
        ',"port":' + String(port) + ',"remote":' + JSON.stringify(remote) +
        ',"state":' + JSON.stringify(state) + '}';
      items.push(obj);
      if (state.indexOf('LISTEN') === 0) {
        listeners.push(obj);
      }
    }
    return '{"ok":true,"count":' + String(items.length) + ',"listeners":[' + listeners.join(',') +
      '],"sockets":[' + items.join(',') + ']}';
  }

  private execJson(r: ExecResult): string {
    return '{"ok":' + (r.code === 0 ? 'true' : 'false') + ',"code":' + r.code +
      ',"out":' + JSON.stringify(r.out) + ',"err":' + JSON.stringify(r.err) + '}';
  }
}

