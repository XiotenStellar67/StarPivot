import { http } from '@kit.NetworkKit';

/**
 * 星桥 Bridge —— StarPivot 本地 HTTP 网关的薄封装。
 *
 * 只做三件事：拼 URL、带令牌、把响应翻译成结构化结果。
 * 不做授权、不存令牌到磁盘、不引入第二套权限模型（令牌由使用方从星枢界面复制后传入）。
 */

/** 失败模式（对应 docs/architecture.md 的「失败模式」） */
export class BridgeErrorCode {
  static readonly OK: string = 'OK';
  /** 该调用在鸿蒙侧没有可翻译的实现 */
  static readonly UNSUPPORTED: string = 'E_UNSUPPORTED';
  /** 连不上 StarPivot（没启动/端口不对/被冻结） */
  static readonly STARPIVOT_DOWN: string = 'E_STARPIVOT_DOWN';
  /** 令牌错误或过期 */
  static readonly TOKEN_INVALID: string = 'E_TOKEN_INVALID';
  /** 返回体不是预期结构 */
  static readonly BAD_RESPONSE: string = 'E_BAD_RESPONSE';
  /** /v1/shell 高危端点没开 */
  static readonly SHELL_OFF: string = 'E_SHELL_OFF';
  /** 还没配置 endpoint */
  static readonly NOT_CONFIGURED: string = 'E_NOT_CONFIGURED';
}

export interface BridgeConfig {
  /** 例如 http://127.0.0.1:18790；省略则保留当前值 */
  endpoint?: string;
  /** StarPivot 令牌；省略则保留当前值 */
  token?: string;
}

export interface PingInfo {
  ok: boolean;
  version: string;
}

export interface ShellResult {
  ok: boolean;
  code: number;
  out: string;
  err: string;
  errorCode: string;
}

interface HttpResult {
  ok: boolean;
  status: number;
  text: string;
  errorCode: string;
}

interface RawPing {
  ok?: boolean;
  service?: string;
  version?: string;
  port?: number;
  broker?: boolean;
}

interface RawCaps {
  ok?: boolean;
  caps?: string[];
  error?: string;
}

interface RawShell {
  ok?: boolean;
  code?: number;
  out?: string;
  err?: string;
  error?: string;
}

interface RawAppList {
  ok?: boolean;
  code?: number;
  out?: string;
  err?: string;
}

export class Bridge {
  // 默认走星枢本机网关；使用方从「中枢」页复制令牌后 configure({ token }) 即可
  private static endpoint: string = 'http://127.0.0.1:18790';
  private static token: string = '';
  private static lastError: string = '';

  static configure(cfg: BridgeConfig): void {
    const ep: string | undefined = cfg.endpoint;
    if (ep !== undefined) {
      let e: string = ep.trim();
      while (e.length > 1 && e.charAt(e.length - 1) === '/') {
        e = e.substring(0, e.length - 1);
      }
      if (e.length > 0) {
        Bridge.endpoint = e;
      }
    }
    const tk: string | undefined = cfg.token;
    if (tk !== undefined) {
      Bridge.token = tk.trim();
    }
  }

  static isConfigured(): boolean {
    return Bridge.endpoint.length > 0;
  }

  static getEndpoint(): string {
    return Bridge.endpoint;
  }

  static hasToken(): boolean {
    return Bridge.token.length > 0;
  }

  static getLastError(): string {
    return Bridge.lastError;
  }

  /** 串行化 + 最小间隔：星枢是单队列，并发会把整条通道压死 */
  private static queue: Promise<void> = Promise.resolve();
  private static lastAt: number = 0;
  private static readonly MIN_GAP_MS: number = 300;

  private static async request(path: string, method: http.RequestMethod,
                               body: string, readTimeout: number): Promise<HttpResult> {
    const first: HttpResult = await Bridge.enqueue(path, method, body, readTimeout);
    // [SP-SHIZUKU-RELAY] 只自动重试只读/幂等请求；/v1/shell 这类可能有副作用的调用
    // 在响应丢失时重放会重复执行，必须交给调用方决定是否重试。
    const idempotent: boolean = method === http.RequestMethod.GET || path === '/v1/ping' ||
      path === '/v1/capabilities';
    if (!idempotent || first.ok || first.errorCode !== BridgeErrorCode.STARPIVOT_DOWN) {
      return first;
    }
    // 星枢偶尔卡住，隔一会儿重试一次（只重试连接类失败）
    await new Promise<void>((resolve: () => void) => {
      setTimeout(() => resolve(), 500);
    });
    return await Bridge.enqueue(path, method, body, readTimeout);
  }

