import { common, bundleManager, abilityAccessCtrl, Permissions, Want } from '@kit.AbilityKit';
import { KeepAlive, KeepResult } from '../common/KeepAlive';
import { preferences } from '@kit.ArkData';
import { pasteboard, BusinessError } from '@kit.BasicServicesKit';
import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { ApiServer } from 'starpivot_common';
import { ApiConfig, API_CONFIG_FILE, writeTextAtomic } from 'starpivot_common';
import { newGatewayToken, isStrongToken } from 'starpivot_common';
import { ExecResult, ProcessItem } from 'starpivot_common';
import { Gateway } from 'starpivot_common';
import { LocalHdc } from 'starpivot_common';
import { BackgroundHost } from '../common/BackgroundHost';
import { BackgroundStatus, isOnline, Liveness, StatusLoad } from 'starpivot_common';
import { BgEvent, byLabel, HistoryLoad, kindLabel, SHOW_HISTORY } from '../common/BackgroundHistory';
import { InstallProgress, WorkerManifest } from '../common/WorkerInstaller';
import { display, window } from '@kit.ArkUI';
// [SP-AUTH] 调用授权：分组元信息、授权表、待确认队列
import { AuthStore, CapMeta, Grant, PendingReq, AuditItem, TTL_OPTIONS, TtlOption, allCaps } from 'starpivot_common';
import { ShizukuCompat, StubPickResult } from '../common/ShizukuCompat';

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
let TEXT: string = '#F2F2F4';

@Observed
class ThemePalette {
  bg: string = '#26262A';
  bgDeep: string = '#1F1F22';
  card: string = '#333338';
  card2: string = '#3D3D44';
  accent: string = '#FFC400';
  accentDim: string = '#D9A400';
  accentSoft: string = '#3A3418';
  okc: string = '#FFC400';
  warn: string = '#FF9B9E';
  text: string = '#F2F2F4';
  muted: string = '#A9A9B2';
  line: string = '#4A4A52';
  onAccent: string = '#17171A';
  delBg: string = '#4DE5484D';
  delTx: string = '#FF9B9E';
  glassCard: string = '#88333338';
  glassCard2: string = '#703D3D44';
  glassBar: string = '#C41F1F22';
  glassEdge: string = '#2EFFFFFF';
  glassEdgeHi: string = '#4DFFFFFF';
  glassGlow: string = '#36FFC400';
  glassGlowZero: string = '#00FFC400';
  glassGlowSub: string = '#1C5AA8FF';
  glassAccent: string = '#33FFC400';
  glassSheenTop: string = '#A843434A';
  glassSheenBot: string = '#851F1F22';
  fs: number = 1;
}

