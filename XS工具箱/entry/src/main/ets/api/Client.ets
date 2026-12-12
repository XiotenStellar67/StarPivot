/**
 * 星枢网关客户端。
 *
 * 这个文件是 XS工具箱 与星枢本体之间**唯一**的网络出口：
 * 所有请求都打到 127.0.0.1 上的 /v1/* 接口，页面层不直接碰 http。
 *
 * 抽出来单独成文件的原因：
 *   1. 原来和 UI 挤在同一个 4000 行文件里，改一行接口要翻半天；
 *   2. 端点、令牌、超时、401/403 语义集中在这里，排查问题只看一处；
 *   3. 后续要做批量自检 / 命令行复用，这层能直接 import。
 *
 * 端点可变（用户在「连接」页填端口与令牌），所以用 Api.setEndpoint()
 * 而不是导出可写变量 —— ESM 的 export let 只能在本模块赋值，
 * 跨模块写会失效或报错。
 */

import { http } from '@kit.NetworkKit';

/** 网关端点。用户可在「连接」页改端口与令牌，改完调 setEndpoint。 */
export class Api {
  /** 星枢网关端口，默认 18790 */
  static port: string = '18790';
  /** 访问令牌，空串表示还没配 */
  static token: string = '';

  /** 设置端点。port 传空则回落默认值，避免填成 "http://127.0.0.1:" 这种半截地址 */
  static setEndpoint(port: string, token: string): void {
    Api.port = port !== undefined && port.length > 0 ? port : '18790';
    Api.token = token === undefined ? '' : token;
  }
}

export interface Rel {
  ok: boolean;
  code?: number;
  out?: string;
  err?: string;
  error?: string;
  count?: number;
  items?: ProcessItem[];
  base64?: string;
  mime?: string;
  json?: string;
  size?: number;
  caps?: string[];
  service?: string;
  version?: string;
  broker?: boolean;
  keepAlive?: string;
  port?: number;
  /** [SP-AUTH] /v1/auth/self 的回包里带总开关状态 */
  enabled?: boolean;
  /** 已分类端点数量，自检时顺带展示覆盖率 */
  classified?: number;
  /** 403 回包里的能力名与请求 id */
  capLabel?: string;
  requestId?: string;
}

export interface ProcessItem {
  pid: number;
  name: string;
  uid: string;
}

export interface HealthInfo {
  sn: string;
  hdc: string;
}

export class ExecResult {
  code: number = 0;
  out: string = '';
  err: string = '';

  constructor(code: number, out: string, err: string) {
    this.code = code;
    this.out = out;
    this.err = err;
  }
}

export interface B64Req {
  path: string;
  expect: number;
}

export interface FileItem {
  name: string;
  isDir: boolean;
  size: string;
  mode: string;
}

export interface AppEntry {
  bundleName: string;
  label: string;
}

export interface DfxCase {
  label: string;
  cmd: string;
  timeout: number;
}

