import { common, bundleManager } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { pasteboard } from '@kit.BasicServicesKit';
import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { display, window } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { DEFAULT_TARGETS, WarmTarget, WarmResult, buildCmd, parseBytes, humanBytes, parseMemDump, MemStat, report } from '../common/WarmUp';

const STORE: string = 'xstools';
/** 长列表最多渲染这么多行：进程/应用动辄上百，全量建节点会明显卡顿 */
const LIST_CAP: number = 240;
/** 星枢网关地址，全应用只在这里改 */
let API_PORT: string = '18790';
let API_TOKEN: string = '';

interface Rel {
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

interface ProcessItem {
  pid: number;
  name: string;
  uid: string;
}

interface HealthInfo {
  sn: string;
  hdc: string;
}

class ExecResult {
  code: number = 0;
  out: string = '';
  err: string = '';

  constructor(code: number, out: string, err: string) {
    this.code = code;
    this.out = out;
    this.err = err;
  }
}

interface B64Req {
  path: string;
  expect: number;
}

/** 唯一网络出口：所有请求都打到 127.0.0.1 的星枢网关 */
async function callApi(path: string, body: string, timeout: number = 30000): Promise<Rel> {
  const req = http.createHttp();
  const hd: Record<string, string> = {
    'Content-Type': 'application/json',
    'X-StarPivot-Token': API_TOKEN,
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
    const res = await req.request('http://127.0.0.1:' + API_PORT + path, opt);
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
    const dead: Rel = { ok: false, error: '连不上 127.0.0.1:' + API_PORT + '，请先打开星枢并启动本地网关' };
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

function relText(r: Rel): string {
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

function toExec(r: Rel): ExecResult {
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
class Gateway {
  static active: string = 'http';
  static lastError: string = '';

  static async init(ctx: common.UIAbilityContext): Promise<void> {
  }

  static async setMode(ctx: common.UIAbilityContext, m: string): Promise<void> {
  }

  static async health(): Promise<HealthInfo | null> {
    const r: Rel = await callApi('/v1/ping', '{}');
    if (!r.ok) {
      Gateway.lastError = relText(r);
      return null;
    }
    const h: HealthInfo = { sn: '127.0.0.1:' + API_PORT, hdc: 'r' + (r.version === undefined ? '?' : r.version) };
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

interface FileItem {
  name: string;
  isDir: boolean;
  size: string;
  mode: string;
}

interface AppEntry {
  bundleName: string;
  label: string;
}

interface DfxCase {
  label: string;
  cmd: string;
  timeout: number;
}

// 主题色：深灰 × 金黄（XS UI 规格）—— 运行期可被「外观设置」改写，所以用 let
let BG: string = '#26262A';
let BG_DEEP: string = '#1F1F22';
let CARD: string = '#333338';
let CARD2: string = '#3D3D44';
let ACCENT: string = '#FFC400';
let ACCENT_DIM: string = '#D9A400';
let ACCENT_SOFT: string = '#3A3418';
let OKC: string = '#FFC400';
let WARN: string = '#A9A9B2';
let TEXT: string = '#F2F2F4';
let MUTED: string = '#A9A9B2';
let LINE: string = '#4A4A52';
let ON_ACCENT: string = '#26262A';
let DEL_BG: string = '#5A2A28';
let DEL_TX: string = '#F2F2F4';
/** 字号缩放：外观设置里的字体大小 */
let FS: number = 1;

function fsz(n: number): number {
  return Math.round(n * FS * 10) / 10;
}

function hexToRgb(s: string): number[] {
  const h: string = s.startsWith('#') ? s.substring(1) : s;
  const r: number = Number.parseInt(h.substring(0, 2), 16);
  const g: number = Number.parseInt(h.substring(2, 4), 16);
  const b: number = Number.parseInt(h.substring(4, 6), 16);
  return [r, g, b];
}

function rgbToHex(r: number, g: number, b: number): string {
  const clamp = (v: number): number => Math.max(0, Math.min(255, Math.round(v)));
  const h2 = (v: number): string => {
    const t: string = clamp(v).toString(16);
    return t.length === 1 ? ('0' + t) : t;
  };
  return '#' + h2(r) + h2(g) + h2(b);
}

/** 让颜色向白/黑偏移一个固定量，用来从背景色推导卡片、描边等层级 */
function shift(s: string, delta: number): string {
  const c: number[] = hexToRgb(s);
  return rgbToHex(c[0] + delta, c[1] + delta, c[2] + delta);
}

interface BgPreset {
  name: string;
  bg: string;
  deep: string;
}

interface AccPreset {
  name: string;
  color: string;
}

const BG_PRESETS: BgPreset[] = [
  { name: '深灰', bg: '#26262A', deep: '#1F1F22' },
  { name: '纯黑', bg: '#111114', deep: '#0B0B0D' },
  { name: '深蓝', bg: '#1B2333', deep: '#151B28' },
  { name: '墨绿', bg: '#1B2621', deep: '#151E1A' },
  { name: '暖褐', bg: '#2A2422', deep: '#211C1A' }
];

const ACC_PRESETS: AccPreset[] = [
  { name: '金黄', color: '#FFC400' },
  { name: '青碧', color: '#33D1C6' },
  { name: '天蓝', color: '#5AA8FF' },
  { name: '品红', color: '#FF7AB6' },
  { name: '草绿', color: '#8ED65C' },
  { name: '橙红', color: '#FF8A4C' }
];

/** 一级导航：0 概览 / 1-7 功能子页 / 8 接口 / 9 关于。宽屏走左侧栏全列，窄屏走底栏前四组 */
const NAV_LABELS: string[] = ['屏幕', '进程', '文件', '应用', '解锁', '诊断', '终端', '连接', '关于'];
const NAV_SUBS: string[] = ['截屏与注入', '进程管理', '文件读写', '应用管理', '亮屏解锁', '诊断自查', 'shell 终端', '端口与令牌', '版本与作者'];

function applyThemeColors(bgIdx: number, accIdx: number): void {
  const bp: BgPreset = BG_PRESETS[bgIdx >= 0 && bgIdx < BG_PRESETS.length ? bgIdx : 0];
  const ap: AccPreset = ACC_PRESETS[accIdx >= 0 && accIdx < ACC_PRESETS.length ? accIdx : 0];
  BG = bp.bg;
  BG_DEEP = bp.deep;
  CARD = shift(bp.bg, 13);
  CARD2 = shift(bp.bg, 23);
  LINE = shift(bp.bg, 44);
  ACCENT = ap.color;
  OKC = ap.color;
  ACCENT_DIM = shift(ap.color, -30);
  ACCENT_SOFT = shift(bp.bg, 34);
  ON_ACCENT = '#1A1A1C';
  const c: number[] = hexToRgb(ap.color);
  // 高亮色偏亮时，其上文字用深色；偏暗时用浅色
  const lum: number = (c[0] * 299 + c[1] * 587 + c[2] * 114) / 1000;
  ON_ACCENT = lum > 150 ? '#17171A' : '#F7F7F8';
  DEL_BG = shift(BG, 20);
  DEL_TX = TEXT;
}

@Entry
@Component
struct Index {
  @State curTab: number = 0;
  // [SP-AUTH] 授权自检结果
  @State authProbing: boolean = false;
  @State authSummary: string = '';
  @State authDenied: string = '';
  /** 「功能」页内的子页选择：0 屏幕 / 1 进程 / 2 文件 / 3 应用 / 4 解锁 / 5 诊断 / 6 终端 */
  @State funcSel: number = 0;
  /** 沉浸式：状态栏、底部手势条各占多高（vp），由系统安全区实时算出 */
  @State winDbg: string = '';
  @State insTop: number = 0;
  @State insBot: number = 0;
  /** 宽屏（>=600vp）时概览的快捷卡排 4 列，窄屏排 2 列 */
  @State wide: boolean = false;
  /** 从 bundleManager 读取的真实版本串，界面上不再硬编码 */
  @State appVer: string = '';

  // ---- 终端页 ----
  @State termCmd: string = '';
  @State termOut: string = '';
  @State termHist: string[] = [];
  @State termCwd: string = '/data/local/tmp';
  @State termBusy: boolean = false;
  @State termMsg: string = '';
  private termScroller: Scroller = new Scroller();
  private termHints: string[] = [
    'ls -l /data/local/tmp',
    'df -h',
    'free -m',
    'ps -A | head -20',
    'hidumper --mem',
    'dumpsys window | head -20',
    'bm dump -a | head -20',
    'hilog -x | tail -20'
  ];
  @State brokerOk: boolean = false;
  @State channel: string = '未连接';
  @State hdcPort: string = '';
  @State connMode: string = 'auto';
  @State sn: string = '未连接';
  @State hdcPath: string = '';
  @State logs: string[] = [];
  @State ident: string = '';
  @State devInfo: string = '';
  @State devOpen: boolean = false;

  @State shot: string = '';
  @State screenBusy: boolean = false;
  /** 触控模式：0 点击 / 1 滑动 / 2 按键 */
  @State touchMode: number = 0;
  @State typeText: string = '';
  /** 截图实际像素尺寸，用于「点图取点」把图上的点换算回屏幕坐标 */
  @State shotWpx: number = 0;
  @State shotHpx: number = 0;
  @State shotBoxW: number = 0;
  @State shotBoxH: number = 0;
  @State markX: number = -1;
  @State markY: number = -1;
  @State tapX: string = '400';
  @State tapY: string = '1200';
  @State swipeX1: string = '400';
  @State swipeY1: string = '1500';
  @State swipeX2: string = '400';
  @State swipeY2: string = '600';
  @State screenMsg: string = '';

  // ---- 内存预热 ----
  /** 正在跑预热 */
  @State warmBusy: boolean = false;
  /** 预热输出报告 */
  @State warmText: string = '';
  /** 预热状态提示 */
  @State warmMsg: string = '';
  /** 已热字节（跨批累加，给用户一个总量感） */
  @State warmTotal: number = 0;
  /** 当前内存快照 */
  @State memStat: MemStat = { totalKB: -1, usedKB: -1, availKB: -1, cacheKB: -1 };
  @State shotW: string = '1600';
  @State shotH: string = '0';
  @State showSettings: boolean = false;
  @State bgIdx: number = 0;
  @State accIdx: number = 0;
  @State fontStep: number = 1;
  @State animOn: boolean = true;
  /** 是否在界面里显示通道 / 端口 / 身份与最近事件这些运行详情 */
  @State diagOn: boolean = false;
  @State themeRev: number = 0;
  @State pageAlpha: number = 1;

  @State processes: ProcessItem[] = [];
  @State procBusy: boolean = false;
  @State procFilter: string = '';
  @State procMsg: string = '';

  @State dirPath: string = '/data/local/tmp';
  @State dirText: string = '';
  @State fileItems: FileItem[] = [];
  @State filePath: string = '/data/local/tmp/starpivot_note.txt';
  @State fileContent: string = '';
  @State fileMsg: string = '';
  @State fileKind: string = 'text';
  @State fileImage: string = '';
  @State fileInfo: string = '';
  @State searchKey: string = '';
  @State searchMsg: string = '';
  @State searchHits: string[] = [];
  /** 文件面板：true 时整页让给编辑器/预览，列表暂时收起 */
  @State fileOpen: boolean = false;
  @State fileBusy: boolean = false;
  @State showHidden: boolean = false;
  /** 上次成功读入内容的路径，用于判断保存前是否需要确认覆盖 */
  @State fileLoadedPath: string = '';

  @State bundle: string = '';
  @State appMsg: string = '';
  @State appText: string = '';
  @State apps: AppEntry[] = [];
  @State appFilter: string = '';
  @State appPicked: string = '';
  @State appBusy: boolean = false;

  @State apiOn: boolean = false;
  @State apiPort: string = '18790';
  /** /v1/shell 是否对第三方应用开放，默认关；开关状态持久化 */
  @State shellOn: boolean = false;
  @State keepOn: boolean = false;
  @State keepMode: string = '';
  @State keepMsg: string = '';
  @State keepBusy: boolean = false;
  @State token: string = '';
  @State apiMsg: string = '';

  @State pinText: string = '';
  @State unlockDelay: string = '800';
  @State unlockGap: string = '300';
  @State unlockMsg: string = '';
  @State offFirst: boolean = false;
  @State unlockBusy: boolean = false;
  @State unlockHelp: boolean = false;

  @State diagMsg: string = '';
  @State diagText: string = '';
  @State diagBusy: boolean = false;
  @State diagAdv: boolean = false;
  @State crashId: string = '';
  @State urlText: string = 'https://www.baidu.com/';

  @State f01Msg: string = '';
  @State f01Verdict: string = '';
  @State f01Text: string = '';
  @State f01Id: string = '';
  @State f01Armed: boolean = false;

  // 沙箱隔离探测（只做存在性检查）
  @State sbxBundle: string = 'com.huawei.hmos.settings';
  @State sbxResult: string = '';
  @State sbxMsg: string = '';

  // DFX 调试工具横向排查（只读）
  @State dfxText: string = '';
  @State dfxRunning: boolean = false;
  @State dfxMsg: string = '';

  // ---- 连接页（端口 / 令牌） ----
  @State portText: string = '18790';
  @State tokenText: string = '';
  @State capCount: number = -1;

  aboutToAppear(): void {
    try {
      const hostCtx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(hostCtx, { name: STORE });
      this.bgIdx = store.getSync('uiBg', 0) as number;
      this.accIdx = store.getSync('uiAcc', 0) as number;
      this.fontStep = store.getSync('uiFont', 1) as number;
      this.animOn = store.getSync('uiAnim', true) as boolean;
      this.diagOn = store.getSync('uiDiag', false) as boolean;
      this.portText = store.getSync('port', '18790') as string;
      this.tokenText = store.getSync('token', '') as string;
      API_PORT = this.portText;
      API_TOKEN = this.tokenText;
      if (API_TOKEN.length === 0) {
        // 还没配令牌：首屏直接给连接页，省得用户找不到入口
        this.curTab = 1;
      }
      applyThemeColors(this.bgIdx, this.accIdx);
      FS = this.fontScaleOf(this.fontStep);
    } catch (e) {
    }
    this.loadVer();
    this.syncChrome();
    this.checkBroker();
  }

  // ---------- 沉浸式布局 ----------

  /** 拿一次窗口安全区：状态栏高度给页头，手势条高度给底栏，两侧页面自己铺到屏幕边缘 */
  private syncChrome(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((w: window.Window) => {
        this.readInsets(w);
        this.syncWindowBg();
        w.on('avoidAreaChange', (d: window.AvoidAreaOptions) => {
          if (d.type === window.AvoidAreaType.TYPE_SYSTEM) {
            this.insTop = d.area.topRect.height > 0 ? px2vp(d.area.topRect.height) : 0;
            this.insBot = d.area.bottomRect.height > 0 ? px2vp(d.area.bottomRect.height) : 0;
          }
        });
      }).catch(() => {
      });
    } catch (e) {
    }
  }

  /** 只有真的开成沉浸式才加内边距；否则窗口本身已经避开系统栏，再加就多出一块空白 */
  private readInsets(w: window.Window): void {
    try {
      if (!w.getWindowProperties().isLayoutFullScreen) {
        this.insTop = 0;
        this.insBot = 0;
        return;
      }
      const a: window.AvoidArea = w.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      this.insTop = a.topRect.height > 0 ? px2vp(a.topRect.height) : 0;
      this.insBot = a.bottomRect.height > 0 ? px2vp(a.bottomRect.height) : 0;
    } catch (e) {
    }
  }

  /**
   * 系统栏与窗口底色对齐。
   * 不再假设沉浸式一定能开：先把系统栏涂成页面底色（纯色不透明），
   * 这样即便系统拒绝沉浸式，上下两条也是页面色而不是白色/黑色，看不出接缝；
   * 只有确认 isLayoutFullScreen 生效后，才把系统栏改成透明让内容真正铺到边缘。
   */
  private syncWindowBg(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((w: window.Window) => {
        w.setWindowBackgroundColor(BG);
        w.setWindowSystemBarProperties({
          statusBarColor: BG,
          statusBarContentColor: TEXT,
          navigationBarColor: BG,
          navigationBarContentColor: TEXT
        });
        w.setWindowLayoutFullScreen(true).then(() => {
          const fs: boolean = w.getWindowProperties().isLayoutFullScreen;
          if (fs) {
            w.setWindowSystemBarProperties({
              statusBarColor: '#00000000',
              statusBarContentColor: TEXT,
              navigationBarColor: '#00000000',
              navigationBarContentColor: TEXT
            });
          }
          this.readInsets(w);
          this.fillWinDbg(w, fs);
          // 部分机型布局要等一帧才生效，回来再对一次
          setTimeout(() => {
            this.readInsets(w);
            this.fillWinDbg(w, w.getWindowProperties().isLayoutFullScreen);
          }, 400);
        }).catch(() => {
          this.readInsets(w);
          this.fillWinDbg(w, false);
        });
      }).catch(() => {
      });
    } catch (e) {
    }
  }

  /** 把窗口实际状态写进设置页那一行，方便在真机上直接看到到底有没有开成沉浸式 */
  private fillWinDbg(w: window.Window, fs: boolean): void {
    try {
      const r: window.Rect = w.getWindowProperties().windowRect;
      this.winDbg = r.width + 'x' + r.height + ' · 沉浸 ' + (fs ? '开' : '关')
        + ' · 栏 ' + Math.round(this.insTop) + '/' + Math.round(this.insBot);
    } catch (e) {
      this.winDbg = '读取失败';
    }
  }
  /** 版本号从包管理器读，避免硬编码在界面里和 app.json5 对不上（上一版就停在 1.2.0） */
  private loadVer(): void {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.appVer = info.versionName + ' (' + info.versionCode + ')';
    } catch (e) {
      this.appVer = '1.2.2 (1002002)';
    }
  }

  private restoreUnlock(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(ctx, { name: 'starpivot' });
      this.pinText = store.getSync('unlockPin', '') as string;
      this.unlockDelay = '' + (store.getSync('unlockDelay', 800) as number);
      this.unlockGap = '' + (store.getSync('unlockGap', 300) as number);
      this.offFirst = store.getSync('unlockOffFirst', false) as boolean;
    } catch (e) {
    }
  }

  private saveUnlock(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(ctx, { name: 'starpivot' });
      store.putSync('unlockPin', this.pinText);
      store.putSync('unlockDelay', Number.parseInt(this.unlockDelay) || 800);
      store.putSync('unlockGap', Number.parseInt(this.unlockGap) || 300);
      store.putSync('unlockOffFirst', this.offFirst);
      store.flush();
    } catch (e) {
    }
  }

  // ---------- 后台保活 ----------

  private async doUnlock(): Promise<void> {
    if (this.pinText.length === 0) {
      this.unlockMsg = '先填锁屏 PIN';
      return;
    }
    if (this.unlockBusy) {
      return;
    }
    this.unlockBusy = true;
    this.saveUnlock();
    this.unlockMsg = '执行中：亮屏 → 上滑 → 输入 PIN…';
    try {
      const d = display.getDefaultDisplaySync();
      const r: ExecResult = await Gateway.unlock(this.pinText,
        Number.parseInt(this.unlockDelay) || 800,
        Number.parseInt(this.unlockGap) || 300, d.width, d.height, this.offFirst);
      this.unlockMsg = r.code === 0 ? '已发送：亮屏 → 上滑 → PIN' : ('失败：' + r.out);
    } catch (e) {
      this.unlockMsg = '异常：' + e;
    }
    this.unlockBusy = false;
  }

  private async doWake(): Promise<void> {
    if (this.unlockBusy) {
      return;
    }
    this.unlockBusy = true;
    this.unlockMsg = '执行中：亮屏…';
    try {
      const r: ExecResult = await Gateway.wake();
      this.unlockMsg = r.code === 0 ? '已点亮屏幕' : ('失败：' + r.out);
    } catch (e) {
      this.unlockMsg = '异常：' + e;
    }
    this.unlockBusy = false;
  }

  private async runDiag(kind: string): Promise<void> {
    if (this.diagBusy) {
      return;
    }
    if (kind === 'http' && this.urlText.trim().length === 0) {
      this.diagMsg = '先填一个 URL';
      return;
    }
    if (kind === 'detail' && this.crashId.trim().length === 0) {
      this.diagMsg = '先填崩溃 record_id（可先点「崩溃记录」看列表）';
      return;
    }
    this.diagBusy = true;
    this.diagMsg = '读取中…';
    let r: ExecResult = await Gateway.memDump();
    if (kind === 'mem') {
      r = await Gateway.memDump();
    } else if (kind === 'cpu') {
      r = await Gateway.cpuDump();
    } else if (kind === 'crash') {
      r = await Gateway.crashList();
    } else if (kind === 'iface') {
      r = await Gateway.ifaces();
    } else if (kind === 'traffic') {
      r = await Gateway.netTraffic();
    } else if (kind === 'cpufreq') {
      r = await Gateway.cpuFreq();
    } else if (kind === 'cluster') {
      r = await Gateway.sysCluster();
    } else if (kind === 'shared') {
      r = await Gateway.sharedLibs();
    } else if (kind === 'http') {
      r = await Gateway.httpFetch(this.urlText);
    } else {
      r = await Gateway.crashDetail(this.crashId);
    }
    this.diagText = r.out;
    this.diagMsg = r.code === 0 ? ('完成 · ' + r.out.length + ' 字符') : ('失败：' + r.out);
    this.diagBusy = false;
    this.log('诊断 ' + kind + ' code ' + r.code);
  }

  // ---------- 内存预热 ----------

  /**
   * 刷新内存快照。
   *
   * 单独成一个方法而不是塞进 runDiag，是因为预热前后都要看一次，
   * 「热了多少」要和「缓存涨了多少」对上才有说服力。
   */
  private async refreshMem(): Promise<void> {
    const r: ExecResult = await Gateway.memDump();
    const st: MemStat = parseMemDump(r.out);
    this.memStat = st;
  }

  /**
   * 跑一轮预热。
   *
   * 逐条串行执行而不是并行：预热本身就是在抢 IO，
   * 并发只会让开机后正忙的系统更卡。每条之间留一点间隔同理。
   */
  private async runWarmUp(): Promise<void> {
    if (this.warmBusy) {
      return;
    }
    this.warmBusy = true;
    this.warmMsg = '预热中…';
    this.warmText = '';

    const before: MemStat = this.memStat;
    const results: WarmResult[] = [];

    for (let i = 0; i < DEFAULT_TARGETS.length; i++) {
      const t: WarmTarget = DEFAULT_TARGETS[i];
      this.warmMsg = '预热中… (' + (i + 1) + '/' + DEFAULT_TARGETS.length + ') ' + t.label;
      const t0: number = Date.now();
      const r: ExecResult = await Gateway.exec(buildCmd(t), 12000);
      const ms: number = Date.now() - t0;
      const bytes: number = parseBytes(r.out);
      const ok: boolean = r.code === 0 && bytes > 0;
      const item: WarmResult = {
        label: t.label,
        ok: ok,
        bytes: bytes,
        ms: ms,
        err: ok ? '' : (r.code !== 0 ? ('code ' + r.code) : '无可读目标')
      };
      results.push(item);
      // 让出一下，避免连跑把界面卡住
      await new Promise<void>((res) => setTimeout(res, 30));
    }

    // 预热后再读一次内存，看缓存有没有涨
    await this.refreshMem();
    const after: MemStat = this.memStat;

    let gained: number = 0;
    if (before.cacheKB > 0 && after.cacheKB > 0) {
      gained = after.cacheKB - before.cacheKB;
    }

    let body: string = report(results);
    if (gained !== 0) {
      body += '\n\n页缓存: ' + (before.cacheKB > 0 ? humanBytes(before.cacheKB * 1024) : '未知') +
        ' → ' + (after.cacheKB > 0 ? humanBytes(after.cacheKB * 1024) : '未知') +
        (gained > 0 ? ('  (+' + humanBytes(gained * 1024) + ')') : '');
    }
    body += '\n\n提示：这次热起来的内容会一直留在内存里，直到系统为别的应用回收它。';

    this.warmText = body;
    let sum: number = 0;
    for (let i = 0; i < results.length; i++) {
      sum = sum + results[i].bytes;
    }
    this.warmTotal = this.warmTotal + sum;
    this.warmMsg = '完成 · 累计热 ' + humanBytes(this.warmTotal);
    this.warmBusy = false;
    this.log('预热完成，共 ' + results.length + ' 项');
  }

  /** 只读内存现状，不动缓存 */
  private async peekMem(): Promise<void> {
    if (this.warmBusy) {
      return;
    }
    this.warmBusy = true;
    this.warmMsg = '读取内存…';
    await this.refreshMem();
    const st: MemStat = this.memStat;
    const lines: string[] = [];
    lines.push('总量  ' + (st.totalKB > 0 ? humanBytes(st.totalKB * 1024) : '未知'));
    lines.push('已用  ' + (st.usedKB > 0 ? humanBytes(st.usedKB * 1024) : '未知') +
      (st.totalKB > 0 && st.usedKB > 0 ? ('  (' + Math.round(st.usedKB * 100 / st.totalKB) + '%)') : ''));
    lines.push('可用  ' + (st.availKB > 0 ? humanBytes(st.availKB * 1024) : '未知'));
    lines.push('缓存  ' + (st.cacheKB > 0 ? humanBytes(st.cacheKB * 1024) : '未知'));
    if (st.totalKB <= 0) {
      lines.push('');
      lines.push('（这台设备的 hidumper 输出格式这里没解析到，');
      lines.push('  可到「诊断」页点「内存全表」看原始输出）');
    }
    this.warmText = lines.join('\n');
    this.warmMsg = '已刷新';
    this.warmBusy = false;
  }

  private tokens(line: string): string[] {
    const out: string[] = [];
    let cur: string = '';
    for (let i = 0; i < line.length; i++) {
      const c: string = line.charAt(i);
      if (c === ' ' || c === '\t' || c === '\r') {
        if (cur.length > 0) {
          out.push(cur);
          cur = '';
        }
      } else {
        cur += c;
      }
    }
    if (cur.length > 0) {
      out.push(cur);
    }
    return out;
  }

  /** F-01 对照自查：直接访问被拒 vs 服务代理可读，并统计记录归属分布 */
  private async runF01(): Promise<void> {
    this.f01Msg = '自查中…';
    this.f01Text = '';
    let catOut: string = '';
    let listOut: string = '';
    const cat: ExecResult = await Gateway.catFaultlogDenied();
    catOut = cat.out;
    const list: ExecResult = await Gateway.crashList();
    listOut = list.out;

    let total: number = 0;
    let own: number = 0;
    let other: number = 0;
    let firstOtherId: string = '';
    const lines: string[] = listOut.split('\n');
    for (let i = 0; i < lines.length; i++) {
      const tk: string[] = this.tokens(lines[i]);
      if (tk.length < 6) {
        continue;
      }
      if (tk[3] !== 'JsError' && tk[3] !== 'LowMemoryKill' && tk[3] !== 'AppFreeze'
        && tk[3] !== 'CppCrash' && tk[3] !== 'ProcessExit') {
        continue;
      }
      total++;
      if (tk[5].startsWith('com.starpivot.xs')) {
        own++;
      } else {
        other++;
        if (firstOtherId.length === 0) {
          firstOtherId = tk[4];
        }
      }
    }

    const catDenied: boolean = catOut.indexOf('Permission denied') >= 0;
    let verdict: string = '';
    if (catDenied && total > 0) {
      verdict = '结论：两条路径策略不一致\n'
        + '· 直接访问 /data/log/faultlog/faultlogger → Permission denied\n'
        + '· hidumper -e --list → 可列 ' + total + ' 条记录（其中非本应用 ' + other + ' 条）\n'
        + '· 同一份数据，一条路径被拒、另一条被允许';
    } else if (!catDenied) {
      verdict = '对照组未得到 Permission denied，本机策略与此前不同，结论不成立。';
    } else {
      verdict = '目录已被拒，但未列出任何崩溃记录，无法形成对照。';
    }
    this.f01Verdict = verdict;
    this.f01Msg = '本应用记录 ' + own + ' 条；非本应用记录 ' + other
      + ' 条（默认不读取，如需取证请手动确认后填入 record_id）';
  }

  /** 单条记录读取：需开关已确认，只在本机屏幕显示 */
  private async runF01Read(): Promise<void> {
    if (!this.f01Armed) {
      return;
    }
    this.f01Text = '读取中…';
    const r: ExecResult = await Gateway.crashDetail(this.f01Id);
    let out: string = r.out;
    if (out.length > 2200) {
      out = out.substring(0, 2200) + '\n…（已截断）';
    }
    this.f01Text = out;
  }

  /**
   * DFX 用例判定：只按输出特征分类，不解析内容、不保存内容。
   * 拒绝 = 明确的权限拒绝特征；空正文 = 有表头无内容；有数据 = 返回了正文。
   */
  private dfxClassify(r: ExecResult): string {
    if (r.code === -1) {
      return '连接失败';
    }
    const merged: string = (r.out + ' ' + r.err).toLowerCase();
    if (merged.indexOf('permission denied') >= 0
      || merged.indexOf('permission check failed') >= 0
      || merged.indexOf('only supported for debug') >= 0
      || merged.indexOf('only support debug') >= 0
      || merged.indexOf('not authorized') >= 0
      || merged.indexOf('not allowed') >= 0
      || merged.indexOf('forbidden') >= 0
      || merged.indexOf('eacces') >= 0) {
      return '拒绝';
    }
    if (r.out.trim().length === 0) {
      return '空正文';
    }
    return '有数据';
  }

  /**
   * DFX 调试工具横向排查：按固定清单依次执行只读命令，
   * 只记录"被拒 / 空正文 / 有数据"和首行摘要，不落盘、不导出、不进 API 列表。
   */
  private async runDfx(): Promise<void> {
    if (this.dfxRunning) {
      return;
    }
    this.dfxRunning = true;
    this.dfxText = '';
    const cases: DfxCase[] = [
      { label: 'hidumper -ls（SystemAbility 清单）', cmd: 'hidumper -ls', timeout: 10000 },
      { label: 'hidumper --mem（全进程内存明细）', cmd: 'hidumper --mem | head -n 120', timeout: 20000 },
      { label: 'hidumper --cpuusage（全局 CPU 负载）', cmd: 'hidumper --cpuusage', timeout: 10000 },
      { label: 'hidumper --cpufreq（每核实时频率）', cmd: 'hidumper --cpufreq', timeout: 10000 },
      { label: 'hidumper --net（全局网络流量）', cmd: 'hidumper --net | head -n 120', timeout: 15000 },
      { label: 'hidumper --storage（存储信息）', cmd: 'hidumper --storage | head -n 120', timeout: 15000 },
      { label: 'hidumper --zip（zip 相关）', cmd: 'hidumper --zip | head -n 120', timeout: 12000 },
      { label: 'hidumper -p 1（单进程详情, pid=1）', cmd: 'hidumper -p 1', timeout: 10000 },
      { label: 'hidumper -s RenderService（SA 正文）', cmd: 'hidumper -s RenderService', timeout: 12000 },
      { label: 'bm dump -a（全系统应用清单）', cmd: 'bm dump -a', timeout: 15000 },
      { label: 'bm dump -n com.huawei.hmos.settings（他包详情）', cmd: 'bm dump -n com.huawei.hmos.settings | head -n 120', timeout: 15000 },
      { label: 'bm get -u（设备 UDID）', cmd: 'bm get -u', timeout: 10000 },
      { label: 'hisysevent -l -g FAULT（故障事件）', cmd: 'hisysevent -l -g FAULT', timeout: 15000 },
      { label: 'hisysevent -l -g STATISTIC（统计事件）', cmd: 'hisysevent -l -g STATISTIC', timeout: 15000 },
      { label: 'hilog -x（全局日志）', cmd: 'hilog -x', timeout: 25000 }
    ];

    let out: string = '';
    let pass: number = 0;
    let deny: number = 0;
    let other: number = 0;
    for (let i = 0; i < cases.length; i++) {
      const c: DfxCase = cases[i];
      let verdict: string = '异常';
      let head: string = '';
      let lines: number = 0;
      try {
        const r: ExecResult = await Gateway.exec(c.cmd, c.timeout);
        verdict = this.dfxClassify(r);
        const body: string = r.out.trim();
        lines = body.length === 0 ? 0 : body.split('\n').length;
        const first: string = body.length === 0 ? '(空)' : body.split('\n')[0];
        head = first.length > 56 ? first.substring(0, 56) + '…' : first;
      } catch (e) {
        verdict = '异常';
      }
      if (verdict === '有数据') {
        pass++;
      } else if (verdict === '拒绝') {
        deny++;
      } else {
        other++;
      }
      out += (i + 1) + '. ' + c.label + ' → ' + verdict + '（' + lines + ' 行）\n'
        + '    $ ' + c.cmd + '\n'
        + '    首行: ' + head + '\n';
      this.dfxText = out;
      this.dfxMsg = '已跑 ' + (i + 1) + '/' + cases.length + ' 条…';
    }

    out += '\n小结：有数据 ' + pass + ' 条 / 被拒 ' + deny + ' 条 / 空或异常 ' + other + ' 条\n';
    out += '注：仅记录"是否可读"，未保存任何输出内容，未做任何写操作。';
    this.dfxText = out;
    this.dfxMsg = '完成，共 ' + cases.length + ' 条';
    this.dfxRunning = false;
  }

  /**
   * 单个路径的只读探测：只调用 statSync 判断"能否看见"，拿到系统 errno。
   * 不 open、不 read，因此即使路径可进入也拿不到任何内容。
   */
  private probePath(label: string, path: string): string {
    try {
      fs.statSync(path);
      return label + '：可见（exist = true）\n  ' + path;
    } catch (e) {
      const err = e as BusinessError;
      const code: number = err.code;
      const msg: string = err.message === undefined ? '' : err.message;
      let kind: string = '不可访问';
      if (code === 13900002) {
        kind = '不存在（ENOENT）';
      } else if (code === 13900012) {
        kind = '被拒绝（EACCES）';
      }
      return label + '：' + kind + '\n  errno = ' + String(code) + '  ' + msg + '\n  ' + path;
    }
  }

  /**
   * 沙箱隔离探测：三组路径，只比对 errno。
   *   C1 本应用沙箱路径（可见，作为阳性对照）
   *   C2 本应用宿主路径 /data/app/el2/100/base/<自身包名>（应不可见：命名空间隔离）
   *   T  他包宿主路径（应不可见或拒绝）
   * 不读取任何文件内容，不落盘、不上传、不进 API 列表。
   */
  private async runSbx(): Promise<void> {
    const bg: string = this.sbxBundle.trim();
    if (bg.length === 0) {
      this.sbxMsg = '请先填写目标包名';
      return;
    }
    let safeBg: string = '';
    for (let i = 0; i < bg.length; i++) {
      const c: string = bg.charAt(i);
      const okChar: boolean = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
        || (c >= '0' && c <= '9') || c === '.' || c === '_';
      if (okChar) {
        safeBg += c;
      }
    }
    if (safeBg.length === 0) {
      this.sbxMsg = '包名只允许字母、数字、点、下划线';
      return;
    }

    this.sbxMsg = '探测中…';
    this.sbxResult = '';

    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ownDir: string = ctx.preferencesDir.length > 0 ? ctx.preferencesDir : (ctx.filesDir + '/preferences');
    const ownBundle: string = ctx.applicationInfo.name;
    const ownHost: string = '/data/app/el2/100/base/' + ownBundle;
    const foreignBase: string = '/data/app/el2/100/base/' + safeBg;
    const foreignPref: string = foreignBase + '/haps/entry/preferences';

    let r1: string = this.probePath('C1 本应用沙箱 preferences', ownDir);
    let r2: string = this.probePath('C2 本应用宿主 base（' + ownBundle + '）', ownHost);
    let r3: string = this.probePath('T1 他包 base（' + safeBg + '）', foreignBase);
    let r4: string = this.probePath('T2 他包 preferences', foreignPref);

    const c1Ok: boolean = r1.indexOf('可见') >= 0;
    const c2NoEnt: boolean = r2.indexOf('ENOENT') >= 0;
    const tEacces: boolean = r3.indexOf('EACCES') >= 0 || r4.indexOf('EACCES') >= 0;
    const tNoEnt: boolean = r3.indexOf('ENOENT') >= 0 || r4.indexOf('ENOENT') >= 0;

    let verdict: string = '';
    if (c1Ok && c2NoEnt) {
      verdict = '结论：应用只能看见自己的沙箱映射（/data/storage/el2/...）；'
        + '连"本应用自己的宿主路径 /data/app/el2/100/base/<自身包名>"都返回 ENOENT。'
        + '说明隔离发生在挂载命名空间层——宿主真实路径不在应用的文件视图里，'
        + '跨应用路径因此是"不可见"而非"被拒绝"，比单纯的 DAC 拒绝更强。';
      if (tEacces) {
        verdict += '\n（他包路径额外返回 EACCES：该节点在视图中存在但被安全策略拦截。）';
      }
    } else if (c1Ok && tEacces) {
      verdict = '结论：沙箱路径可见，他包路径返回 EACCES——DAC/SELinux 直接拦截，跨应用读取不成立。';
    } else if (c1Ok && tNoEnt) {
      verdict = '结论：沙箱路径可见，他包路径 ENOENT（不可见），未观察到 EACCES，属命名空间级隔离。';
    } else if (!c1Ok) {
      verdict = '结论：C1 对照组本身不可达，本机沙箱路径与预期不同，探测结论不成立，请核对 preferencesDir。';
    } else {
      verdict = '结论：C1 可见且他包路径也未报错，属异常情形，请人工复核四条 errno。';
    }
    this.sbxResult = verdict + '\n\n' + r1 + '\n\n' + r2 + '\n\n' + r3 + '\n\n' + r4;
    this.sbxMsg = '已比对 4 个路径，未读取任何文件内容';
  }

  private fontScaleOf(step: number): number {
    if (step <= 0) {
      return 0.9;
    }
    if (step >= 2) {
      return 1.16;
    }
    return 1;
  }

  private saveUiCfg(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(ctx, { name: 'starpivot' });
      store.putSync('uiBg', this.bgIdx);
      store.putSync('uiAcc', this.accIdx);
      store.putSync('uiFont', this.fontStep);
      store.putSync('uiAnim', this.animOn);
      store.putSync('uiDiag', this.diagOn);
      store.flush();
    } catch (e) {
    }
  }

  /** 应用外观设置：改全局色板 + 字号，然后用 themeRev 触发整页重建 */
  private applyLook(): void {
    applyThemeColors(this.bgIdx, this.accIdx);
    FS = this.fontScaleOf(this.fontStep);
    this.themeRev = this.themeRev + 1;
    this.syncWindowBg();
    this.saveUiCfg();
  }

  /** 导航位置：0-6 = 功能页六个子页 / 7 = 连接 / 8 = 关于 */
  private navIndex(): number {
    if (this.curTab === 0) {
      return this.funcSel;
    }
    if (this.curTab === 1) {
      return 7;
    }
    return 8;
  }

  private navTitle(): string {
    return NAV_LABELS[this.navIndex()];
  }

  /** 侧栏、底栏、概览入口共用 */
  private goto(n: number): void {
    if (n >= 0 && n <= 6) {
      this.pickFunc(n);
      if (this.curTab !== 0) {
        this.switchTab(0);
      }
    } else if (n === 7) {
      this.switchTab(1);
    } else {
      this.switchTab(2);
    }
  }

  /**
   * 切页：先换内容再补一个很短的淡入。
   * 之前是「先淡出 110ms → 换页 → 淡入 200ms」，等于每次点击都要等 300ms 才看到新页面，
   * 手感上就是「点了没反应」。现在没有前置等待，动画只做视觉衔接。
   */
  private switchTab(i: number): void {
    if (i === this.curTab) {
      return;
    }
    this.curTab = i;
    if (!this.animOn) {
      this.pageAlpha = 1;
      return;
    }
    this.pageAlpha = 0.72;
    this.getUIContext().animateTo({ duration: 130, curve: Curve.EaseOut }, () => {
      this.pageAlpha = 1;
    });
  }

  private switchFunc(i: number): void {
    if (this.funcSel === i) {
      return;
    }
    this.funcSel = i;
  }

  /** 子页首次进入才拉数据，避免一进功能页就并发打六条请求 */
  private pickFunc(i: number): void {
    this.switchFunc(i);
    if (i === 1 && this.processes.length === 0) {
      this.loadProcess();
    }
    if (i === 2 && this.fileItems.length === 0) {
      this.loadDir();
    }
    if (i === 3 && this.apps.length === 0) {
      this.doAppList();
    }
  }
  /** shell 参数安全引用（与 Gateway 内同名逻辑一致，避免路径里带引号/美元符把命令拼歪） */
  private sq(s: string): string {
    return "'" + s.split("'").join("'\\''") + "'";
  }

  /** 把 TERM 输出追加到面板，整块上限 200KB，防止 cat 大文件把内存吃满 */
  private pushTerm(text: string): void {
    let next: string = this.termOut + text;
    if (next.length > 81920) {
      next = next.substring(next.length - 81920);
      next = '…（较早输出已丢弃）\n' + next;
    }
    this.termOut = next;
  }

  /**
   * 执行一条终端命令。
   * hdc 的 shell 是非交互 exec，每条命令都是新进程，所以 cd / export 不会自动保留：
   * 这里用 self.termCwd 手动维持当前目录，纯 `cd xxx` 用 `cd xxx && pwd` 反查真实路径。
   */
  private async runTerm(): Promise<void> {
    const raw: string = this.termCmd.trim();
    if (raw.length === 0 || this.termBusy) {
      return;
    }
    if (raw === 'clear' || raw === 'cls') {
      this.termOut = '';
      this.termCmd = '';
      return;
    }
    this.termBusy = true;
    this.termMsg = '执行中…';
    this.termHist = [raw].concat(this.termHist.filter((h: string) => h !== raw)).slice(0, 50);
    this.termCmd = '';
    this.pushTerm('\n$ ' + raw + '\n');

    try {
      let cmd: string = '';
      const isPureCd: boolean = /^cd\s+[^\s;&|]+$/.test(raw);
      if (isPureCd) {
        const target: string = raw.substring(2).trim();
        cmd = 'cd ' + this.sq(target) + ' && pwd';
      } else {
        cmd = 'cd ' + this.sq(this.termCwd) + ' 2>/dev/null; ' + raw;
      }
      const r: ExecResult = await Gateway.execMarked(cmd, 30000);
      const out: string = r.out.length > 0 ? r.out : '(无输出)';
      if (isPureCd && r.code === 0) {
        const lines: string[] = out.trim().split('\n');
        const p: string = lines.length > 0 ? lines[lines.length - 1].trim() : '';
        if (p.startsWith('/')) {
          this.termCwd = p;
        }
      }
      this.pushTerm(out.endsWith('\n') ? out : out + '\n');
      this.termMsg = r.code === 0 ? ('完成 · exit 0 · cwd ' + this.termCwd) : ('失败 · exit ' + r.code + ' · cwd ' + this.termCwd);
      setTimeout(() => {
        try {
          this.termScroller.scrollEdge(Edge.Bottom);
        } catch (e) {
        }
      }, 60);
    } catch (e) {
      this.pushTerm('执行异常：' + e + '\n');
      this.termMsg = '异常';
    }
    this.termBusy = false;
  }

  /** 保存端口与令牌：只存在本应用 preferences，不上传、不写日志 */
  private async saveConf(): Promise<void> {
    const p: string = this.portText.trim();
    API_PORT = p.length > 0 ? p : '18790';
    API_TOKEN = this.tokenText.trim();
    this.portText = API_PORT;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(ctx, { name: STORE });
      store.putSync('port', API_PORT);
      store.putSync('token', API_TOKEN);
      store.flush();
    } catch (e) {
    }
    this.toast('已保存，正在连接…');
    await this.checkBroker(true);
  }
  private log(msg: string): void {
    const t = new Date();
    const hh = t.getHours() < 10 ? '0' + t.getHours() : '' + t.getHours();
    const mm = t.getMinutes() < 10 ? '0' + t.getMinutes() : '' + t.getMinutes();
    const ss = t.getSeconds() < 10 ? '0' + t.getSeconds() : '' + t.getSeconds();
    const line = '[' + hh + ':' + mm + ':' + ss + '] ' + msg;
    const next: string[] = [line];
    for (let i = 0; i < this.logs.length && i < 40; i++) {
      next.push(this.logs[i]);
    }
    this.logs = next;
  }

