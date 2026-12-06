import { fileIo as fs } from '@kit.CoreFileKit';

/**
 * 后台常驻（无界面 worker）的共享契约。
 *
 * 主模块与 entry_test 工作模块都 import 这个文件，保证两端对
 * 「文件名 / 心跳窗口 / 启动参数」的理解完全一致 —— 两端唯一的
 * 通信介质就是同一个沙箱目录里的这几个文件。
 */

/** 工作模块名（ohosTest 构建出来的 entry_test） */
export const WORKER_MODULE: string = 'entry_test';
/** 工作模块的测试运行器类名，必须与 testrunner 目录下的类同名 */
export const WORKER_RUNNER: string = 'OpenHarmonyTestRunner';
/** 启动模式：aa test -s mode worker */
export const WORKER_MODE: string = 'worker';
/** 内嵌在 rawfile 里的 worker 产物名 */
export const WORKER_RAW_HAP: string = 'starpivot-worker.hap';
export const WORKER_RAW_JSON: string = 'starpivot-worker.json';
/** 安装回执：记录已装 worker 的 sha256，避免每次激活都重传 */
export const RECEIPT_FILE: string = 'installed-worker.sha256';
/** 心跳文件（工作模块写、主模块读） */
export const STATUS_FILE: string = 'background-status.json';
/** 停止标记（主模块写、工作模块读，读到就自行退出） */
export const STOP_FILE: string = 'background-stop.flag';

/**
 * 网关配置的共享传递文件。
 *
 * 为什么不用 preferences：HarmonyOS 的 preferences 是**按模块隔离**的
 * （实测落在 haps/entry/preferences/ 下），worker 跑在 entry_test 模块里，
 * 用它自己的 context 去 getPreferences('starpivot') 读到的是另一个目录 ——
 * 于是 token / port 全是空的，worker 只能 "读不到网关配置，仅维持心跳"。
 *
 * files 目录则是 base 级共享（/data/app/el2/100/base/<bundle>/files/），
 * 同 bundle 的所有模块都能读写，状态文件与停止标记也正是靠它工作的。
 */
export const API_CONFIG_FILE: string = 'api-config.json';

/** 网关配置的结构，主模块写、工作模块读 */
export class ApiConfig {
  apiOn: boolean = false;
  apiPort: number = 18790;
  token: string = '';
  apiShell: boolean = false;
  listenAll: boolean = false;
  updatedAt: number = 0;
}

/** 心跳间隔 */
export const HEARTBEAT_MS: number = 2000;
/** 超过这个时间没有心跳就判离线（心跳间隔的 3 倍） */
export const ONLINE_WINDOW_MS: number = 6000;
/** aa test 允许的最长会话秒数，0 表示不限时 */
export const MAX_RUN_SECONDS: number = 43200;

/**
 * 工作模块的运行状态。整份对象序列化进 STATUS_FILE。
 * 主模块只读不写这个文件，避免两个进程互相覆盖。
 */
export class BackgroundStatus {
  running: boolean = false;
  /** 本次会话开始时刻 */
  startedAt: number = 0;
  /** 会话截止时刻，0 = 不限时 */
  expiresAt: number = 0;
  /** 最近一次心跳时刻 */
  heartbeatAt: number = 0;
  /** 实际监听端口，0 = 没托管网关 */
  port: number = 0;
  /** 是否正在托管 HTTP 网关 */
  serving: boolean = false;
  /** idle / serving / waiting / finished / error */
  state: string = 'idle';
  message: string = '';
  errorCode: string = '';
  /** 本次会话已处理的 HTTP 请求数 */
  servedCount: number = 0;
  /** 当前走的通道：local（本机 hdcd）/ pc（电脑 broker）/ none */
  channel: string = 'none';
}

/**
 * 判活：必须是 running、有心跳、心跳在窗口内，且没超过会话截止时间。
 * 时间回拨（age < 0）一律判离线，宁可多激活一次也不假装在线。
 */
export function isOnline(st: BackgroundStatus, now: number = Date.now()): boolean {
  if (st === null || st === undefined) {
    return false;
  }
  const age: number = now - st.heartbeatAt;
  return st.running === true && st.heartbeatAt > 0 && age >= 0 && age <= ONLINE_WINDOW_MS &&
    (st.expiresAt === 0 || now < st.expiresAt);
}

/** 先写 .tmp 再 rename：任何时刻读到的都是完整 JSON，不会读到半截 */
export function writeTextAtomic(path: string, text: string): void {
  const f: fs.File = fs.openSync(path + '.tmp', fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(f.fd, text);
  } finally {
    fs.closeSync(f);
  }
  fs.renameSync(path + '.tmp', path);
}

/** 删文件但永不抛异常：清理路径不该把主流程带崩 */
export function removeQuietly(path: string): void {
  try {
    if (fs.accessSync(path)) {
      fs.unlinkSync(path);
    }
  } catch (e) {
  }
}