/** 唯一网络出口：所有请求都打到 127.0.0.1 的星枢网关 */
export async function callApi(path: string, body: string, timeout: number = 30000): Promise<Rel> {
  const req = http.createHttp();
  const hd: Record<string, string> = {
    'Content-Type': 'application/json',
    'X-StarPivot-Token': Api.token,
    // [SP-AUTH] 自报身份：星枢的授权弹窗靠这个显示「谁在申请」。
    // 这只是声明，不是凭证 —— 星枢对它的可信度有明确标注。
    'X-StarPivot-Caller': 'XS工具箱'
  };
  const opt: http.HttpRequestOptions = {
    method: http.RequestMethod.POST,
    header: hd,
    extraData: body,
    connectTimeout: timeout < 4000 ? timeout : 4000,
    readTimeout: timeout
  };
  let txt: string = '';
  try {
    const res = await req.request('http://127.0.0.1:' + Api.port + path, opt);
    if (typeof res.result === 'string') {
      txt = res.result as string;
    }
    if (res.responseCode === 401) {
      req.destroy();
      const bad: Rel = { ok: false, code: 401, error: '令牌不匹配（401），请回星枢「接口」页重新复制' };
      return bad;
    }
    // [SP-AUTH] 403 = 星枢要求授权。后端已经写好给人看的中文提示（含能力名与操作指引），
    // 直接透传比在客户端另编一句更准 —— 客户端不知道对方的分组表长什么样。
    if (res.responseCode === 403) {
      req.destroy();
      let why: string = '';
      let cap: string = '';
      try {
        const o: Record<string, string> = JSON.parse(txt) as Record<string, string>;
        const e: string | undefined = o['error'];
        const c: string | undefined = o['capLabel'];
        why = typeof e === 'string' ? e : '';
        cap = typeof c === 'string' ? c : '';
      } catch (e) {
      }
      const denied: Rel = {
        ok: false,
        code: 403,
        error: (why.length > 0 ? why
          : ('未被授权调用（' + (cap.length > 0 ? cap : path) + '），请到星枢「授权」页批准后重试'))
          + '\n（本次操作未执行）'
      };
      return denied;
    }
  } catch (e) {
    req.destroy();
    const dead: Rel = { ok: false, error: '连不上 127.0.0.1:' + Api.port + '，请先打开星枢并启动本地网关' };
    return dead;
  }
  req.destroy();
  if (txt.length === 0) {
    const empty: Rel = { ok: false, error: '响应为空' };
    return empty;
  }
  let rel: Rel = { ok: false, error: '响应不是 JSON' };
  try {
    rel = JSON.parse(txt) as Rel;
  } catch (e) {
    rel = { ok: false, error: '响应不是 JSON：' + txt.substring(0, 120) };
  }
  return rel;
}

export function relText(r: Rel): string {
  if (r.error !== undefined && r.error.length > 0) {
    return r.error;
  }
  if (r.err !== undefined && r.err.length > 0) {
    return r.err;
  }
  if (r.ok) {
    return 'ok';
  }
  return '调用失败';
}

export function toExec(r: Rel): ExecResult {
  const out: string = r.out === undefined ? '' : r.out;
  const err: string = r.err === undefined ? '' : r.err;
  if (r.error !== undefined && r.error.length > 0) {
    return new ExecResult(-1, out, r.error);
  }
  const code: number = r.code === undefined ? (r.ok ? 0 : -1) : r.code;
  return new ExecResult(code, out, err);
}

/**
 * Gateway：与星枢本体的同名类接口完全一致，但这里不发本地命令，
 * 而是把每个调用翻译成一次 127.0.0.1 上的 HTTP 请求。
 * 页面代码因此可以原样复用。
 */
export class Gateway {
  /** 上一次失败的原因，供界面直接展示 */
  static lastError: string = '';

  static async health(): Promise<HealthInfo | null> {
    const r: Rel = await callApi('/v1/ping', '{}');
    if (!r.ok) {
      Gateway.lastError = relText(r);
      return null;
    }
    const h: HealthInfo = { sn: '127.0.0.1:' + Api.port, hdc: 'r' + (r.version === undefined ? '?' : r.version) };
    return h;
  }

  static async exec(cmd: string, timeout: number): Promise<ExecResult> {
    return toExec(await callApi('/v1/shell', '{"cmd":' + JSON.stringify(cmd) + '}'));
  }

  static async execMarked(cmd: string, timeout: number): Promise<ExecResult> {
    return Gateway.exec(cmd, timeout);
  }

  static async deviceInfo(): Promise<ExecResult> {
    return toExec(await callApi('/v1/device', '{}'));
  }

  static async capture(w: number, h: number): Promise<string> {
    const r: Rel = await callApi('/v1/screen/capture',
      '{"width":' + String(w) + ',"height":' + String(h) + '}');
    if (!r.ok || r.base64 === undefined) {
      Gateway.lastError = relText(r);
      return '';
    }
    return r.base64;
  }

  static async tap(x: number, y: number): Promise<ExecResult> {
    return toExec(await callApi('/v1/screen/tap', '{"x":' + String(x) + ',"y":' + String(y) + '}'));
  }