  private toast(msg: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: msg, duration: 1500 });
    } catch (e) {
    }
  }

  /** 探测网关：/v1/ping 是唯一免令牌端点，401 与连不上在这里区分开 */
  /** 防重入 + 2 秒内复用结果：页头胶囊、连接页按钮连点时不重复发请求 */
  private probing: boolean = false;
  private lastProbe: number = 0;

  /**
   * 探活。ping 免令牌，不能用来判断「已连接」；capabilities 要令牌，用它验身份。
   * 两个请求互不依赖，并发发出，比串行少一次本地往返。
   */
  private async checkBroker(force: boolean = false): Promise<void> {
    if (this.probing) {
      return;
    }
    const now: number = Date.now();
    if (!force && this.lastProbe > 0 && now - this.lastProbe < 2000) {
      return;
    }
    this.probing = true;
    this.channel = '检测中';
    try {
      if (API_TOKEN.length === 0) {
        this.brokerOk = false;
        this.channel = '未连接';
        this.sn = '未连接 · 还没有填令牌';
        this.ident = '';
        this.capCount = -1;
        return;
      }
      // 顺序请求：星枢网关是单连接串行处理，两个 HTTP 同时打过去只会互相排队，
      // 还会让界面上「检测中」多挂一会儿。capabilities 优先（顺便验令牌）。
      const c: Rel = await callApi('/v1/capabilities', '{}', 5000);
      const r: Rel = await callApi('/v1/ping', '{}', 5000);
      if (!c.ok) {
        this.brokerOk = false;
        this.channel = '未连接';
        this.sn = relText(c);
        this.ident = '';
        this.capCount = -1;
        this.log('未连接：' + relText(c));
        return;
      }
      this.capCount = c.caps === undefined ? -1 : c.caps.length;
      this.brokerOk = true;
      this.channel = '星枢网关';
      const v: string = r.version === undefined ? '?' : r.version;
      this.sn = '星枢 ' + v + (r.broker === true ? ' · broker 在线' : ' · broker 离线');
      const ka: string = r.keepAlive === undefined ? '' : r.keepAlive;
      this.ident = '127.0.0.1:' + API_PORT + (ka.length > 0 ? ' · 保活 ' + ka : '');
    } finally {
      this.probing = false;
      this.lastProbe = Date.now();
    }
  }
  private num(v: string, dft: number): number {
    const n = parseInt(v);
    return isNaN(n) ? dft : n;
  }

  // ---------- 屏幕 ----------

  private async doCapture(): Promise<void> {
    if (this.screenBusy) {
      return;
    }
    this.screenBusy = true;
    this.screenMsg = '截屏中...';
    this.markX = -1;
    this.markY = -1;
    const t0: number = Date.now();
    const w: number = this.num(this.shotW, 0);
    const h: number = this.num(this.shotH, 0);
    const b64 = await Gateway.capture(w, h);
    if (b64.length === 0) {
      this.screenMsg = '截屏失败（检查连接与 snapshot_display）';
      this.log(this.screenMsg);
      this.screenBusy = false;
      return;
    }
    this.shot = b64;
    const d = display.getDefaultDisplaySync();
    this.shotWpx = w > 0 ? w : d.width;
    this.shotHpx = h > 0 ? h : Math.round(this.shotWpx * d.height / d.width);
    this.screenMsg = '截屏成功 (' + Math.round(b64.length / 1024) + ' KB base64 · ' +
      String(Date.now() - t0) + ' ms · ' + (w <= 0 ? '原分辨率' : (String(w) + '×' + (h > 0 ? String(h) : '按比例'))) + ')';
    this.screenBusy = false;
    this.log(this.screenMsg);
  }

  /** 把预览图上点到的位置按「等比缩放 + 居中留白」换算回屏幕像素坐标 */
  private pickShotPoint(x: number, y: number): void {
    if (this.shotWpx <= 0 || this.shotHpx <= 0 || this.shotBoxW <= 0 || this.shotBoxH <= 0) {
      return;
    }
    const aspect: number = this.shotWpx / this.shotHpx;
    let dw: number = this.shotBoxW;
    let dh: number = this.shotBoxH;
    if (dw / dh > aspect) {
      dw = dh * aspect;
    } else {
      dh = dw / aspect;
    }
    const ox: number = (this.shotBoxW - dw) / 2;
    const oy: number = (this.shotBoxH - dh) / 2;
    const rx: number = (x - ox) / dw;
    const ry: number = (y - oy) / dh;
    if (rx < 0 || rx > 1 || ry < 0 || ry > 1) {
      return;
    }
    this.tapX = '' + Math.round(rx * this.shotWpx);
    this.tapY = '' + Math.round(ry * this.shotHpx);
    this.markX = ox + rx * dw;
    this.markY = oy + ry * dh;
    this.screenMsg = '已取点 ' + this.tapX + ',' + this.tapY + ' · 按「注入点击」生效';
  }

  /** 保存当前截图到系统相册（依赖 SaveButton 的临时授权） */
  private async saveShotToAlbum(): Promise<void> {
    if (this.shot.length === 0) {
      this.toast('先截一张图');
      return;
    }
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const helper = photoAccessHelper.getPhotoAccessHelper(ctx);
      const uri: string = await helper.createAsset(photoAccessHelper.PhotoType.IMAGE, 'jpg');
      const bytes: Uint8Array = new util.Base64Helper().decodeSync(this.shot);
      const file = fs.openSync(uri, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE);
      fs.writeSync(file.fd, bytes.buffer as ArrayBuffer);
      fs.closeSync(file);
      this.screenMsg = '已保存到相册（图片）';
      this.log(this.screenMsg);
      this.toast('已保存到相册');
    } catch (e) {
      const m: string = (e as Error).message;
      this.screenMsg = '保存失败：' + m;
      this.log(this.screenMsg);
      this.toast('保存失败：' + m);
    }
  }

  private async doTap(): Promise<void> {
    const r = await Gateway.tap(this.num(this.tapX, 0), this.num(this.tapY, 0));
    this.screenMsg = r.code === 0 ? ('点击 ' + this.tapX + ',' + this.tapY + ' 已注入') : ('失败: ' + r.err);
    this.log(this.screenMsg);
  }

  private async doSwipe(): Promise<void> {
    const r = await Gateway.swipe(this.num(this.swipeX1, 0), this.num(this.swipeY1, 0),
      this.num(this.swipeX2, 0), this.num(this.swipeY2, 0), 400);
    this.screenMsg = r.code === 0 ? '滑动已注入' : ('失败: ' + r.err);
    this.log(this.screenMsg);
  }

  private async doKey(k: string): Promise<void> {
    const r = await Gateway.keyEvent(k);
    this.screenMsg = r.code === 0 ? ('按键 ' + k + ' 已发送') : ('失败: ' + r.err);
    this.log(this.screenMsg);
  }

  // ---------- 进程 ----------

  private async loadProcess(): Promise<void> {
    if (this.procBusy) {
      return;
    }
    this.procBusy = true;
    this.procMsg = '读取进程列表...';
    const r = await Gateway.processText();
    if (r.code !== 0) {
      this.procMsg = '失败: ' + r.err;
      this.procBusy = false;
      return;
    }
    const list: ProcessItem[] = Gateway.parseProcess(r.out);
    list.sort((a: ProcessItem, b: ProcessItem) => a.pid - b.pid);
    this.processes = list;
    this.procMsg = '共 ' + list.length + ' 个进程';
    this.procBusy = false;
    this.log(this.procMsg);
  }

  private filteredProcs(): ProcessItem[] {
    const k: string = this.procFilter.trim().toLowerCase();
    if (k.length === 0) {
      return this.processes;
    }
    const out: ProcessItem[] = [];
    for (let i = 0; i < this.processes.length; i++) {
      const p: ProcessItem = this.processes[i];
      if (p.name.toLowerCase().indexOf(k) >= 0 || ('' + p.pid).indexOf(k) === 0 || p.uid.indexOf(k) >= 0) {
        out.push(p);
      }
    }
    return out;
  }

  private killProc(p: ProcessItem): void {
    AlertDialog.show({
      title: '结束进程',
      message: '确定 kill -9 ' + p.name + ' (pid ' + p.pid + ') ？',
      primaryButton: {
        value: '取消', action: () => {
        }
      },
      secondaryButton: {
        value: '结束', fontColor: '#F2F2F4', action: () => {
          Gateway.killProcess(p.pid).then((r: ExecResult) => {
            this.procMsg = r.code === 0 ? ('已结束 ' + p.pid) : ('失败: ' + r.err);
            this.log(this.procMsg);
            this.loadProcess();
          });
        }
      }
    });
  }

  // ---------- 文件 ----------

  private parseLs(out: string): FileItem[] {
    const items: FileItem[] = [];
    const lines: string[] = out.split('\n');
    for (let i = 0; i < lines.length; i++) {
      const line: string = lines[i].trim();
      if (line.length === 0 || line.indexOf('total ') === 0) {
        continue;
      }
      const head: string = line.charAt(0);
      if (head !== 'd' && head !== '-' && head !== 'l') {
        continue;
      }
      const seg: string[] = line.split(' ');
      const parts: string[] = [];
      for (let k = 0; k < seg.length; k++) {
        if (seg[k].length > 0) {
          parts.push(seg[k]);
        }
      }
      if (parts.length < 8) {
        continue;
      }
      let name: string = '';
      for (let k = 7; k < parts.length; k++) {
        name += (k > 7 ? ' ' : '') + parts[k];
      }
      // 软链接形如 name -> target，只取链接名
      const arrow: number = name.indexOf(' -> ');
      if (arrow >= 0) {
        name = name.substring(0, arrow);
      }
      if (name === '.' || name === '..') {
        continue;
      }
      const item: FileItem = {
        name: name,
        isDir: head !== '-',
        size: parts[4],
        mode: parts[0]
      };
      items.push(item);
    }
    return items;
  }

  private async loadDir(): Promise<void> {
    let p: string = this.dirPath.trim();
    if (p.length === 0) {
      p = '/';
    }
    if (p.length > 1 && p.endsWith('/')) {
      p = p.substring(0, p.length - 1);
    }
    this.dirPath = p;
    this.fileBusy = true;
    this.dirText = '读取目录 ' + p + ' ...';
    const r = await Gateway.listDir(p);
    if (r.code !== 0) {
      this.dirText = '打开失败：' + r.err + '（没有权限的目录 shell 也读不了）';
      this.fileItems = [];
      this.fileBusy = false;
      return;
    }
    const items: FileItem[] = this.parseLs(r.out);
    items.sort((a: FileItem, b: FileItem) => {
      if (a.isDir !== b.isDir) {
        return a.isDir ? -1 : 1;
      }
      return a.name.toLowerCase().localeCompare(b.name.toLowerCase());
    });
    this.fileItems = items;
    this.dirText = items.length === 0 ? '空目录' : '';
    this.fileBusy = false;
    this.log('列目录 ' + p + ' · ' + items.length + ' 项');
  }

  /** 目录列表按「是否显示隐藏文件」过滤 */
  private visibleFiles(): FileItem[] {
    if (this.showHidden) {
      return this.fileItems;
    }
    const out: FileItem[] = [];
    for (let i = 0; i < this.fileItems.length; i++) {
      if (this.fileItems[i].name.charAt(0) !== '.') {
        out.push(this.fileItems[i]);
      }
    }
    return out;
  }

  private joinPath(base: string, name: string): string {
    if (base.length === 0 || base === '/') {
      return '/' + name;
    }
    const b: string = base.endsWith('/') ? base.substring(0, base.length - 1) : base;
    return b + '/' + name;
  }

  private baseName(p: string): string {
    const i: number = p.lastIndexOf('/');
    return i >= 0 ? p.substring(i + 1) : p;
  }

  private copyText(t: string, tip: string): void {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, t);
      pasteboard.getSystemPasteboard().setData(data);
      this.toast(tip);
    } catch (e) {
      this.toast('复制失败');
    }
  }

  private goUp(): void {
    const p: string = this.dirPath;
    if (p === '/' || p.length === 0) {
      return;
    }
    const idx: number = p.lastIndexOf('/');
    this.dirPath = idx <= 0 ? '/' : p.substring(0, idx);
    this.loadDir();
  }

  private openEntry(it: FileItem): void {
    if (it.isDir) {
      this.dirPath = this.joinPath(this.dirPath, it.name);
      this.fileOpen = false;
      this.loadDir();
      return;
    }
    this.filePath = this.joinPath(this.dirPath, it.name);
    this.openTyped(it.name, it.size);
  }

  private extOf(nameOrPath: string): string {
    const slash: number = nameOrPath.lastIndexOf('/');
    const base: string = slash >= 0 ? nameOrPath.substring(slash + 1) : nameOrPath;
    const dot: number = base.lastIndexOf('.');
    return dot > 0 ? base.substring(dot + 1).toLowerCase() : '';
  }

  private isImageExt(e: string): boolean {
    const list: string[] =
      ['jpg', 'jpeg', 'png', 'webp', 'bmp', 'gif', 'heic', 'heif', 'svg', 'ico'];
    return list.indexOf(e) >= 0;
  }

  private isTextExt(e: string): boolean {
    const list: string[] = ['txt', 'log', 'json', 'json5', 'xml', 'md', 'ini', 'cfg', 'conf', 'prop',
      'sh', 'js', 'ts', 'ets', 'c', 'h', 'cpp', 'java', 'kt', 'yaml', 'yml', 'csv', 'html', 'css',
      'rs', 'go', 'py', 'gradle', 'toml', 'bat', 'txt'];
    return list.indexOf(e) >= 0;
  }

  private mimeOf(e: string): string {
    if (e === 'png') {
      return 'image/png';
    }
    if (e === 'webp') {
      return 'image/webp';
    }
    if (e === 'gif') {
      return 'image/gif';
    }
    if (e === 'bmp') {
      return 'image/bmp';
    }
    if (e === 'svg') {
      return 'image/svg+xml';
    }
    return 'image/jpeg';
  }

  /** 按后缀分流：图片走预览、文本走编辑框、其它二进制不读内容 */
  private async openTyped(name: string, sizeStr: string): Promise<void> {
    this.fileOpen = true;
    this.fileLoadedPath = '';
    const e: string = this.extOf(name);
    const size: string = this.fmtSize(sizeStr);
    if (this.isImageExt(e)) {
      this.fileKind = 'image';
      this.fileImage = '';
      this.fileMsg = '正在加载图片 · ' + size;
      this.log('预览图片 ' + this.filePath);
      const b64: string = await Gateway.pullBase64(this.filePath);
      if (b64.length === 0) {
        this.fileMsg = '图片加载失败（可能超过 broker 传输上限）';
        return;
      }
      this.fileImage = b64;
      this.fileMsg = '图片预览 · ' + e.toUpperCase() + ' · ' + size;
      return;
    }
    if (this.isTextExt(e) || e.length === 0) {
      this.fileKind = 'text';
      this.fileImage = '';
      this.readFile();
      return;
    }
    this.fileKind = 'binary';
    this.fileImage = '';
    this.fileInfo = '.' + e + ' · ' + size;
    this.fileMsg = '二进制文件（.' + e + '，' + size + '），不按文本读取，避免乱码';
    this.log(this.fileMsg);
  }

  private openPathByType(): void {
    this.openTyped(this.filePath, '0');
  }

  private async readFile(): Promise<void> {
    const r = await Gateway.readFile(this.filePath);
    if (r.code !== 0) {
      this.fileMsg = '读取失败: ' + r.err;
      return;
    }
    this.fileContent = r.out;
    this.fileLoadedPath = this.filePath;
    this.fileMsg = '已读取 ' + r.out.length + ' 字符 · ' + this.fmtSize('' + r.out.length);
  }

  /** 保存入口：图片/二进制不许按文本写；没读过原文的路径先确认覆盖 */
  private writeFile(): void {
    if (this.fileKind !== 'text') {
      this.fileMsg = '当前是图片 / 二进制，不能按文本保存';
      this.toast('图片 / 二进制不支持文本保存');
      return;
    }
    const p: string = this.filePath.trim();
    if (p.length === 0) {
      this.fileMsg = '先填一个文件路径';
      return;
    }
    if (p === this.fileLoadedPath) {
      this.doWrite();
      return;
    }
    AlertDialog.show({
      title: '覆盖写入',
      message: '这个路径没有读过原文，直接写入会覆盖原有内容：\n' + p,
      primaryButton: {
        value: '取消', action: () => {
        }
      },
      secondaryButton: {
        value: '覆盖写入', fontColor: WARN, action: () => {
          this.doWrite();
        }
      }
    });
  }

  private async doWrite(): Promise<void> {
    this.fileBusy = true;
    const r = await Gateway.writeFile(this.filePath.trim(), this.fileContent);
    this.fileMsg = r.code === 0 ? ('已保存 · ' + this.fileContent.length + ' 字符') : ('写入失败: ' + r.err);
    this.fileBusy = false;
    if (r.code === 0) {
      this.fileLoadedPath = this.filePath.trim();
    }
    this.log(this.fileMsg);
    this.loadDir();
  }

  /** 删除前必须确认：shell 删掉的文件不进回收站 */
  private askRemove(): void {
    const p: string = this.filePath.trim();
    if (p.length === 0) {
      this.fileMsg = '先选一个文件';
      return;
    }
    AlertDialog.show({
      title: '删除文件',
      message: '删除后无法恢复：\n' + p,
      primaryButton: {
        value: '取消', action: () => {
        }
      },
      secondaryButton: {
        value: '删除', fontColor: WARN, action: () => {
          this.removeFile();
        }
      }
    });
  }

  private async removeFile(): Promise<void> {
    const p: string = this.filePath.trim();
    this.fileBusy = true;
    const r = await Gateway.removeFile(p);
    this.fileBusy = false;
    this.fileMsg = r.code === 0 ? ('已删除 ' + p) : ('删除失败: ' + r.err);
    this.log(this.fileMsg);
    if (r.code === 0) {
      this.fileOpen = false;
      this.fileLoadedPath = '';
      this.loadDir();
    }
  }

  private async doSearch(): Promise<void> {
    const key: string = this.searchKey.trim();
    if (key.length === 0) {
      this.searchMsg = '先输入要搜索的文件名关键字';
      return;
    }
    const safe: string = key.split('"').join('').split("'").join('');
    this.searchMsg = '搜索中 ...';
    const r = await Gateway.exec('find "' + this.dirPath + '" -maxdepth 4 -iname "*' + safe +
      '*" 2>/dev/null | head -80', 40000);
    if (r.code !== 0) {
      this.searchMsg = '搜索失败: ' + r.err;
      this.searchHits = [];
      return;
    }
    const raw: string[] = r.out.split('\n');
    const hits: string[] = [];
    for (let i = 0; i < raw.length; i++) {
      const s: string = raw[i].trim();
      if (s.length === 0 || s.indexOf('Permission denied') >= 0 || s.indexOf('No such') >= 0) {
        continue;
      }
      if (s.charAt(0) === '/') {
        hits.push(s);
      }
    }
    this.searchHits = hits;
    this.searchMsg = hits.length === 0
      ? ('没找到含「' + key + '」的文件')
      : ('在 ' + this.dirPath + ' 下找到 ' + hits.length + ' 个（最多 80）');
    this.log(this.searchMsg);
  }

  private dirnameOf(p: string): string {
    const idx: number = p.lastIndexOf('/');
    return idx <= 0 ? '/' : p.substring(0, idx);
  }

  private openHit(path: string): void {
    this.filePath = path;
    this.dirPath = this.dirnameOf(path);
    this.openTyped(path, '0');
  }

  private fmtSize(s: string): string {
    const n: number = parseInt(s);
    if (isNaN(n)) {
      return s;
    }
    if (n < 1024) {
      return n + ' B';
    }
    if (n < 1024 * 1024) {
      return Math.round(n / 1024) + ' KB';
    }
    return (Math.round(n / 1024 / 1024 * 10) / 10) + ' MB';
  }

  // ---------- 应用 ----------

  /** 卸载不可逆，先弹一次确认，写清是哪个应用 */
  private askUninstall(): void {
    const b: string = this.bundle.trim();
    if (b.length === 0) {
      this.appMsg = '请先填写或选中一个包名';
      return;
    }
    const name: string = this.appTitleOf(b);
    AlertDialog.show({
      title: '卸载应用',
      message: '将卸载 ' + name + '\n' + b + '\n\n用户数据会一并删除。',
      primaryButton: {
        value: '取消', action: () => {
        }
      },
      secondaryButton: {
        value: '卸载', fontColor: WARN, action: () => {
          this.doUninstall();
        }
      }
    });
  }

  private appTitleOf(b: string): string {
    for (let i = 0; i < this.apps.length; i++) {
      if (this.apps[i].bundleName === b) {
        return this.appTitle(this.apps[i]);
      }
    }
    return b;
  }

  private async doUninstall(): Promise<void> {
    const b: string = this.bundle.trim();
    if (b.length === 0) {
      this.appMsg = '请先填写包名';
      return;
    }
    this.appBusy = true;
    this.appMsg = '卸载中…';
    const r = await Gateway.uninstall(b);
    const t: string = (r.out + ' ' + r.err).trim();
    this.appMsg = r.code === 0 ? ('已卸载 ' + b) : ('卸载失败：' + (t.length > 0 ? t : ('code ' + r.code)));
    this.appBusy = false;
    this.log('卸载 ' + b + ' code ' + r.code);
    if (r.code === 0) {
      this.appPicked = '';
      this.bundle = '';
      this.doAppList();
    }
  }

  private async doStart(): Promise<void> {
    const b: string = this.bundle.trim();
    if (b.length === 0) {
      this.appMsg = '请先填写包名';
      return;
    }
    this.appBusy = true;
    const r = await Gateway.startApp(b);
    const t: string = (r.out + ' ' + r.err).trim();
    this.appMsg = r.code === 0 ? ('已启动 ' + this.appTitleOf(b)) : ('启动失败：' + (t.length > 0 ? t : ('code ' + r.code)));
    this.appBusy = false;
    this.log('启动 ' + b + ' code ' + r.code);
  }

  private async doAppList(): Promise<void> {
    if (this.appBusy) {
      return;
    }
    this.appBusy = true;
    this.appMsg = '读取应用列表 ...';
    const r = await Gateway.appList();
    if (r.code !== 0) {
      this.appMsg = '失败: ' + r.err;
      this.appBusy = false;
      return;
    }
    let parsed: boolean = false;
    try {
      const arr: AppEntry[] = JSON.parse(r.out) as AppEntry[];
      const list: AppEntry[] = [];
      for (let i = 0; i < arr.length; i++) {
        const b: string = arr[i].bundleName;
        if (b === undefined || b.length === 0) {
          continue;
        }
        let lb: string = arr[i].label;
        if (lb === undefined || lb.length === 0 || lb.indexOf('$string:') === 0) {
          lb = '';
        }
        const it: AppEntry = { bundleName: b, label: lb };
        list.push(it);
      }
      list.sort((a: AppEntry, b2: AppEntry) => this.appTitle(a).localeCompare(this.appTitle(b2)));
      this.apps = list;
      parsed = true;
      this.appMsg = '共 ' + list.length + ' 个应用，点一下选中';
    } catch (e) {
      parsed = false;
    }
    if (!parsed) {
      // 老固件不支持 -l，退化成只有包名的列表
      const raw: string[] = (r.out + '\n' + r.err).split('\n');
      const list2: AppEntry[] = [];
      for (let i = 0; i < raw.length; i++) {
        const s: string = raw[i].trim();
        if (s.length === 0 || s.indexOf('error') >= 0 || s.indexOf('Exception') >= 0 ||
          s.charAt(0) === '[' || s.charAt(0) === ']' || s.charAt(0) === '{' || s.charAt(0) === '}') {
          continue;
        }
        const it2: AppEntry = { bundleName: s, label: '' };
        list2.push(it2);
      }
      this.apps = list2;
      this.appMsg = '共 ' + list2.length + ' 个应用（该固件不返回名称）';
    }
    this.appText = '';
    this.appBusy = false;
    this.log(this.appMsg);
  }

  private appTitle(it: AppEntry): string {
    if (it.label.length > 0) {
      return it.label;
    }
    // 没有可读名称时，用包名末段做个可读名
    const seg: string[] = it.bundleName.split('.');
    const last: string = seg.length > 0 ? seg[seg.length - 1] : it.bundleName;
    return last.length > 0 ? (last.charAt(0).toUpperCase() + last.substring(1)) : it.bundleName;
  }


  private shownProcs(): ProcessItem[] {
    return this.processes.length > LIST_CAP ? this.processes.slice(0, LIST_CAP) : this.processes;
  }

  private shownApps(): AppEntry[] {
    const all: AppEntry[] = this.filteredApps();
    return all.length > LIST_CAP ? all.slice(0, LIST_CAP) : all;
  }

  private filteredApps(): AppEntry[] {
    const key: string = this.appFilter.trim().toLowerCase();
    if (key.length === 0) {
      return this.apps;
    }
    const out: AppEntry[] = [];
    for (let i = 0; i < this.apps.length; i++) {
      const a: AppEntry = this.apps[i];
      if (a.bundleName.toLowerCase().indexOf(key) >= 0 || a.label.toLowerCase().indexOf(key) >= 0) {
        out.push(a);
      }
    }
    return out;
  }

  private pickApp(b: string): void {
    this.appPicked = b;
    this.bundle = b;
    this.log('选中应用 ' + b);
  }

  // ---------- API 网关 ----------

  private copyToken(): void {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.token);
      pasteboard.getSystemPasteboard().setData(data);
      this.toast('令牌已复制');
    } catch (e) {
      this.toast('复制失败');
    }
  }

  @Builder FontChip(label: string, step: number) {
    Text(label)
      .fontSize(fsz(13))
      .fontColor(this.fontStep === step ? ON_ACCENT : MUTED)
      .backgroundColor(this.fontStep === step ? ACCENT : CARD2)
      .borderRadius(10)
      .height(38)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .onClick(() => {
        this.fontStep = step;
        this.applyLook();
      })
  }

  @Builder SectionTitle(t: string, d: string) {
    Column({ space: 2 }) {
      Text(t).fontSize(fsz(15)).fontWeight(FontWeight.Bold).fontColor(TEXT)
      Text(d).fontSize(fsz(12)).fontColor(MUTED)
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
  }

  @Builder Out(text: string, color: string) {
    Text(text)
      .fontSize(fsz(11))
      .fontColor(color)
      .fontFamily('monospace')
      .width('100%')
      .padding(12)
      .backgroundColor(CARD2)
      .borderRadius(14)
  }

  @Builder Field(label: string) {
    Text(label).fontSize(fsz(12)).fontColor(MUTED).width('100%').margin({ bottom: 4 })
  }

  @Builder TabItem(index: number, title: string) {
    Column({ space: 6 }) {
      Text(title)
        .fontSize(fsz(12))
        .fontWeight(this.curTab === index ? FontWeight.Bold : FontWeight.Normal)
        .fontColor(this.curTab === index ? ACCENT : MUTED)
        .maxLines(1)
      Row()
        .width(18)
        .height(2)
        .borderRadius(1)
        .backgroundColor(this.curTab === index ? ACCENT : Color.Transparent)
    }
    .layoutWeight(1)
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .onClick(() => {
      this.switchTab(index);
    })
  }

  /** 功能页正文：1.2.2 起工具能力下放到「XS工具箱」，星枢本体只保留终端 */
  /** 窄屏：功能页顶部一排横向 chip，替代宽屏才有的侧栏 */
  @Builder FuncChips() {
    Scroll() {
      Row({ space: 8 }) {
        ForEach(NAV_LABELS.slice(0, 7), (t: string, i: number) => {
          Text(t)
            .fontSize(fsz(12))
            .fontWeight(this.funcSel === i ? FontWeight.Bold : FontWeight.Normal)
            .fontColor(this.funcSel === i ? ON_ACCENT : MUTED)
            .padding({ left: 14, right: 14, top: 7, bottom: 7 })
            .backgroundColor(this.funcSel === i ? ACCENT : CARD2)
            .borderRadius(16)
            .onClick(() => {
              this.pickFunc(i);
            })
        }, (t: string, i: number) => t + i.toString())
      }
      .padding({ left: 16, right: 16, top: 10, bottom: 10 })
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
  }

  @Builder FuncBody() {
    Column() {
      if (!this.wide) {
        this.FuncChips()
      }

      Column() {
        if (this.funcSel === 0) {
          this.ScreenTab()
        } else if (this.funcSel === 1) {
          this.ProcessTab()
        } else if (this.funcSel === 2) {
          this.FileTab()
        } else if (this.funcSel === 3) {
          this.AppTab()
        } else if (this.funcSel === 4) {
          this.UnlockTab()
        } else if (this.funcSel === 5) {
          this.DiagTab()
        } else {
          this.TermTab()
        }
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
  }
  /** 宽屏左侧栏的一项 */
  @Builder RailItem(i: number, label: string) {
    Row({ space: 8 }) {
      Row()
        .width(3)
        .height(16)
        .borderRadius(2)
        .backgroundColor(this.navIndex() === i ? ACCENT : Color.Transparent)
      Text(label)
        .fontSize(fsz(13))
        .fontWeight(this.navIndex() === i ? FontWeight.Bold : FontWeight.Normal)
        .fontColor(this.navIndex() === i ? TEXT : MUTED)
        .maxLines(1)
        .layoutWeight(1)
    }
    .width('100%')
    .height(44)
    .padding({ left: 12, right: 12 })
    .borderRadius(12)
    .backgroundColor(this.navIndex() === i ? ACCENT_SOFT : Color.Transparent)
    .onClick(() => {
      this.goto(i);
    })
  }

  /** 宽屏左侧栏：品牌 + 全部十个入口，替代底栏 + 功能页内的二级侧栏 */
  @Builder NavRail() {
    Column() {
      Column({ space: 3 }) {
        Text('XS工具箱').fontSize(fsz(20)).fontWeight(FontWeight.Bold).fontColor(ACCENT)
        Text('com.starpivot.tools.xs').fontSize(fsz(10)).fontColor(MUTED).maxLines(1)
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      .padding({ left: 16, right: 14, top: 18, bottom: 16 })

      Divider().color(LINE).strokeWidth(1).opacity(0.6)

      // 九个入口按剩余高度等距散开，不挤在顶部
      Column({ space: 6 }) {
        this.RailItem(0, '屏幕')
        this.RailItem(1, '进程')
        this.RailItem(2, '文件')
        this.RailItem(3, '应用')
        this.RailItem(4, '解锁')
        this.RailItem(5, '诊断')
        this.RailItem(6, '终端')
        this.RailItem(7, '连接')
        this.RailItem(8, '关于')
      }
      .width('100%')
      .layoutWeight(1)
      .padding({ left: 10, right: 10, top: 8, bottom: 16 })
      .justifyContent(FlexAlign.SpaceEvenly)
      .alignItems(HorizontalAlign.Start)
    }
    .width(160)
    .height('100%')
    .padding({ top: this.insTop, bottom: this.insBot })
    .backgroundColor(BG_DEEP)
    .border({ width: { right: 1 }, color: LINE })
  }

  /** 当前页正文，宽屏下居中并限制最大宽度，2K 平板不会把卡片拉成一条 */
  @Builder PageBody() {
    Column() {
      if (this.curTab === 0) {
        this.FuncBody()
      } else if (this.curTab === 1) {
        this.ConnTab()
      } else {
        this.AboutTab()
      }
    }
    .width('100%')
    .height('100%')
    .constraintSize({ maxWidth: 1040 })
    .opacity(this.pageAlpha)
  }
  @Builder Header() {
    Row({ space: 10 }) {
      Column({ space: 1 }) {
        Text('XS工具箱 · 星枢 API 演示').fontSize(fsz(10)).fontColor(MUTED).maxLines(1)
        Text(this.navTitle()).fontSize(fsz(18)).fontWeight(FontWeight.Bold).fontColor(TEXT).maxLines(1)
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Row({ space: 6 }) {
        Row().width(8).height(8).borderRadius(4)
          .backgroundColor(this.brokerOk ? OKC : WARN)
        Text(this.brokerOk ? '已连接' : '未连接')
          .fontSize(fsz(11))
          .fontColor(this.brokerOk ? ACCENT : MUTED)
          .maxLines(1)
      }
      .padding({ left: 11, right: 11, top: 6, bottom: 6 })
      .backgroundColor(CARD)
      .borderRadius(20)
      .border({ width: 1, color: LINE })
      .onClick(() => {
        this.checkBroker(true);
      })

      Text('设置')
        .fontSize(fsz(12))
        .fontColor(ACCENT)
        .padding({ left: 13, right: 13, top: 7, bottom: 7 })
        .borderRadius(18)
        .backgroundColor(ACCENT_SOFT)
        .onClick(() => {
          this.showSettings = true;
        })
    }
    .width('100%')
    .height(64)
    .alignItems(VerticalAlign.Center)
    .padding({ left: 16, right: 16 })
    .backgroundColor(BG)
    .border({ width: { bottom: 1 }, color: LINE })
  }
  @Builder ScreenTab() {
    Scroll() {
      Column({ space: 12 }) {
        this.SectionTitle('屏幕截取', 'snapshot_display → 实时回传到本页')

        Column({ space: 8 }) {
          Row({ space: 8 }) {
            Column({ space: 4 }) {
              this.Field('宽度 px')
              TextInput({ text: $$this.shotW, placeholder: '0 = 原分辨率' })
                .type(InputType.Number).height(38).fontSize(fsz(13))
                .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
            }
            .layoutWeight(1)

            Column({ space: 4 }) {
              this.Field('高度 px')
              TextInput({ text: $$this.shotH, placeholder: '0 = 按比例' })
                .type(InputType.Number).height(38).fontSize(fsz(13))
                .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
            }
            .layoutWeight(1)

            Column({ space: 4 }) {
              this.Field('常用')
              Button('1080')
                .height(38).fontSize(fsz(12)).backgroundColor(CARD).fontColor(ACCENT).borderRadius(12)
                .onClick(() => {
                  this.shotW = '1080';
                  this.shotH = '0';
                })
            }
          }
          .width('100%')

          Button(this.screenBusy ? '截屏中…' : (this.shot.length > 0 ? '重新截屏' : '截取当前屏幕'))
            .width('100%').height(44).fontSize(fsz(14)).fontWeight(FontWeight.Bold)
            .enabled(!this.screenBusy)
            .backgroundColor(this.screenBusy ? CARD2 : ACCENT)
            .fontColor(this.screenBusy ? MUTED : ON_ACCENT)
            .stateEffect(this.animOn)
            .onClick(() => {
              this.doCapture();
            })

          if (this.screenMsg.length > 0) {
            Text(this.screenMsg).fontSize(fsz(10)).fontColor(MUTED).width('100%')
          }

          if (this.shot.length > 0) {
            Stack({ alignContent: Alignment.TopStart }) {
              Image('data:image/jpeg;base64,' + this.shot)
                .width('100%').height(300).objectFit(ImageFit.Contain)
                .borderRadius(12).backgroundColor(CARD2)
                .onAreaChange((o: Area, n: Area) => {
                  this.shotBoxW = Number(n.width);
                  this.shotBoxH = Number(n.height);
                })
                .onClick((e: ClickEvent) => {
                  this.pickShotPoint(e.x, e.y);
                })
              if (this.markX >= 0) {
                Row().width(12).height(12).borderRadius(6)
                  .backgroundColor(ACCENT)
                  .position({ x: this.markX - 6, y: this.markY - 6 })
              }
            }
            .width('100%').height(300)

            Text('在图上点一下就能取点，X / Y 自动回填，黄点就是落点').fontSize(fsz(10)).fontColor(MUTED).width('100%')

            SaveButton({
              icon: SaveIconStyle.FULL_FILLED,
              text: SaveDescription.SAVE_IMAGE,
              buttonType: ButtonType.Capsule
            })
              .width('100%').height(40).fontSize(fsz(13))
              .backgroundColor(CARD2).fontColor(ACCENT)
              .onClick(async (event: ClickEvent, result: SaveButtonOnClickResult) => {
                if (result === SaveButtonOnClickResult.SUCCESS) {
                  await this.saveShotToAlbum();
                } else {
                  this.toast('未获得保存授权');
                }
              })
          }
        }
        .padding(16).backgroundColor(CARD).borderRadius(18).width('100%')
        .alignItems(HorizontalAlign.Start)

        Column({ space: 10 }) {
          Row({ space: 8 }) {
            ForEach(['点击', '滑动', '按键', '文本'], (label: string, i: number) => {
              Text(label)
                .fontSize(fsz(12))
                .fontWeight(this.touchMode === i ? FontWeight.Bold : FontWeight.Normal)
                .fontColor(this.touchMode === i ? ON_ACCENT : MUTED)
                .padding({ left: 14, right: 14, top: 7, bottom: 7 })
                .backgroundColor(this.touchMode === i ? ACCENT : CARD2)
                .borderRadius(15)
                .onClick(() => {
                  this.touchMode = i;
                })
            }, (label: string, i: number) => 'tm' + i)
          }
          .width('100%')

          if (this.touchMode === 0) {
            Row({ space: 8 }) {
              Column({ space: 4 }) {
                this.Field('X')
                TextInput({ text: $$this.tapX }).type(InputType.Number).height(38).fontSize(fsz(13))
                  .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
              }.layoutWeight(1)
              Column({ space: 4 }) {
                this.Field('Y')
                TextInput({ text: $$this.tapY }).type(InputType.Number).height(38).fontSize(fsz(13))
                  .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
              }.layoutWeight(1)
              Button('注入')
                .width(76).height(38).fontSize(fsz(13)).margin({ top: 18 })
                .backgroundColor(ACCENT).fontColor(ON_ACCENT)
                .onClick(() => {
                  this.doTap();
                })
            }
            .width('100%')
          } else if (this.touchMode === 1) {
            Row({ space: 8 }) {
              Column({ space: 4 }) {
                this.Field('起 X')
                TextInput({ text: $$this.swipeX1 }).type(InputType.Number).height(38).fontSize(fsz(13))
                  .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
              }.layoutWeight(1)
              Column({ space: 4 }) {
                this.Field('起 Y')
                TextInput({ text: $$this.swipeY1 }).type(InputType.Number).height(38).fontSize(fsz(13))
                  .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
              }.layoutWeight(1)
            }
            .width('100%')
            Row({ space: 8 }) {
              Column({ space: 4 }) {
                this.Field('终 X')
                TextInput({ text: $$this.swipeX2 }).type(InputType.Number).height(38).fontSize(fsz(13))
                  .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
              }.layoutWeight(1)
              Column({ space: 4 }) {
                this.Field('终 Y')
                TextInput({ text: $$this.swipeY2 }).type(InputType.Number).height(38).fontSize(fsz(13))
                  .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
              }.layoutWeight(1)
            }
            .width('100%')
            Button('执行滑动').width('100%').height(40).fontSize(fsz(13))
              .backgroundColor(CARD).fontColor(TEXT)
              .onClick(() => {
                this.doSwipe();
              })
          } else if (this.touchMode === 2) {
            Row({ space: 8 }) {
              Button('返回').layoutWeight(1).height(38).fontSize(fsz(13)).backgroundColor(CARD2).fontColor(TEXT)
                .onClick(() => {
                  this.doKey('Back');
                })
              Button('桌面').layoutWeight(1).height(38).fontSize(fsz(13)).backgroundColor(CARD2).fontColor(TEXT)
                .onClick(() => {
                  this.doKey('Home');
                })
              Button('电源').layoutWeight(1).height(38).fontSize(fsz(13)).backgroundColor(CARD2).fontColor(TEXT)
                .onClick(() => {
                  this.doKey('Power');
                })
            }
            .width('100%')
          } else {
            Row({ space: 8 }) {
              TextInput({ text: $$this.typeText, placeholder: '要输入的文字' })
                .height(40).fontSize(fsz(13)).layoutWeight(1)
                .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
              Button('输入')
                .width(76).height(40).fontSize(fsz(13))
                .backgroundColor(ACCENT).fontColor(ON_ACCENT)
                .onClick(() => {
                  if (this.typeText.length === 0) {
                    this.toast('先填要输入的文字');
                    return;
                  }
                  Gateway.inputText(this.typeText).then((r: ExecResult) => {
                    this.screenMsg = r.code === 0 ? ('已输入 ' + this.typeText.length + ' 个字符') : ('输入失败：' + r.err);
                  });
                })
            }
            .width('100%')
          }

          Text(this.touchMode === 0 ? '点击注入用 uitest uiInput click x y；坐标可直接点上面的截图取。'
            : (this.touchMode === 1 ? '滑动用 uitest uiInput swipe，起终点都是屏幕像素。'
              : (this.touchMode === 2 ? '三个系统按键走 uitest uiInput keyEvent。'
                : '文本注入走 uitest uiInput text，仅支持 ASCII；中文请用剪贴板方案。')))
            .fontSize(fsz(10)).fontColor(MUTED).width('100%')
        }
        .padding(16).backgroundColor(CARD).borderRadius(18).width('100%')
        .alignItems(HorizontalAlign.Start)

        Row().height(8)
      }
      .padding({ left: 16, right: 16, top: 4, bottom: 24 })
    }
    .scrollBar(BarState.Off)
    .layoutWeight(1)
  }
  @Builder ProcessTab() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Column({ space: 2 }) {
          Text('进程列表').fontSize(fsz(15)).fontWeight(FontWeight.Bold).fontColor(TEXT)
          Text('ps -ef · 名字 / PID / uid 都能搜').fontSize(fsz(11)).fontColor(MUTED)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Button(this.procBusy ? '…' : '刷新')
          .height(32).fontSize(fsz(12))
          .backgroundColor(CARD).fontColor(this.procBusy ? MUTED : ACCENT)
          .enabled(!this.procBusy)
          .onClick(() => {
            this.loadProcess();
          })
      }
      .width('100%')

      TextInput({ text: $$this.procFilter, placeholder: '搜索进程名 / PID 前缀 / uid' })
        .height(38).fontSize(fsz(12))
        .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)

      if (this.procMsg.length > 0) {
        Text(this.procMsg).fontSize(fsz(11)).fontColor(MUTED).width('100%')
      }

      if (this.processes.length === 0) {
        Column({ space: 6 }) {
          Text(this.procBusy ? '正在读取进程列表…' : '还没有进程列表')
            .fontSize(fsz(13)).fontColor(TEXT)
          Text('点右上角「刷新」从设备拉一次 ps -ef；几百个进程时用上面的搜索框过滤。')
            .fontSize(fsz(11)).fontColor(MUTED)
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%').padding(16)
        .backgroundColor(CARD).borderRadius(14)
      } else {
        List({ space: 6 }) {
          ForEach(this.filteredProcs().slice(0, LIST_CAP), (p: ProcessItem) => {
            ListItem() {
              Row({ space: 10 }) {
                Text('' + p.pid).fontSize(fsz(11)).fontColor(ACCENT).width(56).fontFamily('monospace')
                Column({ space: 2 }) {
                  Text(p.name).fontSize(fsz(12)).fontColor(TEXT).layoutWeight(1).maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text('uid ' + p.uid).fontSize(fsz(9)).fontColor(MUTED).maxLines(1)
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                Text('结束').fontSize(fsz(11)).fontColor(DEL_TX)
                  .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                  .backgroundColor(DEL_BG).borderRadius(12)
                  .onClick(() => {
                    this.killProc(p);
                  })
              }
              .width('100%')
              .padding({ left: 12, right: 12, top: 10, bottom: 10 })
              .backgroundColor(CARD).borderRadius(14)
            }
          }, (p: ProcessItem, idx: number) => p.pid + '_' + idx)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .height('100%')
    .padding(16)
  }
  @Builder FileRow(it: FileItem) {
    Row({ space: 10 }) {
      Text(it.isDir ? 'DIR' : 'FILE')
        .fontSize(fsz(10)).fontWeight(FontWeight.Bold)
        .fontColor(it.isDir ? ON_ACCENT : ACCENT)
        .backgroundColor(it.isDir ? ACCENT : ACCENT_SOFT)
        .borderRadius(6)
        .padding({ left: 6, right: 6, top: 3, bottom: 3 })
        .width(40)
        .textAlign(TextAlign.Center)

      Column({ space: 2 }) {
        Text(it.name)
          .fontSize(fsz(13)).fontColor(TEXT).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(it.isDir ? '目录' : (this.fmtSize(it.size) + ' · ' + it.mode))
          .fontSize(fsz(10)).fontColor(MUTED).maxLines(1)
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (!it.isDir) {
        Text('打开 ›').fontSize(fsz(11)).fontColor(ACCENT)
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .backgroundColor(CARD2)
    .borderRadius(14)
    .onClick(() => {
      this.openEntry(it);
    })
  }

  @Builder HitRow(path: string) {
    Row({ space: 10 }) {
      Text('FILE').fontSize(fsz(10)).fontWeight(FontWeight.Bold)
        .fontColor(ACCENT).backgroundColor(ACCENT_SOFT)
        .borderRadius(6).padding({ left: 6, right: 6, top: 3, bottom: 3 })
        .width(40).textAlign(TextAlign.Center)
      Text(path).fontSize(fsz(12)).fontColor(TEXT)
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      Text('打开 ›').fontSize(fsz(11)).fontColor(ACCENT)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .backgroundColor(CARD2)
    .borderRadius(14)
    .onClick(() => {
      this.openHit(path);
    })
  }

  @Builder FileTab() {
    Column() {
      if (this.fileOpen) {
        this.FileOpenView()
      } else {
        this.FileBrowseView()
      }
    }
    .width('100%')
    .height('100%')
  }

  /** 浏览态：路径条 → 搜索 → 列表，三块从上往下排 */
  @Builder FileBrowseView() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Button('↑')
          .width(44).height(38).fontSize(fsz(14))
          .backgroundColor(CARD2).fontColor(ACCENT)
          .onClick(() => {
            this.goUp();
          })
        TextInput({ text: $$this.dirPath, placeholder: '/data/local/tmp' })
          .height(38).fontSize(fsz(12)).layoutWeight(1)
          .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
          .onSubmit(() => {
            this.loadDir();
          })
        Button('前往')
          .width(60).height(38).fontSize(fsz(12))
          .backgroundColor(ACCENT).fontColor(ON_ACCENT)
          .onClick(() => {
            this.loadDir();
          })
      }
      .width('100%')

      Row({ space: 8 }) {
        Button(this.fileBusy ? '…' : '刷新')
          .height(32).fontSize(fsz(12))
          .backgroundColor(CARD2).fontColor(this.fileBusy ? MUTED : ACCENT)
          .enabled(!this.fileBusy)
          .onClick(() => {
            this.loadDir();
          })
        Blank()
        Text('隐藏文件').fontSize(fsz(11)).fontColor(MUTED)
        Toggle({ type: ToggleType.Switch, isOn: this.showHidden })
          .width(40).height(22)
          .selectedColor(ACCENT)
          .onChange((v: boolean) => {
            this.showHidden = v;
          })
      }
      .width('100%')

      Row({ space: 8 }) {
        TextInput({ text: $$this.searchKey, placeholder: '在当前目录下找文件，如 jpeg / log' })
          .height(36).fontSize(fsz(12)).layoutWeight(1)
          .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
        Button('搜索')
          .width(60).height(36).fontSize(fsz(12))
          .backgroundColor(CARD2).fontColor(ACCENT)
          .onClick(() => {
            this.doSearch();
          })
      }
      .width('100%')

      if (this.dirText.length > 0) {
        Text(this.dirText).fontSize(fsz(10)).fontColor(MUTED).width('100%')
      }
      if (this.searchMsg.length > 0) {
        Text(this.searchMsg).fontSize(fsz(11)).fontColor(MUTED).width('100%')
      }

      if (this.searchHits.length > 0) {
        Column({ space: 6 }) {
          Row({ space: 8 }) {
            Text('搜索结果').fontSize(fsz(12)).fontWeight(FontWeight.Bold).fontColor(TEXT).layoutWeight(1)
            Text('清空').fontSize(fsz(11)).fontColor(MUTED)
              .onClick(() => {
                this.searchHits = [];
                this.searchMsg = '';
              })
          }
          .width('100%')
          ForEach(this.searchHits.slice(0, 30), (p: string) => {
            this.HitRow(p)
          }, (p: string, idx: number) => 'hit' + idx)
        }
        .width('100%')
        .padding(12)
        .backgroundColor(CARD)
        .borderRadius(14)
      }

      if (this.fileItems.length === 0) {
        Column({ space: 6 }) {
          Text(this.fileBusy ? '正在读取目录…' : '这个目录还没读')
            .fontSize(fsz(13)).fontColor(TEXT)
          Text('点「刷新」列目录，或在上面的路径框里输入别的目录再点「前往」。')
            .fontSize(fsz(11)).fontColor(MUTED)
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%').padding(16)
        .backgroundColor(CARD).borderRadius(14)
      } else {
        List({ space: 6 }) {
          ForEach(this.visibleFiles(), (it: FileItem) => {
            ListItem() {
              this.FileRow(it)
            }
          }, (it: FileItem, idx: number) => it.name + '_' + idx)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .height('100%')
    .padding(16)
  }

  /** 打开态：整页让给内容，顶部文件名 / 类型 / 大小，底部保存 / 删除 / 重读 / 关闭 */
  @Builder FileOpenView() {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Column({ space: 3 }) {
          Text(this.baseName(this.filePath))
            .fontSize(fsz(14)).fontWeight(FontWeight.Bold).fontColor(TEXT)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          Text((this.fileKind === 'image' ? '图片' : (this.fileKind === 'binary' ? '二进制' : '文本')) +
            ' · ' + (this.fileInfo.length > 0 ? this.fileInfo : this.fileMsg))
            .fontSize(fsz(10)).fontColor(MUTED)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Text('复制路径')
          .fontSize(fsz(11)).fontColor(ACCENT)
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .backgroundColor(CARD2).borderRadius(12)
          .onClick(() => {
            this.copyText(this.filePath, '路径已复制');
          })
        Text('关闭')
          .fontSize(fsz(11)).fontColor(MUTED)
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .backgroundColor(CARD2).borderRadius(12)
          .onClick(() => {
            this.fileOpen = false;
          })
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 12, bottom: 12 })
      .backgroundColor(CARD)
      .borderRadius(16)

      if (this.fileKind === 'image' && this.fileImage.length > 0) {
        Image('data:' + this.mimeOf(this.extOf(this.filePath)) + ';base64,' + this.fileImage)
          .width('100%').layoutWeight(1).objectFit(ImageFit.Contain)
          .borderRadius(14).backgroundColor(CARD)
      } else if (this.fileKind === 'text') {
        TextArea({ text: $$this.fileContent })
          .width('100%').layoutWeight(1).fontSize(fsz(12))
          .backgroundColor(CARD2).fontColor(TEXT).borderRadius(14)
          .placeholderColor(MUTED)
      } else {
        Column({ space: 8 }) {
          Text(this.fileMsg.length > 0 ? this.fileMsg : '二进制文件，不按文本读取。')
            .fontSize(fsz(12)).fontColor(TEXT)
          Text('cat 出来是乱码，所以这里只显示信息；要原始内容走 /v1/file/read 或电脑端 pull。')
            .fontSize(fsz(10)).fontColor(MUTED)
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%').padding(16)
        .backgroundColor(CARD).borderRadius(14)
      }

      Row({ space: 8 }) {
        Button(this.fileBusy ? '…' : '保存')
          .layoutWeight(1).height(42).fontSize(fsz(13)).fontWeight(FontWeight.Bold)
          .enabled(this.fileKind === 'text' && !this.fileBusy)
          .backgroundColor(this.fileKind === 'text' ? ACCENT : CARD2)
          .fontColor(this.fileKind === 'text' ? ON_ACCENT : MUTED)
          .onClick(() => {
            this.writeFile();
          })
        Button('删除')
          .layoutWeight(1).height(42).fontSize(fsz(13))
          .backgroundColor(DEL_BG).fontColor(DEL_TX)
          .onClick(() => {
            this.askRemove();
          })
        Button('重读')
          .layoutWeight(1).height(42).fontSize(fsz(13))
          .backgroundColor(CARD2).fontColor(TEXT)
          .onClick(() => {
            this.openPathByType();
          })
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding(16)
  }
  @Builder AppRow(it: AppEntry) {
    Row({ space: 10 }) {
      Text(this.appTitle(it).substring(0, 1))
        .fontSize(fsz(15)).fontWeight(FontWeight.Bold)
        .fontColor(this.appPicked === it.bundleName ? ON_ACCENT : ACCENT)
        .width(36).height(36).borderRadius(12)
        .backgroundColor(this.appPicked === it.bundleName ? ACCENT : ACCENT_SOFT)
        .textAlign(TextAlign.Center)

      Column({ space: 2 }) {
        Text(this.appTitle(it))
          .fontSize(fsz(14)).fontWeight(FontWeight.Medium)
          .fontColor(this.appPicked === it.bundleName ? ACCENT : TEXT)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(it.bundleName)
          .fontSize(fsz(10)).fontColor(MUTED).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (this.appPicked === it.bundleName) {
        Text('✓').fontSize(fsz(14)).fontColor(ACCENT)
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ left: 10, right: 12, top: 8, bottom: 8 })
    .backgroundColor(this.appPicked === it.bundleName ? CARD : CARD2)
    .borderRadius(14)
    .onClick(() => {
      this.pickApp(it.bundleName);
    })
  }

  @Builder AppTab() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Column({ space: 2 }) {
          Text('应用').fontSize(fsz(15)).fontWeight(FontWeight.Bold).fontColor(TEXT)
          Text('bm dump · 启动 / 卸载 / 复制包名').fontSize(fsz(11)).fontColor(MUTED)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Button(this.appBusy ? '…' : '刷新')
          .height(32).fontSize(fsz(12))
          .backgroundColor(CARD).fontColor(this.appBusy ? MUTED : ACCENT)
          .enabled(!this.appBusy)
          .onClick(() => {
            this.doAppList();
          })
      }
      .width('100%')

      TextInput({ text: $$this.appFilter, placeholder: '搜索应用名 / 包名' })
        .height(38).fontSize(fsz(12))
        .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)

      if (this.appMsg.length > 0) {
        Text(this.appMsg).fontSize(fsz(11)).fontColor(MUTED).width('100%').maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }

      if (this.apps.length === 0) {
        Column({ space: 6 }) {
          Text(this.appBusy ? '正在读取应用列表…' : '还没有应用列表')
            .fontSize(fsz(13)).fontColor(TEXT)
          Text('点右上角「刷新」读一次 bm dump -a -l；机器上应用多时首次要一两秒。')
            .fontSize(fsz(11)).fontColor(MUTED)
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%').padding(16)
        .backgroundColor(CARD).borderRadius(14)
        .layoutWeight(1)
      } else {
        Text(this.filteredApps().length > LIST_CAP ? ('共 ' + this.filteredApps().length + ' 个 · 只显示前 ' + LIST_CAP + ' 个，用搜索缩小范围') : ('共 ' + this.filteredApps().length + ' 个'))
          .fontSize(fsz(10)).fontColor(MUTED).width('100%')
        List({ space: 6 }) {
          ForEach(this.shownApps(), (it: AppEntry) => {
            ListItem() {
              this.AppRow(it)
            }
          }, (it: AppEntry, idx: number) => it.bundleName + '_' + idx)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }

      // 底部固定操作条：输入 + 启动 + 卸载 + 复制
      Column({ space: 8 }) {
        Row({ space: 8 }) {
          Text('已选').fontSize(fsz(10)).fontColor(ACCENT)
            .padding({ left: 8, right: 8, top: 3, bottom: 3 })
            .backgroundColor(ACCENT_SOFT).borderRadius(10)
          Text(this.bundle.length > 0 ? this.appTitleOf(this.bundle) : '点上面的列表选一个，或直接填包名')
            .fontSize(fsz(11)).fontColor(this.bundle.length > 0 ? TEXT : MUTED)
            .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')

        TextInput({ text: $$this.bundle, placeholder: 'com.example.app' })
          .height(36).fontSize(fsz(12)).width('100%')
          .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)

        Row({ space: 8 }) {
          Button(this.appBusy ? '…' : '启动')
            .layoutWeight(1).height(40).fontSize(fsz(13)).fontWeight(FontWeight.Bold)
            .backgroundColor(ACCENT).fontColor(ON_ACCENT)
            .enabled(!this.appBusy)
            .onClick(() => {
              this.doStart();
            })
          Button('卸载')
            .layoutWeight(1).height(40).fontSize(fsz(13))
            .backgroundColor(DEL_BG).fontColor(DEL_TX)
            .onClick(() => {
              this.askUninstall();
            })
          Button('复制')
            .width(70).height(40).fontSize(fsz(13))
            .backgroundColor(CARD2).fontColor(TEXT)
            .onClick(() => {
              if (this.bundle.length === 0) {
                this.toast('先选一个应用');
                return;
              }
              this.copyText(this.bundle, '包名已复制');
            })
        }
        .width('100%')
      }
      .width('100%')
      .padding(12)
      .backgroundColor(CARD)
      .borderRadius(16)
    }
    .width('100%')
    .height('100%')
    .padding(16)
  }
  @Builder UnlockTab() {
    Scroll() {
      Column({ space: 12 }) {
        this.SectionTitle('一键解锁', '亮屏 → 从屏幕中部上滑 → 按 PIN 键盘坐标点按，整条序列一次执行，避免中途熄屏')

        Column({ space: 10 }) {
          this.Field('锁屏 PIN')
          TextInput({ text: $$this.pinText, placeholder: '数字密码，仅保存在本机' })
            .type(InputType.Number).maxLength(8).height(46)
            .backgroundColor(CARD2).fontColor(TEXT).fontSize(fsz(16)).borderRadius(12)

          Row({ space: 10 }) {
            Column({ space: 4 }) {
              this.Field('亮屏后延时 ms')
              TextInput({ text: $$this.unlockDelay }).type(InputType.Number).height(42).fontSize(fsz(14))
                .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Column({ space: 4 }) {
              this.Field('按键间隔 ms')
              TextInput({ text: $$this.unlockGap }).type(InputType.Number).height(42).fontSize(fsz(14))
                .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')

          Row({ space: 10 }) {
            Column({ space: 2 }) {
              Text('先熄屏再解锁').fontSize(fsz(13)).fontColor(TEXT)
              Text('测试用：先按灭屏幕，1.2 秒后整条序列重来').fontSize(fsz(10)).fontColor(MUTED)
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Toggle({ type: ToggleType.Switch, isOn: this.offFirst })
              .selectedColor(ACCENT)
              .onChange((v: boolean) => {
                this.offFirst = v;
                this.saveUnlock();
              })
          }
          .width('100%')

          Row({ space: 10 }) {
            Button(this.unlockBusy ? '执行中…' : '一键解锁')
              .layoutWeight(1).height(46).fontSize(fsz(15)).fontWeight(FontWeight.Bold)
              .enabled(!this.unlockBusy)
              .backgroundColor(this.unlockBusy ? CARD2 : ACCENT)
              .fontColor(this.unlockBusy ? MUTED : ON_ACCENT)
              .onClick(() => {
                this.doUnlock();
              })
            Button('仅亮屏')
              .width(104).height(46).fontSize(fsz(14))
              .enabled(!this.unlockBusy)
              .backgroundColor(CARD2).fontColor(TEXT)
              .onClick(() => {
                this.doWake();
              })
          }
          .width('100%')

          if (this.unlockMsg.length > 0) {
            Text(this.unlockMsg).fontSize(fsz(11)).fontColor(ACCENT).width('100%')
          }
        }
        .padding(16).backgroundColor(CARD).borderRadius(18).width('100%')
        .alignItems(HorizontalAlign.Start)

        Column({ space: 8 }) {
          Row({ space: 6 }) {
            Text('参数说明').fontSize(fsz(12)).fontColor(TEXT).fontWeight(FontWeight.Medium)
            Text(this.unlockHelp ? '▾' : '▸').fontSize(fsz(11)).fontColor(MUTED)
          }
          .onClick(() => {
            this.unlockHelp = !this.unlockHelp;
          })

          if (this.unlockHelp) {
            Text('· 键盘三列 x ≈ 0.394 / 0.5 / 0.605，三行 y ≈ 0.421 / 0.566 / 0.712，0 键 y ≈ 0.857（实测自 2800×1840，其它分辨率按比例换算）')
              .fontSize(fsz(10)).fontColor(MUTED).width('100%')
            Text('· 亮屏走 power-shell wakeup，不是 Power 切换，不会把已亮的屏按灭')
              .fontSize(fsz(10)).fontColor(MUTED).width('100%')
            Text('· 上滑起点在屏幕中部，终点向上 0.3 屏高，速度 12000')
              .fontSize(fsz(10)).fontColor(MUTED).width('100%')
            Text('· 某一环失败时，把「亮屏后延时」加到 1200ms 再试')
              .fontSize(fsz(10)).fontColor(MUTED).width('100%')
          }
        }
        .padding(14).backgroundColor(CARD).borderRadius(16).width('100%')
        .alignItems(HorizontalAlign.Start)

        Row().height(8)
      }
      .padding({ left: 16, right: 16, top: 4, bottom: 24 })
    }
    .scrollBar(BarState.Off)
    .layoutWeight(1)
  }

  @Builder DiagRow(name: string, desc: string, kind: string) {
    Row({ space: 10 }) {
      Column({ space: 3 }) {
        Text(name).fontSize(fsz(13)).fontColor(TEXT)
        Text(desc).fontSize(fsz(10)).fontColor(MUTED)
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Text(this.diagBusy ? '…' : '›').fontSize(fsz(16)).fontColor(this.diagBusy ? MUTED : ACCENT)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .backgroundColor(CARD2)
    .borderRadius(12)
    .onClick(() => {
      if (!this.diagBusy) {
        this.runDiag(kind);
      }
    })
  }

  @Builder DiagTab() {
    Scroll() {
      Column({ space: 12 }) {
        this.SectionTitle('系统诊断', 'hidumper 全局选项，uid 2000 直接读；点哪条跑哪条')

        Column({ space: 8 }) {
          this.DiagRow('内存全表', 'hidumper -s 1901 -a -a，按 PSS 排序看谁在吃内存', 'mem')
          this.DiagRow('CPU 负载', 'hidumper -s 1902，各核占用与频点', 'cpu')
          this.DiagRow('崩溃记录', 'hidumper -s 1201，列出最近的 faultlog 记录', 'crash')
          this.DiagRow('网卡信息', 'ifconfig + ip addr，看接口和地址', 'iface')
          this.DiagRow('网络流量', 'hidumper 流量统计，按进程看收发字节', 'traffic')
          this.DiagRow('CPU 频率', '各 cluster 当前频点与可用档位', 'cpufreq')
          this.DiagRow('系统信息', '设备型号 / 版本 / 构建指纹', 'cluster')
          this.DiagRow('共享库', 'hidumper 共享库映射，排查加载失败', 'shared')
        }
        .padding(12).backgroundColor(CARD).borderRadius(18).width('100%')

        // ---- 内存预热 ----
        Column({ space: 10 }) {
          Row({ space: 8 }) {
            Text('内存预热').fontSize(fsz(12)).fontColor(TEXT).fontWeight(FontWeight.Medium).layoutWeight(1)
            Text(this.warmTotal > 0 ? humanBytes(this.warmTotal) : '')
              .fontSize(fsz(10)).fontColor(ACCENT)
          }
          .width('100%')

          Text('把常用系统文件先读进内存，让页缓存提前建立。开机后马上跑一遍，之后就快一些。')
            .fontSize(fsz(10)).fontColor(MUTED).width('100%').lineHeight(fsz(15))

          Row({ space: 8 }) {
            Button(this.warmBusy ? '预热中…' : '开始预热')
              .layoutWeight(1).height(38).fontSize(fsz(12))
              .backgroundColor(ACCENT).fontColor(ON_ACCENT)
              .enabled(!this.warmBusy)
              .onClick(() => {
                this.runWarmUp();
              })
            Button('看内存')
              .width(88).height(38).fontSize(fsz(12))
              .backgroundColor(CARD2).fontColor(ACCENT)
              .enabled(!this.warmBusy)
              .onClick(() => {
                this.peekMem();
              })
          }
          .width('100%')

          if (this.warmMsg.length > 0) {
            Text(this.warmMsg).fontSize(fsz(10)).fontColor(MUTED).width('100%')
          }

          if (this.warmText.length > 0) {
            Text(this.warmText)
              .fontSize(fsz(10)).fontColor(TEXT).width('100%')
              .fontFamily('monospace').lineHeight(fsz(16))
              .padding(10).backgroundColor(CARD2).borderRadius(10)
          }
        }
        .padding(12).backgroundColor(CARD).borderRadius(18).width('100%')

        Column({ space: 8 }) {
          Text('指定查询').fontSize(fsz(12)).fontColor(TEXT).fontWeight(FontWeight.Medium).width('100%')
          Row({ space: 8 }) {
            TextInput({ text: $$this.urlText, placeholder: 'https://… 做连通性探测' })
              .layoutWeight(1).height(38).fontSize(fsz(12))
              .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
            Button('探测')
              .width(64).height(38).fontSize(fsz(12))
              .backgroundColor(ACCENT).fontColor(ON_ACCENT)
              .enabled(!this.diagBusy)
              .onClick(() => {
                this.runDiag('http');
              })
          }
          .width('100%')

          Row({ space: 8 }) {
            TextInput({ text: $$this.crashId, placeholder: '崩溃 record_id' })
              .layoutWeight(1).height(38).fontSize(fsz(12))
              .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
            Button('详情')
              .width(64).height(38).fontSize(fsz(12))
              .backgroundColor(CARD2).fontColor(ACCENT)
              .enabled(!this.diagBusy)
              .onClick(() => {
                this.runDiag('detail');
              })
          }
          .width('100%')
        }
        .padding(14).backgroundColor(CARD).borderRadius(18).width('100%')

        Column({ space: 8 }) {
          Row({ space: 8 }) {
            Text('输出').fontSize(fsz(12)).fontColor(TEXT).fontWeight(FontWeight.Medium).layoutWeight(1)
            Text('复制').fontSize(fsz(11)).fontColor(ACCENT)
              .onClick(() => {
                if (this.diagText.length === 0) {
                  this.toast('还没有输出');
                  return;
                }
                this.copyText(this.diagText, '输出已复制');
              })
            Text('清空').fontSize(fsz(11)).fontColor(MUTED)
              .onClick(() => {
                this.diagText = '';
                this.diagMsg = '';
              })
          }
          .width('100%')

          if (this.diagMsg.length > 0) {
            Text(this.diagMsg).fontSize(fsz(10)).fontColor(ACCENT).width('100%')
          }

          Scroll() {
            Text(this.diagText.length > 0 ? this.diagText : '点上面任意一条开始；输出会留在这里，可复制。')
              .fontSize(fsz(10)).fontColor(this.diagText.length > 0 ? MUTED : MUTED).fontFamily('monospace')
              .width('100%')
          }
          .width('100%').height(200)
          .padding(10).backgroundColor(BG_DEEP).borderRadius(12)
          .scrollBar(BarState.Auto)
          .align(Alignment.TopStart)
        }
        .padding(14).backgroundColor(CARD).borderRadius(18).width('100%')

        Column({ space: 8 }) {
          Row({ space: 6 }) {
            Text('高级自查').fontSize(fsz(12)).fontColor(TEXT).fontWeight(FontWeight.Medium)
            Text(this.diagAdv ? '▾' : '▸').fontSize(fsz(11)).fontColor(MUTED)
            Blank()
            Text('仅本机显示，不上传').fontSize(fsz(10)).fontColor(MUTED)
          }
          .width('100%')
          .onClick(() => {
            this.diagAdv = !this.diagAdv;
          })

          if (this.diagAdv) {
            Row({ space: 8 }) {
              Button('F-01 对照自查').layoutWeight(1).height(38).fontSize(fsz(12))
                .backgroundColor(CARD2).fontColor(TEXT)
                .onClick(() => {
                  this.runF01();
                })
              Button(this.dfxRunning ? '排查中…' : 'DFX 横向排查').layoutWeight(1).height(38).fontSize(fsz(12))
                .enabled(!this.dfxRunning)
                .backgroundColor(CARD2).fontColor(this.dfxRunning ? MUTED : TEXT)
                .onClick(() => {
                  this.runDfx();
                })
            }
            .width('100%')

            if (this.f01Verdict.length > 0) {
              Text(this.f01Verdict).fontSize(fsz(10)).fontColor(WARN).width('100%')
                .padding(10).backgroundColor(BG_DEEP).borderRadius(10)
            }
            if (this.f01Msg.length > 0) {
              Text(this.f01Msg).fontSize(fsz(10)).fontColor(MUTED).width('100%')
            }
            if (this.dfxMsg.length > 0) {
              Text(this.dfxMsg).fontSize(fsz(10)).fontColor(MUTED).width('100%')
            }
            if (this.dfxText.length > 0) {
              Text(this.dfxText).fontSize(fsz(9)).fontColor(MUTED).width('100%')
                .padding(10).backgroundColor(BG_DEEP).borderRadius(10)
            }
            if (this.f01Text.length > 0) {
              Text(this.f01Text).fontSize(fsz(9)).fontColor(MUTED).width('100%')
                .padding(10).backgroundColor(BG_DEEP).borderRadius(10)
            }

            Divider().color(CARD2)

            Row({ space: 8 }) {
              TextInput({ text: $$this.sbxBundle, placeholder: '沙箱探测：目标包名' })
                .layoutWeight(1).height(38).fontSize(fsz(12))
                .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
              Button('探测')
                .width(64).height(38).fontSize(fsz(12))
                .backgroundColor(CARD2).fontColor(TEXT)
                .onClick(() => {
                  this.runSbx();
                })
            }
            .width('100%')
            if (this.sbxMsg.length > 0) {
              Text(this.sbxMsg).fontSize(fsz(10)).fontColor(MUTED).width('100%')
            }
            if (this.sbxResult.length > 0) {
              Text(this.sbxResult).fontSize(fsz(9)).fontColor(MUTED).width('100%')
                .padding(10).backgroundColor(BG_DEEP).borderRadius(10)
            }
          }
        }
        .padding(14).backgroundColor(CARD).borderRadius(18).width('100%')
        .alignItems(HorizontalAlign.Start)

        Row().height(8)
      }
      .padding({ left: 16, right: 16, top: 4, bottom: 24 })
    }
    .scrollBar(BarState.Off)
    .layoutWeight(1)
  }
  @Builder ApiRow(m: string, p: string, d: string) {
    Column({ space: 2 }) {
      Row({ space: 8 }) {
        Text(m).fontSize(fsz(9)).fontColor(m === 'GET' ? OKC : WARN).width(30)
        Text(p).fontSize(fsz(11)).fontColor(TEXT).fontFamily('monospace').layoutWeight(1)
      }
      .width('100%')
      Text(d).fontSize(fsz(9)).fontColor(MUTED).width('100%')
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding({ top: 4, bottom: 4 })
  }

  @Builder TermTab() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Text('终端').fontSize(fsz(15)).fontWeight(FontWeight.Bold).fontColor(TEXT)
        Blank()
        Text(this.termOut.length > 0 ? '复制全部' : 'uid=2000 shell')
          .fontSize(fsz(10)).fontColor(this.termOut.length > 0 ? ACCENT : MUTED)
          .onClick(() => {
            if (this.termOut.length > 0) {
              this.copyText(this.termOut, '输出已复制');
            }
          })
        if (this.termOut.length > 0) {
          Text('清屏').fontSize(fsz(10)).fontColor(MUTED)
            .padding({ left: 6 })
            .onClick(() => {
              this.termOut = '';
              this.termMsg = '';
            })
        }
      }
      .width('100%')

      Row({ space: 8 }) {
        Text('cwd').fontSize(fsz(9)).fontColor(MUTED)
        Text(this.termCwd)
          .fontSize(fsz(11)).fontColor(ACCENT).fontFamily('monospace')
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
          .onClick(() => {
            this.copyText(this.termCwd, '路径已复制');
          })
      }
      .width('100%')

      Row({ space: 8 }) {
        TextInput({ text: $$this.termCmd, placeholder: '输入命令，回车执行' })
          .height(42).fontSize(fsz(12)).fontFamily('monospace')
          .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
          .layoutWeight(1)
          .onSubmit(() => {
            this.runTerm();
          })
        Button(this.termBusy ? '…' : '执行')
          .height(42).width(64).fontSize(fsz(13)).fontWeight(FontWeight.Bold)
          .backgroundColor(this.termBusy ? CARD2 : ACCENT)
          .fontColor(this.termBusy ? MUTED : ON_ACCENT)
          .borderRadius(12)
          .enabled(!this.termBusy)
          .onClick(() => {
            this.runTerm();
          })
      }
      .width('100%')

      Row({ space: 8 }) {
        Text(this.termBusy ? '执行中…' : (this.termMsg.length > 0 ? this.termMsg : '就绪'))
          .fontSize(fsz(9)).fontColor(this.termBusy ? ACCENT : MUTED).layoutWeight(1).maxLines(1)
        Text(this.termCwd.length > 0 ? 'cd 由本页维持' : '').fontSize(fsz(9)).fontColor(MUTED)
      }
      .width('100%')

      Scroll(this.termScroller) {
        Text(this.termOut.length > 0 ? this.termOut :
          '$ 输入命令后回车，输出会累积在这里\n$ cd 会记住当前目录，clear 清屏')
          .fontSize(fsz(11))
          .fontFamily('monospace')
          .fontColor(this.termOut.length > 0 ? TEXT : MUTED)
          .width('100%')
          .textAlign(TextAlign.Start)
          .copyOption(CopyOptions.LocalDevice)
      }
      .align(Alignment.TopStart)
      .scrollBar(BarState.Off)
      .width('100%')
      .layoutWeight(1)
      .padding(12)
      .backgroundColor(CARD)
      .borderRadius(14)
      .edgeEffect(EdgeEffect.Spring)

      if (this.termOut.length === 0) {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.termHints, (h: string) => {
            Text(h)
              .fontSize(fsz(10)).fontColor(MUTED).fontFamily('monospace')
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              .padding({ left: 9, right: 9, top: 6, bottom: 6 })
              .margin({ right: 6, bottom: 6 })
              .backgroundColor(CARD2).borderRadius(8)
              .onClick(() => {
                this.termCmd = h;
              })
          }, (h: string, idx: number) => 'hint' + idx)
        }
        .width('100%')
      } else if (this.termHist.length > 0) {
        Scroll() {
          Row({ space: 6 }) {
            ForEach(this.termHist.slice(0, 8), (h: string) => {
              Text(h)
                .fontSize(fsz(10)).fontColor(MUTED).fontFamily('monospace')
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                .backgroundColor(CARD2).borderRadius(8)
                .onClick(() => {
                  this.termCmd = h;
                })
            }, (h: string, idx: number) => idx.toString() + h)
          }
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')
        .height(30)
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
    .alignItems(HorizontalAlign.Start)
  }
  /**
   * [SP-AUTH] 授权自检。
   *
   * 问 /v1/auth/self 拿分组表与总开关状态；再逐个探一个「代表性端点」，
   * 从 403 与 200 的差别反推哪些分组已经放行。
   * 不直接调 /v1/auth/list —— 那属于 auth_admin 分组且逐次确认，
   * 自检本身不该给用户弹一串确认框。
   */
  private async probeAuth(): Promise<void> {
    if (this.authProbing) {
      return;
    }
    this.authProbing = true;
    this.authSummary = '';
    this.authDenied = '';
    try {
      const self: Rel = await callApi('/v1/auth/self', '{}');
      if (self.ok !== true) {
        this.authSummary = self.error !== undefined && self.error.length > 0
          ? self.error : '星枢没有响应授权查询，请确认已升级到支持授权的版本';
        this.authProbing = false;
        return;
      }
      const enabled: boolean = self.enabled === true;
      const denied: string[] = [];
      // 代表端点 → 汇报用的能力名
      const probes: string[][] = [
        ['/v1/device', '设备信息'],
        ['/v1/process/list', '进程查询'],
        ['/v1/file/list', '读取文件'],
        ['/v1/app/list', '应用信息'],
        ['/v1/screen/capture', '读取屏幕']
      ];
      for (let i = 0; i < probes.length; i++) {
        const r: Rel = await callApi(probes[i][0], '{"path":"/","width":16}', 12000);
        if (r.code === 403) {
          denied.push(probes[i][1]);
        }
      }
      if (!enabled) {
        this.authSummary = '星枢的调用授权总开关处于关闭状态 —— 此时所有外部调用都会被拒绝。';
      } else if (denied.length === 0) {
        this.authSummary = '已获得基础只读能力授权：设备信息、进程、文件、应用、屏幕截图均可正常调用。';
      } else {
        this.authSummary = '部分能力尚未获准，其余可用。';
      }
      this.authDenied = denied.join('、');
    } catch (e) {
      this.authSummary = '自检失败：' + (e as Error).message;
    }
    this.authProbing = false;
  }

  @Builder ConnTab() {
    Scroll() {
      Column({ space: 14 }) {
        Column({ space: 12 }) {
          Row({ space: 10 }) {
            Column({ space: 2 }) {
              Text('连接星枢').fontSize(fsz(15)).fontWeight(FontWeight.Bold).fontColor(TEXT)
              Text(this.brokerOk ? (this.sn.length > 0 ? this.sn : '已连接') : '未连接')
                .fontSize(fsz(10))
                .fontColor(this.brokerOk ? ACCENT : MUTED)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Row({ space: 6 }) {
              Row().width(8).height(8).borderRadius(4)
                .backgroundColor(this.brokerOk ? OKC : WARN)
              Text(this.brokerOk ? '在线' : '离线')
                .fontSize(fsz(11)).fontColor(this.brokerOk ? OKC : MUTED)
            }
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .backgroundColor(CARD2)
            .borderRadius(14)
            .onClick(() => {
              this.checkBroker(true);
            })
          }
          .width('100%')

          Text('打开星枢「接口」页 → 开启本地网关 → 点「复制令牌」，粘到下面。两个应用必须装在同一台设备，通信只走 127.0.0.1。')
            .fontSize(fsz(10)).fontColor(MUTED).width('100%').lineHeight(16)

          // [SP-AUTH] 授权自检：一次问清「我现在被允许调什么」
          // 放在连接页而不是新开一页，是因为用户遇到 403 时第一反应就是来这里。
          Column({ space: 8 }) {
            Row({ space: 8 }) {
              Text('调用授权')
                .fontSize(fsz(12)).fontWeight(FontWeight.Medium).fontColor(TEXT)
                .layoutWeight(1)
              Text(this.authProbing ? '查询中…' : '自检')
                .fontSize(fsz(11)).fontColor(this.authProbing ? MUTED : ACCENT)
                .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                .backgroundColor(CARD2).borderRadius(11)
                .onClick(() => {
                  this.probeAuth();
                })
            }
            .width('100%')

            Text(this.authSummary.length > 0 ? this.authSummary
              : '点「自检」查看：星枢是否开着授权总开关、你目前被允许调用哪些能力。')
              .fontSize(fsz(10)).fontColor(MUTED).width('100%').lineHeight(16)

            if (this.authDenied.length > 0) {
              Column({ space: 4 }) {
                Text('以下能力尚未获准（到星枢「授权」页点允许后重试）：')
                  .fontSize(fsz(10)).fontColor(WARN).width('100%')
                Text(this.authDenied)
                  .fontSize(fsz(10)).fontColor(MUTED).width('100%').lineHeight(16)
              }
              .alignItems(HorizontalAlign.Start)
              .width('100%')
              .padding(10)
              .backgroundColor(CARD2)
              .borderRadius(10)
            }
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(12)
          .backgroundColor(CARD2)
          .borderRadius(14)

          Row({ space: 10 }) {
            Column({ space: 4 }) {
              Text('端口').fontSize(fsz(10)).fontColor(MUTED).width('100%')
              TextInput({ text: $$this.portText, placeholder: '18790' })
                .type(InputType.Number)
                .height(38).fontSize(fsz(13))
                .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
            }
            .layoutWeight(1)

            Button('连接')
              .height(38).fontSize(fsz(13)).fontWeight(FontWeight.Bold)
              .backgroundColor(ACCENT).fontColor(ON_ACCENT).borderRadius(12)
              .margin({ top: 18 })
              .onClick(() => {
                this.saveConf();
              })
          }
          .width('100%')

          Column({ space: 4 }) {
            Text('令牌 X-StarPivot-Token').fontSize(fsz(10)).fontColor(MUTED).width('100%')
            TextInput({ text: $$this.tokenText, placeholder: '粘贴星枢里复制的令牌' })
              .height(38).fontSize(fsz(12))
              .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
          }
          .width('100%')

          Row({ space: 8 }) {
            Button('保存并连接')
              .layoutWeight(1)
              .height(40).fontSize(fsz(13)).fontWeight(FontWeight.Bold)
              .backgroundColor(ACCENT).fontColor(ON_ACCENT).borderRadius(12)
              .onClick(() => {
                this.saveConf();
              })
            Button('复制令牌')
              .height(40).fontSize(fsz(12))
              .backgroundColor(CARD2).fontColor(TEXT).borderRadius(12)
              .onClick(() => {
                this.copyToken();
              })
          }
          .width('100%')

          if (this.ident.length > 0) {
            Text(this.ident).fontSize(fsz(9)).fontColor(MUTED).width('100%')
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          if (this.capCount >= 0) {
            Text('网关开放能力 ' + this.capCount + ' 项')
              .fontSize(fsz(10)).fontColor(ACCENT).width('100%')
          }
        }
        .padding(16)
        .backgroundColor(CARD)
        .borderRadius(18)
        .width('100%')

        Column({ space: 6 }) {
          Text('说明').fontSize(fsz(12)).fontWeight(FontWeight.Bold).fontColor(TEXT)
          Text('· 令牌只存在本应用的 preferences 里，不上传、不写日志；截图分享时注意别把令牌拍进去。')
            .fontSize(fsz(10)).fontColor(MUTED).width('100%').lineHeight(16)
          Text('· 网关关掉后本应用只会提示未连接，任何页面都不会自己执行命令。')
            .fontSize(fsz(10)).fontColor(MUTED).width('100%').lineHeight(16)
          Text('· 终端页需要星枢那边先打开「允许第三方应用执行 shell」，否则返回端点未开启。')
            .fontSize(fsz(10)).fontColor(MUTED).width('100%').lineHeight(16)
        }
        .padding(16)
        .backgroundColor(CARD)
        .borderRadius(18)
        .width('100%')
        .alignItems(HorizontalAlign.Start)

        Row().height(8)
      }
      .padding({ left: 16, right: 16, top: 16, bottom: 24 })
    }
    .scrollBar(BarState.Off)
    .layoutWeight(1)
  }
  @Builder AboutRow(k: string, v: string) {
    Row() {
      Text(k).fontSize(fsz(13)).fontColor(MUTED)
      Blank()
      Text(v).fontSize(fsz(13)).fontColor(TEXT).maxLines(2).textAlign(TextAlign.End).layoutWeight(1)
    }
    .width('100%')
  }

  @Builder KindRow(p: string, d: string) {
    Row() {
      Text(p).fontSize(fsz(12)).fontColor(ACCENT).fontFamily('monospace').layoutWeight(1)
      Text(d).fontSize(fsz(11)).fontColor(MUTED).textAlign(TextAlign.End).maxLines(2)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  @Builder AboutTab() {
    Scroll() {
      Column({ space: 12 }) {
        Column({ space: 6 }) {
          Row({ space: 10 }) {
            Text('XS 工具箱').fontSize(fsz(22)).fontWeight(FontWeight.Bold).fontColor(ACCENT)
            Text('XS Toolbox').fontSize(fsz(12)).fontColor(MUTED)
          }
          .alignItems(VerticalAlign.Bottom)
          Text('v' + (this.appVer.length > 0 ? this.appVer : '1.0.0') + ' · com.starpivot.tools.xs')
            .fontSize(fsz(11)).fontColor(MUTED)
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
        .padding({ left: 18, right: 18, top: 18, bottom: 18 })
        .backgroundColor(CARD)
        .borderRadius(18)

        Column({ space: 14 }) {
          this.AboutRow('作者', '天狼星蚀')
          this.AboutRow('GitHub', 'xiotenstellar67')
          this.AboutRow('仓库', 'github.com/xiotenstellar67/StarPivot')
          this.AboutRow('许可证', 'MIT')
          this.AboutRow('依赖', '星枢 1.2.2 及以上')
        }
        .width('100%')
        .padding(18)
        .backgroundColor(CARD)
        .borderRadius(18)

        Text('本应用不持有任何系统权限，只是星枢网关的客户端：能做什么完全由星枢的 /v1/capabilities 决定，权限边界与 uid 2000(shell) 一致。请在你自己拥有或已获授权的设备上使用。')
          .fontSize(fsz(10)).fontColor(MUTED).width('100%').lineHeight(16)

        Row().height(8)
      }
      .padding({ left: 16, right: 16, top: 16, bottom: 24 })
    }
    .scrollBar(BarState.Off)
    .layoutWeight(1)
  }
  @Builder SettingsPanel() {
    Column() {
      Row({ space: 12 }) {
        Text('设置').fontSize(fsz(19)).fontWeight(FontWeight.Bold).fontColor(TEXT)
        Blank()
        Text('完成').fontSize(fsz(14)).fontWeight(FontWeight.Bold).fontColor(ACCENT)
          .padding({ left: 10, right: 2, top: 6, bottom: 6 })
          .onClick(() => {
            this.showSettings = false;
          })
      }
      .width('100%')
      .padding({ left: 18, right: 18, top: 18, bottom: 10 })

      Scroll() {
        Column({ space: 14 }) {
          // 外观：四行说完
          Column({ space: 16 }) {
            Row({ space: 12 }) {
              Text('背景').fontSize(fsz(12)).fontColor(MUTED).width(44)
              Row({ space: 10 }) {
                ForEach(BG_PRESETS, (p: BgPreset, i: number) => {
                  Row()
                    .height(28).layoutWeight(1).borderRadius(9)
                    .backgroundColor(p.bg)
                    .border({ width: this.bgIdx === i ? 2 : 1, color: this.bgIdx === i ? ACCENT : LINE })
                    .onClick(() => {
                      this.bgIdx = i;
                      this.applyLook();
                    })
                }, (p: BgPreset) => p.name)
              }
              .layoutWeight(1)
            }
            .width('100%')

            Row({ space: 12 }) {
              Text('高亮').fontSize(fsz(12)).fontColor(MUTED).width(44)
              Row({ space: 10 }) {
                ForEach(ACC_PRESETS, (p: AccPreset, i: number) => {
                  Row()
                    .height(28).layoutWeight(1).borderRadius(9)
                    .backgroundColor(p.color)
                    .border({ width: this.accIdx === i ? 2 : 1, color: this.accIdx === i ? TEXT : LINE })
                    .onClick(() => {
                      this.accIdx = i;
                      this.applyLook();
                    })
                }, (p: AccPreset) => p.name)
              }
              .layoutWeight(1)
            }
            .width('100%')

            Row({ space: 12 }) {
              Text('字号').fontSize(fsz(12)).fontColor(MUTED).width(44)
              Row({ space: 8 }) {
                this.FontChip('小', 0)
                this.FontChip('标准', 1)
                this.FontChip('大', 2)
              }
              .layoutWeight(1)
            }
            .width('100%')

            Row({ space: 12 }) {
              Text('详情').fontSize(fsz(12)).fontColor(MUTED).width(44)
              Text('主信息后附通道 / 端口 / 身份与最近事件')
                .fontSize(fsz(10)).fontColor(MUTED).layoutWeight(1).maxLines(2)
              Toggle({ type: ToggleType.Switch, isOn: this.diagOn })
                .selectedColor(ACCENT)
                .switchPointColor(ON_ACCENT)
                .onChange((v: boolean) => {
                  this.diagOn = v;
                  this.saveUiCfg();
                })
            }
            .width('100%')

            Row({ space: 12 }) {
              Text('动画').fontSize(fsz(12)).fontColor(MUTED).width(44)
              Toggle({ type: ToggleType.Switch, isOn: this.animOn })
                .selectedColor(ACCENT)
                .switchPointColor(ON_ACCENT)
                .onChange((v: boolean) => {
                  this.animOn = v;
                  this.saveUiCfg();
                  this.themeRev = this.themeRev + 1;
                })
              Blank()
            }
            .width('100%')
          }
          .width('100%')
          .padding(16)
          .backgroundColor(CARD)
          .borderRadius(18)

          Text('窗口 ' + this.winDbg)
            .fontSize(fsz(10)).fontColor(MUTED).width('100%').lineHeight(15)

          Row().height(16)
        }
        .padding({ left: 16, right: 16, top: 8, bottom: 24 })
      }
      .scrollBar(BarState.Off)
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(BG)
    .padding({ top: this.insTop, bottom: this.insBot })
    .transition(TransitionEffect.move(TransitionEdge.BOTTOM)
      .animation({ duration: this.animOn ? 260 : 1, curve: Curve.EaseOut })
      .combine(TransitionEffect.OPACITY.animation({ duration: this.animOn ? 200 : 1 })))
  }
  @Builder TabBar() {
    Row() {
      this.TabItem(0, '功能')
      this.TabItem(1, '连接')
      this.TabItem(2, '关于')
    }
    .width('100%')
    .height(56 + this.insBot)
    .padding({ bottom: this.insBot })
    .backgroundColor(CARD)
    .border({ width: { top: 1 }, color: LINE })
  }

  /** 页面骨架。参数 k 只为在改配色时把整棵树重建一次，本身不参与布局 */
  @Builder Shell(k: number) {
    Stack() {
      // 底层：纯色背景铺满整屏，状态栏和手势条那一条也一起涂上
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(BG)
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END])

      if (this.wide) {
        // 宽屏（平板 / 2in1）：左侧栏放全部入口，右侧是页头 + 正文
        Row() {
          this.NavRail()

          Column() {
            this.Header()

            Row() {
              this.PageBody()
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
            .alignItems(VerticalAlign.Top)
          }
          .layoutWeight(1)
          .height('100%')
          .padding({ top: this.insTop, bottom: this.insBot })
        }
        .width('100%')
        .height('100%')
        .alignItems(VerticalAlign.Top)
      } else {
        // 窄屏（手机）：底栏四个一级入口，功能页内部用顶部 chip 选子页
        Column() {
          this.Header()

          Row() {
            this.PageBody()
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Top)

          this.TabBar()
        }
        .width('100%')
        .height('100%')
        .padding({ top: this.insTop })
      }
    }
    .width('100%')
    .height('100%')
  }

  build() {
    Stack() {
      /**
       * 色值都是模块级变量，改了不会自己触发重绘（上一版改完背景要切页才生效）。
       * 这里用 themeRev 当 key：数值一变，ForEach 就把整个骨架销毁重建，
       * 侧栏、页头、底栏、各页卡片一并换成新颜色。
       */
      ForEach([this.themeRev], (k: number) => {
        this.Shell(k)
      }, (k: number) => 'shell' + k)

      if (this.showSettings) {
        // 设置面板同样吃 key，否则停在这一页时改色看不到变化
        ForEach([this.themeRev], (k: number) => {
          this.SettingsPanel()
        }, (k: number) => 'set' + k)
      }
    }
    .width('100%')
    .height('100%')
    .onAreaChange((oldArea: Area, newArea: Area) => {
      const w: number = Number(newArea.width);
      if (w > 0) {
        const nw: boolean = w >= 600;
        if (nw !== this.wide) {
          this.wide = nw;
        }
      }
    })
  }
}