  private static async enqueue(path: string, method: http.RequestMethod,
                               body: string, readTimeout: number): Promise<HttpResult> {
    const job: Promise<HttpResult> = Bridge.queue.then(async (): Promise<HttpResult> => {
      const wait: number = Bridge.MIN_GAP_MS - (Date.now() - Bridge.lastAt);
      if (wait > 0) {
        await new Promise<void>((resolve: () => void) => {
          setTimeout(() => resolve(), wait);
        });
      }
      Bridge.lastAt = Date.now();
      return await Bridge.doRequest(path, method, body, readTimeout);
    });
    Bridge.queue = job.then((): void => {
    }, (): void => {
    });
    return await job;
  }

  private static async doRequest(path: string, method: http.RequestMethod,
                                 body: string, readTimeout: number): Promise<HttpResult> {
    if (!Bridge.isConfigured()) {
      return { ok: false, status: 0, text: '', errorCode: BridgeErrorCode.NOT_CONFIGURED };
    }
    const req = http.createHttp();
    try {
      const headers: Record<string, string> = {
        'Content-Type': 'application/json',
        // 星枢 1.2.7.x 的网关对长连接处理不稳，强制每次新连接
        'Connection': 'close'
      };
      if (Bridge.token.length > 0) {
        headers['X-StarPivot-Token'] = Bridge.token;
      }
      // 硬超时兜底：http 模块在网关半死（连上但不回包）时不一定按 readTimeout 返回，
      // 这里再套一层 Promise.race，保证调用方最多等 readTimeout + 2 秒。
      let timer: number = -1;
      const guard: Promise<http.HttpResponse> = new Promise<http.HttpResponse>(
        (resolve: (v: http.HttpResponse) => void, reject: (e: Error) => void) => {
          timer = setTimeout(() => {
            reject(new Error('E_TIMEOUT'));
          }, readTimeout + 2000);
        });
      let res: http.HttpResponse;
      try {
        const call: Promise<http.HttpResponse> = req.request(Bridge.endpoint + path, {
          method: method,
          header: headers,
          extraData: body,
          connectTimeout: 3000,
          readTimeout: readTimeout
        });
        res = await Promise.race<http.HttpResponse>([call, guard]);
      } finally {
        if (timer >= 0) {
          clearTimeout(timer);
        }
      }
      const code: number = res.responseCode;
      const text: string = typeof res.result === 'string' ? (res.result as string) : '';
      if (code === 401) {
        Bridge.lastError = BridgeErrorCode.TOKEN_INVALID;
        return { ok: false, status: code, text: text, errorCode: BridgeErrorCode.TOKEN_INVALID };
      }
      if (code !== 200) {
        Bridge.lastError = 'HTTP ' + code;
        return { ok: false, status: code, text: text, errorCode: BridgeErrorCode.BAD_RESPONSE };
      }
      Bridge.lastError = '';
      return { ok: true, status: code, text: text, errorCode: BridgeErrorCode.OK };
    } catch (e) {
      Bridge.lastError = BridgeErrorCode.STARPIVOT_DOWN;
      return { ok: false, status: 0, text: '', errorCode: BridgeErrorCode.STARPIVOT_DOWN };
    } finally {
      req.destroy();
    }
  }

  /** 一次请求同时拿到「活着」和版本号，省一次调用（星枢单队列，调用越少越稳） */
  static async pingInfo(): Promise<PingInfo> {
    const r: HttpResult = await Bridge.request('/v1/ping', http.RequestMethod.GET, '', 5000);
    if (!r.ok) {
      return { ok: false, version: '' };
    }
    try {
      const p: RawPing = JSON.parse(r.text) as RawPing;
      return { ok: p.ok === true, version: p.version === undefined ? '' : p.version };
    } catch (e) {
      return { ok: false, version: '' };
    }
  }