  static async swipe(x1: number, y1: number, x2: number, y2: number, d: number): Promise<ExecResult> {
    return toExec(await callApi('/v1/screen/swipe', '{"x1":' + String(x1) + ',"y1":' + String(y1) +
      ',"x2":' + String(x2) + ',"y2":' + String(y2) + ',"duration":' + String(d) + '}'));
  }

  static async keyEvent(k: string): Promise<ExecResult> {
    return toExec(await callApi('/v1/screen/key', '{"key":' + JSON.stringify(k) + '}'));
  }

  static async inputText(t: string): Promise<ExecResult> {
    return toExec(await callApi('/v1/screen/text', '{"text":' + JSON.stringify(t) + '}'));
  }

  static async wake(): Promise<ExecResult> {
    return toExec(await callApi('/v1/screen/wake', '{}'));
  }

  static async unlock(pin: string, delay: number, gap: number, w: number, h: number, off: boolean): Promise<ExecResult> {
    return toExec(await callApi('/v1/screen/unlock', '{"delay":' + String(delay) + ',"gap":' + String(gap) +
      ',"off":' + (off ? 'true' : 'false') + '}'));
  }

  static async processText(): Promise<ExecResult> {
    const r: Rel = await callApi('/v1/process/list', '{}');
    if (!r.ok || r.items === undefined) {
      return toExec(r);
    }
    return new ExecResult(0, JSON.stringify(r.items), '');
  }

  static parseProcess(text: string): ProcessItem[] {
    const out: ProcessItem[] = [];
    const t: string = text.trim();
    if (t.startsWith('[')) {
      try {
        const arr: ProcessItem[] = JSON.parse(t) as ProcessItem[];
        return arr;
      } catch (e) {
        return out;
      }
    }
    const lines: string[] = t.split('\n');
    for (let i = 0; i < lines.length; i++) {
      const cols: string[] = lines[i].trim().split(' ');
      const keep: string[] = [];
      for (let k = 0; k < cols.length; k++) {
        if (cols[k].length > 0) {
          keep.push(cols[k]);
        }
      }
      if (keep.length < 3) {
        continue;
      }
      const pid: number = parseInt(keep[1]);
      if (isNaN(pid)) {
        continue;
      }
      const it: ProcessItem = { pid: pid, name: keep[keep.length - 1], uid: keep[0] };
      out.push(it);
    }
    return out;
  }

  static async killProcess(pid: number): Promise<ExecResult> {
    return toExec(await callApi('/v1/process/kill', '{"pid":' + String(pid) + '}'));
  }

  static async procDetail(pid: number): Promise<ExecResult> {
    return toExec(await callApi('/v1/process/detail', '{"pid":' + String(pid) + '}'));
  }

  static async listDir(p: string): Promise<ExecResult> {
    return toExec(await callApi('/v1/file/list', '{"path":' + JSON.stringify(p) + '}'));
  }

  static async readFile(p: string): Promise<ExecResult> {
    return toExec(await callApi('/v1/file/read', '{"path":' + JSON.stringify(p) + '}'));
  }

  static async writeFile(p: string, c: string): Promise<ExecResult> {
    return toExec(await callApi('/v1/file/write', '{"path":' + JSON.stringify(p) +
      ',"content":' + JSON.stringify(c) + '}'));
  }

  static async removeFile(p: string): Promise<ExecResult> {
    return toExec(await callApi('/v1/file/remove', '{"path":' + JSON.stringify(p) + '}'));
  }

  static async appList(): Promise<ExecResult> {
    return toExec(await callApi('/v1/app/list', '{}'));
  }

  static async appDetail(b: string): Promise<ExecResult> {
    const r: Rel = await callApi('/v1/app/detail', '{"bundle":' + JSON.stringify(b) + '}');
    if (!r.ok) {
      return toExec(r);
    }
    return new ExecResult(0, r.json === undefined ? '' : r.json, '');
  }

  static async startApp(b: string): Promise<ExecResult> {
    return toExec(await callApi('/v1/app/start', '{"bundle":' + JSON.stringify(b) + '}'));
  }

  static async forceStop(b: string): Promise<ExecResult> {
    return toExec(await callApi('/v1/app/stop', '{"bundle":' + JSON.stringify(b) + '}'));
  }

