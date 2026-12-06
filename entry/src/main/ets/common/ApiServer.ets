import { socket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { display } from '@kit.ArkUI';
import { bundleManager, common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { ExecResult, HealthInfo, ProcessItem } from './Broker';
import { Gateway } from './Gateway';

/**
 * 星zuku 本地 API 网关。
 * 三方应用 POST 到 http://127.0.0.1:<port>/v1/xxx，
 * 头部 X-StarPivot-Token 必须与 App 内展示的令牌一致。
 */

interface ReqBody {
  cmd?: string;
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
  private logger: (msg: string) => void = (msg: string) => {
  };
  /** 请求串行队列，保证同一时刻只跑一条命令 */
  private queue: Promise<void> = Promise.resolve();
  isRunning: boolean = false;
  /** 已服务的请求数（含失败），后台页与心跳用它报「这次会话干了多少活」 */
  served: number = 0;
  /** /v1/shell 开关，默认关：这条端点等于把 shell 借给任何拿到令牌的本机应用 */
  private shellOn: boolean = false;
  /** 监听地址开关，默认关（仅 127.0.0.1）；打开后监听 0.0.0.0 供容器/局域网访问 */
  private listenAll: boolean = false;
  private ctx: common.Context | null = null;
  private keepAliveMode: string = '';

  setContext(ctx: common.Context): void {
    this.ctx = ctx;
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
      return '1.2.1';
    }
  }

  async start(port: number, token: string, listenAll?: boolean): Promise<void> {
    if (this.isRunning) {
      return;
    }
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
    const s: socket.TCPSocketServer = socket.constructTCPSocketServerInstance();
    // ── 必须重试 ──────────────────────────────────────────────────────
    // 后台模块是被 force-stop 主界面之后才起来的，主界面原来那个监听 socket
    // 刚随进程消失，端口往往还处在释放过程中。一次 listen 失败就放弃的话，
    // 表现就是「worker 明明起来了、心跳也在写，接口却连不上」。
    // 这里给 12 秒窗口（500ms × 24），足够覆盖端口释放。
    let lastErr: Error | null = null;
    let bound: boolean = false;
    for (let i = 0; i < 24; i++) {
      try {
        await s.listen({ address: bindAddr, port: port });
        bound = true;
        break;
      } catch (e) {
        lastErr = e as Error;
        this.logger('端口 ' + port + ' 暂不可用（第 ' + (i + 1) + ' 次）：'
          + (lastErr.message !== undefined ? lastErr.message : String(lastErr)));
        await new Promise<void>((resolve: () => void) => { setTimeout(resolve, 500); });
      }
    }
    if (!bound) {
      throw new Error('端口 ' + port + ' 在 12 秒内始终不可用：'
        + (lastErr !== null && lastErr.message !== undefined ? lastErr.message : '未知原因'));
    }
    s.on('connect', (client: socket.TCPSocketConnection) => {
      this.serve(client);
    });
    this.srv = s;
    this.port = port;
    this.token = token;
    this.isRunning = true;
    this.logger('API 网关已监听 ' + bindAddr + ':' + port);
  }

  async stop(): Promise<void> {
    if (this.srv !== null) {
      try {
        // TCPSocketServer 没有 close()（1.2.2 源码这里写错了，release 构建直接编译失败）。
        // 摘掉 connect 监听即可让端口释放，服务实例随后被 GC 回收。
        this.srv.off('connect');
      } catch (e) {
      }
      this.srv = null;
      this.isRunning = false;
      this.logger('API 网关已停止');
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
      }
    }, 15000);
    client.on('close', () => {
      done = true;
      clearTimeout(idleTimer);
    });
    client.on('error', () => {
      done = true;
      clearTimeout(idleTimer);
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
        this.reply(client, 413, '{"ok":false,"error":"request too large"}');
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
            try {
              // [DSH-FIX-P06] close() 返回 Promise，加 .catch 避免未捕获 rejection
              client.close().catch(() => {});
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
          }
        }
        const firstLine: string[] = lines[0].split(' ');
        method = firstLine.length > 0 ? firstLine[0] : 'GET';
        const rawPath: string = firstLine.length > 1 ? firstLine[1] : '/';
        const qIdx: number = rawPath.indexOf('?');
        path = qIdx >= 0 ? rawPath.substring(0, qIdx) : rawPath;
      }

      if (bufLen - (headEnd + 4) < contentLength) {
        return;
      }
      done = true;
      clearTimeout(idleTimer);
      let body: string = '';
      if (contentLength > 0) {
        try {
          body = dec.decodeToString(buf.subarray(headEnd + 4, headEnd + 4 + contentLength));
        } catch (e) {
          body = '';
        }
      }
      this.dispatch(client, method, path, body, reqToken);
    });
  }

  private reqTimeout(path: string): number {
    if (path === '/v1/app/list') {
      return 95000;
    }
    if (path === '/v1/app/install') {
      return 65000;
    }
    if (path === '/v1/device/memory') {
      return 50000;
    }
    if (path === '/v1/screen/capture' || path === '/v1/shell' || path === '/v1/ui/dump' ||
      path === '/v1/file/read' || path === '/v1/file/base64' || path === '/v1/app/detail' ||
      path === '/v1/log/hilog' || path === '/v1/log/events' || path === '/v1/log/crash' ||
      path === '/v1/log/crashDetail' || path === '/v1/device/top' || path === '/v1/device/cpu' ||
      path === '/v1/net/traffic' || path === '/v1/process/detail' || path === '/v1/app/shared' ||
      path === '/v1/app/patch' || path === '/v1/net/http' || path === '/v1/screen/unlock') {
      return 35000;
    }
    return 18000;
  }

  private dispatch(client: socket.TCPSocketConnection, method: string, path: string,
                   body: string, token: string): void {
    this.logger('请求 ' + method + ' ' + path);
    // 纯本地端点绕过串行队列：capabilities 不碰 hdcd；已在线时的 ping 直接瞬回
    if (path === '/v1/capabilities' && token === this.token) {
      this.reply(client, 200, this.localCapabilities());
      return;
    }
    if (method !== 'OPTIONS' && path === '/v1/ping' && Gateway.isQuickAlive()) {
      this.reply(client, 200, '{"ok":true,"service":"starpivot","version":"' + this.ver() +
        '","port":' + this.port + ',"broker":true,"keepAlive":"' + this.keepAliveMode + '"}');
      return;
    }
    const maxMs: number = this.reqTimeout(path);
    // 全部请求排队串行：底层 hdcd 会话只有一条，并发会让回包错位、甚至卡死整条通道
    const job: () => Promise<void> = async (): Promise<void> => {
      // 超时熔断：按端点真实耗时设上限，避免误杀合法慢操作（如 appList/capture/install）
      let timer: number = -1;
      const timeout: Promise<string> = new Promise<string>((resolve) => {
        timer = setTimeout(() => resolve('{"ok":false,"code":504,"error":"gateway timeout"}'), maxMs);
      });
      try {
        const routeP: Promise<string> = this.route(method, path, body, token);
        // [DSH-FIX-P06] 防止超时后 routeP 仍在后台执行并 reject 时触发未捕获 Promise rejection
        routeP.catch(() => {});
        let payload: string;
        // [SP-FIX-ABORT] 超时即强制丢弃僵死的 hdcd 会话，让下一次请求拿到全新会话
        let timedOut: boolean = false;
        const wrappedTimeout: Promise<string> = timeout.then((v: string) => {
          timedOut = true;
          Gateway.reset();
          return v;
        });
        payload = await Promise.race<string>([routeP, wrappedTimeout]);
        clearTimeout(timer);
        if (timedOut) {
          this.logger('请求超时，已 reset 网关会话: ' + method + ' ' + path);
        }
        const code: number = (payload.indexOf('"code":401') >= 0) ? 401
          : (payload.indexOf('"code":504') >= 0 ? 504 : 200);
        this.reply(client, code, payload);
      } catch (e) {
        clearTimeout(timer);
        this.logger('路由异常: ' + JSON.stringify(e));
        this.reply(client, 500, '{"ok":false,"error":"internal error"}');
      }
    };
    this.queue = this.queue.then(job, job);
  }

  private reply(client: socket.TCPSocketConnection, code: number, payload: string): void {
    // [SP-FIX-REPLY] Build the whole HTTP response as BYTES, then send in 16KB ArrayBuffer chunks.
    const enc: util.TextEncoder = new util.TextEncoder();
    const bodyBytes: Uint8Array = payload.length > 0 ? enc.encodeInto(payload) : new Uint8Array(0);
    const headStr: string = 'HTTP/1.1 ' + code + ' ' + (code === 200 ? 'OK' : (code === 401 ? 'Unauthorized' : 'Error')) + '\r\n' +
      'Content-Type: application/json; charset=utf-8\r\n' +
      'Access-Control-Allow-Origin: *\r\n' +
      'Access-Control-Allow-Headers: *\r\n' +
      'Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n' +
      'Content-Length: ' + bodyBytes.length + '\r\n' +
      'Connection: close\r\n\r\n';
    const headBytes: Uint8Array = enc.encodeInto(headStr);
    const all: Uint8Array = new Uint8Array(headBytes.length + bodyBytes.length);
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
    sendChunks().then(() => {
      try {
        // [DSH-FIX-P06] close() 返回 Promise，加 .catch 避免未捕获 rejection
        client.close().catch(() => {});
      } catch (e) {
      }
    }).catch(() => {
      try {
        // [DSH-FIX-P06] close() 返回 Promise，加 .catch 避免未捕获 rejection
        client.close().catch(() => {});
      } catch (e) {
      }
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
    if (path === '/v1/device') {
      const r: ExecResult = await Gateway.deviceInfo();
      return this.execJson(r);
    }
    if (path === '/v1/shell') {
      if (!this.shellOn) {
        return '{"ok":false,"error":"shell 端点未开启：请在 App 的「接口」页打开「允许第三方应用执行 shell」"}';
      }
      const cmd: string = req.cmd === undefined ? '' : req.cmd;
      if (cmd.length === 0) {
        return '{"ok":false,"error":"缺少 cmd"}';
      }
      // 审计：谁在什么时候执行了什么，只记前 120 字符，避免日志被长命令撑爆
      this.logger('shell 调用: ' + cmd.substring(0, 120));
      const r: ExecResult = await Gateway.execMarked(cmd, 30000);
      return this.execJson(r);
    }
    if (path === '/v1/screen/capture') {
      // 可选 width / height：默认 1600 宽，高度按屏幕比例；传 0 表示原分辨率 / 按比例
      const w: number = req.width === undefined ? 1600 : req.width;
      const h: number = req.height === undefined ? 0 : req.height;
      const b64: string = await Gateway.capture(w, h);
      if (b64.length === 0) {
        return '{"ok":false,"error":"截屏失败"}';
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
        return '{"ok":false,"error":"缺少 text"}';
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
      const r: ExecResult = await Gateway.killProcess(req.pid === undefined ? 0 : req.pid);
      return this.execJson(r);
    }
    if (path === '/v1/file/list') {
      const r: ExecResult = await Gateway.listDir(req.path === undefined ? '/data/local/tmp' : req.path);
      return this.execJson(r);
    }
    if (path === '/v1/file/read') {
      const r: ExecResult = await Gateway.readFile(req.path === undefined ? '' : req.path);
      return this.execJson(r);
    }
    if (path === '/v1/file/base64') {
      const p: string = req.path === undefined ? '' : req.path;
      if (p.length === 0) {
        return '{"ok":false,"error":"缺少 path"}';
      }
      const b64: string = await Gateway.pullBase64(p);
      return '{"ok":' + (b64.length > 0 ? 'true' : 'false') + ',"size":' + String(b64.length)
        + ',"base64":' + JSON.stringify(b64) + '}';
    }
    if (path === '/v1/file/write') {
      const r: ExecResult = await Gateway.writeFile(req.path === undefined ? '' : req.path,
        req.content === undefined ? '' : req.content);
      return this.execJson(r);
    }
    if (path === '/v1/file/remove') {
      const r: ExecResult = await Gateway.removeFile(req.path === undefined ? '' : req.path);
      return this.execJson(r);
    }
    if (path === '/v1/app/uninstall') {
      const r: ExecResult = await Gateway.uninstall(req.bundle === undefined ? '' : req.bundle);
      return this.execJson(r);
    }
    if (path === '/v1/app/start') {
      const r: ExecResult = await Gateway.startApp(req.bundle === undefined ? '' : req.bundle);
      return this.execJson(r);
    }
    if (path === '/v1/app/list') {
      const r: ExecResult = await Gateway.appList();
      return this.execJson(r);
    }
    if (path === '/v1/app/detail') {
      const b: string = req.bundle === undefined ? '' : req.bundle;
      if (b.length === 0) {
        return '{"ok":false,"error":"缺少 bundle"}';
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
        return '{"ok":false,"error":"缺少 path（设备上已签名 HAP 的路径）"}';
      }
      const r: ExecResult = await Gateway.install(p, req.replace === true);
      return this.execJson(r);
    }
    if (path === '/v1/app/stop') {
      const b: string = req.bundle === undefined ? '' : req.bundle;
      if (b.length === 0) {
        return '{"ok":false,"error":"缺少 bundle"}';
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
        return '{"ok":false,"error":"缺少 bundle"}';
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
      // 安全约束：PIN 只能来自本机保存，不接受任何入参传入
      const pin: string = Gateway.localPin();
      if (pin.length === 0) {
        return '{"ok":false,"error":"本机未保存 PIN，请先在 App 的「解锁」页设置"}';
      }
      const delay: number = req.delay === undefined ? 800 : req.delay;
      const gap: number = req.gap === undefined ? 300 : req.gap;
      const off: boolean = req.off === undefined ? false : req.off;
      const d = display.getDefaultDisplaySync();
      const r: ExecResult = await Gateway.unlock(pin, delay, gap, d.width, d.height, off);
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
        return '{"ok":false,"error":"缺少 bundle"}';
      }
      const r: ExecResult = await Gateway.quickFix(b);
      return this.execJson(r);
    }
    if (path === '/v1/net/http') {
      const u: string = req.url === undefined ? '' : req.url;
      if (u.length === 0) {
        return '{"ok":false,"error":"缺少 url"}';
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
        return '{"ok":false,"error":"缺少 pid"}';
      }
      const r: ExecResult = await Gateway.procDetail(pid);
      return this.execJson(r);
    }
    return '{"ok":false,"error":"unknown endpoint"}';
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

