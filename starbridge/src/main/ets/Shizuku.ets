import { Bridge, BridgeConfig, ShellResult, BridgeErrorCode } from './Bridge';

/**
 * Shizuku 形状的门面。
 *
 * 和 Android 上的 Shizuku 不是同一回事：这里没有 Binder、没有跨进程权限，
 * 只有「星桥 → StarPivot → hdcd → shell」这一条 HTTP 链路。
 * 保留同名方法是为了让从 Shizuku 迁过来的代码少改，语义差异见 docs/compat-matrix.md。
 */

function shellQuote(s: string): string {
  if (s.length === 0) {
    return "''";
  }
  if (/^[A-Za-z0-9_\-./:=]+$/.test(s)) {
    return s;
  }
  return "'" + s.split("'").join("'\\''") + "'";
}

/** 简单进程句柄：底层是一次 /v1/shell 调用，不是真正的常驻进程 */
export class Process {
  private cmdline: string = '';
  private result: ShellResult | null = null;
  private inflight: Promise<ShellResult> | null = null;

  constructor(cmdline: string) {
    this.cmdline = cmdline;
  }

  private async ensure(): Promise<ShellResult> {
    if (this.result !== null) {
      return this.result;
    }
    // 缓存 in-flight Promise：并发 waitFor/getStdout 只发起一次 shell 调用。
    if (this.inflight === null) {
      this.inflight = Bridge.shell(this.cmdline);
    }
    try {
      const r: ShellResult = await this.inflight;
      this.result = r;
      return r;
    } finally {
      this.inflight = null;
    }
  }

  /** 对应 java.lang.Process.waitFor()：返回退出码（拿不到返回 -1） */
  async waitFor(): Promise<number> {
    const r: ShellResult = await this.ensure();
    return r.ok ? r.code : -1;
  }

  async getStdout(): Promise<string> {
    const r: ShellResult = await this.ensure();
    return r.out;
  }

  async getStderr(): Promise<string> {
    const r: ShellResult = await this.ensure();
    return r.err;
  }

  /** 结果里带 StarPivot 错误码时给出原始码，便于调用方分支 */
  async getErrorCode(): Promise<string> {
    const r: ShellResult = await this.ensure();
    return r.errorCode;
  }

  /** 丢弃结果（不代表杀掉设备上的进程） */
  destroy(): void {
    this.result = null;
    this.inflight = null;
  }
}

export class Shizuku {
  /** 配置 StarPivot 地址与令牌（令牌由使用方从星枢界面复制） */
  static configure(cfg: BridgeConfig): void {
    Bridge.configure(cfg);
  }

  static isConfigured(): boolean {
    return Bridge.isConfigured();
  }

  /** 对应 Shizuku.pingBinder()：星枢在不在 */
  static async pingBinder(): Promise<boolean> {
    return await Bridge.ping();
  }

  /** 星枢版本号；拿不到返回空串 */
  static async getVersion(): Promise<string> {
    return await Bridge.version();
  }

  /**
   * 执行身份；鸿蒙侧永远是宿主的 shell uid=2000，不是容器里的 uid。
   *
   * 为什么不直接用 `id -u`：星枢的 shell 通道偶发回包污染（短输出会带上前一条命令的残留字符，
   * 实测见过 "+,2000" 和 "2000\n."），`id -u` 的裸数字解析会失败。这里改用 `id` 的
   * `uid=(\d+)` 结构化解析，并对只读命令重试两次。
   */
  static async getUid(): Promise<number> {
    // 主路径：`id` 里找 uid=(d+)，对残留字符免疫
    for (let attempt = 0; attempt < 3; attempt++) {
      const r: ShellResult = await Bridge.shell('id');
      if (r.ok) {
        const i: number = r.out.indexOf('uid=');
        if (i >= 0) {
          const n: number = parseInt(r.out.substring(i + 4), 10);
          if (!isNaN(n)) {
            return n;
          }
        }
      }
      await new Promise<void>((resolve: () => void) => {
        setTimeout(() => { resolve(); }, 250);
      });
    }
    // 兜底：`id -u` 短输出可能被污染（实测 "+,2000"），剥掉非数字并做范围检查
    for (let attempt = 0; attempt < 2; attempt++) {
      const r2: ShellResult = await Bridge.shell('id -u');
      if (r2.ok) {
        const digits: string = r2.out.replace(/[^0-9]/g, '');
        if (digits.length > 0) {
          const n2: number = parseInt(digits, 10);
          if (!isNaN(n2) && n2 > 0 && n2 < 100000) {
            return n2;
          }
        }
      }
      await new Promise<void>((resolve: () => void) => {
        setTimeout(() => { resolve(); }, 250);
      });
    }
    return -1;
  }

  /** 对应 Shizuku.checkSelfPermission()：配置了地址且令牌可用 */
  static async checkSelfPermission(): Promise<boolean> {
    return await Bridge.authorized();
  }

  /**
   * 对应 Shizuku.requestPermission()：鸿蒙侧没有运行时授权弹窗，
   * 授权动作是在星枢「授权」页批准，或使用方直接配置有效令牌；这里只回报当前是否已配置令牌。
   */
  static async requestPermission(): Promise<boolean> {
    return await Bridge.authorized();
  }

  /** 直接执行一条 shell 命令 */
  static async exec(cmd: string): Promise<ShellResult> {
    return await Bridge.shell(cmd);
  }

  /** 对应 Shizuku.newProcess(...)：拼成一条 sh -c 命令交给 /v1/shell */
  static newProcess(cmd: string, args?: string[], env?: string[], dir?: string): Process {
    const parts: string[] = [];
    if (env !== undefined && env.length > 0) {
      parts.push('env');
      for (let i = 0; i < env.length; i++) {
        parts.push(shellQuote(env[i]));
      }
    }
    parts.push(shellQuote(cmd));
    if (args !== undefined) {
      for (let i = 0; i < args.length; i++) {
        parts.push(shellQuote(args[i]));
      }
    }
    let line: string = parts.join(' ');
    if (dir !== undefined && dir.length > 0) {
      line = 'cd ' + shellQuote(dir) + ' && ' + line;
    }
    return new Process(line);
  }

  /** 宿主侧已安装包（不是容器里的 Android 包） */
  static async getInstalledPackages(): Promise<string[]> {
    return await Bridge.installedPackages();
  }

  /** 该方法在鸿蒙侧无对应实现：明确报错，不假装成功 */
  static unsupported(): ShellResult {
    return {
      ok: false,
      code: -1,
      out: '',
      err: 'BinderWrapper / transactRemote 在鸿蒙侧没有对应实现，请改用星枢的具体能力端点',
      errorCode: BridgeErrorCode.UNSUPPORTED
    };
  }
}
