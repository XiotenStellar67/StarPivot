import { common, bundleManager, abilityAccessCtrl, Permissions } from '@kit.AbilityKit';
import { KeepAlive, KeepResult } from '../common/KeepAlive';
import { preferences } from '@kit.ArkData';
import { pasteboard, BusinessError } from '@kit.BasicServicesKit';
import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { ApiServer } from '../common/ApiServer';
import { ApiConfig, API_CONFIG_FILE, writeTextAtomic } from '../common/BackgroundSpec';
import { ExecResult, ProcessItem } from '../common/Broker';
import { Gateway } from '../common/Gateway';
import { LocalHdc } from '../common/LocalHdc';
import { BackgroundHost } from '../common/BackgroundHost';
import { BackgroundStatus } from '../common/BackgroundSpec';
import { InstallProgress, WorkerManifest } from '../common/WorkerInstaller';
import { display, window } from '@kit.ArkUI';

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

/** 一级导航：0 概览 / 1 终端 / 2 后台 / 3 AI 指南 / 4 接口 / 5 关于 */
const NAV_LABELS: string[] = ['概览', '终端', '后台', 'AI 指南', '接口', '关于'];
const GUIDE_ENDPOINTS: string[] = [
  '/v1/ping', '/v1/capabilities', '/v1/shell (默认关)', '/v1/screen/capture', '/v1/screen/tap',
  '/v1/screen/swipe', '/v1/screen/key', '/v1/screen/text', '/v1/ui/dump',
  '/v1/file/list', '/v1/file/read', '/v1/file/write', '/v1/app/list',
  '/v1/app/start', '/v1/app/stop'
];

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
  @State bgSeconds: string = '0';
  @State bgLog: string = '';
  @State bgLogOpen: boolean = false;
  @State apiPort: string = '18790';
  /** 手填 hdcd 端口，0 = 自动探测 */
  @State hdcManual: string = '0';
  /** 重连 / 重新授权进行中 */
  @State linkBusy: boolean = false;
  /** /v1/shell 是否对第三方应用开放，默认关；开关状态持久化 */
  @State shellOn: boolean = false;
  /** 监听地址开关：false=127.0.0.1（默认），true=0.0.0.0（允许局域网/容器访问） */
  @State listenAll: boolean = false;
  /** 运行中切换了 listenAll，等待重启网关生效 */
  @State listenDirty: boolean = false;
  @State keepOn: boolean = false;
  /** 加强后台：看门狗 + 应用恢复 */
  @State strongOn: boolean = false;
  @State keepMode: string = '';
  @State keepMsg: string = '';
  @State keepBusy: boolean = false;
  private strongTimer: number = -1;
  private strongTick: number = 0;
  private strongBusy: boolean = false;
  @State token: string = '';
  @State apiMsg: string = '';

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
      applyThemeColors(this.bgIdx, this.accIdx);
      FS = this.fontScaleOf(this.fontStep);
    } catch (e) {
    }
    this.loadToken();
    this.restoreApi();
    this.restoreUnlock();
    this.restoreKeep();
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
        // [DSH-FIX-P06] 兜底异步 Promise rejection
        w.setWindowSystemBarProperties({
          statusBarColor: BG,
          statusBarContentColor: TEXT,
          navigationBarColor: BG,
          navigationBarContentColor: TEXT
        }).catch(() => {});
        w.setWindowLayoutFullScreen(true).then(() => {
          const fs: boolean = w.getWindowProperties().isLayoutFullScreen;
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
  // ---------- 后台常驻 ----------

  private initBackground(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.bgHost = new BackgroundHost(ctx);
      this.refreshBackground();
      this.loadBgManifest();
      // 心跳 2 秒一次、6 秒窗口；界面每 1.5 秒读一次就够，别跟心跳同频空转
      if (this.bgTimer < 0) {
        this.bgTimer = setInterval(() => {
          this.refreshBackground();
        }, 1500);
      }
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
    this.bgStatus = host.status();
    this.bgOnline = host.online();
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
  private async doBgActivate(): Promise<void> {
    const host: BackgroundHost | null = this.bgHost;
    if (host === null || this.bgBusy) {
      return;
    }
    if (!this.apiOn) {
      this.bgMsg = '先到「接口」页打开 HTTP 网关开关 —— 后台会话托管的正是它';
      return;
    }
    this.bgBusy = true;
    this.bgMsg = '准备后台会话…';
    this.bgPercent = 0;
    this.bgDetail = '';
    try {
      // 让后台模块拿到的是「此刻」的配置：开关、端口、令牌、shell。
      await this.saveApi(this.apiOn);

      // ── 关键：自动申请长时任务 ────────────────────────────────────
      // 长时任务（Continuous Task）是后台能活的前提。以前只有用户手动
      // 打开「后台保活」开关才会申请，而激活后台这条路上从来没申请过 ——
      // 于是 keepAlive 一直是空，进程一切后台就被挂起，用户从多任务划掉
      // 就直接没了。这里无条件申请，不再依赖那个开关。
      const ui0: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (!KeepAlive.isRunning()) {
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

      const secs: number = Number.parseInt(this.bgSeconds) || 0;
      await host.activate(secs, (p: InstallProgress) => {
        this.onInstallProgress(p);
      });
      this.bgMsg = '已调度。本界面将在 1 秒后主动退出（正常退出，不是崩溃），'
        + '端口让给后台模块，接口继续在 127.0.0.1 上提供服务。';
      this.bgPercent = 100;
      const ui: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      setTimeout(() => {
        try {
          this.api.stop();
        } catch (e) {
        }
        try {
          ui.terminateSelf();
        } catch (e) {
        }
      }, 1200);
      this.bgBusy = false;
    } catch (e) {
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

  /** 定位授权只为了拿 location 类型长时任务；被拒绝也没关系，会退到 dataTransfer */
  private async askLocation(): Promise<boolean> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const at = abilityAccessCtrl.createAtManager();
      const perms: Permissions[] = ['ohos.permission.APPROXIMATELY_LOCATION', 'ohos.permission.LOCATION'];
      const res = await at.requestPermissionsFromUser(ctx, perms);
      for (let i = 0; i < res.authResults.length; i++) {
        if (res.authResults[i] !== 0) {
          return false;
        }
      }
      return true;
    } catch (e) {
      return false;
    }
  }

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
      // 2) 网关进程没了 → 重新起
      if (this.apiOn && !this.api.isRunning) {
        try {
          this.api.setListenAll(this.listenAll);
          await this.api.start(this.num(this.apiPort, 18790), this.token, this.listenAll);
          this.api.setShell(this.shellOn);
          this.listenDirty = false;
          this.apiMsg = '看门狗已重启网关';
          this.log('看门狗：网关已重新启动（' + this.api.getListenAddress() + ':' + this.apiPort + '）');
        } catch (e) {
          this.apiMsg = '看门狗重启网关失败：' + e;
          this.log(this.apiMsg);
        }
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
      message: '会停止本地网关、后台保活与加强后台，XS工具箱将立即断开。下次打开会按保存的开关状态恢复。',
      primaryButton: {
        value: '取消', action: () => {
        }
      },
      secondaryButton: {
        value: '关闭', fontColor: WARN, action: () => {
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
    try {
      if (this.keepOn) {
        await KeepAlive.stop(ctx);
        this.keepOn = false;
        this.keepMode = '';
        this.saveKeep(false);
        this.api.setKeepAlive('');
      }
      if (this.apiOn) {
        await this.api.stop();
        this.apiOn = false;
        await this.saveApi(false);
      }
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
      if (tk[5].startsWith('com.starpivot.hdctool.xs')) {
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

  /** 一级导航当前位置：0 概览 / 1 终端 / 2 后台 / 3 AI 指南 / 4 接口 / 5 关于 */
  private navIndex(): number {
    return this.curTab;
  }

  private navTitle(): string {
    return NAV_LABELS[this.navIndex()];
  }

  /** 侧栏、底栏、概览快捷卡共用同一个入口，避免三处各写一套状态 */
  private goto(n: number): void {
    if (n >= 0 && n <= 5) {
      this.switchTab(n);
    }
  }

  /**
   * 切页：先换内容再补一个很短的淡入。
   * 之前是「先淡出 110ms → 换页 → 淡入 200ms」，等于每次点击都要等 300ms 才看到新页面，
   * 手感上就是「点了没反应」。现在没有前置等待，动画只做视觉衔接。
   */
  private switchTab(i: number): void {
    if (i < 0 || i > 5 || i === this.curTab) {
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

  /** 1.2.2 起功能页只剩终端一项，子页索引固定为 0 */
  private switchFunc(i: number): void {
    this.funcSel = 0;
  }

  /** 侧栏 / 概览快捷入口共用：功能页只有终端 */
  private pickFunc(i: number): void {
    this.funcSel = 0;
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
        this.toggleApi(true);
      }
    } catch (e) {
    }
  }

  private async saveApi(on: boolean): Promise<void> {
    const portNum: number = this.num(this.apiPort, 18790);

    // ── 第一件：写 base 级共享配置文件 ────────────────────────────────
    // 必须独立于 preferences，且放在前面。
    // 实测 hilog：PreferencesJsKit 返回 401 "The context is invalid"
    // （failed to get current ability），一旦它在同一个 try 里先抛，
    // 后面的写文件就被整体跳过 —— worker 于是永远读不到配置。
    // 这里先把不依赖 ability 状态的那一份写出去。
    try {
      const ctx0 = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const cfg: ApiConfig = new ApiConfig();
      cfg.apiOn = on;
      cfg.apiPort = portNum;
      cfg.token = this.token;
      cfg.apiShell = this.shellOn;
      cfg.listenAll = this.listenAll;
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
      store.putSync('apiOn', on);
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
      if (t.length < 12) {
        t = '';
        const chars = 'abcdef0123456789';
        for (let i = 0; i < 24; i++) {
          t += chars.charAt(Math.floor(Math.random() * chars.length));
        }
        store.putSync('token', t);
        store.flush();
      }
      this.token = t;
    } catch (e) {
      this.token = 'starpivot-default-token';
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
      const guarded: boolean = await this.withTimeout<boolean>(
        (async (): Promise<boolean> => {
          await LocalHdc.reconnect(ctx, false);
          await this.checkBroker(true);
          return true;
        })(), 15000, false);
      if (!guarded) {
        this.channel = '连接超时';
        this.toast('连接超时（15 秒无响应）：检查设备是否在线、调试授权是否已允许');
        this.log('重连超时：15 秒内未完成握手');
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
          this.toast('已重新发起调试授权：请在平板上点「始终允许」');
        } else {
          this.toast('授权通过，已连接');
        }
      } else if (why.length > 0) {
        this.toast('连接失败：' + why);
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
        this.toast('已发起授权：请在平板上点「始终允许」后重连');
      }
    } catch (e) {
      this.toast('申请授权异常：' + e);
    } finally {
      this.linkBusy = false;
    }
  }

  /** 应用端口设置：网关卡需要重启才生效；hdcd 端口改动会断开旧会话 */
  private async applyPorts(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const mp: number = this.num(this.hdcManual, 0);
    await LocalHdc.setManualPort(ctx, mp);
    await this.saveApi(this.apiOn);
    if (this.apiOn) {
      await this.api.stop();
      try {
        this.api.setListenAll(this.listenAll);
        await this.api.start(this.num(this.apiPort, 18790), this.token, this.listenAll);
        this.api.setShell(this.shellOn);
        this.apiOn = true;
        this.listenDirty = false;
        await this.saveApi(true);
        this.toast('端口已应用：网关 ' + this.api.getListenAddress() + ':' + this.num(this.apiPort, 18790)
          + ' · hdcd ' + (mp > 0 ? mp : '自动'));
      } catch (e) {
        this.apiOn = false;
        await this.saveApi(false);
        this.toast('网关端口启动失败，可能被占用');
      }
    } else {
      this.toast('端口已保存（网关当前关闭）');
    }
    await this.checkBroker(true);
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
    if (on) {
      try {
        this.api.setListenAll(this.listenAll);
        await this.api.start(this.num(this.apiPort, 18790), this.token, this.listenAll);
        this.api.setShell(this.shellOn);
        this.apiOn = true;
        this.listenDirty = false;
        await this.saveApi(true);
      } catch (e) {
        this.apiOn = false;
        this.listenDirty = false;
        await this.saveApi(false);
        this.log('网关启动失败: ' + JSON.stringify(e));
        this.toast('网关启动失败，端口可能被占用');
      }
    } else {
      await this.api.stop();
      this.apiOn = false;
      this.listenDirty = false;
      this.saveApi(false);
    }
  }

  private async restartApi(): Promise<void> {
    if (this.apiOn) {
      await this.api.stop();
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

  private copySample(): void {
    const port = this.num(this.apiPort, 18790);
    const sample = 'curl -X POST http://127.0.0.1:' + port + '/v1/process/list \\\n'
      + '  -H "Content-Type: application/json" \\\n'
      + '  -H "X-StarPivot-Token: ' + this.token + '"\n'
      + '// ArkTS: http.createHttp().request(url, { method: http.RequestMethod.POST,'
      + ' header: { "X-StarPivot-Token": "' + this.token + '" } })';
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, sample);
      pasteboard.getSystemPasteboard().setData(data);
      this.toast('接入示例已复制');
    } catch (e) {
      this.toast('复制失败');
    }
  }

  private guidePort(): number {
    return this.num(this.apiPort, 18790);
  }

  private guideArkTsCode(): string {
    const port: number = this.guidePort();
    return "import { http } from '@kit.NetworkKit';\n\n"
      + "async function checkGateway(): Promise<string> {\n"
      + "  const req = http.createHttp();\n"
      + "  try {\n"
      + "    // /v1/ping 免令牌即可测通；如需调用 /v1/shell，须先在「接口」页打开开关\n"
      + "    const res = await req.request('http://127.0.0.1:" + port + "/v1/ping', {\n"
      + "      method: http.RequestMethod.POST,\n"
      + "      header: {\n"
      + "        'Content-Type': 'application/json',\n"
      + "        'Connection': 'close',\n"
      + "        'X-StarPivot-Token': '<在「接口」页查看>'\n"
      + "      },\n"
      + "      extraData: '{}',\n"
      + "      connectTimeout: 5000,\n"
      + "      readTimeout: 15000\n"
      + "    });\n"
      + "    return String(res.result);\n"
      + "  } finally {\n"
      + "    req.destroy();\n"
      + "  }\n"
      + "}";
  }

  private guideProbeCode(): string {
    const port: number = this.guidePort();
    return "PORT=" + port + "\n"
      + "HOST_IP=\"\"\n"
      + "for ip in 172.17.1.1 172.17.11.1 172.17.0.1; do\n"
      + "  if curl -s --connect-timeout 1 \\\n"
      + "    -H \"Connection: close\" \\\n"
      + "    \"http://$ip:$PORT/v1/ping\" | grep -q \"ok\"; then\n"
      + "    HOST_IP=\"$ip\"\n"
      + "    break\n"
      + "  fi\n"
      + "done\n"
      + "echo \"StarPivot host: $HOST_IP\"";
  }

  private guideAiPrompt(): string {
    const port: number = this.guidePort();
    return "我正在本机运行 StarPivot（星枢），它把 HDC shell 能力封装成 HTTP 接口用于操控当前鸿蒙手机。\n"
      + "- 请先加载配套 skill：starpivot-phone-control（获取完整端点、参数与避坑规范）。\n"
      + "- 端点地址：鸿蒙本机访问 http://127.0.0.1:" + port + "；若你在卓易通容器内运行，请先在星枢「接口」页打开「允许局域网/容器访问」开关并重启网关，再动态探测宿主机网卡 IP（Wi-Fi 172.17.1.1 / 热点 172.17.11.1 / 蜂窝 172.17.0.1），切勿写死单一 IP。\n"
      + "- 鉴权与请求方式：全部端点均支持 POST + JSON（Content-Type: application/json）；除 /v1/ping 外均需请求头 X-StarPivot-Token: <在星枢「接口」页复制的令牌>，且每次请求必须带 Connection: close（单连接只处理一个请求；网关串行执行，请勿并发）。\n"
      + "- 能力探测与开关：开工前先调用 /v1/capabilities 检查可用能力；仅当 caps 含 \"shell\" 时才代表 /v1/shell 已开启（默认关闭，需在「接口」页手动打开）。\n"
      + "- 常用参数：/v1/shell 传 {\"cmd\":\"...\"}；/v1/app/list|start|stop 传 {\"bundle\":\"包名\"}（字段名是 bundle，不是 bundleName）；/v1/screen/tap 传 {\"x\":400,\"y\":800}；/v1/file/list|read|write 传 {\"path\":\"...\"}。\n"
      + "- 权限边界：当前执行身份是 uid=2000 (shell)，不是 root。\n"
      + "- 大响应建议：/v1/file/read 对超过 ~90KB 的文件会截断；截图、UI dump 等大数据若已开启 /v1/shell，建议在设备侧过滤或用 dd 分段读取。";
  }

  private async selfTestApi(): Promise<void> {
    this.apiMsg = '正在测试网关 ...';
    const port = this.num(this.apiPort, 18790);
    try {
      const req = http.createHttp();
      const res = await req.request('http://127.0.0.1:' + port + '/v1/ping',
        { method: http.RequestMethod.GET, connectTimeout: 3000, readTimeout: 3000 });
      this.apiMsg = 'HTTP ' + res.responseCode + ' · ' + ('' + res.result);
      req.destroy();
    } catch (e) {
      this.apiMsg = '自测失败：' + JSON.stringify(e) + '（检查开关是否打开、端口是否被占用）';
    }
    this.log(this.apiMsg);
  }

  // ---------- UI ----------

  @Builder ModeChip(label: string, mode: string) {
    Text(label)
      .fontSize(fsz(13))
      .fontColor(this.connMode === mode ? ON_ACCENT : MUTED)
      .backgroundColor(this.connMode === mode ? ACCENT : CARD)
      .borderRadius(10)
      .height(38)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .onClick(() => {
        this.setMode(mode);
      })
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

  @Builder BackgroundTab() {
    Scroll() {
      Column({ space: 12 }) {
        this.SectionTitle('后台常驻', '无界面工作模块托管本机 HTTP 网关，界面被杀后接口仍可用')

        // ---- 状态卡 ----
        Column({ space: 8 }) {
          Row({ space: 8 }) {
            Text(this.bgOnline ? '在线' : '离线')
              .fontSize(fsz(13))
              .fontWeight(FontWeight.Bold)
              .fontColor(this.bgOnline ? OKC : MUTED)
            Text(this.bgStatus.state)
              .fontSize(fsz(11))
              .fontColor(MUTED)
            Blank()
            Text(this.bgAgeText())
              .fontSize(fsz(11))
              .fontColor(MUTED)
          }
          .width('100%')

          Text('端口 ' + (this.bgStatus.port > 0 ? '' + this.bgStatus.port : '—')
            + ' · 已服务 ' + this.bgStatus.servedCount + ' 次'
            + ' · 通道 ' + this.bgStatus.channel)
            .fontSize(fsz(11)).fontColor(MUTED).width('100%')

          Text(this.bgStatus.message.length > 0 ? this.bgStatus.message : '尚无后台会话记录')
            .fontSize(fsz(11)).fontColor(MUTED).width('100%')

          Text('工作模块：' + (this.bgManifest.length > 0 ? this.bgManifest : '读取中…'))
            .fontSize(fsz(11)).fontColor(MUTED).width('100%')
        }
        .width('100%')
        .padding(12)
        .backgroundColor(CARD)
        .borderRadius(14)
        .alignItems(HorizontalAlign.Start)

        // ---- 进度 ----
        if (this.bgBusy) {
          Column({ space: 6 }) {
            Row() {
              Text(this.bgMsg.length > 0 ? this.bgMsg : '执行中…')
                .fontSize(fsz(11)).fontColor(TEXT).layoutWeight(1)
              Text(this.bgPercent + '%').fontSize(fsz(11)).fontColor(ACCENT)
            }
            .width('100%')
            Progress({ value: this.bgPercent, total: 100, type: ProgressType.Linear })
              .width('100%').color(ACCENT)
            Text(this.bgDetail).fontSize(fsz(10)).fontColor(MUTED).width('100%')
          }
          .width('100%').padding(12).backgroundColor(CARD2).borderRadius(14)
          .alignItems(HorizontalAlign.Start)
        } else if (this.bgMsg.length > 0) {
          this.Out(this.bgMsg, this.bgMsg.indexOf('失败') >= 0 ? '#FF8A80' : MUTED)
        }

        // ---- 操作 ----
        Column({ space: 10 }) {
          Row({ space: 8 }) {
            Button('激活后台')
              .layoutWeight(1).height(46).backgroundColor(ACCENT).fontColor(ON_ACCENT)
              .fontSize(fsz(14)).fontWeight(FontWeight.Bold).enabled(!this.bgBusy)
              .onClick(() => { this.doBgActivate(); })
          }
          .width('100%')

          Row({ space: 8 }) {
            Button('停止后台')
              .layoutWeight(1).height(42).backgroundColor(DEL_BG).fontColor(DEL_TX)
              .fontSize(fsz(12)).enabled(!this.bgBusy)
              .onClick(() => { this.doBgStop(); })
            Button('查看日志')
              .layoutWeight(1).height(42).backgroundColor(CARD2).fontColor(TEXT)
              .fontSize(fsz(12)).onClick(() => { this.doBgLog(); })
          }
          .width('100%')

          Row({ space: 8 }) {
            Text('会话时长（秒，0 = 不限）').fontSize(fsz(11)).fontColor(MUTED).layoutWeight(1)
            TextInput({ text: this.bgSeconds, placeholder: '0' })
              .width(90).height(36).backgroundColor(CARD2).fontColor(TEXT)
              .fontSize(fsz(12)).type(InputType.Number)
              .onChange((v: string) => { this.bgSeconds = v; })
          }
          .width('100%')
        }
        .width('100%')

        if (this.bgLog.length > 0) {
          this.Out(this.bgLog, MUTED)
        }

        // ---- 机制说明 ----
        Column({ space: 6 }) {
          Text('它是怎么跑的').fontSize(fsz(13)).fontWeight(FontWeight.Bold).fontColor(TEXT)
          Text('1. 后台模块（entry_test）装一次就好：用小白调试助手或 hdc 手动装，应用自己签不了名，不再在机内搬运；')
            .fontSize(fsz(11)).fontColor(MUTED)
          Text('2. 点「激活后台」只用一条命令：nohup setsid aa test 拉起模块，再 force-stop 本界面，接口转由模块托管；')
            .fontSize(fsz(11)).fontColor(MUTED)
          Text('3. 工作模块没有界面、没有图标、不在最近任务里；它每 2 秒写一次心跳文件，本页靠心跳判断在线；')
            .fontSize(fsz(11)).fontColor(MUTED)
          Text('4. 停止时写一个标记文件，工作模块读到就自行收尾退出，不需要 root。')
            .fontSize(fsz(11)).fontColor(MUTED)
          Text('说明：概览页的「连接与保活」走系统长时任务，界面退到后台仍可用，但被划掉/回收就没了；本页的 worker 是独立进程，界面被杀也继续托管。两者可以同时开。')
            .fontSize(fsz(11)).fontColor(MUTED)
        }
        .width('100%')
        .padding(12)
        .backgroundColor(CARD)
        .borderRadius(14)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .padding(12)
      .alignItems(HorizontalAlign.Start)
    }
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .width('100%').height('100%')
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

  @Builder CenterTabItem(index: number, line1: string, line2: string) {
    Column() {
      Column({ space: 1 }) {
        Text(line1)
          .fontSize(fsz(14))
          .fontWeight(FontWeight.Bold)
          .fontColor(ON_ACCENT)
          .maxLines(1)
        Text(line2)
          .fontSize(fsz(9))
          .fontWeight(FontWeight.Bold)
          .fontColor(ON_ACCENT)
          .maxLines(1)
      }
      .width(52)
      .height(52)
      .borderRadius(26)
      .backgroundColor(ACCENT)
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
      .border({ width: 2, color: this.curTab === index ? TEXT : LINE })
      .shadow({ radius: 10, color: '#4D000000', offsetX: 0, offsetY: 3 })
      .offset({ y: -12 })
      .onClick(() => {
        this.switchTab(index);
      })

      Row()
        .width(18)
        .height(2)
        .borderRadius(1)
        .backgroundColor(this.curTab === index ? ACCENT : Color.Transparent)
        .margin({ top: -6 })
    }
    .width(64)
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .onClick(() => {
      this.switchTab(index);
    })
  }

  /** 功能页正文：1.2.2 起工具能力下放到「XS工具箱」，星枢本体只保留终端 */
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
    .padding({ left: 10, right: 10 })
    .borderRadius(12)
    .backgroundColor(this.navIndex() === i ? ACCENT_SOFT : Color.Transparent)
    .onClick(() => {
      this.goto(i);
    })
  }

  /** 宽屏左侧栏 AI 指南突出入口，与窄屏底栏 CenterTabItem 保持视觉一致 */
  @Builder CenterRailItem(i: number, badge: string, label: string) {
    Row({ space: 8 }) {
      Row()
        .width(3)
        .height(18)
        .borderRadius(2)
        .backgroundColor(this.navIndex() === i ? ACCENT : Color.Transparent)
      Row() {
        Text(badge)
          .fontSize(fsz(10))
          .fontWeight(FontWeight.Bold)
          .fontColor(ON_ACCENT)
          .maxLines(1)
      }
      .width(26)
      .height(26)
      .borderRadius(13)
      .backgroundColor(ACCENT)
      .justifyContent(FlexAlign.Center)
      .border({ width: 1.5, color: this.navIndex() === i ? TEXT : LINE })

      Text(label)
        .fontSize(fsz(13))
        .fontWeight(FontWeight.Bold)
        .fontColor(this.navIndex() === i ? TEXT : ACCENT)
        .maxLines(1)
        .layoutWeight(1)
    }
    .width('100%')
    .height(48)
    .padding({ left: 10, right: 10 })
    .borderRadius(14)
    .backgroundColor(this.navIndex() === i ? ACCENT_SOFT : CARD)
    .border({ width: 1, color: this.navIndex() === i ? ACCENT : LINE })
    .onClick(() => {
      this.goto(i);
    })
  }

  /** 宽屏左侧栏：品牌 + 六个入口，替代底栏 */
  @Builder NavRail() {
    Column() {
      // 品牌块：不再放分组小标题，整列只留入口本身
      Column({ space: 3 }) {
        Text('星枢').fontSize(fsz(20)).fontWeight(FontWeight.Bold).fontColor(ACCENT)
        Text('StarPivot').fontSize(fsz(10)).fontColor(MUTED).maxLines(1)
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      .padding({ left: 16, right: 14, top: 18, bottom: 16 })

      Divider().color(LINE).strokeWidth(1).opacity(0.6)

      // 均匀平铺：六个入口按剩余高度等距散开，不再挤在顶部
      Column({ space: 6 }) {
        this.RailItem(0, '概览')
        this.RailItem(1, '终端')
        this.RailItem(2, '后台')
        this.CenterRailItem(3, 'AI', '指南')
        this.RailItem(4, '接口')
        this.RailItem(5, '关于')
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
        this.OverviewTab()
      } else if (this.curTab === 1) {
        this.FuncBody()
      } else if (this.curTab === 2) {
        this.BackgroundTab()
      } else if (this.curTab === 3) {
        this.AiGuideTab()
      } else if (this.curTab === 4) {
        this.ApiTab()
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
        Text('StarPivot · 星枢').fontSize(fsz(10)).fontColor(MUTED).maxLines(1)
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
  @Builder CapCell(t: string, s: string) {
    Column({ space: 2 }) {
      Text(t).fontSize(fsz(14)).fontWeight(FontWeight.Bold).fontColor(ACCENT)
      Text(s).fontSize(fsz(11)).fontColor(MUTED)
    }
    .alignItems(HorizontalAlign.Start)
    .padding(16)
    .layoutWeight(1)
    .backgroundColor(CARD2)
    .borderRadius(14)
  }

  @Builder QuickCell(title: string, sub: string, idx: number) {
    Column({ space: 3 }) {
      Text(title).fontSize(fsz(13)).fontWeight(FontWeight.Bold).fontColor(TEXT).maxLines(1)
      Text(sub).fontSize(fsz(9)).fontColor(MUTED).maxLines(1)
    }
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 10, right: 10, top: 10, bottom: 10 })
    .layoutWeight(1)
    .backgroundColor(CARD2)
    .borderRadius(12)
    .onClick(() => {
      this.pickFunc(idx);
      this.switchTab(1);
    })
  }

  @Builder QuickTab(title: string, sub: string, tab: number) {
    Column({ space: 3 }) {
      Text(title).fontSize(fsz(13)).fontWeight(FontWeight.Bold).fontColor(TEXT).maxLines(1)
      Text(sub).fontSize(fsz(9)).fontColor(MUTED).maxLines(1)
    }
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 10, right: 10, top: 10, bottom: 10 })
    .layoutWeight(1)
    .backgroundColor(CARD2)
    .borderRadius(12)
    .onClick(() => {
      this.switchTab(tab);
    })
  }

  @Builder OverviewTab() {
    Scroll() {
      Column({ space: 14 }) {
        // 一、连接：一行说清状态，两个动作
        Column({ space: 14 }) {
          Row({ space: 12 }) {
            Column({ space: 4 }) {
              Row({ space: 7 }) {
                Row().width(9).height(9).borderRadius(5)
                  .backgroundColor(this.brokerOk ? OKC : WARN)
                Text(this.brokerOk ? '已连接' : '未连接')
                  .fontSize(fsz(18)).fontWeight(FontWeight.Bold)
                  .fontColor(this.brokerOk ? TEXT : MUTED)
              }
              Text(this.brokerOk ? (this.channel + ' · ' + this.sn) : '没有可用通道')
                .fontSize(fsz(11)).fontColor(MUTED).maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              if (this.diagOn) {
                Text((this.hdcPort.length > 0 ? ('hdcd ' + this.hdcPort) : 'hdcd 未探测')
                  + ' · ' + (this.ident.length > 0 ? this.ident : 'shell')
                  + ' · :' + this.apiPort)
                  .fontSize(fsz(9)).fontColor(MUTED).maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Button(this.linkBusy ? '连接中…' : (this.brokerOk ? '重连' : '连接'))
              .height(38).fontSize(fsz(13)).fontWeight(FontWeight.Bold)
              .backgroundColor(this.linkBusy ? CARD2 : ACCENT)
              .fontColor(this.linkBusy ? MUTED : ON_ACCENT).borderRadius(12)
              .stateEffect(this.animOn)
              .enabled(!this.linkBusy)
              .onClick(() => {
                this.reconnectNow();
              })
          }
          .width('100%')

          Row({ space: 10 }) {
            Text(this.devOpen ? '收起设备信息' : '设备信息 ›')
              .fontSize(fsz(12)).fontColor(this.brokerOk ? ACCENT : MUTED)
              .onClick(async () => {
                this.devOpen = !this.devOpen;
                if (this.devOpen && this.devInfo.length === 0) {
                  const di = await Gateway.deviceInfo();
                  this.devInfo = di.out.trim();
                }
              })
            Blank()
            Text('重新授权')
              .fontSize(fsz(11)).fontColor(this.linkBusy ? MUTED : ACCENT)
              .padding({ left: 6, right: 6, top: 4, bottom: 4 })
              .onClick(() => {
                this.requestAuth();
              })
            Text('v' + this.appVer).fontSize(fsz(10)).fontColor(MUTED).maxLines(1)
          }
          .width('100%')
        }
        .padding(16)
        .backgroundColor(CARD)
        .borderRadius(18)
        .width('100%')

        if (this.devOpen && this.devInfo.length > 0) {
          Text(this.devInfo)
            .fontSize(fsz(10)).fontColor(TEXT).fontFamily('monospace')
            .width('100%').padding(12)
            .backgroundColor(CARD2).borderRadius(12)
            .maxLines(12).textOverflow({ overflow: TextOverflow.Ellipsis })
        }

        // 二、后台保活：只留开关和一句状态
        Column({ space: 6 }) {
          Row({ space: 10 }) {
            Column({ space: 2 }) {
              Text('后台保活').fontSize(fsz(14)).fontWeight(FontWeight.Bold).fontColor(TEXT)
              Text(this.keepOn ? ('运行中 · ' + this.keepMode) : '关闭时代码退到后台会被系统冻结')
                .fontSize(fsz(10)).fontColor(this.keepOn ? ACCENT : MUTED).maxLines(1)
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Toggle({ type: ToggleType.Switch, isOn: this.keepOn })
              .selectedColor(ACCENT)
              .enabled(!this.keepBusy)
              .onChange((v: boolean) => {
                this.toggleKeep(v);
              })
          }
          .width('100%')

          if (this.keepMsg.length > 0) {
            Text(this.keepMsg).fontSize(fsz(10)).fontColor(MUTED).width('100%').maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }

          Divider().color(CARD2).margin({ top: 4, bottom: 2 })

          Row({ space: 10 }) {
            Column({ space: 2 }) {
              Text('加强后台').fontSize(fsz(13)).fontColor(TEXT).fontWeight(FontWeight.Medium)
              Text(this.strongOn ? '守护中 · 15 秒自检，掉线自动补' : '进程崩溃 / 冻屏自动拉起，网关掉了自动重启')
                .fontSize(fsz(10)).fontColor(this.strongOn ? ACCENT : MUTED).maxLines(2)
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Toggle({ type: ToggleType.Switch, isOn: this.strongOn })
              .selectedColor(ACCENT)
              .onChange((v: boolean) => {
                this.toggleStrong(v);
              })
          }
          .width('100%')
        }
        .padding(16)
        .backgroundColor(CARD)
        .borderRadius(18)
        .width('100%')

        // 三、直达入口：八个方格，两行排完
        Row({ space: 8 }) {
          this.QuickCell('终端', 'shell 命令', 0)
          this.QuickTab('后台', '界面杀掉后仍在跑', 2)
          this.QuickTab('接口', 'HTTP 网关', 4)
        }
        .width('100%')
        Text('屏幕 / 进程 / 文件 / 应用 / 解锁 / 诊断 已下放到「XS工具箱」')
          .fontSize(fsz(9)).fontColor(MUTED).width('100%')

        if (this.diagOn && this.logs.length > 0) {
          Column({ space: 4 }) {
            Text('最近事件').fontSize(fsz(9)).fontColor(MUTED).width('100%')
            ForEach(this.logs.slice(this.logs.length > 6 ? this.logs.length - 6 : 0), (l: string, i: number) => {
              Text(l).fontSize(fsz(9)).fontColor(MUTED).width('100%').maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }, (l: string, i: number) => i + '_' + l)
          }
          .alignItems(HorizontalAlign.Start)
          .padding(12)
          .backgroundColor(CARD2)
          .borderRadius(12)
          .width('100%')
        }
      }
      .padding({ left: 16, right: 16, top: 16, bottom: 24 })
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
  @Builder ApiTab() {
    Scroll() {
      Column({ space: 12 }) {
        // 网关开关 + 端口，一张卡
        Column({ space: 12 }) {
          Row({ space: 12 }) {
            Toggle({ type: ToggleType.Switch, isOn: this.apiOn })
              .selectedColor(ACCENT)
              .onChange((v: boolean) => {
                this.toggleApi(v);
              })
            Text(this.apiOn ? '网关运行中' : '网关已关闭')
              .fontSize(fsz(15)).fontWeight(FontWeight.Bold)
              .fontColor(this.apiOn ? TEXT : MUTED)
            Blank()
            TextInput({ text: $$this.apiPort })
              .type(InputType.Number).width(76).height(34).fontSize(fsz(12))
              .backgroundColor(CARD2).fontColor(TEXT).borderRadius(10)
          }
          .width('100%')

          Row({ space: 8 }) {
            Text((this.listenAll ? 'http://0.0.0.0:' : 'http://127.0.0.1:') + this.apiPort)
              .fontSize(fsz(11)).fontColor(ACCENT).fontFamily('monospace')
              .layoutWeight(1).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text('复制令牌').fontSize(fsz(11)).fontColor(ACCENT)
              .onClick(() => {
                this.copyToken();
              })
          }
          .width('100%')
        }
        .padding(16)
        .backgroundColor(CARD)
        .borderRadius(18)
        .width('100%')

        // 监听地址开关：默认 127.0.0.1，打开后 0.0.0.0 供局域网/卓易通容器访问
        Column({ space: 8 }) {
          Row({ space: 10 }) {
            Column({ space: 2 }) {
              Text('允许局域网/容器访问').fontSize(fsz(13)).fontColor(TEXT)
              Text(this.listenAll ? '监听 0.0.0.0（局域网与容器可连）' : '仅监听 127.0.0.1（本机回环，默认）')
                .fontSize(fsz(10)).fontColor(this.listenAll ? ACCENT : MUTED).maxLines(1)
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.listenAll })
              .selectedColor(ACCENT)
              .onChange((v: boolean) => {
                if (v === this.listenAll) {
                  return;
                }
                this.listenAll = v;
                this.api.setListenAll(v);
                this.saveApi(this.apiOn);
                if (this.apiOn) {
                  this.listenDirty = true;
                  this.toast('监听地址已切换为 ' + (v ? '0.0.0.0' : '127.0.0.1') + '，重启网关后生效');
                } else {
                  this.listenDirty = false;
                }
                this.log('监听地址设置已改为 ' + (v ? '0.0.0.0' : '127.0.0.1'));
              })
          }
          .width('100%')

          if (this.listenAll) {
            Text('安全提示：同局域网设备可探测端口，但无 token 无法调用。')
              .fontSize(fsz(10)).fontColor(WARN).lineHeight(15).width('100%')
          }

          if (this.listenDirty && this.apiOn) {
            Row({ space: 8 }) {
              Text('切换后需重启网关生效')
                .fontSize(fsz(10)).fontColor(ACCENT).layoutWeight(1)
              Text('立即重启')
                .fontSize(fsz(10)).fontWeight(FontWeight.Bold).fontColor(ON_ACCENT)
                .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                .backgroundColor(ACCENT).borderRadius(8)
                .onClick(() => {
                  this.restartApi();
                })
            }
            .width('100%')
          } else {
            Text('切换后需重启网关（或重激活后台）生效')
              .fontSize(fsz(10)).fontColor(MUTED).width('100%')
          }
        }
        .width('100%')
        .padding(16)
        .backgroundColor(CARD)
        .borderRadius(18)
        .alignItems(HorizontalAlign.Start)

        // 高危端点：一句话说清风险，不留长文
        Row({ space: 10 }) {
          Column({ space: 2 }) {
            Text('/v1/shell').fontSize(fsz(13)).fontColor(TEXT).fontFamily('monospace')
            Text('允许同机应用以 shell 身份执行任意命令')
              .fontSize(fsz(10)).fontColor(this.shellOn ? ACCENT : MUTED).maxLines(1)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.shellOn })
            .selectedColor(ACCENT)
            .onChange((v: boolean) => {
              this.shellOn = v;
              this.api.setShell(v);
              this.saveApi(this.apiOn);
              this.log('shell 端点 ' + (v ? '已开启' : '已关闭'));
            })
        }
        .width('100%')
        .padding(16)
        .backgroundColor(CARD)
        .borderRadius(18)

        // 解锁 PIN：/v1/screen/unlock 只读本机 preferences 的 unlockPin
        Column({ space: 8 }) {
          Row({ space: 8 }) {
            Column({ space: 2 }) {
              Text('解锁 PIN').fontSize(fsz(13)).fontColor(TEXT)
              Text(this.pinSaved ? '已保存（/v1/screen/unlock 可用）' : '未保存（/v1/screen/unlock 会报未保存 PIN）')
                .fontSize(fsz(10)).fontColor(this.pinSaved ? ACCENT : WARN).maxLines(1)
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Text(this.pinSaved ? '清除' : '')
              .fontSize(fsz(11)).fontColor(this.pinSaved ? ACCENT : MUTED)
              .onClick(() => {
                if (this.pinSaved) {
                  this.pinText = '';
                  this.savePin();
                }
              })
          }
          .width('100%')

          Row({ space: 8 }) {
            TextInput({ text: $$this.pinText, placeholder: '锁屏数字 PIN，仅存本机' })
              .type(InputType.Password).maxLength(12).height(38).fontSize(fsz(12))
              .backgroundColor(CARD2).fontColor(TEXT).borderRadius(10).layoutWeight(1)
            Button('保存')
              .height(38).width(64).fontSize(fsz(12)).fontWeight(FontWeight.Bold)
              .backgroundColor(ACCENT).fontColor(ON_ACCENT).borderRadius(10)
              .onClick(() => {
                this.savePin();
              })
          }
          .width('100%')

          Text('PIN 只写进星枢自己的 preferences 键 unlockPin，任何接口都不接受 PIN 入参；不填则 /v1/screen/unlock 只能报「本机未保存 PIN」。')
            .fontSize(fsz(10)).fontColor(MUTED).lineHeight(15).width('100%')
        }
        .width('100%')
        .padding(16)
        .backgroundColor(CARD)
        .borderRadius(18)
        .alignItems(HorizontalAlign.Start)

        Row({ space: 8 }) {
          Button('自测 /v1/ping').layoutWeight(1).height(46).fontSize(fsz(14)).fontWeight(FontWeight.Bold)
            .backgroundColor(ACCENT).fontColor(ON_ACCENT).borderRadius(12)
            .stateEffect(this.animOn)
            .onClick(() => {
              this.selfTestApi();
            })
          Button('复制示例').layoutWeight(1).height(46).fontSize(fsz(14))
            .backgroundColor(Color.Transparent).fontColor(ACCENT).borderRadius(12)
            .border({ width: 1.5, color: ACCENT })
            .onClick(() => {
              this.copySample();
            })
        }
        .width('100%')

        if (this.apiMsg.length > 0) {
          this.Out(this.apiMsg, MUTED)
        }

        Text('完整端点与示例见 docs/接口调用.md')
          .fontSize(fsz(10)).fontColor(MUTED).width('100%').textAlign(TextAlign.Center)
        Row().height(8)
      }
      .padding({ left: 16, right: 16, top: 16, bottom: 24 })
    }
    .scrollBar(BarState.Off)
    .layoutWeight(1)
  }

  @Builder GuideCodeBlock(title: string, tip: string, code: string) {
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        Text(title).fontSize(fsz(12)).fontWeight(FontWeight.Bold).fontColor(TEXT).layoutWeight(1)
        Text('复制')
          .fontSize(fsz(11))
          .fontWeight(FontWeight.Bold)
          .fontColor(ACCENT)
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          .borderRadius(10)
          .backgroundColor(ACCENT_SOFT)
          .onClick(() => {
            this.copyText(code, tip);
          })
      }
      .width('100%')

      this.Out(code, TEXT)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder AiGuideTab() {
    Scroll() {
      Column({ space: 14 }) {
        // ---- 前置必读：先开网关 ----
        Column({ space: 8 }) {
          Text('【第一步：先在「接口」页打开「HTTP 网关」开关（网关默认关闭，不开的话所有请求都会 connection refused）】')
            .fontSize(fsz(13))
            .fontWeight(FontWeight.Bold)
            .fontColor(ACCENT)
            .lineHeight(20)
            .width('100%')

          Row({ space: 8 }) {
            Text(this.apiOn ? '当前状态：网关已开启' : '当前状态：网关未开启（请先前往「接口」页开启）')
              .fontSize(fsz(11))
              .fontColor(this.apiOn ? ACCENT : TEXT)
              .layoutWeight(1)
            Text('去「接口」页 ›')
              .fontSize(fsz(11))
              .fontWeight(FontWeight.Bold)
              .fontColor(ON_ACCENT)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .backgroundColor(ACCENT)
              .borderRadius(8)
              .onClick(() => {
                this.switchTab(4);
              })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .padding(14)
        .backgroundColor(ACCENT_SOFT)
        .borderRadius(16)
        .border({ width: 1.5, color: ACCENT })
        .alignItems(HorizontalAlign.Start)

        // ---- 1. 接入方法 ----
        this.SectionTitle('1. 接入方法', '按调用方环境选择本机回环或宿主机网卡接入')

        // A. 鸿蒙 App 接入
        Column({ space: 10 }) {
          Row({ space: 8 }) {
            Text('A. 鸿蒙 App 接入').fontSize(fsz(14)).fontWeight(FontWeight.Bold).fontColor(ACCENT).layoutWeight(1)
            Text('去「接口」页 ›')
              .fontSize(fsz(11)).fontColor(ACCENT)
              .onClick(() => {
                this.switchTab(4);
              })
          }
          .width('100%')

          this.KindRow('端点地址', 'http://127.0.0.1:' + this.guidePort())
          this.KindRow('鉴权请求头', 'X-StarPivot-Token（在「接口」页查看）')
          this.KindRow('连接策略', '单连接只处理一个请求，必须 Connection: close')

          Text('注意：星枢 HTTP 网关不支持 HTTP Keep-Alive 复用，务必显式传入 Connection: close 并在请求结束后销毁请求对象，避免后续请求挂起。')
            .fontSize(fsz(11)).fontColor(MUTED).lineHeight(17).width('100%')

          this.GuideCodeBlock('ArkTS 调用示例', 'ArkTS 示例已复制', this.guideArkTsCode())

          Text('常用端点（均支持 POST + JSON，除 /v1/ping 免令牌外均需携带 X-StarPivot-Token）：')
            .fontSize(fsz(11)).fontWeight(FontWeight.Bold).fontColor(TEXT).width('100%').margin({ top: 4 })

          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(GUIDE_ENDPOINTS, (ep: string) => {
              Text(ep)
                .fontSize(fsz(10))
                .fontColor(ACCENT)
                .fontFamily('monospace')
                .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                .margin({ right: 6, bottom: 6 })
                .backgroundColor(CARD2)
                .borderRadius(8)
            }, (ep: string) => ep)
          }
          .width('100%')

          Text('参数与开关要点：\n'
            + '• /v1/capabilities：无需设备通道，可立即探测可用能力及 shell 开关状态\n'
            + '• /v1/shell：默认关闭，需先在「接口」页打开开关，body 为 {"cmd":"..."}\n'
            + '• /v1/app/list|start|stop：包名参数名是 bundle（不是 bundleName），如 {"bundle":"..."}\n'
            + '• 其它常用 body：screen/capture(width,height)、screen/tap(x,y)、screen/swipe(x1,y1,x2,y2,duration)、screen/key(key)、screen/text(text)、file/list|read|write(path,content)\n'
            + '• 串行排队：网关一次处理一个请求，请勿并发调用')
            .fontSize(fsz(10)).fontColor(MUTED).lineHeight(16).width('100%')
        }
        .width('100%')
        .padding(16)
        .backgroundColor(CARD)
        .borderRadius(18)
        .alignItems(HorizontalAlign.Start)

        // B. 卓易通容器接入
        Column({ space: 10 }) {
          Text('B. 卓易通容器接入').fontSize(fsz(14)).fontWeight(FontWeight.Bold).fontColor(ACCENT).width('100%')

          Text('默认仅监听 127.0.0.1，容器内的 127.0.0.1 指向容器自身。请先在「接口」页打开「允许局域网/容器访问」开关并重启网关（绑定 0.0.0.0），再连以下宿主机虚拟网卡 IP。')
            .fontSize(fsz(11)).fontColor(TEXT).lineHeight(17).width('100%')

          this.KindRow('Wi-Fi 宿主机 IP', '172.17.1.1')
          this.KindRow('个人热点宿主机 IP', '172.17.11.1')
          this.KindRow('蜂窝网络宿主机 IP', '172.17.0.1')

          Text('注意：先打开允许局域网访问开关并重启网关，再按顺序探测可用 IP（切勿写死单一 IP）。若个别容器网络模式下直连不可达，可改走 PC broker + hdc rport。')
            .fontSize(fsz(11)).fontColor(MUTED).lineHeight(17).width('100%')

          this.GuideCodeBlock('宿主机 IP 探测脚本（curl 循环）', '探测脚本已复制', this.guideProbeCode())
        }
        .width('100%')
        .padding(16)
        .backgroundColor(CARD)
        .borderRadius(18)
        .alignItems(HorizontalAlign.Start)

        // ---- 2. 给 AI 的提示词 ----
        this.SectionTitle('2. 给 AI 的提示词', '复制下方整段提示词发给 AI，即可直接上手控制手机')

        Column({ space: 10 }) {
          this.GuideCodeBlock('提示词模板（含端点、鉴权与权限说明）', 'AI 提示词已复制', this.guideAiPrompt())

          Button('一键复制 AI 提示词')
            .width('100%')
            .height(44)
            .fontSize(fsz(13))
            .fontWeight(FontWeight.Bold)
            .backgroundColor(ACCENT)
            .fontColor(ON_ACCENT)
            .borderRadius(12)
            .stateEffect(this.animOn)
            .onClick(() => {
              this.copyText(this.guideAiPrompt(), 'AI 提示词已复制');
            })
        }
        .width('100%')
        .padding(16)
        .backgroundColor(CARD)
        .borderRadius(18)
        .alignItems(HorizontalAlign.Start)

        // ---- 3. 配套 Skill ----
        this.SectionTitle('3. 配套 Skill', '让 AI 自动加载完整端点协议与容器探测流程')

        Column({ space: 10 }) {
          this.KindRow('Skill 名称', 'starpivot-phone-control')
          this.KindRow('发布方式', '暂未公开发布')

          Text('AI 加载 starpivot-phone-control 后，会自动掌握所有 /v1/* 接口的参数结构、卓易通宿主机探测、截图与 UI 树大响应落盘读取等全部细节，无需每次手动粘贴文档。')
            .fontSize(fsz(11)).fontColor(MUTED).lineHeight(17).width('100%')

          Text('配套 Skill：starpivot-phone-control（发布地址待补充，可搜索 GitHub 关键词 starpivot skill）。'
            + '在正式仓库地址公布前，请直接复制本页「提示词模板」，效果等价。')
            .fontSize(fsz(11)).fontColor(ACCENT).lineHeight(17).width('100%')
        }
        .width('100%')
        .padding(16)
        .backgroundColor(CARD)
        .borderRadius(18)
        .alignItems(HorizontalAlign.Start)

        Row().height(12)
      }
      .padding({ left: 16, right: 16, top: 16, bottom: 24 })
      .alignItems(HorizontalAlign.Start)
    }
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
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
            Text('星枢').fontSize(fsz(22)).fontWeight(FontWeight.Bold).fontColor(ACCENT)
            Text('StarPivot').fontSize(fsz(12)).fontColor(MUTED)
          }
          .alignItems(VerticalAlign.Bottom)
          Text('v' + (this.appVer.length > 0 ? this.appVer : '1.2.2') + ' · com.starpivot.hdctool.xs')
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
        }
        .width('100%')
        .padding(18)
        .backgroundColor(CARD)
        .borderRadius(18)

        Text('能力边界与 uid 2000(shell) 完全一致，不绕过系统权限模型。请在你自己拥有或已获授权的设备上使用。')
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
          // 启动模式：只留三个按钮
          Row({ space: 8 }) {
            this.ModeChip('自动', 'auto')
            this.ModeChip('仅电脑', 'pc')
            this.ModeChip('仅本机', 'local')
          }
          .width('100%')

          // 端口：网关 + hdcd，各一行
          Column({ space: 10 }) {
            Text('端口').fontSize(fsz(12)).fontColor(MUTED).width('100%')

            Row({ space: 8 }) {
              Text('网关').fontSize(fsz(12)).fontColor(TEXT).width(40)
              TextInput({ text: $$this.apiPort })
                .type(InputType.Number).width(88).height(34).fontSize(fsz(12))
                .backgroundColor(CARD2).fontColor(TEXT).borderRadius(10)
              Text((this.listenAll ? '0.0.0.0:' : '127.0.0.1:') + this.apiPort)
                .fontSize(fsz(10)).fontColor(MUTED).layoutWeight(1).maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .width('100%')

            Row({ space: 8 }) {
              Text('hdcd').fontSize(fsz(12)).fontColor(TEXT).width(40)
              TextInput({ text: $$this.hdcManual, placeholder: '0 = 自动' })
                .type(InputType.Number).width(88).height(34).fontSize(fsz(12))
                .backgroundColor(CARD2).fontColor(TEXT).borderRadius(10)
              Text('连不上时可手填，留 0 自动扫描')
                .fontSize(fsz(10)).fontColor(MUTED).layoutWeight(1).maxLines(2)
            }
            .width('100%')

            Row({ space: 8 }) {
              Button(this.linkBusy ? '应用中…' : '应用端口')
                .height(34).fontSize(fsz(12))
                .backgroundColor(ACCENT).fontColor(ON_ACCENT)
                .enabled(!this.linkBusy)
                .onClick(() => {
                  this.applyPorts();
                })
              Text('改网关卡会重启网关，XS工具箱要填同一个端口')
                .fontSize(fsz(10)).fontColor(MUTED).layoutWeight(1).maxLines(2)
            }
            .width('100%')
          }
          .width('100%')
          .padding(16)
          .backgroundColor(CARD)
          .borderRadius(18)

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

          Column({ space: 8 }) {
            Button('关闭星枢')
              .width('100%').height(42).fontSize(fsz(14)).fontWeight(FontWeight.Bold)
              .backgroundColor(DEL_BG).fontColor(DEL_TX)
              .onClick(() => {
                this.confirmShutdown();
              })
            Text('停止本地网关、后台保活与加强后台，然后退出应用')
              .fontSize(fsz(10)).fontColor(MUTED).width('100%')
          }
          .width('100%')
          .padding(16)
          .backgroundColor(CARD)
          .borderRadius(18)
          .alignItems(HorizontalAlign.Start)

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
      this.TabItem(0, '概览')
      this.TabItem(1, '功能')
      this.TabItem(2, '后台')
      this.CenterTabItem(3, 'AI', '指南')
      this.TabItem(4, '接口')
      this.TabItem(5, '关于')
    }
    .width('100%')
    .height(56 + this.insBot)
    .padding({ bottom: this.insBot })
    .backgroundColor(CARD)
    .border({ width: { top: 1 }, color: LINE })
    .zIndex(2)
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
        // 窄屏（手机）：底栏六个一级入口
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