function argb(alpha: number, s: string): string {
  const clamp = (v: number): number => Math.max(0, Math.min(255, Math.round(v)));
  const a: number = clamp(alpha * 255);
  const ah: string = a.toString(16);
  const a2: string = ah.length === 1 ? ('0' + ah) : ah;
  const h: string = s.startsWith('#') ? s.substring(1) : s;
  const rgb: string = h.length >= 6 ? h.substring(h.length - 6) : h;
  return '#' + a2 + rgb;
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

/** 一级导航：0 中枢（概览+后台+接口） / 1 终端 / 2 接入AI / 3 关于 / 4 授权 */
const NAV_LABELS: string[] = ['中枢', '终端', '接入AI', '关于', '授权'];
/** 免责声明条目：文案是产品的一部分，改动需同步 README 与官网 */
class DisclaimerItem {
  title: string = '';
  body: string = '';
}

function dItem(t: string, b: string): DisclaimerItem {
  const d: DisclaimerItem = new DisclaimerItem();
  d.title = t;
  d.body = b;
  return d;
}

const DISCLAIMER_ITEMS: DisclaimerItem[] = [
  dItem('1. 自担风险',
    '本应用以「现状」提供，不对任何明示或暗示的担保负责，包括但不限于适销性、特定用途适用性与不侵权。'
    + '你使用本应用所做的一切操作及其后果，由你本人承担。'),
  dItem('2. 能力边界与越权声明',
    '本应用不获取 root，不绕过系统权限模型，执行身份固定为 uid 2000(shell)，与开发者调试通道同权。'
    + '它不能读取其它应用的私有数据，也不能修改系统分区。任何声称「本应用可 root」的说法都是误传。'),
  dItem('3. 数据与隐私',
    '本应用不上传、不收集、不分析任何设备数据；所有操作在本机完成，网络仅用于本机回环通信。'
    + '授权记录、令牌、PIN 只保存在本机应用沙箱内。卸载即随沙箱一并清除。'),
  dItem('4. 第三方调用与授权',
    '同机其它应用调用本应用接口时，须经你逐项手动批准。授权以「应用标识 × 能力分组」为粒度，'
    + '可随时撤销、可设有效期。本机无法取得对端包名，调用方身份是自报的，'
    + '因此同一台设备上的恶意应用可能冒用名称复用授权 —— 请只授权你信任的应用。'),
  dItem('5. 不可用于违规用途',
    '禁止用于侵犯他人隐私、未经许可控制他人设备、绕过他人设备的安全设置、'
    + '规避应用商店审核或其他违反当地法律法规的行为。'),
  dItem('6. 设备损坏风险',
    '写入或删除系统路径、强停关键进程、安装来路不明的应用，可能导致设备异常、'
    + '数据丢失或需要恢复出厂设置。请勿在主力工作设备上执行未经确认的批量操作。'),
  dItem('7. 无保修与责任限制',
    '在法律允许的最大范围内，作者与贡献者不对因使用或无法使用本应用造成的任何直接、间接、'
    + '偶然、特殊或后果性损害承担责任，包括但不限于数据丢失、设备损坏、业务中断与利润损失。'),
  dItem('8. 第三方组件与商标',
    '本应用仅使用 HarmonyOS 系统 Kit，无第三方运行时依赖。文中提及的产品名、商标、'
    + '界面图标归各自权利人所有，仅作说明用途，不代表任何形式的关联、赞助或背书。')
];

/** 一级导航页数（越界一律回 0） */
const NAV_COUNT: number = 5;

function buildThemePalette(bgIdx: number, accIdx: number, fsScale: number): ThemePalette {
  const bp: BgPreset = BG_PRESETS[bgIdx >= 0 && bgIdx < BG_PRESETS.length ? bgIdx : 0];
  const ap: AccPreset = ACC_PRESETS[accIdx >= 0 && accIdx < ACC_PRESETS.length ? accIdx : 0];
  const p: ThemePalette = new ThemePalette();
  p.bg = bp.bg;
  p.bgDeep = bp.deep;
  p.card = shift(bp.bg, 13);
  p.card2 = shift(bp.bg, 23);
  p.line = shift(bp.bg, 44);
  p.accent = ap.color;
  p.okc = ap.color;
  p.accentDim = shift(ap.color, -30);
  p.accentSoft = shift(bp.bg, 34);
  const c: number[] = hexToRgb(ap.color);
  // 高亮色偏亮时，其上文字用深色；偏暗时用浅色
  const lum: number = (c[0] * 299 + c[1] * 587 + c[2] * 114) / 1000;
  p.onAccent = lum > 150 ? '#17171A' : '#F7F7F8';
  // 危险动作使用暗红玻璃态，避免与普通灰色按钮混淆
  p.delBg = '#4DE5484D';
  p.delTx = '#FF9B9E';
  p.warn = '#FF9B9E';
  p.glassCard = argb(0.56, p.card);
  p.glassCard2 = argb(0.46, p.card2);
  p.glassBar = argb(0.78, p.bgDeep);
  p.glassEdge = '#2EFFFFFF';
  p.glassEdgeHi = '#4DFFFFFF';
  p.glassGlow = argb(0.24, p.accent);
  p.glassGlowZero = argb(0.0, p.accent);
  p.glassGlowSub = argb(0.12, '#5AA8FF');
  p.glassAccent = argb(0.22, p.accent);
  p.glassSheenTop = argb(0.66, shift(p.card, 16));
  p.glassSheenBot = argb(0.52, p.bgDeep);
  p.fs = fsScale;
  // 同步给窗口 chrome 读取
  BG = p.bg;
  BG_DEEP = p.bgDeep;
  return p;
}

@Entry
@Component
struct Index {
  @State curTab: number = 0;
  /** 响应式主题色板：直接驱动属性重绘，无需销毁重建整棵页面树 */
  @State th: ThemePalette = buildThemePalette(0, 0, 1);
  /** 沉浸式：状态栏、底部手势条各占多高（vp），由系统安全区实时算出 */
  @State winDbg: string = '';
  @State insTop: number = 0;
  @State insBot: number = 0;
  @State kbH: number = 0;
  /** 宽屏（>=600vp）时切换左侧栏与并排布局 */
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
  @State shotW: string = '1600';
  @State shotH: string = '0';
  @State showSettings: boolean = false;
  @State bgIdx: number = 0;
  @State accIdx: number = 0;
  @State fontStep: number = 1;
  @State animOn: boolean = true;
  /** 是否在界面里显示通道 / 端口 / 身份与最近事件这些运行详情 */
  @State diagOn: boolean = false;
  @State pageAlpha: number = 1;

  // ---------- Shizuku 兼容（存根安装 / 执行回传） ----------
  @StorageProp('stubRelay') @Watch('onStubRelay') stubRelay: string = '';
  @State stubAskRaw: string = '';
  @State stubAskCmd: string = '';
  @State stubAskMeta: string = '';
  @State stubAskBusy: boolean = false;
  @State stubBusy: boolean = false;
  @State stubResUri: string = '';
  @State stubMsg: string = '';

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
  /**
   * [SP-FIX-YIELD-FLAG] 正在把 18790 让给后台模块的窗口期。
   * 只用于抑制看门狗，**不写进共享配置**、也不参与 effectiveApiOn() ——
   * 否则用户在等待期间拨任何开关，都会把 api-config.json 的 apiOn 改成 false。
   */
  private apiYielding: boolean = false;
  @State configWriteError: string = '';

  // ---------- 后台常驻（1.2.3 融合：无界面 worker 托管网关）----------
  private bgHost: BackgroundHost | null = null;
  private bgTimer: number = -1;
  @State bgStatus: BackgroundStatus = new BackgroundStatus();
  @State bgOnline: boolean = false;
  @State bgBusy: boolean = false;
  @State bgMsg: string = '';
  @State bgPercent: number = 0;
  @State bgDetail: string = '';
  @State bgManifest: string = '';
  @State bgLog: string = '';
  @State bgLogOpen: boolean = false;
  // [SP-FIX-LIVENESS-UI] 判活的三态展示位。
  //   bgLiveLabel   —— 已本地化的人话（在线 / 在线（心跳停更）/ 疑似冻结 / 无心跳 …）
  //   bgLiveDetail  —— 判据说明，排障时直接可读
  //   bgSuspectedFreeze —— 心跳停但进程还在（端口能握手），这是「该点停止再激活」的信号
  //   bgStatusIssue —— 状态文件读不出来时的原因（坏 JSON / 超大 / 读失败），空串表示一切正常
  @State bgLiveLabel: string = '';
  @State bgLiveDetail: string = '';
  @State bgSuspectedFreeze: boolean = false;
  @State bgStatusIssue: string = '';
  /** 最近后台事件（有界：最多 SHOW_HISTORY 条）。判活算得细但会被下次覆盖，这里是它的存档 */
  @State bgEvents: BgEvent[] = [];
  /** 历史文件本身的问题（坏行数/读不出来）。空串表示正常 */
  @State bgHistoryIssue: string = '';
  /** 事件区是否展开：默认收起，避免卡片太长 */
  @State bgEventsOpen: boolean = false;
  /** 判活结果的代次：异步落地时比对，旧结果一律丢弃（见 refreshBackground 的注释） */
  private bgLiveSeq: number = 0;
  @State apiPort: string = '18790';
  @State editApiPort: string = '18790';
  /** 手填 hdcd 端口，0 = 自动探测 */
  @State hdcManual: string = '0';
  @State editHdcManual: string = '0';
  private chromeWin: window.Window | null = null;
  private disposed: boolean = false;
  @State apiBusy: boolean = false;
  /** 重连 / 重新授权进行中 */
  @State linkBusy: boolean = false;
  /** /v1/shell 是否对第三方应用开放，默认关；开关状态持久化 */
  @State shellOn: boolean = false;
  private shellConfirming: boolean = false;
  /** 监听地址开关：false=127.0.0.1（默认），true=0.0.0.0（允许局域网/容器访问） */
  @State listenAll: boolean = false;
  /** 运行中切换了 listenAll，等待重启网关生效 */
  @State listenDirty: boolean = false;
  @State keepOn: boolean = false;
  /** 加强后台：看门狗 + 应用恢复 */
  @State strongOn: boolean = false;
  /**
   * 热点保活：worker 里定期 ping 热点网桥对端，防热点因空闲自动断开。
   * 默认开 —— 关着的时候卓易通经 172.17.11.1 的网桥一断就全断，用户不会想到去开它。
   */
  @State hotspotKeep: boolean = true;
  @State keepMode: string = '';
  @State keepMsg: string = '';
  @State keepBusy: boolean = false;
  private strongTimer: number = -1;
  private strongTick: number = 0;
  private strongBusy: boolean = false;
  /** [SP-FIX-WATCHDOG-LOOP] 网关连续启动失败次数与最后一次原因，用来终止自动重启死循环 */
  private gwFailStreak: number = 0;
  private gwLastFail: string = '';
  @State token: string = '';
  @State apiMsg: string = '';
  @State guideZytOpen: boolean = false;
  @State bgHelpOpen: boolean = false;
  // 液态玻璃改版：折叠开关与 接入AI 详情路由（'' | 'dshgo' | 'gemini'）
  @State bgExtraOpen: boolean = false;
  @State netExtraOpen: boolean = false;
  @State pinEditOpen: boolean = false;
  @State aboutLegalOpen: boolean = false;
  @State aiDetail: string = '';
  /** [SP-UI-PROMPT-COLLAPSE] DSH GO 提示词是否展开（默认只露 5 行） */
  @State aiCodeOpen: boolean = false;
  /** 顶栏是否已滚动：true 时收成悬浮胶囊（DeepSeek 官网那种） */
  @State navScrolled: boolean = false;
  /**
   * [SP-FIX-NAV-SCROLL] 4 个页面级 Scroll 各自的 Scroller。
   *
   * 为什么不用 onScroll 的增量累加：`scroll.d.ts` 明确 onScroll 回调的是**每帧相对增量**，
   * 且在 `EdgeEffect.Spring` 越界回弹期间持续触发，并且它自 API 12 起已 `@deprecated`。
   * 顶部下拉回弹时负增量被夹成 0、松手回弹的正增量却全额累加 —— 结果就是
   * 「页面已静止在顶部，顶栏却永久卡在胶囊态」。改成读 `currentOffset().yOffset`
   * 这个**绝对偏移**，再配合 onScrollEdge 兜底复位，与回弹方向无关。
   */
  private hubScroller: Scroller = new Scroller();
  private aiListScroller: Scroller = new Scroller();
  private aiDetailScroller: Scroller = new Scroller();
  private aboutScroller: Scroller = new Scroller();
  private authScroller: Scroller = new Scroller();

  // ---------- [SP-AUTH] 调用授权（谁在调、允许干什么、每次都点头）----------
  /** 授权总开关（关闭 = 全部拒绝，不是全部放行） */
  @State authOn: boolean = true;
  /** 待确认队列：调用方已发起、等用户拍板 */
  @State authPending: PendingReq[] = [];
  /** 已生效的长期授权 */
  @State authGrants: Grant[] = [];
  /** 最近审计流水 */
  @State authAudit: AuditItem[] = [];
  /** 当前弹窗展示的待确认请求（null = 无弹窗） */
  @State authAsk: PendingReq | null = null;
  /** 用户选中的时长档位下标（对应 TTL_OPTIONS） */
  @State authTtlIdx: number = 1;
  @State authMsg: string = '';
  @State authShowAudit: boolean = false;
  @State authCaps: CapMeta[] = [];
  private authTimer: number = -1;

  @State pinText: string = '';
  /** 本机 preferences 是否已存解锁 PIN（/v1/screen/unlock 只认这里） */
  @State pinSaved: boolean = false;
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

  private api: ApiServer = new ApiServer();

  aboutToAppear(): void {
    this.api.setLogger((m: string) => {
      this.log(m);
    });
    KeepAlive.setListener((running: boolean, mode: string, msg: string) => {
      if (this.disposed) {
        return;
      }
      this.keepOn = running;
      this.keepMode = running ? mode : '';
      if (msg.length > 0) {
        this.keepMsg = msg;
      }
      this.api.setKeepAlive(this.keepMode);
      this.saveKeep(running);
      this.log(running ? ('后台保活状态更新：' + mode) : ('后台保活已停止：' + msg));
    });
    this.initBackground();
    try {
      const hostCtx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.api.setContext(hostCtx);
      Gateway.init(hostCtx);
      const store = preferences.getPreferencesSync(hostCtx, { name: 'starpivot' });
      this.connMode = store.getSync('connMode', 'auto') as string;
      this.bgIdx = store.getSync('uiBg', 0) as number;
      this.accIdx = store.getSync('uiAcc', 0) as number;
      this.fontStep = store.getSync('uiFont', 1) as number;
      this.animOn = store.getSync('uiAnim', true) as boolean;
      this.diagOn = store.getSync('uiDiag', false) as boolean;
      this.hdcManual = '' + (store.getSync('hdcManualPort', 0) as number);
      this.stubResUri = store.getSync('stubResUri', '') as string;
      this.th = buildThemePalette(this.bgIdx, this.accIdx, this.fontScaleOf(this.fontStep));
    } catch (e) {
    }
    this.loadToken();
    this.restoreApi();
    this.restoreUnlock();
    this.restoreKeep();
    this.loadVer();
    this.syncChrome();
    this.checkBroker();
    this.pullStubRelay();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    KeepAlive.setListener(null);
    this.stopAuthPoll();
    this.stopBgPoll();
    this.stopStrongWatch();
    if (this.chromeWin !== null) {
      try {
        this.chromeWin.off('avoidAreaChange');
        this.chromeWin.off('keyboardHeightChange');
      } catch (e) {
      }
      this.chromeWin = null;
    }
  }

  onPageShow(): void {
    // [SP-FIX-DISPOSED-RESET] 防御性复位。正常路径下 aboutToDisappear 只随组件析构触发、
    // 重建即新实例，disposed 自然为 false；但若哪条重建/复用路径让本实例在
    // 「onPageShow 还会执行」的情况下被置过 true，判活更新会被静默截断、UI 停在旧值，
    // 且没有任何提示 —— 这类失效最难查。复位成本为零，直接做掉。
    this.disposed = false;
    this.startBgPoll();
    // [SP-FIX-AUTH-GLOBAL] 授权队列从进前台就盯：外部调用随时可能来，
    // 不能等用户切到授权页才开工。
    this.startAuthPoll();
    // [SP-FORM] 从卡片点进来：优先弹出卡片上那一条，而不是队列第一条。
    // 冷启动时 onCreate 已经把 requestId 写进 AppStorage，这里取出来用。
    this.focusCardRequest();
    this.refreshBackground();
    this.reconcileKeepOnShow();
  }

  /**
   * [SP-FORM] 定位卡片/通知带来的那条待授权。
   *
   * 不做「按 id 精确匹配」的强绑定：那条可能已被处理或已过期，此时退回
   * refreshAuth 的默认行为（弹队列第一条）。重点是别让用户点进来面对空白。
   */
  private focusCardRequest(): void {
    let rid: string = '';
    try {
      rid = AppStorage.get<string>('cardAuthReqId') ?? '';
    } catch (e) {
      rid = '';
    }
    if (rid.length === 0) {
      return;
    }
    try {
      const store: AuthStore = AuthStore.get();
      const list: PendingReq[] = store.listPending();
      for (let i = 0; i < list.length; i++) {
        if (list[i].id === rid) {
          this.authAsk = list[i];
          this.authTtlIdx = 1;
          this.authMsg = '';
          break;
        }
      }
    } catch (e) {
      // 读不到就让 refreshAuth 走默认
    }
    // 消费掉，避免每次回前台都强制弹同一条
    AppStorage.setOrCreate<string>('cardAuthReqId', '');
  }

  private async reconcileKeepOnShow(): Promise<void> {
    if (this.keepBusy || this.disposed) {
      return;
    }
    try {
      if (this.keepOn && KeepAlive.isRunning()) {
        const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
        await KeepAlive.reassert(ctx);
      }
    } catch (e) {
    }
    if (this.keepBusy || this.disposed) {
      return;
    }
    const keepRunning: boolean = KeepAlive.isRunning();
    const keepMode: string = KeepAlive.currentMode();
    if (this.keepOn !== keepRunning || this.keepMode !== keepMode) {
      this.keepOn = keepRunning;
      this.keepMode = keepRunning ? keepMode : '';
      const lastMsg: string = KeepAlive.lastMsg();
      if (!keepRunning && lastMsg.length > 0) {
        this.keepMsg = lastMsg;
      }
      this.api.setKeepAlive(this.keepMode);
      this.saveKeep(this.keepOn);
    }
  }

  onPageHide(): void {
    this.stopBgPoll();
    // 退到后台就没必要再轮询：既没人看得到弹窗，也白耗电。
    // 回到前台时 onPageShow 会重新启动，队列里的请求还在（60 秒内都算有效）。
    this.stopAuthPoll();
  }

  private openSettings(): void {
    this.editApiPort = this.apiPort;
    this.editHdcManual = this.hdcManual;
    this.showSettings = true;
  }

  onBackPress(): boolean {
    if (this.showSettings) {
      this.showSettings = false;
      return true;
    }
    if (this.curTab === 2 && this.aiDetail.length > 0) {
      // [SP-FIX-NAV-DETAIL] aiDetail 切换会销毁旧 Scroll、挂载新 Scroll，
      // 新 Scroll 默认 yOffset=0 但不会主动派发 onDidScroll/onScrollEdge，
      // 于是 navScrolled 维持旧值 true —— 新页面明明在顶部却顶着胶囊。必须手动复位。
      this.aiDetail = '';
      this.resetNavScroll();
      return true;
    }
    return false;
  }

  private sz(n: number): number {
    return Math.round(n * this.th.fs * 10) / 10;
  }

  // ---------- 沉浸式布局 ----------

  /** 拿一次窗口安全区：状态栏高度给页头，手势条高度给底栏，两侧页面自己铺到屏幕边缘 */
  private syncChrome(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((w: window.Window) => {
        if (this.disposed) {
          return;
        }
        this.chromeWin = w;
        this.readInsets(w);
        this.syncWindowBg();
        w.on('avoidAreaChange', (d: window.AvoidAreaOptions) => {
          if (this.disposed) {
            return;
          }
          if (d.type === window.AvoidAreaType.TYPE_SYSTEM) {
            this.insTop = d.area.topRect.height > 0 ? px2vp(d.area.topRect.height) : 0;
            // [SP-FIX-AUDIT-4B] 与 readInsets 保持一致：这里也必须做 28vp 保底。
            // 手势导航切换/折叠屏展开时该回调会带 0 高度触发，若直接赋值会把 insBot 打回 0，
            // 抵消 readInsets 里的保底，审核的「底部导航条适配不足 28vp」会复现。
            const botVp2: number = d.area.bottomRect.height > 0 ? px2vp(d.area.bottomRect.height) : 0;
            this.insBot = Math.max(botVp2, 28);
          }
        });
        w.on('keyboardHeightChange', (kh: number) => {
          if (!this.disposed) {
            this.kbH = kh > 0 ? kh : 0;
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
      // [SP-FIX-AUDIT-4] 审核驳回：底部导航条适配不足 28vp。
      // 部分机型 getWindowAvoidArea 在沉浸式下返回 0 或偏小（例如折叠屏、手势导航切换瞬间），
      // 导致底栏控件压到手势条上。这里给一个最小保底：只要沉浸式生效，就用不少于 28vp。
      const botVp: number = a.bottomRect.height > 0 ? px2vp(a.bottomRect.height) : 0;
      this.insBot = Math.max(botVp, 28);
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
        if (this.disposed) {
          return;
        }
        w.setWindowBackgroundColor(BG);
        // [DSH-FIX-P06] 兜底异步 Promise rejection
        w.setWindowSystemBarProperties({
          statusBarColor: BG,
          statusBarContentColor: TEXT,
          navigationBarColor: BG,
          navigationBarContentColor: TEXT
        }).catch(() => {});
        w.setWindowLayoutFullScreen(true).then(() => {
          if (this.disposed) {
            return;
          }
          let fs: boolean = false;
          try {
            fs = w.getWindowProperties().isLayoutFullScreen;
          } catch (e) {
          }
          if (fs) {
            w.setWindowSystemBarProperties({
              statusBarColor: '#00000000',
              statusBarContentColor: TEXT,
              navigationBarColor: '#00000000',
              navigationBarContentColor: TEXT
            }).catch(() => {});
          }
          this.readInsets(w);
          this.fillWinDbg(w, fs);
          // 部分机型布局要等一帧才生效，回来再对一次
          setTimeout(() => {
            if (this.disposed) {
              return;
            }
            this.readInsets(w);
            let fs2: boolean = false;
            try {
              fs2 = w.getWindowProperties().isLayoutFullScreen;
            } catch (e) {
            }
            this.fillWinDbg(w, fs2);
          }, 400);
        }).catch(() => {
          if (this.disposed) {
            return;
          }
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
  // ---------- 后台常驻 ----------

  private startBgPoll(): void {
    if (this.bgHost === null || this.bgTimer >= 0) {
      return;
    }
    this.bgTimer = setInterval(() => {
      this.refreshBackground();
    }, 1500);
  }

  private stopBgPoll(): void {
    if (this.bgTimer >= 0) {
      clearInterval(this.bgTimer);
      this.bgTimer = -1;
    }
  }

  private initBackground(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.bgHost = new BackgroundHost(ctx);
      this.refreshBackground();
      this.loadBgManifest();
      // 心跳 2 秒一次、6 秒窗口；界面每 1.5 秒读一次就够，别跟心跳同频空转
      this.startBgPoll();
    } catch (e) {
      this.bgMsg = '后台模块初始化失败：' + e;
    }
  }

  /** 读心跳 + 读清单：心跳决定「在线」与否，清单决定能不能启动 */
  private refreshBackground(): void {
    const host: BackgroundHost | null = this.bgHost;
    if (host === null) {
      return;
    }
    // [SP-FIX-LIVENESS-UI] 一次读盘拿三样东西：
    //   1. status    —— 心跳内容（可能是降级视图：读不出来时 state 直接是 missing/broken/oversize）
    //   2. online    —— 单纯「心跳新鲜吗」，供 8 处 bgOnline 表达式继续用，语义不变
    //   3. liveness  —— 补一条证据：心跳停了但端口还能握手 = 进程在、被冻结；
    //                   握手被拒 = 进程真没了。这两件事旧版在界面上是同一句话。
    //
    // liveness() 内部有 5 秒节流 + 4 秒保鲜 + 在途去重，只在「心跳过期且 running=true
    // 且距上次探测 ≥5 秒」时才发一次本机 ping，所以按 1.5 秒轮询调它不会打爆任何东西。
    // [SP-FIX-ONE-READ] 一次读盘，派生三个结论。
    // 原实现 status() / online() / liveness() 各读一次文件，三份数据可能来自
    // 三个不同版本（worker 每 2 秒覆盖写一次），界面就会自相矛盾。
    const load: StatusLoad = host.statusLoad();
    this.bgStatus = BackgroundHost.viewOf(load);
    this.bgOnline = isOnline(this.bgStatus);
    // 读盘状态先行落地：状态文件坏了要让用户看见，而不是伪装成「离线」
    this.bgStatusIssue = load.ok() ? '' : load.detail;
    // [SP-FIX-LIVENESS-RACE] 结果必须带代次，防止旧结果覆盖新结果。
    //
    // liveness() 是 async，这里 fire-and-forget。虽然 BackgroundHost 里有 probeInFlight
    // 挡住并发发起，但**挡不住结果乱序返回**：第一次调用（探测超时 1.5 秒）可能比
    // 第二次调用（复用快照，立刻返回）还晚落地，于是 UI 上「最新状态」被旧结论盖掉。
    // 症状是徽章文案偶发跳回上一秒的值，很难复现更难排查。
    // 解法：每次发起递增 umer，落地时代次已变就整条丢弃。
    const seq: number = ++this.bgLiveSeq;
    host.liveness(load).then((lv: Liveness) => {
      if (seq !== this.bgLiveSeq || this.disposed) {
        return;
      }
      // [SP-FIX-SAME-GEN] 状态卡与徽章必须同代落地。
      //
      // 探测是 async 的：等待期间 worker 可能又写了一次心跳，
      // 此时 liveness() 内部会按**新** load 重判，而上面那句
      // `this.bgStatus = BackgroundHost.viewOf(load)` 用的还是**旧** load。
      // 于是会出现一轮「状态卡显示无心跳 + 徽章显示在线」的自相矛盾，
      // 下一轮轮询才收敛 —— 用户偶尔看到互相打架的两处字，很难相信哪个是真的。
      //
      // 修法：落地时用 lastStatusLoad() 再同步一次。它**不额外读盘** ——
      // liveness 内部若重读过，它返回的就是那份新的；没重读就是本函数开头那份。
      const sync: StatusLoad = host.lastStatusLoad();
      this.bgStatus = BackgroundHost.viewOf(sync);
      this.bgOnline = isOnline(this.bgStatus);
      this.bgStatusIssue = sync.ok() ? '' : sync.detail;
      this.bgLiveLabel = lv.label();
      this.bgLiveDetail = lv.detail;
      this.bgSuspectedFreeze = lv.suspectedFreeze;
      // 判活落地后顺手取最近事件：它由 noteTransition 写入，
      // 与本次判活同源，所以放这里能保证「事件」和「当前状态」是同一时刻的。
      // recent() 是纯读文件 + 排序，最多 120 行，代价远小于一次截屏。
      this.bgEvents = host.recentEvents(SHOW_HISTORY);
      this.bgHistoryIssue = host.historyIssue();
    }).catch((e: Error) => {
      if (seq !== this.bgLiveSeq || this.disposed) {
        return;
      }
      // 判活本身出错不该盖住界面：保持上一次结论，只记原因
      this.bgLiveDetail = '判活异常：' + e.message;
    });
  }

  /** 事件时间显示成 HH:mm:ss（24 小时制，补零） */
  private eventClock(ms: number): string {
    if (!(ms > 0)) {
      return '--:--:--';
    }
    const d: Date = new Date(ms);
    const p2 = (n: number): string => (n < 10 ? ('0' + n) : ('' + n));
    return p2(d.getHours()) + ':' + p2(d.getMinutes()) + ':' + p2(d.getSeconds());
  }

  private loadBgManifest(): void {
    const host: BackgroundHost | null = this.bgHost;
    if (host === null) {
      return;
    }
    host.manifest().then((m: WorkerManifest) => {
      this.bgManifest = 'entry_test · ' + Math.round(m.size / 1024) + ' KB · ' + m.sha256.substring(0, 12);
    }).catch((e: Error) => {
      // 清单缺失是最常见的「忘了打包 worker」，说清楚怎么补
      this.bgManifest = '未内嵌工作模块（' + e.message + '）';
    });
  }

  private onInstallProgress(p: InstallProgress): void {
    this.bgPercent = p.percent;
    this.bgDetail = p.detail;
  }

  /** 只装模块，不启动：先用它确认「装得上」，再点激活 */
    /** 内置自装入口。界面已不再暴露（应用不能自签名，机内 bm install 必被信任根拒），
   *  仅保留给「主包已重签成用户自有签名」的场景，可临时接回按钮使用。 */
private async doBgInstall(): Promise<void> {
    const host: BackgroundHost | null = this.bgHost;
    if (host === null || this.bgBusy) {
      return;
    }
    this.bgBusy = true;
    this.bgMsg = '安装工作模块…';
    this.bgPercent = 0;
    this.bgDetail = '';
    try {
      const didInstall: boolean = await host.installOnly((p: InstallProgress) => {
        this.onInstallProgress(p);
      });
      this.bgMsg = didInstall ? '工作模块已安装' : '工作模块已是当前版本';
      this.bgDetail = '';
      this.bgPercent = 100;
    } catch (e) {
      this.bgMsg = '安装失败：' + (e as Error).message;
      this.bgDetail = '';
    }
    this.bgBusy = false;
  }

  /**
   * 一键激活。注意：设备侧会在两秒后 force-stop 本应用，
   * 所以这里拿到回执就立刻把界面切成「即将关闭」，不做任何轮询。
   */
  /**
   * [SP-UI-CALM-FREEZE] 心跳停了多少 —— **分钟级**，不返回秒。
   *
   * 判活每 1.5 秒算一次；如果这里带秒，同一句话每次轮询都会变，界面就在抖。
   * 分钟级最多一分钟变一次，肉眼是静的。
   */
  /** [SP-UI-CALM-FREEZE] 心跳停了多久（分钟数，用于选文案） */
  private bgHeartbeatAgeMin(): number {
    const hb: number = this.bgStatus.heartbeatAt;
    if (hb <= 0) {
      return 99999;
    }
    return Math.floor((Date.now() - hb) / 60000);
  }

  /** [SP-UI-STABLE-BOX] 状态框的文案：只依赖状态，不含任何随时间变化的数字 */
  private bgStatusLine(): string {
    if (this.bgStatusIssue.length > 0) {
      return '状态文件异常：' + this.bgStatusIssue;
    }
    if (this.bgSuspectedFreeze) {
      return '后台心跳已停 · 可能被系统冻结\n点「停止」再「激活」即可恢复';
    }
    if (this.bgOnline) {
      return '后台正在托管 · 心跳正常';
    }
    if (this.bgMsg.length > 0) {
      return this.bgMsg;
    }
    return '后台未托管 · 点「激活后台」可交由独立进程维持';
  }

  private bgHeartbeatAgeText(): string {
    const hb: number = this.bgStatus.heartbeatAt;
    if (hb <= 0) {
      return '很久';
    }
    const mins: number = Math.floor((Date.now() - hb) / 60000);
    if (mins < 1) {
      return '不到 1 分钟';
    }
    if (mins < 60) {
      return mins + ' 分钟';
    }
    const hrs: number = Math.floor(mins / 60);
    return hrs + ' 小时 ' + (mins % 60) + ' 分钟';
  }

  private async doBgActivate(): Promise<void> {
    const host: BackgroundHost | null = this.bgHost;
    if (host === null || this.bgBusy) {
      return;
    }
    const hostServing: boolean = this.bgOnline && this.bgStatus.serving;
    if (!this.apiOn && !hostServing) {
      this.bgMsg = '请先打开上方「HTTP 网关」开关 —— 后台会话托管的正是它';
      return;
    }
    this.bgBusy = true;
    this.bgMsg = '准备后台会话…';
    this.bgPercent = 0;
    this.bgDetail = '';
    // [SP-FIX-PORT-YIELD] 记录激活前的前台网关状态，失败时要还回去
    let yieldApiOn: boolean = false;
    try {
      // 让后台模块拿到的是「此刻」的配置：开关、端口、令牌、shell。
      await this.saveApi(true);

      // ── 关键：自动申请长时任务 ────────────────────────────────────
      // [SP-FIX-MAIN-KEEP] 随包路径**不要**在主进程申请长时任务：
      //   1. 1.2 秒后主进程就 terminateSelf 了，这个任务在 onDestroy 里又要释放，
      //      纯属白跑一次 IPC；
      //   2. 同一应用的 entry 与 :worker 两个进程在 1 秒窗口内并发申请/持有
      //      dataTransfer，会撞配额（系统侧 9800005 一类），而真正需要它的是 worker。
      // 只有旧侧载路径（USE_BUNDLED_WORKER=false，主进程不退出）才需要前台自己保活。
      const ui0: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (!BackgroundHost.useBundled() && !KeepAlive.isRunning()) {
        try {
          const kr: KeepResult = await KeepAlive.start(ui0);
          this.keepOn = kr.ok;
          this.keepMode = kr.mode;
          this.keepMsg = kr.msg;
          this.api.setKeepAlive(kr.mode);
          this.saveKeep(kr.ok);
          this.log(kr.ok ? ('后台保活已开启（' + kr.mode + '）') : ('后台保活失败：' + kr.msg));
          if (!kr.ok) {
            this.bgDetail = '长时任务申请被系统拒绝：' + kr.msg;
          }
        } catch (e) {
          this.log('申请长时任务异常：' + (e as Error).message);
        }
      }

      // [SP-FIX-DURATION] 固定 0：随包分发路径由长时任务维持，不做限时会话。
      // 旧代码读 bgSeconds，但那个输入框已移除（值反正会被忽略）。
      // ── [SP-FIX-PORT-YIELD] 必须先让出 18790，再激活后台模块 ─────────────
      // 因果链：host.activate() 会阻塞等 worker 写出「serving=true」的状态，
      // 而 worker 要 bind 的正是 18790 —— 这个端口此刻仍被本进程的前台网关卡着。
      // 原来把 api.stop() 放在 activate() 返回之后（下面的 setTimeout 里），
      // 于是 worker 起来时必然 EADDRINUSE：bind 失败 → state=error →
      // activate() 抛「起来了但没站住」→ 永远走不到释放端口那一步。首次激活 100% 失败。
      // 这里只改本地开关、不写共享配置：worker 要读到 apiOn=true 才会真正托管。
      // [SP-FIX-YIELD-FLAG] 不能用 `this.apiOn = false` 来「让出端口」：
      // effectiveApiOn() = apiOn || (bgOnline && serving)，激活等待期间后台还没上线，
      // 一旦把 apiOn 置 false，effectiveApiOn() 立刻变 false —— 用户只要在这 5~20 秒里
      // 顺手拨一下「局域网/热点/shell」任何一个开关，saveApi(effectiveApiOn()) 就会把
      // 共享配置里的 apiOn 改写成 false，worker 读到后直接走 waiting 分支不监听。
      // 所以改用独立的让位标志：apiOn 保持用户的真实意图，看门狗与配置都不受影响。
      yieldApiOn = this.apiOn;
      this.apiYielding = true;
      // [SP-FIX-STOP-ALWAYS] 无条件 stop：看门狗可能正处在 listen 重试中
      // （那时 isRunning 仍是 false，但底层已经在 bind），漏掉它就会留下
      // 一个正在抢 18790 的前台网关。
      try {
        await this.api.stop();
      } catch (e) {
        this.log('让出端口时停止前台网关失败：' + (e as Error).message);
      }
      this.apiMsg = '端口已让给后台模块…';

      await host.activate(0, (p: InstallProgress) => {
        this.onInstallProgress(p);
      });
      this.bgMsg = '已调度。本界面即将主动退出（正常退出，不是崩溃），'
        + '端口让给后台模块，接口继续在 127.0.0.1 上提供服务。';
      this.bgPercent = 100;
      // [SP-FIX-KEEP-YIELD] 成功后**不要**把 apiYielding 置回 false：
      // 此刻 bgOnline/bgStatus 还是 1.5 秒轮询的旧值（可能是 false），
      // 看门狗若在这 1.2 秒窗口里跑一次，会判定「apiOn && !yielding && !isRunning」
      // 而立刻 api.start() 把刚被 worker 绑上的 18790 抢回来。
      // 马上就要 terminateSelf，让位标志保持到进程退出即可。
      const ui: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      // [SP-FIX-EXIT-FAST] 端口在 L892 已经 await 让出过了，这里不再 stop 第二遍，
      // 也就没必要等 1200ms —— 留 400ms 让界面把「已调度」画完即可。
      setTimeout(() => {
        ui.terminateSelf().then(() => {
          console.info('[SP-UI] terminateSelf 完成');
        }).catch((e: BusinessError) => {
          // [SP-FIX-EXIT-CATCH] terminateSelf 返回 Promise，同步 try/catch 捕不到它。
          // 退出失败时必须自复位，否则 bgBusy / apiYielding 永久为 true，界面锁死。
          console.warn('[SP-UI] terminateSelf 失败：' + e.code + ' ' + e.message);
          this.bgBusy = false;
          this.apiYielding = false;
          this.bgMsg = '后台已就绪，但本界面未能自动退出。请手动返回桌面（不影响后台服务）。';
        });
      }, 400);
    } catch (e) {
      // [SP-FIX-PORT-YIELD] 激活失败 → 把前台网关还回去，
      // 别把用户丢在「后台没起来、前台也让出了」的双空状态里。
      // [SP-FIX-RESTORE-ORDER] apiOn 只在真正 start 成功后才置 true：
      // 原来先置 true 再 start，一旦 start 抛错，开关会假亮成「运行中」，
      // 看门狗接着每 15 秒去撞一次必然失败的端口。
      this.apiYielding = false;
      if (yieldApiOn) {
        try {
          this.api.setListenAll(this.listenAll);
          await this.api.start(this.num(this.apiPort, 18790), this.token, this.listenAll);
          this.api.setShell(this.shellOn);
          this.apiOn = true;
          this.apiMsg = '激活失败，前台网关已恢复';
        } catch (e2) {
          this.apiOn = false;
          const m2: string = (e2 as Error).message;
          const inUse: boolean = m2.indexOf('2303198') >= 0
            || m2.toLowerCase().indexOf('in use') >= 0 || m2.indexOf('被占用') >= 0;
          this.refreshBackground();
          this.apiMsg = inUse
            ? '激活确认失败，但端口已被占用（后台可能已接管），请先点「停止」再试'
            : ('激活失败，且前台网关恢复失败：' + m2);
        }
      }
      this.bgMsg = '激活失败：' + (e as Error).message;
      this.bgPercent = 0;
      this.bgBusy = false;
    }
  }

  private async doBgStop(): Promise<void> {
    const host: BackgroundHost | null = this.bgHost;
    if (host === null || this.bgBusy) {
      return;
    }
    this.bgBusy = true;
    this.bgMsg = '正在停止后台会话…';
    try {
      await host.stop();
      this.refreshBackground();
      this.bgMsg = this.bgOnline ? '仍有进程在响应，可再点一次停止' : '后台会话已停止';
    } catch (e) {
      this.bgMsg = '停止失败：' + (e as Error).message;
    }
    this.bgBusy = false;
  }

  private async doBgLog(): Promise<void> {
    const host: BackgroundHost | null = this.bgHost;
    if (host === null) {
      return;
    }
    this.bgLogOpen = true;
    if (this.bgLog.length > 0) {
      this.bgLog = '';
      return;
    }
    this.bgLog = '读取中…';
    try {
      const t: string = await host.workerLog(40);
      this.bgLog = t.length > 0 ? t : '（日志为空，可能从未启动过，或已被清理）';
    } catch (e) {
      this.bgLog = '读日志失败：' + (e as Error).message;
    }
  }

  private bgAgeText(): string {
    const st: BackgroundStatus = this.bgStatus;
    if (st.heartbeatAt <= 0) {
      return '无心跳记录';
    }
    const age: number = Math.floor((Date.now() - st.heartbeatAt) / 1000);
    if (age < 0) {
      return '时钟异常';
    }
    if (age < 60) {
      return age + ' 秒前';
    }
    if (age < 3600) {
      return Math.floor(age / 60) + ' 分钟前';
    }
    return Math.floor(age / 3600) + ' 小时前';
  }

  /** 距上次成功保活多久。没有记录就直说，不要假装刚打过 */
  private hotspotAgeText(): string {
    const at: number = this.bgStatus.hotspotLastAt;
    if (at <= 0) {
      return '尚未成功';
    }
    const age: number = Math.floor((Date.now() - at) / 1000);
    if (age < 0) {
      return '时钟异常';
    }
    if (age < 60) {
      return age + ' 秒前';
    }
    if (age < 3600) {
      return Math.floor(age / 60) + ' 分钟前';
    }
    return Math.floor(age / 3600) + ' 小时前';
  }

  /** 版本号从包管理器读，避免硬编码在界面里和 app.json5 对不上（上一版就停在 1.2.0） */
  private loadVer(): void {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.appVer = info.versionName + ' (' + info.versionCode + ')';
    } catch (e) {
      this.appVer = '1.2.7.33 (10020103)';
    }
  }

  private restoreUnlock(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(ctx, { name: 'starpivot' });
      const p = store.getSync('unlockPin', '') as string;
      this.pinText = p;
      this.pinSaved = p.length > 0;
      this.unlockDelay = '' + (store.getSync('unlockDelay', 800) as number);
      this.unlockGap = '' + (store.getSync('unlockGap', 300) as number);
      this.offFirst = store.getSync('unlockOffFirst', false) as boolean;
    } catch (e) {
    }
  }

  /** 只存 PIN：/v1/screen/unlock 的唯一数据来源，不接受请求体传入 */
  private savePin(): void {
    const v: string = this.pinText.trim();
    if (v.length > 0 && !/^\d+$/.test(v)) {
      this.toast('锁屏 PIN 仅支持数字');
      return;
    }
    this.pinText = v;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(ctx, { name: 'starpivot' });
      store.putSync('unlockPin', v);
      store.flush();
      this.pinSaved = v.length > 0;
      if (v.length > 0) {
        this.toast('解锁 PIN 已保存（仅存本机 preferences）');
        this.log('解锁 PIN 已写入 preferences: unlockPin');
      } else {
        this.toast('解锁 PIN 已清空，/v1/screen/unlock 将不可用');
        this.log('解锁 PIN 已清空');
      }
    } catch (e) {
      this.toast('保存失败：' + e);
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

  private restoreKeep(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(ctx, { name: 'starpivot' });
      this.keepOn = store.getSync('keepAlive', false) as boolean;
      this.strongOn = store.getSync('keepStrong', false) as boolean;
      this.hotspotKeep = store.getSync('hotspotKeep', true) as boolean;
    } catch (e) {
    }
    if (this.keepOn) {
      this.toggleKeep(true);
    }
    if (this.strongOn) {
      this.startStrongWatch();
    }
  }

  private saveStrong(on: boolean): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(ctx, { name: 'starpivot' });
      store.putSync('keepStrong', on);
      store.flush();
    } catch (e) {
    }
  }

  private saveKeep(on: boolean): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(ctx, { name: 'starpivot' });
      store.putSync('keepAlive', on);
      store.flush();
    } catch (e) {
    }
  }

  /**
   * 热点保活开关。
   *
   * 两处都要落：preferences 给界面自己记住（下次打开还原开关位置），
   * 共享配置文件给 worker 读 —— preferences 是按模块隔离的，worker 在 entry_test
   * 里读不到这份，共享文件是两端唯一可靠的通道。
   * saveApi() 会把 hotspotKeep 一起写进 api-config.json，所以这里直接复用它。
   */
  private saveHotspot(on: boolean): void {
    this.hotspotKeep = on;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(ctx, { name: 'starpivot' });
      store.putSync('hotspotKeep', on);
      store.flush();
    } catch (e) {
    }
    this.saveApi(this.effectiveApiOn());
    this.log('热点保活已' + (on ? '开启（worker 里 45 秒打一次 172.17.11.2）' : '关闭'));
  }

  private effectiveApiOn(): boolean {
    // [SP-FIX-EFF-ON] apiYielding 期间后台还没上线（bgOnline=false），
    // 只看 apiOn||serving 会在「从后台托管中重激活」时跌成 false ——
    // 那段时间用户拨任何一个开关，都会把共享配置写成 apiOn:false，worker 直接罢工。
    return this.apiOn || this.apiYielding || (this.bgOnline && this.bgStatus.serving);
  }

  /**
   * [SP-FIX-CFG-GUARD] 共享 api-config.json 的 apiOn 是**前台与后台共用**的一份事实。
   *
   * 只要满足任一条，就不能把它改写成 false：
   *   1. 后台 worker 正在服务（它靠这份配置决定下次是否监听）；
   *   2. 失败原因明确是端口被占（很可能就是后台 worker 占的）。
   * 否则会出现「前台启动失败 → 写 false → worker 自恢复时读到 false → 只剩心跳」的连锁失效。
   */
  private bgCfgMustKeep(): boolean {
    if (this.bgOnline && this.bgStatus.serving) {
      return true;
    }
    const f: string = this.gwLastFail;
    return f.indexOf('2303198') >= 0 || f.toLowerCase().indexOf('in use') >= 0
      || f.indexOf('被占用') >= 0;
  }

  // [DSH-FIX-ACL] 删除 askLocation()：位置权限声明已从 module.json5 移除，
  // 且该方法自 1.2.7.17 起已无任何调用点（KeepAlive 不再使用 location 长时任务）。

  private async toggleKeep(v: boolean): Promise<void> {
    if (this.keepBusy) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.keepOn = v;
    this.keepBusy = true;
    if (v) {
      this.keepMsg = '申请中…';
      // 这里原来先 await this.askLocation() 申请定位权限。
      // 但 location 模式已在 1.2.7.17 从 MODES 里移除（它会永久挂起，让整个
      // 申请链卡死），剩下的 multiDeviceConnection/dataTransfer/taskKeeping
      // 都不需要定位权限。这行留下只有一个后果：点开关先弹定位授权，
      // 没授权就一直停在这一句上，界面永远显示「申请中…」，开关不落位。
      const r: KeepResult = await KeepAlive.start(ctx);
      this.keepOn = r.ok;
      this.keepMode = r.mode;
      this.keepMsg = r.msg;
      this.api.setKeepAlive(r.mode);
      this.log(r.ok ? ('后台保活已开启（' + r.mode + '）') : ('后台保活失败：' + r.msg));
    } else {
      const r: KeepResult = await KeepAlive.stop(ctx);
      this.keepMode = '';
      this.keepMsg = r.msg;
      this.api.setKeepAlive('');
      this.log(r.ok ? '后台保活已关闭' : ('关闭失败：' + r.msg));
    }
    this.keepBusy = false;
    this.saveKeep(this.keepOn);
  }
  /** 加强后台：开着就每 15 秒自检一次，保活 / 网关掉一个补一个 */
  private async toggleStrong(v: boolean): Promise<void> {
    this.strongOn = v;
    this.saveStrong(v);
    if (v) {
      if (!this.keepOn) {
        await this.toggleKeep(true);
      }
      if (!this.keepOn) {
        this.strongOn = false;
        this.saveStrong(false);
        this.toast('保活没申请下来，加强后台未开启');
        return;
      }
      this.startStrongWatch();
      this.toast('加强后台已开启：15 秒自检，崩溃/冻屏自动重启');
      this.log('加强后台已开启（keep=' + this.keepMode + '）');
    } else {
      this.stopStrongWatch();
      this.toast('加强后台已关闭');
      this.log('加强后台已关闭');
    }
  }

  private startStrongWatch(): void {
    this.stopStrongWatch();
    this.strongTimer = setInterval(() => {
      this.strongCheck();
    }, 15000);
  }

  private stopStrongWatch(): void {
    if (this.strongTimer >= 0) {
      clearInterval(this.strongTimer);
      this.strongTimer = -1;
    }
  }

  private async strongCheck(): Promise<void> {
    if (!this.strongOn || this.strongBusy) {
      return;
    }
    this.strongBusy = true;
    this.strongTick = this.strongTick + 1;
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      // 1) 保活被系统撤掉 → 重新申请
      if (this.keepOn && !KeepAlive.isRunning()) {
        const r: KeepResult = await KeepAlive.start(ctx);
        this.keepOn = r.ok;
        this.keepMode = r.mode;
        this.keepMsg = '看门狗重启保活：' + r.msg;
        this.api.setKeepAlive(r.mode);
        this.saveKeep(r.ok);
        this.log(this.keepMsg);
      } else if (this.keepOn && this.strongTick % 16 === 0) {
        await KeepAlive.reassert(ctx);
      }
      // 2) 网关掉了 → 重新起
      //    [SP-FIX-WATCHDOG-LOOP] 原来这里没有失败上限：只要 apiOn=true 而 listen 永远失败
      //    （典型是后台 worker 已占着同一端口），看门狗每 15 秒就重启一次、每次白等 12 秒，
      //    日志里满屏「端口暂不可用（第 1..24 次）」—— 这就是「网关自己启动、自己陷死循环」。
      //    现在连续失败 3 次就放弃，把开关落回关闭并明确提示，等人来处理。
      //
      //    [SP-FIX-WATCHDOG-BG] 还必须避让后台 worker：
      //    后台已在该端口托管时，前台看门狗去抢只会必然失败，且失败分支若写
      //    api-config.json 的 apiOn=false，会把 worker 的配置一起改成「不开网关」，
      //    下次 worker 自恢复就只剩心跳 —— 这是比"多试几次"严重得多的连带伤害。
      const portNum: number = this.num(this.apiPort, 18790);
      if (this.apiOn && !this.apiYielding && !this.api.isRunning) {
        if (this.bgOnline && this.bgStatus.serving && this.bgStatus.port === portNum) {
          // 后台正在托管：前台主动让位。共享配置保 true（worker 要继续监听），
          // 前台偏好如实落 false（否则冷启动 restoreApi 又会来抢一次）。
          this.apiOn = false;
          this.gwFailStreak = 0;
          this.apiMsg = '网关已由后台托管运行（:' + portNum + '），前台看门狗停止拉起';
          this.log(this.apiMsg);
          await this.saveApi(false, true);
        } else if (this.gwFailStreak >= 3) {
          this.apiOn = false;
          this.gwFailStreak = 0;
          this.apiMsg = '网关连续 3 次启动失败，已停止自动重启：' + this.gwLastFail;
          this.log(this.apiMsg);
          await this.saveApi(false, this.bgCfgMustKeep());
        } else {
          try {
            this.api.setListenAll(this.listenAll);
            await this.api.start(portNum, this.token, this.listenAll);
            this.api.setShell(this.shellOn);
            this.listenDirty = false;
            this.gwFailStreak = 0;
            this.apiMsg = '看门狗已重启网关';
            this.log('看门狗：网关已重新启动（' + this.api.getListenAddress() + ':' + this.apiPort + '）');
          } catch (e) {
            this.gwFailStreak = this.gwFailStreak + 1;
            this.gwLastFail = (e as Error).message;
            if (this.gwFailStreak >= 3) {
              // [SP-FIX-WATCHDOG-IMMEDIATE] 第 3 次失败当场止停，不再拖到第 4 轮（多等 15 秒）
              this.apiOn = false;
              this.apiMsg = '网关连续 3 次启动失败，已停止自动重启：' + this.gwLastFail;
              this.log(this.apiMsg);
              await this.saveApi(false, this.bgCfgMustKeep());
            } else {
              this.apiMsg = '看门狗重启网关失败（' + this.gwFailStreak + '/3）：' + this.gwLastFail;
              this.log(this.apiMsg);
            }
          }
        }
      } else if (this.api.isRunning) {
        this.gwFailStreak = 0;
      }
    } catch (e) {
      this.log('看门狗异常：' + e);
    } finally {
      this.strongBusy = false;
    }
  }

  /** 「关闭」：先停保活和网关，再退出应用 */
  private confirmShutdown(): void {
    AlertDialog.show({
      title: '关闭星枢',
      message: '会停止本地网关、后台保活与加强后台，XS工具箱将立即断开。下次打开需手动重新开启。',
      primaryButton: {
        value: '取消', action: () => {
        }
      },
      secondaryButton: {
        value: '关闭', fontColor: this.th.warn, action: () => {
          this.doShutdown();
        }
      }
    });
  }

  private async doShutdown(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.strongOn = false;
    this.saveStrong(false);
    this.stopStrongWatch();
    this.stopBgPoll();
    try {
      if (this.keepOn) {
        await KeepAlive.stop(ctx);
        this.keepOn = false;
        this.keepMode = '';
        this.saveKeep(false);
        this.api.setKeepAlive('');
      }
      // [SP-FIX-SHUTDOWN-STOP] 无条件停：看门狗可能正在后台拉起网关，
      // 此时 apiOn 已为 false 但 api.isRunning 可能为 true / 正在 listen 中。
      await this.api.stop();
      this.apiOn = false;
      await this.saveApi(false);
    } catch (e) {
      this.log('关闭时异常：' + e);
    }
    ctx.terminateSelf();
  }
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

  /** 应用外观设置：直接更新响应式主题对象，避免整页重建与动画重播 */
  private applyLook(): void {
    this.th = buildThemePalette(this.bgIdx, this.accIdx, this.fontScaleOf(this.fontStep));
    this.syncWindowBg();
    this.saveUiCfg();
  }

  /** 一级导航当前位置：0 中枢（概览+后台+接口） / 1 终端 / 2 接入AI / 3 关于 */
  private navIndex(): number {
    return this.curTab >= 0 && this.curTab < NAV_COUNT ? this.curTab : 0;
  }

  private navTitle(): string {
    return NAV_LABELS[this.navIndex()];
  }

  /**
   * [SP-FIX-NAV-SCROLL] 按绝对偏移决定顶栏形态，带滞回区间：
   * 下滚超过 10vp 才收成胶囊，回到 4vp 以内才散开 —— 避免在临界点反复抖动。
   */
  private syncNavScroll(scroller: Scroller): void {
    try {
      const y: number = scroller.currentOffset().yOffset;
      if (!this.navScrolled && y > 10) {
        this.navScrolled = true;
      } else if (this.navScrolled && y < 4) {
        this.navScrolled = false;
      }
    } catch (e) {
    }
  }

  /** 切页 / 进出详情时强制复位，防止新页面还没滚动就顶着胶囊 */
  private resetNavScroll(): void {
    if (this.navScrolled) {
      this.navScrolled = false;
    }
  }

  /** 侧栏、底栏共用同一个入口 */
  private goto(n: number): void {
    if (n >= 0 && n < NAV_COUNT) {
      this.switchTab(n);
    }
  }

  /**
   * 切页：先换内容再补一个很短的淡入。
   */
  private switchTab(i: number): void {
    if (i < 0 || i >= NAV_COUNT || i === this.curTab) {
      return;
    }
    this.curTab = i;
    // [SP-FIX-AUTH-GLOBAL] 授权轮询不再绑定授权页。
    //
    // 原来的写法是「只在第 4 个 Tab 轮询，离开就停」，后果很严重：
    // 用户在屏幕/进程/文件页时，外部应用来调用 → authGate 判 need-approval →
    // 入队 + 回 403，但界面这边没有任何人在读队列，弹窗永远不出现。
    // 用户只会看到「对方一直超时」，而他根本不知道有请求在等。
    // 授权是要人点头的东西，不能要求用户先摸到那个页面才可能看见。
    //
    // 现在改为：只要页面在前台就轮询（onPageShow 起、onPageHide 停），
    // 弹窗由 build() 里的全局浮层负责，与当前停在哪个 Tab 无关。
    // 切页时顶栏回到透明态，否则新页面还没滚动就顶着胶囊
    this.resetNavScroll();
    if (i !== 2) {
      this.aiDetail = '';
    }
    if (!this.animOn) {
      this.pageAlpha = 1;
      return;
    }
    this.pageAlpha = 0.72;
    this.getUIContext().animateTo({ duration: 130, curve: Curve.EaseOut }, () => {
      this.pageAlpha = 1;
    });
  }

  // ══════════════ [SP-AUTH] 调用授权 ══════════════
  //
  // 设计原则（与 ApiServer.authGate 一一对应）：
  //   · 授权是「应用 × 能力分组」的组合，不是「整机放行」；
  //   · 危险分组（shell / 文件写 / 装卸应用 / 强停进程 / 主动联网）即便授权过，
  //     每次调用仍弹窗要人点一次 —— 这是「手动批准」的实质；
  //   · 拒绝也记账，用户能在审计里看见「谁被我拒过」，避免无感放行。

  /**
   * 授权队列轮询：进前台就起，退后台就停（与授权页无关）。
   *
   * 间隔 1000ms。待批请求 60 秒作废，2 秒一轮的延迟放在「人已经站在面前
   * 等你点头」这件事上没有必要；1 秒足够跟手，又不至于空转太凶。
   */
  private startAuthPoll(): void {
    if (this.authTimer >= 0) {
      return;
    }
    this.refreshAuth();
    this.authTimer = setInterval(() => {
      if (this.disposed) {
        return;
      }
      this.refreshAuth();
    }, 1000);
  }

  private stopAuthPoll(): void {
    if (this.authTimer >= 0) {
      clearInterval(this.authTimer);
      this.authTimer = -1;
    }
  }

  /** 读一次授权状态（直接读内存里的单例，不走 HTTP：本进程就是授权表的主人） */
  private refreshAuth(): void {
    try {
      const store: AuthStore = AuthStore.get();
      this.authOn = store.isEnabled();
      this.authPending = store.listPending();
      this.authGrants = store.listGrants();
      this.authAudit = store.listAudit();
      this.authCaps = allCaps();
      // 有待确认就自动弹出最近一条（用户拒绝后不再重复弹，靠 authMsg 抑制）
      if (this.authAsk === null && this.authPending.length > 0) {
        this.authAsk = this.authPending[0];
        this.authTtlIdx = 1;
        this.authMsg = '';
      }
      if (this.authAsk !== null) {
        // 当前展示的那条可能已过期或被处理，同步刷新内容
        let alive: boolean = false;
        for (let i = 0; i < this.authPending.length; i++) {
          if (this.authPending[i].id === this.authAsk.id) {
            alive = true;
            break;
          }
        }
        if (!alive) {
          this.authAsk = null;
          this.authMsg = '该请求已失效（超时或已被处理）';
        }
      }
    } catch (e) {
    }
  }

  private capLabelOf(id: string): string {
    for (let i = 0; i < this.authCaps.length; i++) {
      if (this.authCaps[i].id === id) {
        return this.authCaps[i].label;
      }
    }
    return id;
  }

  private capRiskOf(id: string): number {
    for (let i = 0; i < this.authCaps.length; i++) {
      if (this.authCaps[i].id === id) {
        return this.authCaps[i].risk;
      }
    }
    return 2;
  }

  /** 风险色：0 低调、1 提醒、2 警示 */
  private riskColor(risk: number): string {
    if (risk >= 2) {
      return '#FF7A6B';
    }
    if (risk === 1) {
      return '#FFC46B';
    }
    return this.th.muted;
  }

  private ttlLabelNow(): string {
    const opts: TtlOption[] = TTL_OPTIONS;
    if (this.authTtlIdx < 0 || this.authTtlIdx >= opts.length) {
      return '仅此一次';
    }
    return opts[this.authTtlIdx].label;
  }

  private ttlSecondsNow(): number {
    const opts: TtlOption[] = TTL_OPTIONS;
    if (this.authTtlIdx < 0 || this.authTtlIdx >= opts.length) {
      return 0;
    }
    return opts[this.authTtlIdx].seconds;
  }

  /** 批准当前请求 */
  private async approveAuth(): Promise<void> {
    const req: PendingReq | null = this.authAsk;
    if (req === null) {
      return;
    }
    try {
      // [SP-APP-GRANT] 一次批准这个应用的全部能力，不再逐个能力问
      await AuthStore.get().approveApp(req, this.ttlSecondsNow(), this.ttlLabelNow());
      this.authMsg = '已允许：' + req.callerName + ' · 全部能力（' + this.ttlLabelNow() + '）';
      this.log(this.authMsg);
    } catch (e) {
      this.authMsg = '批准失败：' + (e as Error).message;
    }
    this.authAsk = null;
    this.refreshAuth();
  }

  /** 拒绝当前请求 */
  private async denyAuth(): Promise<void> {
    const req: PendingReq | null = this.authAsk;
    if (req === null) {
      return;
    }
    try {
      await AuthStore.get().deny(req, '用户在授权页拒绝');
      this.authMsg = '已拒绝：' + req.callerName + ' · ' + this.capLabelOf(req.cap);
      this.log(this.authMsg);
    } catch (e) {
      this.authMsg = '拒绝失败：' + (e as Error).message;
    }
    this.authAsk = null;
    this.refreshAuth();
  }

  /** 总开关 */
  private async toggleAuthAll(on: boolean): Promise<void> {
    try {
      await AuthStore.get().setEnabled(on);
      this.authOn = on;
      this.authMsg = on ? '已开启调用授权：未获批准的应用一律调不动' : '已关闭调用授权：所有外部调用都会被拒绝';
      // 关闭时清空，避免界面残留旧卡片
      this.authAsk = null;
      this.refreshAuth();
    } catch (e) {
      this.authMsg = '切换失败：' + (e as Error).message;
    }
  }

  private async revokeOne(g: Grant): Promise<void> {
    try {
      await AuthStore.get().revoke(g.caller, g.cap);
      this.authMsg = '已撤销：' + g.callerName + ' · ' + this.capLabelOf(g.cap);
      this.refreshAuth();
    } catch (e) {
      this.authMsg = '撤销失败：' + (e as Error).message;
    }
  }

  private async revokeEverything(): Promise<void> {
    try {
      await AuthStore.get().revokeAll();
      this.authMsg = '已撤销全部授权';
      this.refreshAuth();
    } catch (e) {
      this.authMsg = '撤销失败：' + (e as Error).message;
    }
  }

  private fmtTime(ms: number): string {
    if (ms <= 0) {
      return '—';
    }
    const d: Date = new Date(ms);
    const p2 = (n: number): string => n < 10 ? ('0' + String(n)) : String(n);
    return p2(d.getMonth() + 1) + '-' + p2(d.getDate()) + ' ' + p2(d.getHours()) + ':' + p2(d.getMinutes());
  }

  /** 剩余有效时长 */
  private fmtLeft(expireAt: number): string {
    const left: number = expireAt - Date.now();
    if (left <= 0) {
      return '已过期';
    }
    const min: number = Math.floor(left / 60000);
    if (min < 60) {
      return String(min) + ' 分钟后过期';
    }
    const hr: number = Math.floor(min / 60);
    if (hr < 24) {
      return String(hr) + ' 小时后过期';
    }
    return String(Math.floor(hr / 24)) + ' 天后过期';
  }

  private auditResultLabel(r: string): string {
    if (r === 'allow') {
      return '允许';
    }
    if (r === 'deny') {
      return '拒绝';
    }
    if (r === 'expire') {
      return '超时';
    }
    if (r === 'revoke') {
      return '撤销';
    }
    if (r === 'each-confirm') {
      return '逐次确认';
    }
    return r;
  }

  /** shell 参数安全引用（与 Gateway 内同名逻辑一致，避免路径里带引号/美元符把命令拼歪） */
  private sq(s: string): string {
    return "'" + s.split("'").join("'\\''") + "'";
  }

  /** 把 TERM 输出追加到面板，整块上限 200KB，防止 cat 大文件把内存吃满 */
  private pushTerm(text: string): void {
    let next: string = this.termOut + text;
    if (next.length > 204800) {
      next = next.substring(next.length - 204800);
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
    let raw: string = this.termCmd.trim();
    while (raw.startsWith(';') || raw.endsWith(';')) {
      raw = raw.substring(raw.startsWith(';') ? 1 : 0, raw.endsWith(';') ? raw.length - 1 : raw.length).trim();
    }
    if (raw.length === 0 || this.termBusy) {
      if (this.termCmd.trim().length > 0 && raw.length === 0) {
        this.termCmd = '';
        this.termMsg = '命令为空';
      }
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
      const out: string = r.out.length > 0 ? r.out : (r.err.length > 0 ? r.err : '(无输出)');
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

  private restoreApi(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(ctx, { name: 'starpivot' });
      const p = store.getSync('apiPort', 18790) as number;
      if (p > 0) {
        this.apiPort = '' + p;
      }
      const wasOn = store.getSync('apiOn', false) as boolean;
      // 默认关闭：shell 是权限最大的一条端点，必须由用户显式打开
      this.shellOn = store.getSync('apiShell', false) as boolean;
      this.api.setShell(this.shellOn);
      // 默认关闭：仅绑定 127.0.0.1；打开后绑定 0.0.0.0
      this.listenAll = store.getSync('listenAll', false) as boolean;
      this.api.setListenAll(this.listenAll);
      if (wasOn) {
        const portNum: number = this.num(this.apiPort, 18790);
        if (this.bgOnline && this.bgStatus.serving && this.bgStatus.port === portNum) {
          this.apiOn = false;
          this.apiMsg = '网关正由后台托管运行（:' + portNum + '）';
        } else {
          this.toggleApi(true);
        }
      }
    } catch (e) {
    }
  }

  /**
   * [SP-FIX-CFG-DECOUPLE] 前台偏好与后台共享配置解耦。
   *
   * 旧实现把两个布尔绑死：`preferences.apiOn`（本模块记住的开关状态）
   * 和 `api-config.json` 的 `apiOn`（worker 读它决定下次是否监听）。
   * 于是出现两难：
   *   · 失败时一律写 false → 把后台 worker 的配置也改成「不开」，它自恢复只剩心跳；
   *   · 为保护后台而完全跳过写盘 → 前台偏好永远停在 true，每次冷启动都闪一次开关并弹失败。
   *
   * 现在分开：`on` 只写 preferences（前台如实反映本次是否成功），
   * `keepSharedOn` 决定共享文件里要不要保住 true（后台在服 / 端口被占时）。
   */
  private async saveApi(on: boolean, keepSharedOn: boolean = false): Promise<void> {
    const portNum: number = this.num(this.apiPort, 18790);
    const sharedOn: boolean = on || keepSharedOn;

    // ── 第一件：写 base 级共享配置文件 ────────────────────────────────
    // 必须独立于 preferences，且放在前面。
    // 实测 hilog：PreferencesJsKit 返回 401 "The context is invalid"
    // （failed to get current ability），一旦它在同一个 try 里先抛，
    // 后面的写文件就被整体跳过 —— worker 于是永远读不到配置。
    // 这里先把不依赖 ability 状态的那一份写出去。
    try {
      const ctx0 = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const cfg: ApiConfig = new ApiConfig();
      cfg.apiOn = sharedOn;
      cfg.apiPort = portNum;
      cfg.token = this.token;
      cfg.apiShell = this.shellOn;
      cfg.listenAll = this.listenAll;
      // worker 靠这份文件决定要不要起热点保活（preferences 按模块隔离，它读不到）
      cfg.hotspotKeep = this.hotspotKeep;
      cfg.updatedAt = Date.now();
      const json: string = JSON.stringify(cfg);
      // UIAbilityContext.filesDir 是**模块级**（haps/entry/files），
      // ApplicationContext.filesDir 才是 base 级（files/）。
      // worker 跑在 entry_test 模块，它自己的 filesDir 也在模块级，
      // 但状态文件证明它能写 base 级 —— 两处都写，worker 两处都读。
      writeTextAtomic(ctx0.getApplicationContext().filesDir + '/' + API_CONFIG_FILE, json);
      writeTextAtomic(ctx0.filesDir + '/' + API_CONFIG_FILE, json);
      this.configWriteError = '';
    } catch (e) {
      this.configWriteError = '写共享配置失败：' + (e as Error).message;
      this.log(this.configWriteError);
    }

    // ── 第二件：写 preferences（同模块内自测用，失败不影响上面那份）────
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(ctx, { name: 'starpivot' });
      store.putSync('apiOn', on);   // 前台如实落盘，冷启动才不会闪
      store.putSync('apiPort', portNum);
      store.putSync('apiShell', this.shellOn);
      store.putSync('listenAll', this.listenAll);
      await store.flush();
    } catch (e) {
      this.log('写 preferences 失败：' + (e as Error).message);
    }
  }

  // ---------- 基础 ----------

  private loadToken(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const store = preferences.getPreferencesSync(ctx, { name: 'starpivot' });
      let t = store.getSync('token', '') as string;
      // [SP-FIX-TOKEN] 判据统一走共享库的 isStrongToken：长度够、非历史默认值、
      // 非单字符重复。老版本可能已经把弱令牌落盘了，这里读到就换新。
      if (!isStrongToken(t)) {
        t = newGatewayToken();
        store.putSync('token', t);
        store.flush();
      }
      this.token = t;
    } catch (e) {
      // [SP-FIX-TOKEN] 这里原来是 `this.token = 'starpivot-default-token'`。
      // 那串常量随代码公开 —— 一旦走到本分支，api-config.json 就会把它带给
      // worker，网关等于零鉴权；再叠加 listenAll(0.0.0.0) 就是同热点下可远程
      // 调用的未授权接口。现在改成：只生成一个存在于本次进程内存里的随机令牌，
      // 不落盘、不可预测。宁可用户这一次要重新复制令牌，也绝不用公开常量服务。
      let fallback: string = '';
      try {
        fallback = newGatewayToken();
      } catch (e2) {
        // CSPRNG 都不可用时宁可留空：ApiServer.start() 会 fail-closed 拒绝监听，
        // 而不是拿一个弱令牌把网关暴露出去。
        fallback = '';
      }
      this.token = fallback;
      this.log('读取令牌失败，已临时生成随机令牌（本次运行有效）：' + (e as Error).message);
    }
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


  // ---------- Shizuku 兼容：存根安装 / 结果文件授权 / 执行回传确认 ----------

  private pullStubRelay(): void {
    const pending: string | undefined = AppStorage.get<string>('stubRelay');
    const cur: string = pending === undefined ? '' : pending;
    if (cur.length > 0 && this.stubAskRaw.length === 0) {
      this.stubAskCmd = ShizukuCompat.describe(cur);
      this.stubAskMeta = ShizukuCompat.commandMeta(cur);
      this.stubAskRaw = cur;
    }
  }

  private onStubRelay(): void {
    this.pullStubRelay();
  }

  private async installShizukuStub(): Promise<void> {
    if (this.stubBusy) {
      return;
    }
    this.stubBusy = true;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const msg: string = await ShizukuCompat.installStub(ctx);
      this.stubMsg = msg;
      this.log(msg);
      this.toast(msg);
    } catch (e) {
      this.stubMsg = '调起安装器失败：' + JSON.stringify(e);
      this.toast(this.stubMsg);
    } finally {
      this.stubBusy = false;
    }
  }

  private async pickStubResult(): Promise<void> {
    if (this.stubBusy) {
      return;
    }
    this.stubBusy = true;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const r: StubPickResult = await ShizukuCompat.pickResultFile(ctx);
      this.stubMsg = r.msg;
      if (r.ok) {
        this.stubResUri = r.uri;
      }
      this.log(r.msg);
      this.toast(r.msg);
    } catch (e) {
      this.stubMsg = '授权失败：' + JSON.stringify(e);
      this.toast(this.stubMsg);
    } finally {
      this.stubBusy = false;
    }
  }

  private async answerStubRelay(approve: boolean): Promise<void> {
    if (this.stubAskRaw.length === 0 || this.stubAskBusy) {
      return;
    }
    this.stubAskBusy = true;
    const raw: string = this.stubAskRaw;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const msg: string = await ShizukuCompat.answerRelay(ctx, raw, approve);
      this.stubMsg = msg;
      this.log(msg);
      this.toast(msg);
    } catch (e) {
      this.stubMsg = '执行请求处理失败：' + JSON.stringify(e);
      this.toast(this.stubMsg);
    } finally {
      this.stubAskBusy = false;
      this.stubAskRaw = '';
      this.stubAskCmd = '';
      this.stubAskMeta = '';
      AppStorage.setOrCreate<string>('stubRelay', '');
      this.stubRelay = '';
    }
  }

  /** 内部入口：用系统浏览器打开 Hearth，保留已登录的 Web 会话。 */
  private openHearth(): void {
    const context = getContext(this) as common.UIAbilityContext;
    const want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: 'https://hearth.shoumen.wang/feedback'
    };
    context.startAbility(want).catch((error: BusinessError) => {
      console.error(`StarPivot: open Hearth failed: ${JSON.stringify(error)}`);
      this.toast('请用浏览器访问 hearth.shoumen.wang');
    });
  }

  /** 防重入：页头胶囊、连接卡按钮都可能连点，避免同时开几路 hdc */
  private probing: boolean = false;

  /**
   * 探活。health() 只测通道；ident / devInfo 各要起一次进程，
   * 已经有值就不再重复取，除非 force（用户手动点重连 / 切换连接方式）。
   */
  /** 给任意 Promise 套一个上限，超时返回 fallback 而不抛异常。
   *  用来把「可能永远不返回」的网络/握手操作变成有界等待。 */
  private withTimeout<T>(p: Promise<T>, ms: number, fallback: T): Promise<T> {
    return new Promise<T>((resolve: (v: T) => void) => {
      let done: boolean = false;
      const timer: number = setTimeout(() => {
        if (done) { return; }
        done = true;
        resolve(fallback);
      }, ms);
      p.then((v: T) => {
        if (done) { return; }
        done = true;
        clearTimeout(timer);
        resolve(v);
      }).catch(() => {
        if (done) { return; }
        done = true;
        clearTimeout(timer);
        resolve(fallback);
      });
    });
  }

  /** 重连：先强制断开旧会话再握手；鉴权失败时自动轮换密钥，重新申请调试授权 */
  private async reconnectNow(): Promise<void> {
    if (this.linkBusy) {
      return;
    }
    this.linkBusy = true;
    this.brokerOk = false;
    this.channel = '重新连接…';
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      // 这两个 await 原本都没有超时。LocalHdc.reconnect 要建 TCP 并做鉴权握手，
      // checkBroker 还要走一次 HTTP 探活，任何一步卡住（设备掉线、hdcd 没响应、
      // 调试授权窗口没点），linkBusy 就一直为 true，按钮看起来「点了卡住」——
      // 既不完成也不报错。这里给整条链一个总超时，到点就明确告知。
      //
      // [SP-FIX-AUDIT-3B] 超时值必须大于 LocalHdc 的端口扫描总时长（25 秒），
      // 否则未开开发者模式时永远先撞这里的 15 秒超时，只弹「连接超时」，
      // 下面那段「需要开发者模式」的友好提示永远走不到（审核驳回的正是这个场景）。
      // 取 40 秒：覆盖 25 秒扫描 + 建连握手 + 一次 HTTP 探活。
      const guardMs: number = 40000;
      const guarded: boolean = await this.withTimeout<boolean>(
        (async (): Promise<boolean> => {
          await LocalHdc.reconnect(ctx, false);
          await this.checkBroker(true);
          return true;
        })(), guardMs, false);
      if (!guarded) {
        this.channel = '连接超时';
        this.toast('连接超时（' + Math.round(guardMs / 1000) +
          ' 秒无响应）：请确认已开启「开发者模式」与「USB 调试」，并允许调试授权');
        this.log('重连超时：' + Math.round(guardMs / 1000) + ' 秒内未完成握手');
        return;
      }
      if (this.brokerOk) {
        this.toast('已重新连接 · ' + this.channel);
        return;
      }
      const why: string = LocalHdc.lastError;
      const low: string = why.toLowerCase();
      const needAuth: boolean = why.indexOf('授权') >= 0 || why.indexOf('鉴权') >= 0
        || low.indexOf('unauth') >= 0 || low.indexOf('nonce') >= 0 || low.indexOf('auth') >= 0;
      if (needAuth) {
        this.channel = '重新申请调试授权…';
        this.log('鉴权未通过（' + (why.length > 0 ? why : 'unknown') + '），轮换密钥重新申请');
        await LocalHdc.resetKey(ctx);
        await LocalHdc.reconnect(ctx, false);
        await this.checkBroker(true);
        if (!this.brokerOk) {
          this.toast('已重新发起调试授权：请在本机弹窗点「始终允许」');
        } else {
          this.toast('授权通过，已连接');
        }
      } else if (why.length > 0) {
        // [SP-FIX-AUDIT-3] 审核驳回：审核员在未开开发者模式的机器上点「连接」直接失败，
        // 只看到一句原始报错，不知道是环境前提不满足。这里识别典型错误并给出可操作指引。
        const lowWhy: string = why.toLowerCase();
        const needDevMode: boolean = lowWhy.indexOf('permission') >= 0
          || lowWhy.indexOf('denied') >= 0 || lowWhy.indexOf('refused') >= 0
          || lowWhy.indexOf('not found') >= 0 || lowWhy.indexOf('econnrefused') >= 0
          || why.indexOf('拒绝') >= 0 || why.indexOf('找不到') >= 0 || why.indexOf('不可用') >= 0
          // [SP-FIX-AUDIT-3C] 实际报错文案是「未找到监听端口」「扫描超时…未找到」，
          // 只匹配「找不到」会漏掉，落到兜底提示上，审核看到的仍是一句原始错误。
          || why.indexOf('未找到') >= 0 || why.indexOf('扫描超时') >= 0;
        if (needDevMode) {
          this.channel = '需要开发者模式';
          this.toast('无法连接：请先开启「开发者模式」与「USB 调试」，再点重连');
          this.log('连接被拒（' + why + '）：疑似未开启开发者模式，hdcd 未监听');
        } else {
          this.toast('连接失败：' + why);
        }
      }
    } catch (e) {
      this.log('重连异常：' + e);
      this.toast('重连异常：' + e);
    } finally {
      this.linkBusy = false;
    }
  }

  /** 明确地重新申请一次调试授权（轮换本机 hdc 密钥，让 hdcd 重新弹信任窗） */
  private async requestAuth(): Promise<void> {
    if (this.linkBusy) {
      return;
    }
    this.linkBusy = true;
    this.brokerOk = false;
    this.channel = '申请调试授权…';
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      await LocalHdc.resetKey(ctx);
      await LocalHdc.reconnect(ctx, false);
      await this.checkBroker(true);
      if (this.brokerOk) {
        this.toast('授权成功，已连接');
      } else {
        this.toast('已发起授权：请在本机弹窗点「始终允许」后重连');
      }
    } catch (e) {
      this.toast('申请授权异常：' + e);
    } finally {
      this.linkBusy = false;
    }
  }

  /** 应用端口设置：网关卡需要重启才生效；hdcd 端口改动会断开旧会话 */
  private async applyPorts(): Promise<void> {
    if (this.linkBusy || this.apiBusy) {
      return;
    }
    const rawApi: string = this.editApiPort.trim();
    if (!/^\d+$/.test(rawApi)) {
      this.toast('网关端口需为 1024–65535 的整数');
      return;
    }
    const portNum: number = Number.parseInt(rawApi, 10);
    if (portNum < 1024 || portNum > 65535) {
      this.toast('网关端口范围需在 1024–65535');
      return;
    }
    const rawHdc: string = this.editHdcManual.trim();
    let mp: number = 0;
    if (rawHdc.length > 0 && rawHdc !== '0') {
      if (!/^\d+$/.test(rawHdc)) {
        this.toast('hdcd 端口需为 0 或 1–65535 的整数');
        return;
      }
      mp = Number.parseInt(rawHdc, 10);
      if (mp < 1 || mp > 65535) {
        this.toast('hdcd 端口范围需在 1–65535（0 为自动）');
        return;
      }
    }
    this.linkBusy = true;
    try {
      this.apiPort = '' + portNum;
      this.editApiPort = this.apiPort;
      this.hdcManual = '' + mp;
      this.editHdcManual = this.hdcManual;
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await LocalHdc.setManualPort(ctx, mp);
      await this.saveApi(this.effectiveApiOn());
      if (this.apiOn) {
        this.apiBusy = true;
        try {
          await this.api.stop();
          this.api.setListenAll(this.listenAll);
          await this.api.start(portNum, this.token, this.listenAll);
          this.api.setShell(this.shellOn);
          this.apiOn = true;
          this.listenDirty = false;
          await this.saveApi(true);
          this.toast('端口已应用：网关 ' + this.api.getListenAddress() + ':' + portNum
            + ' · hdcd ' + (mp > 0 ? mp : '自动'));
        } catch (e) {
          this.apiOn = false;
          this.gwLastFail = (e as Error).message;
          await this.saveApi(false, this.bgCfgMustKeep());
          this.toast('网关端口启动失败：' + this.gwLastFail);
        } finally {
          this.apiBusy = false;
        }
      } else if (this.bgOnline && this.bgStatus.serving) {
        this.toast('端口已保存，请重激活后台托管使其生效');
      } else {
        this.toast('端口已保存（网关当前关闭）');
      }
      await this.checkBroker(true);
    } finally {
      this.linkBusy = false;
    }
  }
  private async checkBroker(force: boolean = false): Promise<void> {
    if (this.probing) {
      return;
    }
    this.probing = true;
    this.channel = '检测中';
    const timer = setInterval(() => {
      if (LocalHdc.phase.length > 0) {
        this.channel = '检测中 · ' + LocalHdc.phase;
      }
    }, 1200);
    try {
      const h = await Gateway.health();
      this.channel = Gateway.active === 'local' ? '本机直连' : (Gateway.active === 'pc' ? '电脑 broker' : '未连接');
      this.hdcPort = LocalHdc.port > 0 ? ('' + LocalHdc.port) : '';
      if (h === null) {
        this.brokerOk = false;
        this.sn = '未连接';
        this.ident = '';
        this.devInfo = '';
        const why: string = Gateway.lastError.length > 0
          ? Gateway.lastError
          : (LocalHdc.lastError.length > 0 ? LocalHdc.lastError : LocalHdc.phase);
        this.log('未连接：' + (why.length > 0 ? why : '电脑端 broker 离线，且本机 hdcd 不可达'));
        return;
      }
      this.brokerOk = true;
      const rawSn: string = h.sn;
      this.sn = rawSn && rawSn.length > 0 ? rawSn : '未知';
      this.hdcPath = h.hdc;
      if (!force && this.ident.length > 0 && this.devInfo.length > 0) {
        return;
      }
      // 注意：不要并发。底下的 shell 通道是串行的，两路同时下去会互相等，
      // 反而把「连接」这一步拖成好几秒。这里顺序执行，靠上面的缓存避免重复取。
      const idOut: ExecResult = await Gateway.exec('id');
      this.ident = idOut.out.trim().length > 0 ? idOut.out.trim() : idOut.err.trim();
      const di: ExecResult = await Gateway.deviceInfo();
      this.devInfo = di.out.trim();
      this.log('已连接 · ' + this.channel + ' · 设备 ' + this.sn);
    } finally {
      clearInterval(timer);
      this.probing = false;
    }
  }

  private async setMode(m: string): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    await Gateway.setMode(ctx, m);
    this.connMode = m;
    this.log('连接方式切换为 ' + (m === 'pc' ? '仅电脑 broker' : (m === 'local' ? '仅本机直连' : '自动')));
    await this.checkBroker(true);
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
      const why: string = Gateway.lastCaptureError.length > 0 ? Gateway.lastCaptureError : '未知原因';
      this.screenMsg = '截屏失败：' + why;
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
        value: '覆盖写入', fontColor: this.th.warn, action: () => {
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
        value: '删除', fontColor: this.th.warn, action: () => {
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
        value: '卸载', fontColor: this.th.warn, action: () => {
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

  private async toggleApi(on: boolean): Promise<void> {
    if (this.apiBusy) {
      return;
    }
    const portNum: number = this.num(this.apiPort, 18790);
    if (on && this.bgOnline && this.bgStatus.serving && this.bgStatus.port === portNum) {
      // 先同步跃迁再下一帧复位，防止 ArkUI 因 false->false 同值赋值导致 Toggle 滑块停在开启态
      this.apiOn = true;
      setTimeout(() => {
        // [SP-FIX-TOGGLE-RACE] 必须同时判 apiBusy / isRunning：
        // 用户 20ms 内又点了一次开关时，这次复位会把新开启态误打回 false。
        if (!this.disposed && !this.apiBusy && !this.api.isRunning) {
          this.apiOn = false;
        }
      }, 20);
      this.apiMsg = '网关正由后台托管运行（:' + portNum + '），请先停止后台托管后再切回前台';
      this.toast('后台托管运行中，请先点「停止」再开启前台网关');
      return;
    }
    this.apiBusy = true;
    try {
      if (on) {
        this.apiOn = true;
        try {
          this.api.setListenAll(this.listenAll);
          await this.api.start(portNum, this.token, this.listenAll);
          this.api.setShell(this.shellOn);
          this.apiOn = true;
          this.listenDirty = false;
          this.gwFailStreak = 0;
          await this.saveApi(true);
        } catch (e) {
          this.listenDirty = false;
          this.gwFailStreak = 0;
          const why: string = (e as Error).message;
          this.gwLastFail = why;
          this.apiMsg = '网关启动失败：' + why;
          // 下一帧复位：ArkUI 对 false->false 同值赋值不重绘，滑块会停在开启态
          setTimeout(() => {
            // [SP-FIX-TOGGLE-RACE] 同上：只在「确实没起来且不在忙」时才复位
            if (!this.disposed && !this.apiBusy && !this.api.isRunning) {
              this.apiOn = false;
            }
          }, 20);
          // [SP-FIX-CFG-DECOUPLE] 前台偏好如实落 false（冷启动不闪），
          // 共享配置在后台在服 / 端口被占时保 true（worker 要继续监听）。
          await this.saveApi(false, this.bgCfgMustKeep());
          this.log(this.apiMsg);
          this.toast(this.apiMsg);
        }
      } else {
        this.apiOn = false;
        this.gwFailStreak = 0;
        await this.api.stop();
        this.listenDirty = false;
        await this.saveApi(false);
      }
    } finally {
      this.apiBusy = false;
    }
  }

  private async restartApi(): Promise<void> {
    // [SP-FIX-RESTART-GUARD] 让位窗口内绝不能重启前台网关：18790 刚被让出去，
    // 这时候重绑要么直接失败，要么在 worker 起来之前把端口抢回来。
    if (this.apiBusy || this.apiYielding || this.bgBusy) {
      return;
    }
    if (this.apiOn) {
      this.apiBusy = true;
      try {
        await this.api.stop();
      } finally {
        this.apiBusy = false;
      }
    }
    await this.toggleApi(true);
    if (this.apiOn) {
      this.toast('网关已重启，当前监听 ' + this.api.getListenAddress() + ':' + this.num(this.apiPort, 18790));
    }
  }

  private copyToken(): void {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.token);
      pasteboard.getSystemPasteboard().setData(data);
      this.toast('令牌已复制');
    } catch (e) {
      this.toast('复制失败');
    }
  }

  private guidePort(): number {
    return this.num(this.apiPort, 18790);
  }

  private guideProbeCode(): string {
    const port: number = this.guidePort();
    return 'PORT=' + port + '\n'
      + 'HOST_IP=""\n'
      + 'for ip in 172.17.11.1 172.17.1.1 172.17.0.1; do\n'
      + '  if curl -s -m 2 --connect-timeout 1 -H "Connection: close" "http://$ip:$PORT/v1/ping" | grep -q "ok"; then\n'
      + '    HOST_IP="$ip"; break\n'
      + '  fi\n'
      + 'done\n'
      + 'echo "StarPivot host: $HOST_IP"';
  }

  private guideDshGoPrompt(): string {
    const port: number = this.guidePort();
    const tok: string = this.token.length > 0 ? this.token : '<在「中枢」页复制令牌>';
    return '你正在 DSH GO 环境通过星枢（StarPivot）HTTP 网关操控当前鸿蒙手机：\n'
      + '1. 地址探测：若与星枢同跑在本机直接用 http://127.0.0.1:' + port + '；若在卓易通等容器内，须先打开星枢「局域网访问（卓易通需要）」并开启个人热点，再执行 `ip route | awk \'/default/ {print $3}\'` 或探测 172.17.11.1（热点推荐）/ 172.17.1.1（Wi-Fi）的 /v1/ping。\n'
      + '2. 请求规范：全部 POST + JSON，必带请求头 `Connection: close` 和 `X-StarPivot-Token: ' + tok + '`（/v1/ping 免令牌）；串行调用，禁止并发轰炸。\n'
      + '3. 操控准则：优先调 `/v1/ui/dump` 取控件 `bounds` 中心点再 `/v1/screen/tap`，默认不频繁全屏截图；点输入框后先二次 dump 上半区坐标再 `/v1/screen/text`。\n'
      + '4. 能力发现：先调 `/v1/ping` 看 `broker:true`，再调 `/v1/capabilities`（点号换斜杠即接口路径，当前身份 uid=2000 shell）。\n'
      + '5. 后台防冻结：若需跨应用执行长任务（在其它应用停留超 20 秒），请先在星枢「中枢」页点「激活后台」交由独立进程托管。\n'
      + '6. 配套规范：完整脚本配方见 skill `starpivot-phone-control`（github.com/mijumiju10086/starpivot-phone-control）。';
  }

  private async selfTestApi(): Promise<void> {
    this.apiMsg = '正在测试网关 ...';
    const port = this.num(this.apiPort, 18790);
    let req: http.HttpRequest | null = null;
    try {
      req = http.createHttp();
      const res = await req.request('http://127.0.0.1:' + port + '/v1/ping',
        { method: http.RequestMethod.GET, connectTimeout: 3000, readTimeout: 3000 });
      this.apiMsg = 'HTTP ' + res.responseCode + ' · ' + ('' + res.result);
    } catch (e) {
      this.apiMsg = '自测失败：' + JSON.stringify(e) + '（检查开关是否打开、端口是否被占用）';
    } finally {
      if (req !== null) {
        try {
          req.destroy();
        } catch (e) {
        }
      }
    }
    this.log(this.apiMsg);
  }

  // ---------- UI ----------

  @Builder ModeChip(label: string, mode: string) {
    Text(label)
      .fontSize(this.sz(13))
      .fontWeight(this.connMode === mode ? FontWeight.Bold : FontWeight.Normal)
      .fontColor(this.connMode === mode ? this.th.onAccent : this.th.text)
      .backgroundColor(this.connMode === mode ? this.th.accent : this.th.glassCard2)
      .borderRadius(12)
      .border({ width: 1, color: this.connMode === mode ? this.th.accent : this.th.glassEdge })
      .height(38)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .onClick(() => {
        this.setMode(mode);
      })
  }

  @Builder FontChip(label: string, step: number) {
    Text(label)
      .fontSize(this.sz(13))
      .fontWeight(this.fontStep === step ? FontWeight.Bold : FontWeight.Normal)
      .fontColor(this.fontStep === step ? this.th.onAccent : this.th.text)
      .backgroundColor(this.fontStep === step ? this.th.accent : this.th.glassCard2)
      .borderRadius(12)
      .border({ width: 1, color: this.fontStep === step ? this.th.accent : this.th.glassEdge })
      .height(38)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .onClick(() => {
        this.fontStep = step;
        this.applyLook();
      })
  }

  /**
   * [SP-UI-STABLE-BOX] 后台托管的固定状态框：**高度恒定**，只换文字。
   * 以前这里是 if/else 链，状态每 1.5 秒翻一次，框就会一现一隐，整张卡片跟着跳。
   */
  @Builder StatusBox(text: string) {
    Text(text)
      .fontSize(this.sz(11))
      .fontColor(this.th.muted)
      .width('100%')
      .height(56)
      .maxLines(2)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
      .backgroundColor(this.th.glassCard2)
      .borderRadius(16)
      .border({ width: 1, color: this.th.glassEdge })
  }

  @Builder Out(text: string, color: string) {
    Text(text)
      .fontSize(this.sz(11))
      .fontColor(color)
      .fontFamily('monospace')
      .width('100%')
      .padding(12)
      .backgroundColor(this.th.glassCard2)
      .borderRadius(16)
      .border({ width: 1, color: this.th.glassEdge })
  }

  @Builder Field(label: string) {
    Text(label).fontSize(this.sz(12)).fontColor(this.th.muted).width('100%').margin({ bottom: 4 })
  }

  @Builder TabItem(index: number, title: string) {
    Column({ space: 2 }) {
      Text(title)
        .fontSize(this.sz(12))
        .fontWeight(this.curTab === index ? FontWeight.Bold : FontWeight.Medium)
        .fontColor(this.curTab === index ? this.th.accent : this.th.muted)
        .maxLines(1)
    }
    .layoutWeight(1)
    .height(38)
    .borderRadius(19)
    .backgroundColor(this.curTab === index ? this.th.glassAccent : Color.Transparent)
    .border({ width: this.curTab === index ? 1 : 0, color: this.curTab === index ? this.th.glassEdgeHi : Color.Transparent })
    .justifyContent(FlexAlign.Center)
    .onClick(() => {
      this.switchTab(index);
    })
  }

  /** 功能页正文：终端 */
  @Builder FuncBody() {
    Column() {
      this.TermTab()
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
        .backgroundColor(this.navIndex() === i ? this.th.accent : Color.Transparent)
      Text(label)
        .fontSize(this.sz(13))
        .fontWeight(this.navIndex() === i ? FontWeight.Bold : FontWeight.Normal)
        .fontColor(this.navIndex() === i ? this.th.text : this.th.muted)
        .maxLines(1)
        .layoutWeight(1)
    }
    .width('100%')
    .height(44)
    .padding({ left: 12, right: 12 })
    .borderRadius(14)
    .backgroundColor(this.navIndex() === i ? this.th.glassAccent : Color.Transparent)
    .border({ width: this.navIndex() === i ? 1 : 0, color: this.navIndex() === i ? this.th.glassEdge : Color.Transparent })
    .onClick(() => {
      this.goto(i);
    })
  }

  /** 宽屏左侧栏（4 栏合并精简版） */
  @Builder NavRail() {
    Column() {
      Column() {
        Text('星枢').fontSize(this.sz(20)).fontWeight(FontWeight.Bold).fontColor(this.th.accent)
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      .padding({ left: 16, right: 14, top: 20, bottom: 16 })

      Divider().color(this.th.glassEdge).strokeWidth(1)

      Column({ space: 8 }) {
        this.RailItem(0, '中枢')
        this.RailItem(1, '终端')
        this.RailItem(2, '接入AI')
        this.RailItem(4, '授权')
        this.RailItem(3, '关于')
      }
      .width('100%')
      .layoutWeight(1)
      .padding({ left: 10, right: 10, top: 12, bottom: 16 })
      .alignItems(HorizontalAlign.Start)
    }
    .width(156)
    .height('100%')
    .padding({ top: this.insTop, bottom: this.insBot })
    .backgroundColor(this.th.glassBar)
    .backdropBlur(24)
    .border({ width: { right: 1 }, color: this.th.glassEdge })
  }

  /** 当前页正文，宽屏居中限宽 */
  @Builder PageBody() {
    Column() {
      if (this.curTab === 0) {
        this.HubTab()
      } else if (this.curTab === 1) {
        this.FuncBody()
      } else if (this.curTab === 2) {
        this.AiGuideTab()
      } else if (this.curTab === 4) {
        this.AuthTab()
      } else {
        this.AboutTab()
      }
    }
    .width('100%')
    .height('100%')
    .constraintSize({ maxWidth: 1040 })
    .opacity(this.pageAlpha)
  }

  /**
   * 顶栏。
   * 静止时完全透明（只留文字，和背景融为一体）；
   * 内容一滚动，收成一颗悬浮胶囊：圆角 + 毛玻璃 + 细描边 + 阴影，像 DeepSeek 官网那种。
   */
  @Builder Header() {
    // [SP-FIX-HEADER-OVERFLOW] 外层负责「滚动后左右内缩 + 顶部留白」，内层 Row 始终 100% 宽。
    // 旧写法是同一层 width('100%') 再加 margin 左右各 10vp，两者相加必然宽出父容器 20vp，
    // 胶囊右缘会被裁掉。
    Column() {
      // [SP-FIX-HEADER-BLUR] 模糊底板独立一层，用 opacity 淡入淡出。
      // 原来直接对内层 Row 切 backdropBlur(0 <-> 26)，RenderService 反复挂载/卸载
      // 模糊层会闪一下。改成常驻一层、只动透明度，不触发模糊层重建。
      Row()
        .width('100%')
        .height('100%')
        .position({ x: 0, y: 0 })
        .backgroundColor(this.th.glassBar)
        .borderRadius(26)
        .border({ width: 1, color: this.th.glassEdgeHi })
        .shadow({ radius: 20, color: '#50000000', offsetX: 0, offsetY: 8 })
        .backdropBlur(26)
        .opacity(this.navScrolled ? 1 : 0)
        .hitTestBehavior(HitTestMode.None)
        .animation({ duration: this.animOn ? 200 : 1, curve: Curve.EaseOut })

      Row({ space: 10 }) {
        Text(this.navTitle())
          .fontSize(this.sz(20))
          .fontWeight(FontWeight.Bold)
          .fontColor(this.th.text)
          .maxLines(1)
          .layoutWeight(1)

        // 内部胶囊不再叠加 backdropBlur，避免嵌套模糊发灰
        Row({ space: 6 }) {
          Row().width(8).height(8).borderRadius(4)
            .backgroundColor(this.brokerOk ? this.th.okc : this.th.muted)
          Text(this.brokerOk ? '已连接' : '未连接')
            .fontSize(this.sz(11))
            .fontColor(this.brokerOk ? this.th.text : this.th.muted)
            .maxLines(1)
        }
        .padding({ left: 11, right: 11, top: 6, bottom: 6 })
        .backgroundColor(this.th.glassCard2)
        .borderRadius(20)
        .border({ width: 1, color: this.th.glassEdge })
        .onClick(() => {
          this.checkBroker(true);
        })

        Text('设置')
          .fontSize(this.sz(12))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th.text)
          .padding({ left: 14, right: 14, top: 7, bottom: 7 })
          .borderRadius(20)
          .backgroundColor(this.th.glassCard2)
          .border({ width: 1, color: this.th.glassEdge })
          .onClick(() => {
            this.openSettings();
          })
      }
      .width('100%')
      .height(this.navScrolled ? 52 : 58)
      .alignItems(VerticalAlign.Center)
      .padding({ left: 16, right: 16 })
      .animation({ duration: this.animOn ? 200 : 1, curve: Curve.EaseOut })
    }
    .width('100%')
    .height(58)
    .padding({
      left: this.navScrolled ? 10 : 0,
      right: this.navScrolled ? 10 : 0,
      top: this.navScrolled ? 6 : 0
    })
    .animation({ duration: this.animOn ? 200 : 1, curve: Curve.EaseOut })
  }

  /** 第 1 栏「中枢」：合并原概览 + 后台 + 接口 */
  @Builder HubTab() {
    Scroll(this.hubScroller) {
      Column({ space: 14 }) {
        // ---- 内部入口：Hearth 社区 / 反馈 ----
        Row({ space: 12 }) {
          Text('H')
            .width(42).height(42).borderRadius(14)
            .backgroundColor('#E8453C')
            .fontColor('#FFFFFF').fontSize(this.sz(21)).fontWeight(FontWeight.Bold)
            .textAlign(TextAlign.Center).alignSelf(ItemAlign.Center)
          Column({ space: 3 }) {
            Text('Hearth · 内部反馈')
              .fontSize(this.sz(15)).fontWeight(FontWeight.Bold).fontColor(this.th.text)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text('内部反馈、社区与项目协作入口')
              .fontSize(this.sz(11)).fontColor(this.th.muted)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text('hearth.shoumen.wang/feedback')
              .fontSize(this.sz(10)).fontColor(this.th.accent)
              .fontFamily('monospace').maxLines(1)
          }
          .alignItems(HorizontalAlign.Start).layoutWeight(1)
          Button('打开')
            .height(36).constraintSize({ minWidth: 64 }).fontSize(this.sz(12)).fontWeight(FontWeight.Bold)
            .backgroundColor(this.th.accent).fontColor(this.th.onAccent).borderRadius(12)
            .onClick(() => { this.openHearth(); })
        }
        .width('100%').alignItems(VerticalAlign.Center)
        .padding(14)
        .backgroundColor(this.th.glassCard)
        .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
        .borderRadius(20)
        .border({ width: 1, color: this.th.glassEdge })
        .shadow({ radius: 12, color: '#38000000', offsetX: 0, offsetY: 5 })
        .onClick(() => { this.openHearth(); })

        // ---- 卡 1：设备通道 & HTTP 网关总控 ----
        Column({ space: 12 }) {
          Row({ space: 12 }) {
            Column({ space: 3 }) {
              Row({ space: 7 }) {
                Row().width(9).height(9).borderRadius(5)
                  .backgroundColor(this.brokerOk ? this.th.okc : this.th.warn)
                Text(this.brokerOk ? '已连接' : '未连接')
                  .fontSize(this.sz(18)).fontWeight(FontWeight.Bold)
                  .fontColor(this.brokerOk ? this.th.text : this.th.muted)
              }
              Text(this.brokerOk
                ? (this.channel + ' · ' + this.sn)
                : (this.channel.length > 0 && this.channel !== '未连接' ? this.channel : '本机通道未就绪'))
                .fontSize(this.sz(11)).fontColor(this.th.muted).maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              if (!this.brokerOk) {
                Text('请先在系统设置开启「开发者模式」与「USB 调试」后点连接')
                  .fontSize(this.sz(11)).fontColor(this.th.accent).maxLines(2)
              }
              if (this.diagOn) {
                Text((this.hdcPort.length > 0 ? ('hdcd ' + this.hdcPort) : 'hdcd 未探测')
                  + ' · ' + (this.ident.length > 0 ? this.ident : 'shell'))
                  .fontSize(this.sz(11)).fontColor(this.th.muted).maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            // 未连接时用实心主色引导，已连接后降级为透明玻璃次按钮
            Button(this.linkBusy ? '连接中…' : (this.brokerOk ? '重连' : '连接'))
              .height(36).fontSize(this.sz(13)).fontWeight(FontWeight.Bold)
              .backgroundColor(this.linkBusy || this.brokerOk ? this.th.glassCard2 : this.th.accent)
              .fontColor(this.linkBusy ? this.th.muted : (this.brokerOk ? this.th.text : this.th.onAccent))
              .borderRadius(14)
              .border({ width: 1, color: this.th.glassEdge })
              .stateEffect(this.animOn)
              .enabled(!this.linkBusy)
              .onClick(() => {
                this.reconnectNow();
              })
          }
          .width('100%')

          Divider().color(this.th.glassEdge)

          // ── 网关开关区：文字在左、开关在右（右手拇指可达） ──
          Row({ space: 10 }) {
            Column({ space: 2 }) {
              Text(this.apiOn ? 'HTTP 网关运行中'
                : (this.bgOnline && this.bgStatus.serving ? 'HTTP 网关由后台托管中' : 'HTTP 网关已关闭'))
                .fontSize(this.sz(14)).fontWeight(FontWeight.Bold)
                .fontColor(this.effectiveApiOn() ? this.th.text : this.th.muted)
                .maxLines(1)
              Text(this.listenAll ? '允许本机及热点 / 容器访问' : '仅本机回环访问')
                .fontSize(this.sz(11)).fontColor(this.th.muted).maxLines(1)
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Text(':' + this.apiPort)
              .fontSize(this.sz(11)).fontColor(this.th.muted).fontFamily('monospace')
              .onClick(() => {
                this.openSettings();
              })
            Toggle({ type: ToggleType.Switch, isOn: this.apiOn })
              .selectedColor(this.th.accent)
              .enabled(!this.apiBusy && !this.bgBusy)
              .onChange((v: boolean) => {
                if (v === this.apiOn) {
                  return;
                }
                this.toggleApi(v);
              })
          }
          .width('100%')

          // ── 地址与令牌：地址占左，动作是纯文本 ──
          Row({ space: 14 }) {
            Text((this.listenAll ? '0.0.0.0:' : '127.0.0.1:') + this.apiPort)
              .fontSize(this.sz(11)).fontColor(this.th.muted).fontFamily('monospace')
              .layoutWeight(1).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text('复制地址')
              .fontSize(this.sz(12)).fontWeight(FontWeight.Medium).fontColor(this.th.accent)
              .onClick(() => {
                const u: string = 'http://127.0.0.1:' + this.apiPort;
                this.copyText(u, '已复制 ' + u);
              })
            Text('复制令牌')
              .fontSize(this.sz(12)).fontWeight(FontWeight.Medium).fontColor(this.th.accent)
              .onClick(() => {
                this.copyToken();
              })
          }
          .width('100%')

          // ── 维护动作：统一文本按钮，右对齐，不再抢视觉 ──
          Row({ space: 16 }) {
            Blank()
            Text(this.devOpen ? '设备信息 ▴' : '设备信息 ▾')
              .fontSize(this.sz(12)).fontColor(this.brokerOk ? this.th.muted : this.th.muted)
              .onClick(async () => {
                if (!this.brokerOk && this.devInfo.length === 0) {
                  this.devOpen = false;
                  this.toast('请先连接本机通道');
                  return;
                }
                this.devOpen = !this.devOpen;
                if (this.devOpen && this.devInfo.length === 0) {
                  const di: ExecResult = await Gateway.deviceInfo();
                  this.devInfo = di.out.trim();
                }
              })
            Text('自测')
              .fontSize(this.sz(12)).fontColor(this.th.muted)
              .onClick(() => {
                this.selfTestApi();
              })
            Text('重新授权')
              .fontSize(this.sz(12)).fontColor(this.th.muted)
              .onClick(() => {
                this.requestAuth();
              })
          }
          .width('100%')

          if (this.apiMsg.length > 0) {
            this.Out(this.apiMsg, this.th.muted)
          }
          if (this.devOpen && this.devInfo.length > 0) {
            Text(this.devInfo)
              .fontSize(this.sz(11)).fontColor(this.th.text).fontFamily('monospace')
              .width('100%').padding(10)
              .backgroundColor(this.th.glassCard2).borderRadius(12)
              .border({ width: 1, color: this.th.glassEdge })
              .maxLines(10).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .padding(16)
        .backgroundColor(this.th.glassCard)
        .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
        .borderRadius(22)
        .border({ width: 1, color: this.th.glassEdge })
        .shadow({ radius: 14, color: '#38000000', offsetX: 0, offsetY: 6 })
        .width('100%')

        // ---- 卡 2：后台托管 & 保活 ----
        Column({ space: 10 }) {
          Row({ space: 10 }) {
            Column({ space: 2 }) {
              Row({ space: 8 }) {
                Text('后台托管').fontSize(this.sz(15)).fontWeight(FontWeight.Bold).fontColor(this.th.text)
                // [SP-FIX-LIVENESS-UI] 徽章文案改用判活结论，不再只用「在线/离线」两个词。
                // 旧版把「被冻结」「进程没了」「心跳文件坏了」都显示成「离线」，
                // 用户只能靠反复点激活试出来 —— 现在三种情况各有各的话，且各给各的动作。
                Text(this.bgLiveLabel.length > 0
                  ? this.bgLiveLabel
                  : (this.bgOnline ? '在线' : '离线'))
                  .fontSize(this.sz(11)).fontWeight(FontWeight.Bold)
                  .fontColor(this.bgOnline ? this.th.accent
                    : (this.bgSuspectedFreeze ? this.th.delTx : this.th.muted))
                  .padding({ left: 8, right: 8, top: 2, bottom: 2 })
                  .borderRadius(10)
                  .backgroundColor(this.bgOnline ? this.th.glassAccent : this.th.glassCard2)
              }
              Text(this.bgOnline
                ? (':' + (this.bgStatus.port > 0 ? '' + this.bgStatus.port : '—')
                  + ' · ' + this.bgStatus.servedCount + '次 · ' + this.bgAgeText())
                : '独立进程')
                .fontSize(this.sz(11)).fontColor(this.th.muted).maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            if (this.bgOnline) {
              Button('停止')
                .height(34).backgroundColor(this.th.delBg).fontColor(this.th.delTx)
                .fontSize(this.sz(12)).borderRadius(12)
                .border({ width: 1, color: '#40FF9B9E' })
                .enabled(!this.bgBusy)
                .onClick(() => { this.doBgStop(); })
            }
            Button('激活后台')
              .height(34)
              .backgroundColor(this.bgOnline ? this.th.glassCard2 : this.th.accent)
              .fontColor(this.bgOnline ? this.th.text : this.th.onAccent)
              .fontSize(this.sz(12)).fontWeight(FontWeight.Bold).borderRadius(12)
              .border({ width: 1, color: this.th.glassEdge })
              .enabled(!this.bgBusy)
              .onClick(() => { this.doBgActivate(); })
          }
          .width('100%')

          if (this.bgBusy) {
            Column({ space: 6 }) {
              Row() {
                Text(this.bgMsg.length > 0 ? this.bgMsg : '执行中…')
                  .fontSize(this.sz(11)).fontColor(this.th.text).layoutWeight(1)
                Text(this.bgPercent + '%').fontSize(this.sz(11)).fontColor(this.th.accent)
              }
              .width('100%')
              Progress({ value: this.bgPercent, total: 100, type: ProgressType.Linear })
                .width('100%').color(this.th.accent)
              if (this.bgDetail.length > 0) {
                Text(this.bgDetail).fontSize(this.sz(11)).fontColor(this.th.muted).width('100%')
              }
            }
            .width('100%').padding(10).backgroundColor(this.th.glassCard2).borderRadius(12)
            .border({ width: 1, color: this.th.glassEdge })
          } else {
            // [SP-UI-STABLE-BOX] 这块以前是 if/else 链：判活状态在「疑似冻结 / 在线 / 有消息」
            // 之间每 1.5 秒翻一次，框就一会儿有一会儿没有 —— 整个卡片高度跟着跳。
            // 现在**永远渲染**同一个固定高度的框，只换文字（最多两行），布局不再动。
            this.StatusBox(this.bgStatusLine())
          }

          Divider().color(this.th.glassEdge)

          // ── 最近事件（有界历史）──────────────────────────────────
          // 判活每 1.5 秒算一次、每次都被下一次覆盖，用户来问「刚才怎么断了」时
          // 现场早没了。这一小块是那件事唯一的存档。
          // 默认收起：它属于排查信息，不该在正常使用时占满卡片。
          Column({ space: 6 }) {
            Row({ space: 8 }) {
              Text('最近事件')
                .fontSize(this.sz(13)).fontColor(this.th.text).fontWeight(FontWeight.Medium)
              if (this.bgEvents.length > 0) {
                Text('' + this.bgEvents.length)
                  .fontSize(this.sz(10)).fontColor(this.th.muted)
                  .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                  .borderRadius(8).backgroundColor(this.th.glassCard2)
              }
              Blank()
              Text(this.bgEventsOpen ? '收起' : '展开')
                .fontSize(this.sz(11)).fontColor(this.th.accent)
            }
            .width('100%')
            .onClick(() => { this.bgEventsOpen = !this.bgEventsOpen; })

            if (this.bgHistoryIssue.length > 0) {
              // 历史文件本身坏了要说出来，不能当「没有事件」
              Text(this.bgHistoryIssue)
                .fontSize(this.sz(11)).fontColor(this.th.delTx).width('100%')
            }
            if (this.bgEventsOpen) {
              if (this.bgEvents.length === 0) {
                Text(this.bgHistoryIssue.length > 0 ? '—' : '还没有事件记录')
                  .fontSize(this.sz(11)).fontColor(this.th.muted).width('100%')
              } else {
                ForEach(this.bgEvents, (ev: BgEvent) => {
                  Row({ space: 6 }) {
                    Text(this.eventClock(ev.at))
                      .fontSize(this.sz(10)).fontColor(this.th.muted).fontFamily('monospace')
                    Text(kindLabel(ev.kind))
                      .fontSize(this.sz(11))
                      .fontColor(ev.kind === 'frozen-suspect' || ev.kind === 'install-failed'
                        || ev.kind === 'status-corrupted' ? this.th.delTx : this.th.text)
                    Text(byLabel(ev.by, ev.inferred))
                      .fontSize(this.sz(10)).fontColor(this.th.muted)
                  }
                  .width('100%')
                }, (ev: BgEvent) => '' + ev.at + ev.kind)
              }
            }
          }
          .width('100%').alignItems(HorizontalAlign.Start)

          Divider().color(this.th.glassEdge)

          Row({ space: 10 }) {
            Column({ space: 2 }) {
              Text('系统后台保活').fontSize(this.sz(13)).fontColor(this.th.text).fontWeight(FontWeight.Medium)
              Text(this.keepOn ? ('运行中 · ' + this.keepMode) : '短时防冻结（长任务请激活后台）')
                .fontSize(this.sz(11)).fontColor(this.keepOn ? this.th.accent : this.th.muted).maxLines(1)
            }
            .alignItems(HorizontalAlign.Start).layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.keepOn })
              .selectedColor(this.th.accent).enabled(!this.keepBusy)
              .onChange((v: boolean) => {
                if (v === this.keepOn) {
                  return;
                }
                this.toggleKeep(v);
              })
          }
          .width('100%')

          Row({ space: 10 }) {
            Column({ space: 2 }) {
              Text('加强守护').fontSize(this.sz(13)).fontColor(this.th.text).fontWeight(FontWeight.Medium)
              Text(this.strongOn ? '运行中 · 15s 自检' : '掉线自拉起')
                .fontSize(this.sz(11)).fontColor(this.strongOn ? this.th.accent : this.th.muted).maxLines(1)
            }
            .alignItems(HorizontalAlign.Start).layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.strongOn })
              .selectedColor(this.th.accent)
              .onChange((v: boolean) => {
                if (v === this.strongOn) {
                  return;
                }
                this.toggleStrong(v);
              })
          }
          .width('100%')

          if (this.keepMsg.length > 0) {
            Text(this.keepMsg).fontSize(this.sz(11)).fontColor(this.th.muted).width('100%').maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }

          if (this.bgOnline && this.bgStatus.hotspotOn) {
            Text('热点保活 · 已保活 ' + this.bgStatus.hotspotOk + ' 次'
              + (this.bgStatus.hotspotPeer.length > 0 ? (' · ' + this.bgStatus.hotspotPeer) : '')
              + ' · ' + this.hotspotAgeText())
              .fontSize(this.sz(11)).fontColor(this.th.accent).width('100%')
          } else if (this.hotspotKeep && this.bgOnline) {
            Text('热点保活未运行，重激活后台后生效')
              .fontSize(this.sz(11)).fontColor(this.th.warn).width('100%')
          }

          // 折叠：整行可点，增大热区
          Row() {
            Text(this.bgExtraOpen ? '收起后台选项 ▴' : '更多后台选项 ▾')
              .fontSize(this.sz(12)).fontColor(this.th.muted)
            Blank()
          }
          .width('100%')
          .padding({ top: 8, bottom: 4 })
          .onClick(() => { this.bgExtraOpen = !this.bgExtraOpen; })

          if (this.bgExtraOpen) {
            Column({ space: 8 }) {
              Row({ space: 8 }) {
                Text('会话时长').fontSize(this.sz(11)).fontColor(this.th.muted).layoutWeight(1)
                // [SP-FIX-DURATION] 原来这里是个可输入框（秒，0=不限），但随包分发路径
                // 下 WorkerCore 固定传 0（不限时），输入任何非零值都会被静默忽略 —
                // 用户以为设了 30 分钟，实际无限跑。改成就绪状态展示，不再假装可配。
                Text(BackgroundHost.useBundled() ? '不限时（长时任务维持）' : '按输入时长')
                  .fontSize(this.sz(12)).fontColor(this.th.accent)
              }
              .width('100%')

              Row({ space: 18 }) {
                Text('查看后台日志')
                  .fontSize(this.sz(12)).fontColor(this.th.accent)
                  .onClick(() => { this.doBgLog(); })
                Text(this.bgHelpOpen ? '收起说明' : '运行说明')
                  .fontSize(this.sz(12)).fontColor(this.th.muted)
                  .onClick(() => { this.bgHelpOpen = !this.bgHelpOpen; })
                Blank()
              }
              .width('100%')

              if (this.bgStatus.message.length > 0) {
                Text(this.bgStatus.message).fontSize(this.sz(11)).fontColor(this.th.muted).width('100%')
                  .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              if (this.bgManifest.length > 0) {
                Text('模块 ' + this.bgManifest).fontSize(this.sz(11)).fontColor(this.th.muted).width('100%')
              }
              if (this.bgLog.length > 0) {
                this.Out(this.bgLog, this.th.muted)
              }
              if (this.bgHelpOpen) {
                Text('独立进程 entry_test 托管网关，每 2 秒写心跳；与上方系统保活相互独立。')
                  .fontSize(this.sz(11)).fontColor(this.th.muted).lineHeight(16).width('100%')
              }
            }
            .width('100%')
            .padding(10)
            .backgroundColor(this.th.glassCard2)
            .borderRadius(14)
            .border({ width: 1, color: this.th.glassEdge })
          }
        }
        .padding(16)
        .backgroundColor(this.th.glassCard)
        .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
        .borderRadius(22)
        .border({ width: 1, color: this.th.glassEdge })
        .shadow({ radius: 14, color: '#38000000', offsetX: 0, offsetY: 6 })
        .width('100%')

        // ---- 卡 3：网络与安全（含卓易通支持 & shell 二次确认） ----
        Column({ space: 10 }) {
          Row({ space: 10 }) {
            Column({ space: 2 }) {
              Text('局域网访问（卓易通需要）').fontSize(this.sz(13)).fontColor(this.th.text)
            }
            .alignItems(HorizontalAlign.Start).layoutWeight(1)
            // [SP-UI-LAN-HINT-RIGHT] 「需开热点」从标题下面的小字挪到开关左边，并放大：
            // 它是对开关状态的即时说明，放在开关旁边才看得懂；下面已经有开关，不需要再加横幅。
            if (this.listenAll) {
              Text('需开热点')
                .fontSize(this.sz(14))
                .fontWeight(FontWeight.Bold)
                .fontColor(this.th.accent)
                .maxLines(1)
            }
            Toggle({ type: ToggleType.Switch, isOn: this.listenAll })
              .selectedColor(this.th.accent)
              .onChange((v: boolean) => {
                if (v === this.listenAll) {
                  return;
                }
                this.listenAll = v;
                this.api.setListenAll(v);
                this.saveApi(this.effectiveApiOn());
                this.listenDirty = this.apiOn;
                this.log('监听地址已改为 ' + (v ? '0.0.0.0' : '127.0.0.1'));
              })
          }
          .width('100%')

          if (this.listenDirty && this.apiOn) {
            Row({ space: 8 }) {
              Text('监听已改，需重启网关（若已激活后台请重激活）')
                .fontSize(this.sz(11)).fontColor(this.th.accent).layoutWeight(1)
              Text('立即重启')
                .fontSize(this.sz(12)).fontWeight(FontWeight.Bold).fontColor(this.th.accent)
                .onClick(() => { this.restartApi(); })
            }
            .width('100%')
          }

          Row({ space: 10 }) {
            Text('热点保活').fontSize(this.sz(13)).fontColor(this.th.text).layoutWeight(1)
            // [SP-UI-HOTSPOT-HINT] 与「需开热点」同样的位置：开关左边、放大。
            // 保活实际跑在 worker 里，所以后台没托管时给「需激活后台」，已托管时给「已托管」。
            if (this.hotspotKeep) {
              Text(this.bgOnline ? '已托管' : '需激活后台')
                .fontSize(this.sz(14))
                .fontWeight(FontWeight.Bold)
                .fontColor(this.bgOnline ? this.th.muted : this.th.accent)
                .maxLines(1)
            }
            Toggle({ type: ToggleType.Switch, isOn: this.hotspotKeep })
              .selectedColor(this.th.accent)
              .onChange((v: boolean) => {
                if (v === this.hotspotKeep) {
                  return;
                }
                this.saveHotspot(v);
                this.toast(v ? '热点保活已开启' : '热点保活已关闭');
              })
          }
          .width('100%')

          Divider().color(this.th.glassEdge)

          // [SP-SHIZUKU-COMPAT] 卓易通里的 Shizuku 兼容模块：存根由星枢自带资源安装，
          // 结果文件授权与网关配置同存 starpivot 偏好；页面不再另起一套「伴星」界面。
          Row({ space: 10 }) {
            Column({ space: 2 }) {
              Text('Shizuku 兼容模块').fontSize(this.sz(13)).fontColor(this.th.text)
              Text('让卓易通内的 Android 应用按 Shizuku 接口调用星枢')
                .fontSize(this.sz(11)).fontColor(this.th.muted).maxLines(2)
            }
            .alignItems(HorizontalAlign.Start).layoutWeight(1)
            Button(this.stubBusy ? '处理中…' : '安装 / 更新')
              .height(34).constraintSize({ minWidth: 78 }).fontSize(this.sz(12)).fontWeight(FontWeight.Bold)
              .backgroundColor(this.th.glassCard2).fontColor(this.th.text).borderRadius(12)
              .border({ width: 1, color: this.th.glassEdge })
              .enabled(!this.stubBusy)
              .onClick(() => { this.installShizukuStub(); })
          }
          .width('100%')

          Row({ space: 8 }) {
            Text(this.stubResUri.length > 0 ? '执行结果将回写到已授权文件' : '还未授权执行结果文件')
              .fontSize(this.sz(11)).fontColor(this.stubResUri.length > 0 ? this.th.muted : this.th.accent)
              .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.stubResUri.length > 0 ? '更换 ›' : '去授权 ›')
              .fontSize(this.sz(11)).fontWeight(FontWeight.Bold).fontColor(this.th.accent)
              .padding({ left: 8, right: 2, top: 4, bottom: 4 })
              .onClick(() => { this.pickStubResult(); })
          }
          .width('100%')

          if (this.stubMsg.length > 0) {
            Text(this.stubMsg)
              .fontSize(this.sz(11)).fontColor(this.th.muted).width('100%').maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }

          Row({ space: 10 }) {
            Column({ space: 2 }) {
              Text('/v1/shell').fontSize(this.sz(13)).fontColor(this.th.text).fontFamily('monospace')
              Text('允许同机或已授权调用方执行 shell 命令')
                .fontSize(this.sz(11)).fontColor(this.shellOn ? this.th.warn : this.th.muted).maxLines(1)
            }
            .alignItems(HorizontalAlign.Start).layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.shellOn })
              .selectedColor(this.th.accent)
              .onChange((v: boolean) => {
                if (v === this.shellOn) {
                  return;
                }
                if (v) {
                  if (this.shellConfirming) {
                    return;
                  }
                  this.shellConfirming = true;
                  this.shellOn = true;
                  AlertDialog.show({
                    title: '开启 /v1/shell',
                    message: '开启后，已授权调用方可通过接口以 uid=2000(shell) 身份执行任意命令。确认开启吗？',
                    primaryButton: {
                      value: '取消',
                      fontColor: this.th.muted,
                      action: () => {
                        this.shellOn = false;
                        this.shellConfirming = false;
                      }
                    },
                    secondaryButton: {
                      value: '确认开启',
                      fontColor: this.th.warn,
                      action: () => {
                        this.shellConfirming = false;
                        this.shellOn = true;
                        this.api.setShell(true);
                        this.saveApi(this.effectiveApiOn());
                        this.log('shell 端点 已开启');
                      }
                    },
                    cancel: () => {
                      this.shellOn = false;
                      this.shellConfirming = false;
                    }
                  });
                } else {
                  this.shellConfirming = false;
                  this.shellOn = false;
                  this.api.setShell(false);
                  this.saveApi(this.effectiveApiOn());
                  this.log('shell 端点 已关闭');
                }
              })
          }
          .width('100%')

          // 解锁 PIN 默认折叠
          Row({ space: 8 }) {
            Text('解锁 PIN').fontSize(this.sz(13)).fontColor(this.th.text).layoutWeight(1)
            Text(this.pinSaved ? '已保存' : '未设置')
              .fontSize(this.sz(11)).fontColor(this.pinSaved ? this.th.accent : this.th.muted)
            Text(this.pinEditOpen ? '收起' : '编辑 ›')
              .fontSize(this.sz(11)).fontColor(this.th.accent)
          }
          .width('100%')
          .padding({ top: 4, bottom: 4 })
          .onClick(() => { this.pinEditOpen = !this.pinEditOpen; })

          if (this.pinEditOpen) {
            Row({ space: 8 }) {
              TextInput({ text: $$this.pinText, placeholder: '锁屏数字 PIN' })
                .type(InputType.NUMBER_PASSWORD).maxLength(12).height(36).fontSize(this.sz(12))
                .backgroundColor(this.th.glassCard2).fontColor(this.th.text).borderRadius(10).layoutWeight(1)
                .border({ width: 1, color: this.th.glassEdge })
              Button('保存')
                .height(36).constraintSize({ minWidth: 58 }).fontSize(this.sz(12)).fontWeight(FontWeight.Bold)
                .backgroundColor(this.th.accent).fontColor(this.th.onAccent).borderRadius(10)
                .onClick(() => { this.savePin(); })
              if (this.pinSaved) {
                Button('清除')
                  .height(36).constraintSize({ minWidth: 58 }).fontSize(this.sz(12))
                  .backgroundColor(this.th.delBg).fontColor(this.th.delTx).borderRadius(10)
                  .border({ width: 1, color: '#40FF9B9E' })
                  .onClick(() => {
                    this.pinText = '';
                    this.savePin();
                  })
              }
            }
            .width('100%')
          }

          Row() {
            Text(this.netExtraOpen ? '收起卓易通宿主机 IP ▴' : '卓易通宿主机 IP ▾')
              .fontSize(this.sz(12)).fontColor(this.th.muted)
            Blank()
          }
          .width('100%')
          .padding({ top: 8, bottom: 4 })
          .onClick(() => { this.netExtraOpen = !this.netExtraOpen; })

          if (this.netExtraOpen) {
            Column({ space: 5 }) {
              Text('个人热点：172.17.11.1（推荐，需开热点配合热点保活）').fontSize(this.sz(11)).fontColor(this.th.accent).width('100%')
              Text('Wi-Fi：172.17.1.1  ·  蜂窝：172.17.0.1（多半不通）').fontSize(this.sz(11)).fontColor(this.th.muted).width('100%')
            }
            .width('100%')
            .padding(10)
            .backgroundColor(this.th.glassCard2)
            .borderRadius(12)
            .border({ width: 1, color: this.th.glassEdge })
          }
        }
        .padding(16)
        .backgroundColor(this.th.glassCard)
        .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
        .borderRadius(22)
        .border({ width: 1, color: this.th.glassEdge })
        .shadow({ radius: 14, color: '#38000000', offsetX: 0, offsetY: 6 })
        .width('100%')

        if (this.diagOn && this.logs.length > 0) {
          Column({ space: 4 }) {
            ForEach(this.logs.slice(0, 6), (l: string, i: number) => {
              Text(l).fontSize(this.sz(11)).fontColor(this.th.muted).width('100%').maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }, (l: string, i: number) => i + '_' + l)
          }
          .alignItems(HorizontalAlign.Start)
          .padding(12)
          .backgroundColor(this.th.glassCard2)
          .borderRadius(16)
          .border({ width: 1, color: this.th.glassEdge })
          .width('100%')
        }
      }
      .padding({ left: 16, right: 16, top: 14, bottom: this.wide ? 24 : (84 + this.insBot) })
    }
    .align(Alignment.Top)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .onDidScroll(() => { this.syncNavScroll(this.hubScroller); })
    .onScrollStop(() => { this.syncNavScroll(this.hubScroller); })
    .onScrollEdge((edge: Edge) => {
      if (edge === Edge.Top) {
        this.navScrolled = false;
      }
    })
    .layoutWeight(1)
  }

  @Builder TermTab() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Text(this.termCwd)
          .fontSize(this.sz(12)).fontColor(this.th.accent).fontFamily('monospace')
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .backgroundColor(this.th.glassCard2).borderRadius(12)
          .border({ width: 1, color: this.th.glassEdge })
          .onClick(() => {
            this.copyText(this.termCwd, '路径已复制');
          })
        if (this.termOut.length > 0) {
          Text('复制')
            .fontSize(this.sz(11)).fontColor(this.th.accent)
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .backgroundColor(this.th.glassAccent).borderRadius(12)
            .onClick(() => {
              this.copyText(this.termOut, '输出已复制');
            })
          Text('清屏')
            .fontSize(this.sz(11)).fontColor(this.th.muted)
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .backgroundColor(this.th.glassCard2).borderRadius(12)
            .onClick(() => {
              this.termOut = '';
              this.termMsg = '';
            })
        }
      }
      .width('100%')

      Row({ space: 8 }) {
        TextInput({ text: $$this.termCmd, placeholder: '输入命令，回车执行' })
          .height(42).fontSize(this.sz(12)).fontFamily('monospace')
          .backgroundColor(this.th.glassCard2).fontColor(this.th.text).borderRadius(14)
          .border({ width: 1, color: this.th.glassEdge })
          .layoutWeight(1)
          .onSubmit(() => {
            this.runTerm();
          })
        Button(this.termBusy ? '…' : '执行')
          .height(42).constraintSize({ minWidth: 64 }).fontSize(this.sz(13)).fontWeight(FontWeight.Bold)
          .backgroundColor(this.termBusy ? this.th.glassCard2 : this.th.accent)
          .fontColor(this.termBusy ? this.th.muted : this.th.onAccent)
          .borderRadius(14)
          .enabled(!this.termBusy)
          .onClick(() => {
            this.runTerm();
          })
      }
      .width('100%')

      if (this.termBusy || this.termMsg.length > 0) {
        Text(this.termBusy ? '执行中…' : this.termMsg)
          .fontSize(this.sz(11)).fontColor(this.termBusy ? this.th.accent : this.th.muted).width('100%').maxLines(1)
      }

      Scroll(this.termScroller) {
        Text(this.termOut.length > 0 ? this.termOut : '$ 输入命令后回车')
          .fontSize(this.sz(12))
          .fontFamily('monospace')
          .fontColor(this.termOut.length > 0 ? this.th.text : this.th.muted)
          .width('100%')
          .textAlign(TextAlign.Start)
          .copyOption(CopyOptions.LocalDevice)
      }
      .align(Alignment.TopStart)
      .scrollBar(BarState.Off)
      .width('100%')
      .layoutWeight(1)
      .padding(14)
      .backgroundColor(this.th.glassCard)
      .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
      .borderRadius(20)
      .border({ width: 1, color: this.th.glassEdge })
      .edgeEffect(EdgeEffect.Spring)

      if (this.termOut.length === 0) {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.termHints, (h: string) => {
            Text(h)
              .fontSize(this.sz(11)).fontColor(this.th.muted).fontFamily('monospace')
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              .padding({ left: 9, right: 9, top: 6, bottom: 6 })
              .margin({ right: 6, bottom: 6 })
              .backgroundColor(this.th.glassCard2).borderRadius(10)
              .border({ width: 1, color: this.th.glassEdge })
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
                .fontSize(this.sz(11)).fontColor(this.th.muted).fontFamily('monospace')
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                .backgroundColor(this.th.glassCard2).borderRadius(10)
                .border({ width: 1, color: this.th.glassEdge })
                .onClick(() => {
                  this.termCmd = h;
                })
            }, (h: string, idx: number) => idx.toString() + h)
          }
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')
        .height(32)
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: (this.wide || this.kbH > 0) ? 12 : (74 + this.insBot) })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder AiGatewayAlert() {
    if (!this.effectiveApiOn()) {
      Row({ space: 8 }) {
        Row().width(8).height(8).borderRadius(4).backgroundColor(this.th.warn)
        Text('HTTP 网关未开启')
          .fontSize(this.sz(12)).fontWeight(FontWeight.Medium).fontColor(this.th.text).layoutWeight(1)
        Text('前往中枢开启 ›')
          .fontSize(this.sz(12)).fontWeight(FontWeight.Bold).fontColor(this.th.accent)
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 10, bottom: 10 })
      .backgroundColor(this.th.delBg)
      .borderRadius(16)
      .border({ width: 1, color: '#40FF9B9E' })
      .onClick(() => {
        this.switchTab(0);
      })
    }
  }

  /**
   * AI 入口大框。
   * locked=true：卡片置灰、脚注写「敬请期待」、点击只弹提示不进入详情。
   */
  @Builder AiTile(key: string, icon: Resource, tag: string, title: string, desc: string,
                  footText: string, tint: string, locked: boolean) {
    Column({ space: 14 }) {
      Row({ space: 12 }) {
        // [SP-FIX-TILE-OPACITY] 禁用态不再对整卡 .opacity() —— 那会连带
        // backgroundBlurStyle 走 SaveLayer 衰减，卡片底色变脏。只压图标 + 灰度。
        if (key !== 'gemini') {
          Image(icon)
            .width(62)
            .height(62)
            .objectFit(ImageFit.Contain)
            .shadow({ radius: 10, color: '#30000000', offsetX: 0, offsetY: 4 })
            .opacity(locked ? 0.45 : 1)
            .grayscale(locked ? 0.7 : 0)
        } else {
          Stack() {
            Row()
              .width(62)
              .height(62)
              .borderRadius(18)
              .backgroundColor(tint)
              .border({ width: 1, color: this.th.glassEdgeHi })
              .opacity(locked ? 0.45 : 1)
            Image(icon)
              .width(40)
              .height(40)
              .objectFit(ImageFit.Contain)
              .opacity(locked ? 0.45 : 1)
              .grayscale(locked ? 0.7 : 0)
          }
          .width(62)
          .height(62)
        }

        Blank()

        Text(tag)
          .fontSize(this.sz(11))
          .fontWeight(FontWeight.Bold)
          .fontColor(locked ? this.th.muted : this.th.accent)
          .padding({ left: 12, right: 12, top: 5, bottom: 5 })
          .borderRadius(14)
          .backgroundColor(locked ? this.th.glassCard2 : this.th.glassAccent)
          .border({ width: 1, color: this.th.glassEdgeHi })
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      Column({ space: 5 }) {
        Text(title)
          .fontSize(this.sz(21))
          .fontWeight(FontWeight.Bold)
          .fontColor(locked ? this.th.muted : this.th.text)
          .width('100%')
        Text(desc)
          .fontSize(this.sz(12))
          .fontColor(this.th.muted)
          .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      Row() {
        Text(footText)
          .fontSize(this.sz(12))
          .fontColor(locked ? this.th.muted : this.th.accent)
          .fontFamily('monospace')
          .layoutWeight(1)
        if (locked) {
          Text('敬请期待')
            .fontSize(this.sz(11))
            .fontWeight(FontWeight.Bold)
            .fontColor(this.th.muted)
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .borderRadius(11)
            .backgroundColor(this.th.glassCard2)
            .border({ width: 1, color: this.th.glassEdge })
        } else {
          Text('›')
            .fontSize(this.sz(16))
            .fontWeight(FontWeight.Bold)
            .fontColor(this.th.accent)
            .width(26)
            .height(26)
            .textAlign(TextAlign.Center)
            .borderRadius(13)
            .backgroundColor(this.th.glassAccent)
            .border({ width: 1, color: this.th.glassEdge })
        }
      }
      .width('100%')
      .padding({ top: 10 })
      .border({ width: { top: 1 }, color: '#18FFFFFF' })
    }
    .width('100%')
    .padding(20)
    .backgroundColor(this.th.glassCard)
    .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
    .borderRadius(26)
    .border({ width: 1.2, color: this.th.glassEdgeHi })
    .shadow({ radius: 14, color: '#38000000', offsetX: 0, offsetY: 6 })
    .alignItems(HorizontalAlign.Start)
    .onClick(() => {
      if (locked) {
        this.toast('该接入方式敬请期待');
        return;
      }
      this.aiDetail = key;
      this.resetNavScroll();
    })
  }

  @Builder AiCodeCard(title: string, tip: string, code: string) {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Text(title).fontSize(this.sz(14)).fontWeight(FontWeight.Bold).fontColor(this.th.text).layoutWeight(1)
        // [SP-UI-PROMPT-COLLAPSE] 提示词太长，默认只露 5 行；「展开/收起」在复制按钮左边，
        // 复制按钮始终复制**完整**内容，不受折叠影响。
        Text(this.aiCodeOpen ? '收起' : '展开')
          .fontSize(this.sz(12))
          .fontColor(this.th.muted)
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .borderRadius(12)
          .backgroundColor(this.th.glassCard2)
          .border({ width: 1, color: this.th.glassEdge })
          .onClick(() => {
            this.aiCodeOpen = !this.aiCodeOpen;
          })
        Text('复制')
          .fontSize(this.sz(12))
          .fontWeight(FontWeight.Bold)
          .fontColor(this.th.onAccent)
          .padding({ left: 12, right: 12, top: 5, bottom: 5 })
          .borderRadius(12)
          .backgroundColor(this.th.accent)
          .onClick(() => {
            this.copyText(code, tip);
          })
      }
      .width('100%')

      Text(code)
        .fontSize(this.sz(11))
        .fontColor(this.th.text)
        .fontFamily('monospace')
        .lineHeight(18)
        .width('100%')
        .maxLines(this.aiCodeOpen ? 9999 : 5)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .padding(14)
        .backgroundColor(this.th.glassCard2)
        .borderRadius(16)
        .border({ width: 1, color: this.th.glassEdge })
        .copyOption(CopyOptions.LocalDevice)
    }
    .width('100%')
    .padding(16)
    .backgroundColor(this.th.glassCard)
    .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
    .borderRadius(22)
    .border({ width: 1, color: this.th.glassEdge })
    .shadow({ radius: 14, color: '#38000000', offsetX: 0, offsetY: 6 })
    .alignItems(HorizontalAlign.Start)
  }

  /** 敬请期待卡片内的单个 AI 入口项（无内层 blur，纯平玻璃子块） */
  @Builder AiFutureItem(name: string, sub: string, icon: Resource, tint: string) {
    Row({ space: 10 }) {
      if (tint.length === 0) {
        Image(icon)
          .width(40)
          .height(40)
          // [SP-UI-ICON-FULL] 无 tint 的入口直接画满 40×40，并补圆角：
          // 小豆/Muse 的官方图标是整块方图（四角不透明），不加圆角会显得比别的方块硬。
          .borderRadius(12)
          .objectFit(ImageFit.Cover)
          .opacity(0.92)
      } else {
        Stack() {
          Row()
            .width(40)
            .height(40)
            .borderRadius(12)
            .backgroundColor(tint)
            .border({ width: 1, color: this.th.glassEdgeHi })
          Image(icon)
            .width(24)
            .height(24)
            .objectFit(ImageFit.Contain)
            .opacity(0.88)
        }
        .width(40)
        .height(40)
      }

      Column({ space: 2 }) {
        Text(name)
          .fontSize(this.sz(14))
          .fontWeight(FontWeight.Bold)
          .fontColor(this.th.text)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(sub)
          .fontSize(this.sz(11))
          .fontColor(this.th.muted)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .layoutWeight(1)
    .padding(10)
    .backgroundColor(this.th.glassCard2)
    .borderRadius(16)
    .border({ width: 1, color: this.th.glassEdge })
    .accessibilityText(name + '，敬请期待')
    .onClick(() => {
      this.toast(name + ' 接入敬请期待');
    })
  }

  /** 第二栏：其他 AI 应用（扣子 / Gemini / GPT / TODAY，敬请期待） */
  @Builder AiComingSoonCard() {
    Column({ space: 14 }) {
      Row({ space: 12 }) {
        Column({ space: 4 }) {
          Text('其他应用')
            .fontSize(this.sz(19))
            .fontWeight(FontWeight.Bold)
            .fontColor(this.th.text)
            .width('100%')
          Text('更多 AI 客户端接入适配中')
            .fontSize(this.sz(12))
            .fontColor(this.th.muted)
            .width('100%')
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Text('敬请期待')
          .fontSize(this.sz(11))
          .fontWeight(FontWeight.Bold)
          .fontColor(this.th.muted)
          .padding({ left: 12, right: 12, top: 5, bottom: 5 })
          .borderRadius(14)
          .backgroundColor(this.th.glassCard2)
          .border({ width: 1, color: this.th.glassEdgeHi })
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      Column({ space: 10 }) {
        Row({ space: 10 }) {
          this.AiFutureItem('扣子', 'Coze', $r('app.media.ai_coze'), '#384D53E8')
          this.AiFutureItem('Gemini', 'Google AI', $r('app.media.ai_gemini'), '#265AA8FF')
        }
        .width('100%')

        Row({ space: 10 }) {
          this.AiFutureItem('GPT', 'OpenAI', $r('app.media.ai_gpt'), '#3310A37F')
          this.AiFutureItem('TODAY', 'AI 助手', $r('app.media.ai_today'), '')
        }
        .width('100%')

        Row({ space: 10 }) {
          // [SP-UI-AI-ICONS] 新增两个待接入入口（用户点名要的）。
          // tint 传空串 = 走「无底色平铺」路径，图标才能画满 40×40（带 tint 时只画 24×24）。
          this.AiFutureItem('小豆', 'AI 伙伴', $r('app.media.ai_xiaodou'), '')
          this.AiFutureItem('Muse', 'AI 创作', $r('app.media.ai_muse'), '')
        }
        .width('100%')
      }
      .width('100%')
    }
    .width('100%')
    .padding(20)
    .backgroundColor(this.th.glassCard)
    .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
    .borderRadius(26)
    .border({ width: 1.2, color: this.th.glassEdgeHi })
    .shadow({ radius: 14, color: '#38000000', offsetX: 0, offsetY: 6 })
    .alignItems(HorizontalAlign.Start)
  }

  /** 第 3 栏「接入AI」：分为两栏（第一栏 DSH GO，第二栏其他应用敬请期待） */
  @Builder AiGuideTab() {
    if (this.aiDetail === '') {
      Scroll(this.aiListScroller) {
        Column({ space: 14 }) {
          this.AiGatewayAlert()

          if (this.wide) {
            Row({ space: 16 }) {
              Column() {
                this.AiTile('dshgo', $r('app.media.ai_dshgo'), 'PROMPT', '接入 DSH GO',
                  '提示词 · 含卓易通容器支持', 'HTTP · :' + this.guidePort(), '#264D6BFE', false)
              }
              .layoutWeight(1)

              Column() {
                this.AiComingSoonCard()
              }
              .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Top)
          } else {
            Column({ space: 14 }) {
              this.AiTile('dshgo', $r('app.media.ai_dshgo'), 'PROMPT', '接入 DSH GO',
                '提示词 · 含卓易通容器支持', 'HTTP · :' + this.guidePort(), '#264D6BFE', false)
              this.AiComingSoonCard()
            }
            .width('100%')
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 14, bottom: this.wide ? 24 : (84 + this.insBot) })
      }
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .onDidScroll(() => { this.syncNavScroll(this.aiListScroller); })
      .onScrollStop(() => { this.syncNavScroll(this.aiListScroller); })
      .onScrollEdge((edge: Edge) => {
        if (edge === Edge.Top) {
          this.navScrolled = false;
        }
      })
      .layoutWeight(1)
    } else {
      Scroll(this.aiDetailScroller) {
        Column({ space: 14 }) {
          Row({ space: 10 }) {
            Text('‹ 返回')
              .fontSize(this.sz(13))
              .fontWeight(FontWeight.Medium)
              .fontColor(this.th.accent)
              .padding({ left: 12, right: 12, top: 6, bottom: 6 })
              .borderRadius(16)
              .backgroundColor(this.th.glassCard2)
              .border({ width: 1, color: this.th.glassEdge })
              .onClick(() => {
                this.aiDetail = '';
                this.resetNavScroll();
              })

            Image(this.aiDetail === 'dshgo' ? $r('app.media.ai_dshgo') : $r('app.media.ai_gemini'))
              .width(24)
              .height(24)
              .objectFit(ImageFit.Contain)

            Text(this.aiDetail === 'dshgo' ? '接入 DSH GO' : '敬请期待')
              .fontSize(this.sz(17))
              .fontWeight(FontWeight.Bold)
              .fontColor(this.th.text)
              .layoutWeight(1)
              .maxLines(1)
          }
          .width('100%')

          this.AiGatewayAlert()

          if (this.aiDetail === 'dshgo') {
            this.AiCodeCard('DSH GO 提示词', 'DSH GO 提示词已复制', this.guideDshGoPrompt())

            // 卓易通容器接入（保留完整功能，内部直铺平面容器，不嵌套第二层 blur 与 shadow）
            Column({ space: 10 }) {
              Row({ space: 8 }) {
                Text('卓易通接入（容器宿主机 IP）')
                  .fontSize(this.sz(13)).fontWeight(FontWeight.Bold).fontColor(this.th.text).layoutWeight(1)
                Text(this.guideZytOpen ? '收起 ▴' : '展开 ▾')
                  .fontSize(this.sz(12)).fontColor(this.th.accent)
              }
              .width('100%')
              .padding({ top: 2, bottom: 2 })
              .onClick(() => {
                this.guideZytOpen = !this.guideZytOpen;
              })

              if (this.guideZytOpen) {
                Text('容器内 127.0.0.1 指向容器本身。请先在「中枢」打开「局域网访问（卓易通需要）」并开启个人热点，优先连宿主 IP 172.17.11.1（Wi-Fi 为 172.17.1.1）。')
                  .fontSize(this.sz(11)).fontColor(this.th.muted).lineHeight(17).width('100%')

                Row({ space: 8 }) {
                  Text('宿主机 IP 探测脚本')
                    .fontSize(this.sz(12)).fontWeight(FontWeight.Bold).fontColor(this.th.text).layoutWeight(1)
                  Text('复制')
                    .fontSize(this.sz(11)).fontWeight(FontWeight.Bold).fontColor(this.th.onAccent)
                    .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                    .borderRadius(10).backgroundColor(this.th.accent)
                    .onClick(() => {
                      this.copyText(this.guideProbeCode(), '探测脚本已复制');
                    })
                }
                .width('100%')

                Text(this.guideProbeCode())
                  .fontSize(this.sz(11)).fontColor(this.th.text).fontFamily('monospace')
                  .lineHeight(17).width('100%').padding(12)
                  .backgroundColor(this.th.glassCard2).borderRadius(14)
                  .border({ width: 1, color: this.th.glassEdge })
                  .copyOption(CopyOptions.LocalDevice)
              }
            }
            .width('100%')
            .padding(16)
            .backgroundColor(this.th.glassCard)
            .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
            .borderRadius(22)
            .border({ width: 1, color: this.th.glassEdge })
            .shadow({ radius: 14, color: '#38000000', offsetX: 0, offsetY: 6 })
          } else {
            // 其他接入方式目前均未开放：即使 aiDetail 被历史状态带进来，也只显示占位说明
            Column({ space: 10 }) {
              Text('敬请期待')
                .fontSize(this.sz(20)).fontWeight(FontWeight.Bold).fontColor(this.th.text).width('100%')
              Text('该接入方式尚未开放（扣子、Gemini、GPT、TODAY 等平台适配中，敬请期待）。')
                .fontSize(this.sz(12)).fontColor(this.th.muted).lineHeight(19).width('100%')
              Text('当前可用：返回上一页，进入「接入 DSH GO」，用 HTTP · :' + this.guidePort() + ' 的提示词操控本机。')
                .fontSize(this.sz(12)).fontColor(this.th.accent).lineHeight(19).width('100%')
            }
            .width('100%')
            .padding(18)
            .backgroundColor(this.th.glassCard)
            .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
            .borderRadius(22)
            .border({ width: 1, color: this.th.glassEdge })
            .shadow({ radius: 14, color: '#38000000', offsetX: 0, offsetY: 6 })
            .alignItems(HorizontalAlign.Start)
          }
        }
        .padding({ left: 16, right: 16, top: 14, bottom: this.wide ? 24 : (84 + this.insBot) })
        .alignItems(HorizontalAlign.Start)
      }
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .onDidScroll(() => { this.syncNavScroll(this.aiDetailScroller); })
      .onScrollStop(() => { this.syncNavScroll(this.aiDetailScroller); })
      .onScrollEdge((edge: Edge) => {
        if (edge === Edge.Top) {
          this.navScrolled = false;
        }
      })
      .layoutWeight(1)
    }
  }

  @Builder AboutRow(k: string, v: string) {
    Row() {
      Text(k).fontSize(this.sz(13)).fontColor(this.th.muted)
      Blank()
      Text(v).fontSize(this.sz(13)).fontColor(this.th.text).maxLines(2).textAlign(TextAlign.End).layoutWeight(1)
    }
    .width('100%')
  }

  // ══════════════ [SP-AUTH] 授权页 ══════════════

  /** 页头卡片：总开关 + 一句话说清「这一页是干什么的」 */
  @Builder AuthHeadCard() {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Text('调用授权')
          .fontSize(this.sz(17)).fontWeight(FontWeight.Bold).fontColor(this.th.text)
          .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.authOn })
          .selectedColor(this.th.accent)
          .onChange((on: boolean) => {
            this.toggleAuthAll(on);
          })
      }
      .width('100%')

      Text('令牌只能证明「对方知道口令」，证明不了「对方是谁」。这里按能力分组授权：'
        + '每个应用要单独申请它需要的那几项，你点了同意才放行；'
        + '危险能力（命令行、写文件、装卸应用、强停进程）即便授权过，每次调用仍要你点一次。')
        .fontSize(this.sz(11.5)).fontColor(this.th.muted).lineHeight(this.sz(18))

      Row({ space: 8 }) {
        Row().width(7).height(7).borderRadius(4)
          .backgroundColor(this.authOn ? this.th.okc : '#FF7A6B')
        Text(this.authOn ? '授权已开启 · 未获批准的应用一律调不动' : '授权已关闭 · 所有外部调用都会被拒绝')
          .fontSize(this.sz(11))
          .fontColor(this.authOn ? this.th.text : '#FF7A6B')
          .layoutWeight(1)
      }
      .width('100%')

      Text('身份识别的真实限度：本机回环下拿不到对端包名，判定依据是调用方自报的名字（请求头 '
        + 'X-StarPivot-Caller 或 User-Agent）。同一台机器上的另一个应用若冒用同名，'
        + '会继承它的授权 —— 这是 API 12 上讲不清的，不是本页能补上的。')
        .fontSize(this.sz(10.5)).fontColor(this.th.muted).lineHeight(this.sz(16))
        .padding(10).backgroundColor(this.th.glassCard2).borderRadius(12)
    }
    .width('100%')
    .padding(16)
    .backgroundColor(this.th.glassCard)
    .borderRadius(20)
    .border({ width: 1, color: this.th.glassEdge })
  }

  /** 待确认卡片：调用方想干什么 + 时长档位 + 允许/拒绝 */
  @Builder AuthAskCard() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Text('请求使用')
          .fontSize(this.sz(11)).fontColor(this.th.muted)
        Text(this.authAsk === null ? '—' : this.capLabelOf(this.authAsk.cap))
          .fontSize(this.sz(14)).fontWeight(FontWeight.Bold)
          .fontColor(this.riskColor(this.authAsk === null ? 2 : this.capRiskOf(this.authAsk.cap)))
        Text(this.authAsk !== null && this.authAsk.cap === 'shell' ? '每次都要批准' : '')
          .fontSize(this.sz(10)).fontColor('#FF7A6B')
          .padding({ left: 8, right: 8, top: 2, bottom: 2 })
          .backgroundColor('#33FF7A6B').borderRadius(8)
      }
      .width('100%')

      Text(this.authAsk === null ? '' : this.authAsk.callerName)
        .fontSize(this.sz(12)).fontColor(this.th.text).maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      if (this.authAsk !== null && this.authAsk.bodyHint.length > 0) {
        Text(this.authAsk.method + ' ' + this.authAsk.path + '\n' + this.authAsk.bodyHint)
          .fontSize(this.sz(10.5)).fontFamily('monospace').fontColor(this.th.muted)
          .padding(9).backgroundColor(this.th.glassCard2).borderRadius(10)
          .width('100%').maxLines(4).textOverflow({ overflow: TextOverflow.Ellipsis })
      } else if (this.authAsk !== null) {
        Text(this.authAsk.method + ' ' + this.authAsk.path)
          .fontSize(this.sz(10.5)).fontFamily('monospace').fontColor(this.th.muted)
          .width('100%')
      }

      Text('授权时长')
        .fontSize(this.sz(10.5)).fontColor(this.th.muted)
        .width('100%')

      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(TTL_OPTIONS, (opt: TtlOption, idx: number) => {
          Text(opt.label)
            .fontSize(this.sz(11))
            .fontColor(this.authTtlIdx === idx ? this.th.onAccent : this.th.text)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .margin({ right: 8, bottom: 8 })
            .backgroundColor(this.authTtlIdx === idx ? this.th.accent : this.th.glassCard2)
            .borderRadius(14)
            .border({ width: 1, color: this.th.glassEdge })
            .onClick(() => {
              this.authTtlIdx = idx;
            })
        })
      }
      .width('100%')

      Row({ space: 10 }) {
        Button('拒绝')
          .height(40).layoutWeight(1)
          .fontSize(this.sz(13)).fontColor(this.th.text)
          .backgroundColor(this.th.glassCard2)
          .border({ width: 1, color: this.th.glassEdge })
          .borderRadius(14)
          .onClick(() => {
            this.denyAuth();
          })
        Button('允许此应用')
          .height(40).layoutWeight(1)
          .fontSize(this.sz(13)).fontWeight(FontWeight.Bold)
          .fontColor(this.th.onAccent)
          .backgroundColor(this.th.accent)
          .borderRadius(14)
          .onClick(() => {
            this.approveAuth();
          })
      }
      .width('100%')

      Text('批准的是这个应用：它的全部能力都会放行，有效期按上面选的来。不点则这条请求超时作废，作废即拒绝，调用方只能重试。')
        .fontSize(this.sz(10)).fontColor(this.th.muted)
        .width('100%')
    }
    .width('100%')
    .padding(16)
    .backgroundColor(this.th.glassCard)
    .borderRadius(20)
    .border({ width: 1, color: this.riskColor(this.authAsk === null ? 0 : this.capRiskOf(this.authAsk.cap)) })
    .shadow({ radius: 16, color: '#40000000', offsetX: 0, offsetY: 6 })
  }

  /** 已授权列表的一行 */
  @Builder GrantRow(g: Grant) {
    Row({ space: 10 }) {
      Column({ space: 3 }) {
        Row({ space: 6 }) {
          Text(g.callerName)
            .fontSize(this.sz(12)).fontColor(this.th.text)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Text(this.capLabelOf(g.cap))
            .fontSize(this.sz(10))
            .fontColor(this.riskColor(this.capRiskOf(g.cap)))
            .padding({ left: 7, right: 7, top: 2, bottom: 2 })
            .backgroundColor(this.th.glassCard2).borderRadius(8)
        }
        .width('100%')
        Text(g.ttlLabel + ' · ' + this.fmtLeft(g.expireAt))
          .fontSize(this.sz(10)).fontColor(this.th.muted)
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Text('撤销')
        .fontSize(this.sz(11)).fontColor('#FF8F80')
        .padding({ left: 12, right: 12, top: 6, bottom: 6 })
        .backgroundColor(this.th.glassCard2).borderRadius(12)
        .onClick(() => {
          this.revokeOne(g);
        })
    }
    .width('100%')
    .padding({ top: 9, bottom: 9 })
  }

  /** 主页面 */
  /**
   * [SP-FIX-AUTH-GLOBAL] 全局授权浮层。
   *
   * 为什么不能只在授权页弹：授权是「外部应用正在等这个人点头」，
   * 而用户此刻可能停在屏幕页、进程页、终端页 —— 任何位置。
   * 要求他先摸到第 4 个 Tab 才可能看见请求，等于把授权做成了
   * 「只有已经知道的人才能发现」，这不是授权，是碰运气。
   *
   * 浮层盖在 Shell 之上（build 里最后一个孩子），与当前 Tab 无关。
   * 授权页自己那份卡片保留：那里是「集中管理」的入口，能看历史与撤销，
   * 而这里只解决「此刻必须让用户知道」。
   */
  @Builder AuthGlobalOverlay() {
    Stack() {
      // 遮罩：故意不响应点击 —— 误触关掉就等于替用户拒了一次，
      // 而调用方那边只会看到莫名其妙超时。
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#B3000000')

      Column({ space: 0 }) {
        // 倒计时：请求 60 秒就作废，不告诉用户的话他慢慢选完会扑空
        if (this.authAsk !== null) {
          Row({ space: 8 }) {
            Row().width(6).height(6).borderRadius(3)
              .backgroundColor(this.riskColor(this.capRiskOf(this.authAsk.cap)))
            Text('外部调用正在等待你的批准')
              .fontSize(this.sz(11)).fontColor(this.th.muted).layoutWeight(1)
            Text(this.fmtLeft(this.authAsk.expireAt) + ' 后失效')
              .fontSize(this.sz(10.5)).fontColor('#FFB86B')
          }
          .width('100%')
          .padding({ left: 4, right: 4, bottom: 8 })
        }

        this.AuthAskCard()
      }
      .width('92%')
      .constraintSize({ maxWidth: 430 })
    }
    .width('100%')
    .height('100%')
    .zIndex(90)
  }

  /**
   * [SP-SHIZUKU-RELAY] 存根请求执行命令的全局确认浮层。
   *
   * starpivot://exec 来自 exported EntryAbility，任何应用都能发 —— 所以绝不能
   * 收到就执行。这里与外部调用授权一个标准：把命令原样摆给用户看，点「允许并执行」
   * 才走 Gateway（uid 2000），否则回写一条拒绝结果；不点不执行。
   */
  @Builder StubRelayOverlay() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#B3000000')

      Column({ space: 12 }) {
        Row({ space: 8 }) {
          Row().width(6).height(6).borderRadius(3)
            .backgroundColor(this.th.accent)
          Text('Shizuku 兼容模块请求执行命令')
            .fontSize(this.sz(11)).fontColor(this.th.muted).layoutWeight(1)
          Text('每次确认')
            .fontSize(this.sz(10)).fontColor('#FF7A6B')
            .padding({ left: 8, right: 8, top: 2, bottom: 2 })
            .backgroundColor('#33FF7A6B').borderRadius(8)
        }
        .width('100%')

        Text('卓易通里的兼容模块请求经星枢本机通道、以 uid=2000(shell) 执行下面的命令（受 /v1/shell 开关约束）。确认后才会执行，结果写入你授权的结果文件。')
          .fontSize(this.sz(12)).fontColor(this.th.text).width('100%')

        if (this.stubAskMeta.length > 0) {
          Text(this.stubAskMeta)
            .fontSize(this.sz(10.5)).fontColor(this.th.muted).width('100%')
        }

        Scroll() {
          Text(this.stubAskCmd.length > 0 ? this.stubAskCmd : '（空命令）')
            .fontSize(this.sz(11.5)).fontFamily('monospace').fontColor(this.th.text)
            .width('100%')
        }
        .width('100%')
        .constraintSize({ maxHeight: 180 })
        .padding(12)
        .backgroundColor(this.th.glassCard2)
        .borderRadius(12)
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring)

        Row({ space: 10 }) {
          Button(this.stubAskBusy ? '处理中…' : '拒绝')
            .height(40).layoutWeight(1)
            .fontSize(this.sz(13)).fontColor(this.th.text)
            .backgroundColor(this.th.glassCard2)
            .border({ width: 1, color: this.th.glassEdge })
            .borderRadius(14)
            .enabled(!this.stubAskBusy)
            .onClick(() => {
              this.answerStubRelay(false);
            })
          Button('允许并执行')
            .height(40).layoutWeight(1)
            .fontSize(this.sz(13)).fontWeight(FontWeight.Bold)
            .fontColor(this.th.onAccent)
            .backgroundColor(this.th.accent)
            .borderRadius(14)
            .enabled(!this.stubAskBusy)
            .onClick(() => {
              this.answerStubRelay(true);
            })
        }
        .width('100%')
      }
      .width('92%')
      .constraintSize({ maxWidth: 430 })
      .padding(16)
      .backgroundColor(this.th.glassCard)
      .borderRadius(20)
      .border({ width: 1, color: this.th.accent })
      .shadow({ radius: 16, color: '#40000000', offsetX: 0, offsetY: 6 })
    }
    .width('100%')
    .height('100%')
    .zIndex(91)
  }

  @Builder AuthTab() {
    Scroll(this.authScroller) {
      Column({ space: 14 }) {
        this.AuthHeadCard()

        if (this.authAsk !== null) {
          this.AuthAskCard()
        } else if (this.authPending.length > 0) {
          Text('有 ' + String(this.authPending.length) + ' 条待确认请求')
            .fontSize(this.sz(11)).fontColor(this.th.accent).width('100%')
        }

        if (this.authMsg.length > 0) {
          Text(this.authMsg)
            .fontSize(this.sz(11)).fontColor(this.th.muted)
            .padding(11).width('100%')
            .backgroundColor(this.th.glassCard2).borderRadius(12)
        }

        // 已生效授权
        Column({ space: 6 }) {
          Row({ space: 8 }) {
            Text('已生效授权')
              .fontSize(this.sz(13)).fontWeight(FontWeight.Bold).fontColor(this.th.text)
              .layoutWeight(1)
            if (this.authGrants.length > 0) {
              Text('全部撤销')
                .fontSize(this.sz(11)).fontColor('#FF8F80')
                .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                .backgroundColor(this.th.glassCard2).borderRadius(12)
                .onClick(() => {
                  this.revokeEverything();
                })
            }
          }
          .width('100%')

          if (this.authGrants.length === 0) {
            Text('还没有任何应用获得授权。等应用来调接口时，这里会出现待确认请求。')
              .fontSize(this.sz(11)).fontColor(this.th.muted)
              .padding({ top: 4, bottom: 4 }).width('100%')
          } else {
            ForEach(this.authGrants, (g: Grant) => {
              this.GrantRow(g)
              Divider().color(this.th.glassEdge).strokeWidth(1).opacity(0.6)
            }, (g: Grant) => g.caller + '|' + g.cap)
          }
        }
        .width('100%')
        .padding(16)
        .backgroundColor(this.th.glassCard)
        .borderRadius(20)
        .border({ width: 1, color: this.th.glassEdge })

        // 能力分组说明
        Column({ space: 4 }) {
          Text('能力分组（授权的最小单位）')
            .fontSize(this.sz(13)).fontWeight(FontWeight.Bold).fontColor(this.th.text)
            .width('100%')
          ForEach(this.authCaps, (m: CapMeta) => {
            Row({ space: 8 }) {
              Column({ space: 2 }) {
                Row({ space: 6 }) {
                  Text(m.label)
                    .fontSize(this.sz(11.5)).fontColor(this.th.text)
                  if (m.confirmEach) {
                    Text('每次确认')
                      .fontSize(this.sz(9)).fontColor('#FF7A6B')
                      .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                      .backgroundColor('#33FF7A6B').borderRadius(6)
                  }
                }
                Text(m.desc).fontSize(this.sz(10)).fontColor(this.th.muted)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Row().width(6).height(6).borderRadius(3)
                .backgroundColor(this.riskColor(m.risk))
            }
            .width('100%')
            .padding({ top: 6, bottom: 6 })
          }, (m: CapMeta) => m.id)
        }
        .width('100%')
        .padding(16)
        .backgroundColor(this.th.glassCard)
        .borderRadius(20)
        .border({ width: 1, color: this.th.glassEdge })

        // 审计流水
        Column({ space: 6 }) {
          Row({ space: 8 }) {
            Text('审计流水（最近 200 条）')
              .fontSize(this.sz(13)).fontWeight(FontWeight.Bold).fontColor(this.th.text)
              .layoutWeight(1)
            Text(this.authShowAudit ? '收起' : '展开')
              .fontSize(this.sz(11)).fontColor(this.th.accent)
              .padding({ left: 12, right: 12, top: 6, bottom: 6 })
              .backgroundColor(this.th.glassCard2).borderRadius(12)
              .onClick(() => {
                this.authShowAudit = !this.authShowAudit;
              })
          }
          .width('100%')

          if (this.authShowAudit) {
            if (this.authAudit.length === 0) {
              Text('暂无记录').fontSize(this.sz(11)).fontColor(this.th.muted).width('100%')
            } else {
              ForEach(this.authAudit.slice().reverse(), (a: AuditItem) => {
                Row({ space: 8 }) {
                  Text(this.fmtTime(a.at))
                    .fontSize(this.sz(9.5)).fontFamily('monospace').fontColor(this.th.muted)
                  Text(this.auditResultLabel(a.result))
                    .fontSize(this.sz(9.5))
                    .fontColor(a.result === 'allow' ? this.th.okc
                      : (a.result === 'deny' ? '#FF8F80' : this.th.muted))
                  Text(a.callerName + ' · ' + this.capLabelOf(a.cap))
                    .fontSize(this.sz(9.5)).fontColor(this.th.muted)
                    .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                }
                .width('100%')
                .padding({ top: 4, bottom: 4 })
              }, (a: AuditItem) => String(a.at) + a.callerName + a.path + a.result)
            }
          }
        }
        .width('100%')
        .padding(16)
        .backgroundColor(this.th.glassCard)
        .borderRadius(20)
        .border({ width: 1, color: this.th.glassEdge })

        Blank().height(24)
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 8, bottom: 24 })
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
  }

  @Builder AboutTab() {
    Scroll(this.aboutScroller) {
      Column({ space: 14 }) {
        Row({ space: 14 }) {
          Image($r('app.media.appicon_pivot'))
            .width(46)
            .height(46)
            .borderRadius(12)
          Column({ space: 4 }) {
            Row({ space: 8 }) {
              Text('星枢').fontSize(this.sz(20)).fontWeight(FontWeight.Bold).fontColor(this.th.accent)
              Text('StarPivot').fontSize(this.sz(12)).fontColor(this.th.muted)
            }
            .alignItems(VerticalAlign.Bottom)
            Text('v' + (this.appVer.length > 0 ? this.appVer : '1.2.7.33') + ' · com.starpivot.xs')
              .fontSize(this.sz(11)).fontColor(this.th.muted)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
        }
        .width('100%')
        .padding(18)
        .backgroundColor(this.th.glassCard)
        .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
        .borderRadius(22)
        .border({ width: 1, color: this.th.glassEdge })
        .shadow({ radius: 14, color: '#38000000', offsetX: 0, offsetY: 6 })

        Column({ space: 14 }) {
          this.AboutRow('上游项目', 'StarPivot（MIT 开源）')
          this.AboutRow('许可证', 'MIT')
          Row() {
            Text('QQ 交流群').fontSize(this.sz(13)).fontColor(this.th.muted)
            Blank()
            Text('1136691578（点击复制）')
              .fontSize(this.sz(13))
              .fontColor(this.th.accent)
              .maxLines(1)
              .textAlign(TextAlign.End)
          }
          .width('100%')
          .onClick(() => {
            this.copyText('1136691578', 'QQ 交流群号已复制');
          })
        }
        .width('100%')
        .padding(18)
        .backgroundColor(this.th.glassCard)
        .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
        .borderRadius(22)
        .border({ width: 1, color: this.th.glassEdge })
        .shadow({ radius: 14, color: '#38000000', offsetX: 0, offsetY: 6 })

        Column({ space: 6 }) {
          // [SP-UI-ABOUT-FLAT] 关于页这一段不再折叠：内容只有一句，多一次点击没有意义。
          Text('权限边界')
            .fontSize(this.sz(12)).fontColor(this.th.muted)
            .padding({ top: 4, bottom: 4 })
          Text('能力边界与 uid 2000(shell) 一致，不绕过系统权限模型，仅在已授权设备上使用。')
            .fontSize(this.sz(11)).fontColor(this.th.muted).width('100%').lineHeight(17)
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
        .padding({ left: 6, right: 6 })

        // [SP-DISCLAIMER] 免责声明：常显，不折叠。
        // 折叠等于把「你可能承担什么」藏起来，而这套工具的破坏力（写文件、装应用、
        // 强停进程、任意 shell）恰恰最需要用户事先知道。
        Column({ space: 8 }) {
          Row({ space: 8 }) {
            Text('免责声明')
              .fontSize(this.sz(13)).fontWeight(FontWeight.Bold).fontColor('#FF8F80')
              .layoutWeight(1)
            Text('必读')
              .fontSize(this.sz(9)).fontColor('#FF8F80')
              .padding({ left: 7, right: 7, top: 2, bottom: 2 })
              .backgroundColor('#2AFF8F80').borderRadius(6)
          }
          .width('100%')

          ForEach(DISCLAIMER_ITEMS, (it: DisclaimerItem) => {
            Column({ space: 3 }) {
              Text(it.title)
                .fontSize(this.sz(11.5)).fontWeight(FontWeight.Medium).fontColor(this.th.text)
                .width('100%')
              Text(it.body)
                .fontSize(this.sz(10.5)).fontColor(this.th.muted).lineHeight(this.sz(17))
                .width('100%')
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
          }, (it: DisclaimerItem) => it.title)

          Divider().color(this.th.glassEdge).strokeWidth(1).opacity(0.5)

          Text('继续使用本应用，即表示你已阅读并接受以上全部条款。若不同意，请立即卸载并删除本应用及其产生的所有数据。')
            .fontSize(this.sz(10.5)).fontColor(this.th.text).lineHeight(this.sz(17))
            .width('100%')
            .padding(11)
            .backgroundColor('#1AFF8F80')
            .borderRadius(12)
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
        .padding(16)
        .backgroundColor(this.th.glassCard)
        .borderRadius(20)
        .border({ width: 1, color: '#4DFF8F80' })
      }
      .padding({ left: 16, right: 16, top: 16, bottom: this.wide ? 24 : (84 + this.insBot) })
    }
    .align(Alignment.Top)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .onDidScroll(() => { this.syncNavScroll(this.aboutScroller); })
    .onScrollStop(() => { this.syncNavScroll(this.aboutScroller); })
    .onScrollEdge((edge: Edge) => {
      if (edge === Edge.Top) {
        this.navScrolled = false;
      }
    })
    .layoutWeight(1)
  }

  @Builder SettingsPanel() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.th.bgDeep)
      Column()
        .width(340)
        .height(340)
        .position({ x: '-15%', y: '-6%' })
        .radialGradient({ center: [170, 170], radius: 170, colors: [[this.th.glassGlow, 0.0], [this.th.glassGlowZero, 1.0]] })
        .hitTestBehavior(HitTestMode.None)

      Column() {
        Row({ space: 12 }) {
          Text('设置').fontSize(this.sz(19)).fontWeight(FontWeight.Bold).fontColor(this.th.text)
          Blank()
          Text('完成').fontSize(this.sz(14)).fontWeight(FontWeight.Bold).fontColor(this.th.accent)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .borderRadius(14)
            .backgroundColor(this.th.glassAccent)
            .border({ width: 1, color: this.th.glassEdge })
            .onClick(() => {
              this.showSettings = false;
            })
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 16, bottom: 10 })

        Scroll() {
          Column({ space: 14 }) {
            Row({ space: 8 }) {
              this.ModeChip('自动', 'auto')
              this.ModeChip('仅电脑', 'pc')
              this.ModeChip('仅本机', 'local')
            }
            .width('100%')

            Column({ space: 10 }) {
              Text('端口').fontSize(this.sz(12)).fontColor(this.th.muted).width('100%')

              Row({ space: 8 }) {
                Text('网关').fontSize(this.sz(12)).fontColor(this.th.text).width(44)
                TextInput({ text: $$this.editApiPort })
                  .type(InputType.Number).width(88).height(34).fontSize(this.sz(12))
                  .backgroundColor(this.th.glassCard2).fontColor(this.th.text).borderRadius(10)
                  .border({ width: 1, color: this.th.glassEdge })
                Text((this.listenAll ? '0.0.0.0:' : '127.0.0.1:') + this.editApiPort)
                  .fontSize(this.sz(11)).fontColor(this.th.muted).layoutWeight(1).maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .width('100%')

              Row({ space: 8 }) {
                Text('hdcd').fontSize(this.sz(12)).fontColor(this.th.text).width(44)
                TextInput({ text: $$this.editHdcManual, placeholder: '0 = 自动' })
                  .type(InputType.Number).width(88).height(34).fontSize(this.sz(12))
                  .backgroundColor(this.th.glassCard2).fontColor(this.th.text).borderRadius(10)
                  .border({ width: 1, color: this.th.glassEdge })
                Text('0 = 自动扫描')
                  .fontSize(this.sz(11)).fontColor(this.th.muted).layoutWeight(1).maxLines(1)
              }
              .width('100%')

              Button((this.linkBusy || this.apiBusy) ? '应用中…' : '应用端口')
                .width('100%').height(36).fontSize(this.sz(12)).fontWeight(FontWeight.Bold)
                .backgroundColor(this.th.accent).fontColor(this.th.onAccent).borderRadius(12)
                .enabled(!(this.linkBusy || this.apiBusy))
                .onClick(() => {
                  this.applyPorts();
                })
            }
            .width('100%')
            .padding(16)
            .backgroundColor(this.th.glassCard)
            .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
            .borderRadius(22)
            .border({ width: 1, color: this.th.glassEdge })

            Column({ space: 14 }) {
              Row({ space: 12 }) {
                Text('背景').fontSize(this.sz(12)).fontColor(this.th.muted).width(44)
                Row({ space: 10 }) {
                  ForEach(BG_PRESETS, (p: BgPreset, i: number) => {
                    Row()
                      .height(28).layoutWeight(1).borderRadius(9)
                      .backgroundColor(p.bg)
                      .border({ width: this.bgIdx === i ? 2 : 1, color: this.bgIdx === i ? this.th.accent : this.th.glassEdge })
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
                Text('高亮').fontSize(this.sz(12)).fontColor(this.th.muted).width(44)
                Row({ space: 10 }) {
                  ForEach(ACC_PRESETS, (p: AccPreset, i: number) => {
                    Row()
                      .height(28).layoutWeight(1).borderRadius(9)
                      .backgroundColor(p.color)
                      .border({ width: this.accIdx === i ? 2 : 1, color: this.accIdx === i ? this.th.text : this.th.glassEdge })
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
                Text('字号').fontSize(this.sz(12)).fontColor(this.th.muted).width(44)
                Row({ space: 8 }) {
                  this.FontChip('小', 0)
                  this.FontChip('标准', 1)
                  this.FontChip('大', 2)
                }
                .layoutWeight(1)
              }
              .width('100%')

              Row({ space: 12 }) {
                Text('详情').fontSize(this.sz(12)).fontColor(this.th.muted).width(44)
                Blank()
                Toggle({ type: ToggleType.Switch, isOn: this.diagOn })
                  .selectedColor(this.th.accent)
                  .switchPointColor(this.th.onAccent)
                  .onChange((v: boolean) => {
                    this.diagOn = v;
                    this.saveUiCfg();
                  })
              }
              .width('100%')

              Row({ space: 12 }) {
                Text('动画').fontSize(this.sz(12)).fontColor(this.th.muted).width(44)
                Blank()
                Toggle({ type: ToggleType.Switch, isOn: this.animOn })
                  .selectedColor(this.th.accent)
                  .switchPointColor(this.th.onAccent)
                  .onChange((v: boolean) => {
                    this.animOn = v;
                    this.saveUiCfg();
                  })
              }
              .width('100%')
            }
            .width('100%')
            .padding(16)
            .backgroundColor(this.th.glassCard)
            .backgroundBlurStyle(BlurStyle.Thin, { colorMode: ThemeColorMode.DARK, adaptiveColor: AdaptiveColor.DEFAULT })
            .borderRadius(22)
            .border({ width: 1, color: this.th.glassEdge })

            Button('关闭星枢')
              .width('100%').height(44).fontSize(this.sz(14)).fontWeight(FontWeight.Bold)
              .backgroundColor(this.th.delBg).fontColor(this.th.delTx).borderRadius(16)
              .border({ width: 1, color: '#40FF9B9E' })
              .onClick(() => {
                this.confirmShutdown();
              })

            if (this.diagOn && this.winDbg.length > 0) {
              Text('窗口 ' + this.winDbg)
                .fontSize(this.sz(11)).fontColor(this.th.muted).width('100%').lineHeight(15)
            }

            Row().height(16)
          }
          .padding({ left: 16, right: 16, top: 8, bottom: 24 })
        }
        .scrollBar(BarState.Off)
        .layoutWeight(1)
      }
      .width('100%')
      .height('100%')
      .padding({ top: this.insTop, bottom: this.insBot })
    }
    .width('100%')
    .height('100%')
    .transition(TransitionEffect.move(TransitionEdge.BOTTOM)
      .animation({ duration: this.animOn ? 260 : 1, curve: Curve.EaseOut })
      .combine(TransitionEffect.OPACITY.animation({ duration: this.animOn ? 200 : 1 })))
  }

  @Builder TabBar() {
    Row() {
      Row({ space: 4 }) {
        this.TabItem(0, '中枢')
        this.TabItem(1, '终端')
        this.TabItem(2, '接入AI')
        this.TabItem(3, '关于')
        this.TabItem(4, '授权')
      }
      .width('100%')
      .height(50)
      .padding({ left: 6, right: 6 })
      .backgroundColor(this.th.glassBar)
      .backdropBlur(26)
      .borderRadius(25)
      .border({ width: 1, color: this.th.glassEdgeHi })
      .shadow({ radius: 18, color: '#48000000', offsetX: 0, offsetY: 6 })
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 6, bottom: 8 + this.insBot })
    .zIndex(2)
  }

  /** 页面骨架：直接响应 @State th 变化，底栏用 Stack 真正悬浮在滚动正文之上 */
  @Builder Shell() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.th.bgDeep)
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END])

      Column()
        .width(340)
        .height(340)
        .position({ x: '-15%', y: '-6%' })
        .radialGradient({ center: [170, 170], radius: 170, colors: [[this.th.glassGlow, 0.0], [this.th.glassGlowZero, 1.0]] })
        .hitTestBehavior(HitTestMode.None)

      Column()
        .width(360)
        .height(360)
        .position({ x: '35%', y: '48%' })
        .radialGradient({ center: [180, 180], radius: 180, colors: [[this.th.glassGlowSub, 0.0], ['#005AA8FF', 1.0]] })
        .hitTestBehavior(HitTestMode.None)

      if (this.wide) {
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
        Stack({ alignContent: Alignment.Bottom }) {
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
          .width('100%')
          .height('100%')
          .padding({ top: this.insTop })

          if (this.kbH === 0) {
            this.TabBar()
          }
        }
        .width('100%')
        .height('100%')
      }
    }
    .width('100%')
    .height('100%')
  }

  build() {
    Stack() {
      this.Shell()

      if (this.showSettings) {
        this.SettingsPanel()
      }

      // [SP-FIX-AUTH-GLOBAL] 有待批请求就全局盖一层，不管现在停在哪个 Tab。
      // 授权页自己那份卡片仍然保留（在 Tab 4 里），那里能看历史、撤销已有授权；
      // 这里只保证「请求来了，人一定看得见」。
      if (this.authAsk !== null) {
        this.AuthGlobalOverlay()
      }

      if (this.stubAskRaw.length > 0) {
        this.StubRelayOverlay()
      }
    }
    .width('100%')
    .height('100%')
    .onAreaChange((oldArea: Area, newArea: Area) => {
      const w: number = Number(newArea.width);
      if (w > 0) {
        // [SP-FIX-BREAKPOINT-HYSTERESIS] 加滞回区间，避免折叠屏展开 / 自由多窗拖到边界时
        // 三列↔两列↔单列反复闪跳。开启阈值高于关闭阈值 40vp。
        const nw: boolean = this.wide ? (w >= 580) : (w >= 620);
        if (nw !== this.wide) {
          this.wide = nw;
          // [SP-FIX-WIDE-RESET] 切档会重建 Shell 里的 Scroll，新 Scroll 在顶部
          // 但不会派发 onDidScroll，顶栏会卡在胶囊态。旋转屏幕必现。
          this.resetNavScroll();
        }
      }
    })
  }
}