  /** GET /v1/ping：免令牌，用来判断星枢是否活着 */
  static async ping(): Promise<boolean> {
    const r: HttpResult = await Bridge.request('/v1/ping', http.RequestMethod.GET, '', 5000);
    if (!r.ok) {
      return false;
    }
    try {
      const p: RawPing = JSON.parse(r.text) as RawPing;
      return p.ok === true;
    } catch (e) {
      return false;
    }
  }

  /** 版本号来自 /v1/ping；拿不到返回空串 */
  static async version(): Promise<string> {
    const r: HttpResult = await Bridge.request('/v1/ping', http.RequestMethod.GET, '', 5000);
    if (!r.ok) {
      return '';
    }
    try {
      const p: RawPing = JSON.parse(r.text) as RawPing;
      return p.version === undefined ? '' : p.version;
    } catch (e) {
      return '';
    }
  }

  /** 带令牌探活：401 说明令牌不对；成功返回能力列表 */
  static async capabilities(): Promise<string[]> {
    const r: HttpResult = await Bridge.request('/v1/capabilities', http.RequestMethod.GET, '', 8000);
    if (!r.ok) {
      return [];
    }
    try {
      const c: RawCaps = JSON.parse(r.text) as RawCaps;
      return c.caps === undefined ? [] : c.caps;
    } catch (e) {
      return [];
    }
  }

  /** 带令牌才能通过：用来实现 Shizuku.checkSelfPermission() */
  static async authorized(): Promise<boolean> {
    const caps: string[] = await Bridge.capabilities();
    return caps.length > 0;
  }

  /** POST /v1/shell：核心执行入口，30 秒服务端上限，这里给 35 秒读超时 */
  static async shell(cmd: string): Promise<ShellResult> {
    const body: string = '{"cmd":' + JSON.stringify(cmd) + '}';
    const r: HttpResult = await Bridge.request('/v1/shell', http.RequestMethod.POST, body, 35000);
    if (!r.ok) {
      return { ok: false, code: -1, out: '', err: r.errorCode, errorCode: r.errorCode };
    }
    try {
      const sr: RawShell = JSON.parse(r.text) as RawShell;
      const code: number = sr.code === undefined ? -1 : sr.code;
      const out: string = sr.out === undefined ? '' : sr.out;
      let err: string = '';
      if (sr.err !== undefined) {
        err = sr.err;
      } else if (sr.error !== undefined) {
        err = sr.error;
      }
      if (sr.ok === false) {
        const ec: string = err.indexOf('shell 端点未开启') >= 0
          ? BridgeErrorCode.SHELL_OFF : BridgeErrorCode.BAD_RESPONSE;
        return { ok: false, code: code, out: out, err: err, errorCode: ec };
      }
      return { ok: true, code: code, out: out, err: err, errorCode: BridgeErrorCode.OK };
    } catch (e) {
      return { ok: false, code: -1, out: '', err: r.text, errorCode: BridgeErrorCode.BAD_RESPONSE };
    }
  }

  /**
   * 最佳努力的「已安装包」探测：读 /v1/app/list 的 out 文本，按行取 bundleName。
   * 注意：拿到的是鸿蒙宿主侧的包，不是卓易通容器里的 Android 包（见兼容矩阵）。
   */
  static async installedPackages(): Promise<string[]> {
    const r: HttpResult = await Bridge.request('/v1/app/list', http.RequestMethod.GET, '', 20000);
    if (!r.ok) {
      return [];
    }
    try {
      const a: RawAppList = JSON.parse(r.text) as RawAppList;
      const out: string = a.out === undefined ? '' : a.out;
      const lines: string[] = out.split('\n');
      const names: string[] = [];
      for (let i = 0; i < lines.length; i++) {
        const line: string = lines[i].trim();
        if (line.length === 0) {
          continue;
        }
        if (line.indexOf('.') > 0 && line.indexOf(' ') < 0 && line.indexOf('@@') < 0) {
          names.push(line);
        }
      }
      return names;
    } catch (e) {
      return [];
    }
  }
}