  static async uninstall(b: string): Promise<ExecResult> {
    return toExec(await callApi('/v1/app/uninstall', '{"bundle":' + JSON.stringify(b) + '}'));
  }

  static async install(p: string, replace: boolean): Promise<ExecResult> {
    return toExec(await callApi('/v1/app/install', '{"path":' + JSON.stringify(p) +
      ',"replace":' + (replace ? 'true' : 'false') + '}'));
  }

  static async cleanBundle(b: string, mode: string): Promise<ExecResult> {
    return toExec(await callApi('/v1/app/clean', '{"bundle":' + JSON.stringify(b) +
      ',"mode":' + JSON.stringify(mode) + '}'));
  }

  static async sharedLibs(): Promise<ExecResult> {
    return toExec(await callApi('/v1/app/shared', '{}'));
  }

  static async quickFix(b: string): Promise<ExecResult> {
    return toExec(await callApi('/v1/app/patch', '{"bundle":' + JSON.stringify(b) + '}'));
  }

  static async sysParams(): Promise<ExecResult> {
    return toExec(await callApi('/v1/device/params', '{}'));
  }

  static async storage(): Promise<ExecResult> {
    return toExec(await callApi('/v1/device/storage', '{}'));
  }

  static async topSnapshot(): Promise<ExecResult> {
    return toExec(await callApi('/v1/device/top', '{}'));
  }

  static async udid(): Promise<ExecResult> {
    return toExec(await callApi('/v1/device/udid', '{}'));
  }

  static async memDump(): Promise<ExecResult> {
    return toExec(await callApi('/v1/device/memory', '{}'));
  }

  static async cpuDump(): Promise<ExecResult> {
    return toExec(await callApi('/v1/device/cpu', '{}'));
  }

  static async cpuFreq(): Promise<ExecResult> {
    return toExec(await callApi('/v1/device/cpufreq', '{}'));
  }

  static async sysCluster(): Promise<ExecResult> {
    return toExec(await callApi('/v1/device/cluster', '{}'));
  }

  static async ifaces(): Promise<ExecResult> {
    return toExec(await callApi('/v1/net/iface', '{}'));
  }

  static async netTraffic(): Promise<ExecResult> {
    return toExec(await callApi('/v1/net/traffic', '{}'));
  }

  static async httpFetch(u: string): Promise<ExecResult> {
    return toExec(await callApi('/v1/net/http', '{"url":' + JSON.stringify(u) + '}'));
  }

  static async sockets(): Promise<ExecResult> {
    return toExec(await callApi('/v1/net/sockets', '{}'));
  }

  static async hilogTail(c: number): Promise<ExecResult> {
    return toExec(await callApi('/v1/log/hilog', '{"count":' + String(c) + '}'));
  }

  static async sysEvents(t: string, d: string, n: string, c: number): Promise<ExecResult> {
    return toExec(await callApi('/v1/log/events', '{"type":' + JSON.stringify(t) +
      ',"domain":' + JSON.stringify(d) + ',"name":' + JSON.stringify(n) + ',"count":' + String(c) + '}'));
  }

  static async crashList(): Promise<ExecResult> {
    return toExec(await callApi('/v1/log/crash', '{}'));
  }

  static async crashDetail(id: string): Promise<ExecResult> {
    return toExec(await callApi('/v1/log/crashDetail', '{"id":' + JSON.stringify(id) + '}'));
  }

  static async dumpUi(): Promise<ExecResult> {
    return toExec(await callApi('/v1/ui/dump', '{}'));
  }

  static async catFaultlogDenied(): Promise<ExecResult> {
    return toExec(await callApi('/v1/log/crash', '{}'));
  }

  /** 取文件 base64（星枢 /v1/file/base64）；失败返回空串 */
  static async pullBase64(p: string, expectSize: number = 0): Promise<string> {
    const req: B64Req = { path: p, expect: expectSize };
    const r: Rel = await callApi('/v1/file/base64', JSON.stringify(req));
    if (r.base64 === undefined || r.base64.length === 0) {
      return '';
    }
    return r.base64;
  }

  static async pullBase(): Promise<string> {
    return '/data/local/tmp';
  }
}

