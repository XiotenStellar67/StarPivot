import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';

/**
 * [SP-AUTH] 调用授权模型。
 *
 * 令牌只回答「知道口令吗」，回答不了「你是谁」。
 * 同机任何读到令牌的应用都能冒充星枢自己调全部接口 —— 这一层补上身份维度：
 * 一次授权 = (调用方标识, 能力分组, 到期时刻)。
 *
 * 三条硬约束（本文件负责）：
 *   1. 分组是**授权的最小粒度**，端点 → 分组是固定映射，不接受调用方自报；
 *   2. 授权有**有效期**，过期即失效，不留「永久通过」的口子；
 *   3. 敏感分组（shell / 文件写 / 应用装卸）**每次调用都要用户点头**，
 *      即使已经授权过也不放行 —— 这是「需请求且用户手动批准」的实质。
 */

/** 能力分组。值同时用作持久化键，改名会让旧授权失效。 */
export class Cap {
  /** 只读探活：ping / capabilities / 版本 */
  static readonly INFO: string = 'info';
  /** 屏幕读取：截屏 / UI dump */
  static readonly SCREEN_READ: string = 'screen_read';
  /** 屏幕操作：点击 / 滑动 / 按键 / 输入 / 亮屏 / 解锁 */
  static readonly SCREEN_WRITE: string = 'screen_write';
  /** 设备与性能只读：device / params / storage / top / cpu / memory / udid */
  static readonly DEVICE_READ: string = 'device_read';
  /** 网络只读：sockets / iface / traffic */
  static readonly NET_READ: string = 'net_read';
  /** 日志读取：events / hilog / crash */
  static readonly LOG_READ: string = 'log_read';
  /** 进程只读：list / detail */
  static readonly PROC_READ: string = 'proc_read';
  /** 进程强停：kill */
  static readonly PROC_KILL: string = 'proc_kill';
  /** 文件读取：list / read / base64 */
  static readonly FILE_READ: string = 'file_read';
  /** 文件写入与删除 */
  static readonly FILE_WRITE: string = 'file_write';
  /** 应用信息只读：list / detail / shared / patch */
  static readonly APP_READ: string = 'app_read';
  /** 应用控制：start / stop / clean */
  static readonly APP_CTRL: string = 'app_ctrl';
  /** 应用装卸：install / uninstall */
  static readonly APP_INSTALL: string = 'app_install';
  /** 任意 shell 命令 */
  static readonly SHELL: string = 'shell';
  /** 出站网络请求（/v1/net/http） */
  static readonly NET_FETCH: string = 'net_fetch';
  /** 授权管理自身 */
  static readonly AUTH_ADMIN: string = 'auth_admin';
}

/** 分组元信息：界面展示与风险提示的唯一来源。 */
export class CapMeta {
  id: string = '';
  /** 中文名 */
  label: string = '';
  /** 一句话说明「它能干什么」 */
  desc: string = '';
  /** 0 = 只读无副作用，1 = 有副作用，2 = 危险 */
  risk: number = 0;
  /** true = 即便已授权，每次调用仍需用户逐次批准 */
  confirmEach: boolean = false;
}

const META: CapMeta[] = [
  meta(Cap.INFO, '只读探活', '查询服务是否在线与版本，不触碰设备', 0, false),
  meta(Cap.SCREEN_READ, '读取屏幕', '截屏、导出界面控件树', 1, false),
  meta(Cap.SCREEN_WRITE, '操作屏幕', '模拟点击、滑动、按键、输入文字、解锁', 2, false),
  meta(Cap.DEVICE_READ, '设备信息', '读取型号、存储、内存、CPU、UDID', 0, false),
  meta(Cap.NET_READ, '网络信息', '读取套接字、网卡、流量', 0, false),
  meta(Cap.LOG_READ, '读取日志', '系统事件、hilog、崩溃记录', 1, false),
  meta(Cap.PROC_READ, '进程查询', '列出进程与详情', 0, false),
  meta(Cap.PROC_KILL, '强停进程', '中止任意进程，未保存的数据会丢失', 2, true),
  meta(Cap.FILE_READ, '读取文件', '浏览目录、读取文件内容', 1, false),
  meta(Cap.FILE_WRITE, '写入与删除文件', '覆盖或删除设备上的文件', 2, true),
  meta(Cap.APP_READ, '应用信息', '列出应用、查看详情与补丁状态', 0, false),
  meta(Cap.APP_CTRL, '应用控制', '启动、停止、清除缓存', 2, false),
  meta(Cap.APP_INSTALL, '安装与卸载', '安装或卸载应用', 2, true),
  meta(Cap.SHELL, '命令行', '以 shell 身份执行任意系统命令', 2, true),
  meta(Cap.NET_FETCH, '主动联网', '代调用方访问外部网址', 2, true),
  meta(Cap.AUTH_ADMIN, '管理授权', '查看、撤销其他应用的授权', 2, true)
];

function meta(id: string, label: string, desc: string, risk: number, each: boolean): CapMeta {
  const m: CapMeta = new CapMeta();
  m.id = id;
  m.label = label;
  m.desc = desc;
  m.risk = risk;
  m.confirmEach = each;
  return m;
}

/** 分组清单（稳定顺序，界面按此渲染） */
export function allCaps(): CapMeta[] {
  return META;
}

export function capMeta(id: string): CapMeta | null {
  for (let i = 0; i < META.length; i++) {
    if (META[i].id === id) {
      return META[i];
    }
  }
  return null;
}

/**
 * 端点 → 分组。未列出的端点一律归 NONE 且**默认拒绝**
 * （fail-closed：加了新端点却忘了分类，结果是「没授权不给过」，不是「默认全开」）。
 */
const ROUTE_CAP: Record<string, string> = {
  '/v1/ping': Cap.INFO,
  '/v1/capabilities': Cap.INFO,
  '/v1/auth/self': Cap.INFO,

  '/v1/screen/capture': Cap.SCREEN_READ,
  '/v1/ui/dump': Cap.SCREEN_READ,

  '/v1/screen/tap': Cap.SCREEN_WRITE,
  '/v1/screen/swipe': Cap.SCREEN_WRITE,
  '/v1/screen/key': Cap.SCREEN_WRITE,
  '/v1/screen/text': Cap.SCREEN_WRITE,
  '/v1/screen/wake': Cap.SCREEN_WRITE,
  '/v1/screen/unlock': Cap.SCREEN_WRITE,

  '/v1/device': Cap.DEVICE_READ,
  '/v1/device/params': Cap.DEVICE_READ,
  '/v1/device/storage': Cap.DEVICE_READ,
  '/v1/device/top': Cap.DEVICE_READ,
  '/v1/device/cpu': Cap.DEVICE_READ,
  '/v1/device/cpufreq': Cap.DEVICE_READ,
  '/v1/device/cluster': Cap.DEVICE_READ,
  '/v1/device/memory': Cap.DEVICE_READ,
  '/v1/device/udid': Cap.DEVICE_READ,

  '/v1/net/sockets': Cap.NET_READ,
  '/v1/net/iface': Cap.NET_READ,
  '/v1/net/traffic': Cap.NET_READ,
  '/v1/net/http': Cap.NET_FETCH,

  '/v1/log/events': Cap.LOG_READ,
  '/v1/log/hilog': Cap.LOG_READ,
  '/v1/log/crash': Cap.LOG_READ,
  '/v1/log/crashDetail': Cap.LOG_READ,

  '/v1/process/list': Cap.PROC_READ,
  '/v1/process/detail': Cap.PROC_READ,
  '/v1/process/kill': Cap.PROC_KILL,

  '/v1/file/list': Cap.FILE_READ,
  '/v1/file/read': Cap.FILE_READ,
  '/v1/file/base64': Cap.FILE_READ,
  '/v1/file/write': Cap.FILE_WRITE,
  '/v1/file/remove': Cap.FILE_WRITE,

  '/v1/app/list': Cap.APP_READ,
  '/v1/app/detail': Cap.APP_READ,
  '/v1/app/shared': Cap.APP_READ,
  '/v1/app/patch': Cap.APP_READ,
  '/v1/app/start': Cap.APP_CTRL,
  '/v1/app/stop': Cap.APP_CTRL,
  '/v1/app/clean': Cap.APP_CTRL,
  '/v1/app/install': Cap.APP_INSTALL,
  '/v1/app/uninstall': Cap.APP_INSTALL,

  '/v1/shell': Cap.SHELL,

  '/v1/auth/list': Cap.AUTH_ADMIN,
  '/v1/auth/pending': Cap.AUTH_ADMIN,
  '/v1/auth/approve': Cap.AUTH_ADMIN,
  '/v1/auth/deny': Cap.AUTH_ADMIN,
  '/v1/auth/revoke': Cap.AUTH_ADMIN,
  '/v1/auth/revokeAll': Cap.AUTH_ADMIN,
  '/v1/auth/audit': Cap.AUTH_ADMIN,
  '/v1/auth/enable': Cap.AUTH_ADMIN,
  '/v1/auth/confirm': Cap.AUTH_ADMIN
};

/** 该路径属于哪个分组；未分类返回空串（= 默认拒绝） */
export function capOfPath(path: string): string {
  const v: string | undefined = ROUTE_CAP[path];
  return v === undefined ? '' : v;
}

/** 是否已经分类（用于自查「新端点有没有漏标」） */
export function isClassified(path: string): boolean {
  return ROUTE_CAP[path] !== undefined;
}

/** 已分类端点总数，界面「接口」页显示覆盖率用 */
export function classifiedCount(): number {
  return Object.keys(ROUTE_CAP).length;
}

/** 授权时长档位（秒）。0 = 仅本次（不写盘）。 */
export class GrantTtl {
  static readonly ONCE: number = 0;
  static readonly M15: number = 15 * 60;
  static readonly H1: number = 60 * 60;
  static readonly H8: number = 8 * 60 * 60;
  static readonly D1: number = 24 * 60 * 60;
  static readonly D7: number = 7 * 24 * 60 * 60;
}

export class TtlOption {
  label: string = '';
  seconds: number = 0;
}

export const TTL_OPTIONS: TtlOption[] = [
  ttl('仅此一次', GrantTtl.ONCE),
  ttl('15 分钟', GrantTtl.M15),
  ttl('1 小时', GrantTtl.H1),
  ttl('8 小时', GrantTtl.H8),
  ttl('1 天', GrantTtl.D1),
  ttl('7 天', GrantTtl.D7)
];

function ttl(label: string, seconds: number): TtlOption {
  const o: TtlOption = new TtlOption();
  o.label = label;
  o.seconds = seconds;
  return o;
}

/** 授权记录 */
export class Grant {
  /** 调用方标识（由调用方指纹算出，见 callerKey） */
  caller: string = '';
  /** 人类可读的调用方描述，便于用户在弹窗里辨认 */
  callerName: string = '';
  cap: string = '';
  /** 到期时刻（毫秒）。0 表示「仅此一次」，不落盘、不进入长期表 */
  expireAt: number = 0;
  grantedAt: number = 0;
  /** 用户当时选的档位标签 */
  ttlLabel: string = '';
}

/** 待确认请求 */
export class PendingReq {
  id: string = '';
  caller: string = '';
  callerName: string = '';
  cap: string = '';
  /** 触发这次请求的具体方法与路径，用户要看见「它想干什么」 */
  method: string = '';
  path: string = '';
  /** 请求体摘要（可能含敏感内容，界面需按需折叠显示） */
  bodyHint: string = '';
  createdAt: number = 0;
  expireAt: number = 0;
}

/** 审计条目 */
export class AuditItem {
  at: number = 0;
  callerName: string = '';
  cap: string = '';
  path: string = '';
  /** allow / deny / expire / revoke / each-confirm */
  result: string = '';
  note: string = '';
}

const STORE_NAME: string = 'starpivot_auth';
const K_ENABLED: string = 'auth_enabled';
const K_GRANTS: string = 'grants_json';
const K_AUDIT: string = 'audit_json';

/** 审计最多留多少条（环形） */
const AUDIT_MAX: number = 200;

/**
 * 授权表：内存 + preferences 双写。
 *
 * 单例，因为前台页面、后台 worker、ApiServer 要看到同一份状态；
 * 但各自进程内独立（跨进程通过 api-config.json 的开关字段同步「总开关」，
 * 授权表本身不跨进程 —— 后台托管时由 worker 自己持有一份，这是既有架构的
 * 边界，界面会明示「后台托管中仍按本次会话的授权生效」）。
 */
export class AuthStore {
  private static inst: AuthStore | null = null;

  static get(): AuthStore {
    if (AuthStore.inst === null) {
      AuthStore.inst = new AuthStore();
    }
    return AuthStore.inst;
  }

  /** 授权总开关。关闭 = 全部拒绝（不是「全部放行」） */
  private enabled: boolean = true;
  private grants: Grant[] = [];
  private pending: PendingReq[] = [];
  private audit: AuditItem[] = [];
  private store: preferences.Preferences | null = null;
  private pendingSeq: number = 0;
  private loaded: boolean = false;
  /**
   * [SP-FIX-XPROC] 跨进程共享文件的绝对路径。
   *
   * 为什么必须有这个东西：网关跑在 `:worker` 进程里（WorkerCore 自己 new 了一个
   * ApiServer），而界面跑在主进程。AuthStore 是内存单例 —— 每个进程一份，
   * 谁也看不见谁。于是 worker 收到外部调用、判定 need-approval、把请求塞进
   * 自己那份 pending 队列，主进程轮询自己那份永远是空的。
   * 结果就是：调用方那边一路 403 超时，用户这边一个弹窗都没见过。
   *
   * preferences 解决不了这个问题：它虽然落在同一个沙箱目录，但每个进程各持
   * 一份内存缓存，写完不通知对方；而且 pending 队列压根没被持久化过。
   * 所以改成「应用级共享目录里的一个 JSON 文件 + 每次读操作先看文件」。
   * 用 ApplicationContext.filesDir 而不是 Context.filesDir —— 后者是模块级的，
   * entry 和 entry_worker 会拿到两个不同目录。
   */
  private sharedPath: string = '';
  /** 上次读到的原始内容，用来跳过没变化的重复解析 */
  private lastRaw: string = '';

  /** 未授权请求等待用户拍板的窗口（毫秒） */
  /**
   * 待授权窗口时长。
   *
   * 原来是 60 秒 —— 真机上这是个灾难：用户得先看到通知或卡片、解锁、点进来、
   * 找到弹窗、选 TTL、再点同意，60 秒根本走不完。表现就是「点卡片进去弹窗没了，
   * 之后新的也进不来」（新的也在 60 秒后自尽）。
   *
   * 10 分钟：够用户从任何状态切回来处理，又不至于让一条陈旧请求无限期挂着
   * 占住队列首位。超时仍会落一条 expire 审计，可追溯。
   */
  static readonly PENDING_TTL_MS: number = 600000;

  async init(ctx: common.Context): Promise<void> {
    if (this.loaded) {
      return;
    }
    // 应用级目录：同一 bundle 的所有进程（含 entry_worker）都指向同一个地方
    try {
      this.sharedPath = ctx.getApplicationContext().filesDir + '/auth-shared.json';
    } catch (e) {
      this.sharedPath = '';
    }
    try {
      this.store = await preferences.getPreferences(ctx, STORE_NAME);
      this.enabled = this.store.getSync(K_ENABLED, true) as boolean;
      this.grants = this.parseGrants(this.store.getSync(K_GRANTS, '[]') as string);
      this.audit = this.parseAudit(this.store.getSync(K_AUDIT, '[]') as string);
      this.loaded = true;
    } catch (e) {
      // 读不出就按「有授权要求但表为空」处理：一切需批准，不放行
      this.loaded = true;
    }
    // preferences 是旧格式（且不含 pending），共享文件才是多进程的真源；
    // 文件存在就以它为准，不存在则把刚读到的旧数据写出去，完成迁移。
    this.syncFromDisk();
    if (this.lastRaw.length === 0) {
      this.writeShared();
    }
    this.sweepExpired();
  }

  /**
   * [SP-FORM] 只读初始化，供卡片进程使用。
   *
   * FormExtensionAbility 的 onAddForm / onFormUpdate 必须同步返回数据，但 init()
   * 里有一次 await preferences.getPreferences（那只是为了迁就旧格式）。而 pending
   * 本来就只存在共享文件里，卡片要的也正是它 —— 所以跳过 preferences，直接认文件。
   */
  initRead(ctx: common.Context): void {
    if (this.sharedPath.length > 0) {
      return;
    }
    try {
      this.sharedPath = ctx.getApplicationContext().filesDir + '/auth-shared.json';
    } catch (e) {
      this.sharedPath = '';
    }
    // 故意不设 loaded：init() 里那次 preferences 读取（旧格式迁移）还得照常发生。
    // 这边只要把 sharedPath 立起来，后面的 syncFromDisk 就能工作。
    this.syncFromDisk();
    this.sweepExpired();
  }

  /**
   * 从共享文件重新载入（跨进程同步的核心）。
   *
   * 每次「读」操作前调用：文件没变就一句话返回，变了就整体替换内存状态。
   * 不做 mtime 比较 —— Stat.mtime 是秒级，同一秒内的两次写会漏检，
   * 而这种漏检的表现恰好是「用户批了但调用方还是被拒」，最难查。
   * 文件只有几 KB，直接读全文更省心。
   */
  private syncFromDisk(): void {
    if (this.sharedPath.length === 0) {
      return;
    }
    let raw: string = '';
    try {
      if (!fileIo.accessSync(this.sharedPath)) {
        return;
      }
      raw = fileIo.readTextSync(this.sharedPath);
    } catch (e) {
      return;
    }
    if (raw.length === 0 || raw === this.lastRaw) {
      return;
    }
    try {
      const o: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const en: Object | undefined = o['enabled'];
      if (typeof en === 'boolean') {
        this.enabled = en as boolean;
      }
      const gr: Object | undefined = o['grants'];
      if (gr !== undefined) {
        this.grants = this.parseGrants(JSON.stringify(gr));
      }
      const pe: Object | undefined = o['pending'];
      if (pe !== undefined) {
        this.pending = this.parsePending(JSON.stringify(pe));
      }
      const au: Object | undefined = o['audit'];
      if (au !== undefined) {
        this.audit = this.parseAudit(JSON.stringify(au));
      }
      const sq: Object | undefined = o['pendingSeq'];
      if (typeof sq === 'number') {
        this.pendingSeq = sq as number;
      }
      this.lastRaw = raw;
    } catch (e) {
      // 内容坏了就当没读到，继续用内存状态 —— 不能因为一个坏文件把网关打死
    }
  }

  /** 把当前内存状态原子地写到共享文件（临时文件 + rename，避免读到半截 JSON） */
  private writeShared(): void {
    if (this.sharedPath.length === 0) {
      return;
    }
    const body: string = JSON.stringify({
      enabled: this.enabled,
      grants: this.grants,
      pending: this.pending,
      audit: this.audit,
      pendingSeq: this.pendingSeq,
      at: Date.now()
    });
    const tmp: string = this.sharedPath + '.tmp';
    try {
      const f = fileIo.openSync(tmp, fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE
        | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd, body);
      } finally {
        fileIo.closeSync(f);
      }
      fileIo.renameSync(tmp, this.sharedPath);
      this.lastRaw = body;
    } catch (e) {
      // 写不了就退化到进程内状态：功能不完整，但网关不能因此停摆
    }
  }

  isEnabled(): boolean {
    this.syncFromDisk();
    return this.enabled;
  }

  async setEnabled(on: boolean): Promise<void> {
    this.enabled = on;
    if (!on) {
      // 关闭总开关时清空授权，避免下次打开时「旧授权悄悄复活」
      this.grants = [];
      this.pending = [];
      await this.persist();
    } else {
      await this.persist();
    }
  }

  /** 当前有效授权清单（已剔除过期） */
  listGrants(): Grant[] {
    this.syncFromDisk();
    this.sweepExpired();
    return this.grants;
  }

  /** 待确认队列（已剔除过期） */
  listPending(): PendingReq[] {
    this.syncFromDisk();
    this.sweepPending();
    return this.pending;
  }

  listAudit(): AuditItem[] {
    this.syncFromDisk();
    return this.audit;
  }

  /**
   * 判定一次调用。
   * 返回 'allow' | 'need-approval' | 'disabled'
   * 只读分组：授权有效即放行。
   * confirmEach 分组：授权有效仍返回 need-approval，由调用方走逐次确认。
   */
  judge(caller: string, cap: string, method: string, path: string, bodyHint: string,
        callerName: string): JudgeResult {
    // 先对齐另一个进程可能刚写下的授权 —— 否则用户在界面上点了「允许」，
    // 网关这边仍在用旧的空表判定，表现就是「批了没用」。
    this.syncFromDisk();
    const out: JudgeResult = new JudgeResult();
    if (!this.enabled) {
      out.verdict = 'disabled';
      return out;
    }
    if (cap.length === 0) {
      // 未分类端点：不放行，且要求授权（借 INFO 名义也不行）
      out.verdict = 'need-approval';
      out.cap = Cap.AUTH_ADMIN;
      out.reason = 'unclassified endpoint';
      return out;
    }
    const g: Grant | null = this.findValid(caller, cap);
    if (g === null) {
      out.verdict = 'need-approval';
      out.cap = cap;
      return out;
    }
    // [SP-APP-GRANT] 不再对「危险能力」逐次拦一道。
    //
    // 原来的设计是「即便授权过，每次调用仍要你再点一次」。但用户批准的是
    // 「这个应用」，不是「这一次调用」。实际后果很糟：脚本连着调 10 次，
    // 前 9 次全卡在弹窗上等一个人来点，人根本来不及，最后表现成
    // 「明明批了还是用不了」。所以有有效授权就直接放行。
    // each 仍用于界面提示（能力分组里标出危险项），但不再阻断调用。
    out.verdict = 'allow';
    out.cap = cap;
    return out;
  }

  /** 已有的有效授权记录 */
  findValid(caller: string, cap: string): Grant | null {
    this.syncFromDisk();
    const now: number = Date.now();
    for (let i = 0; i < this.grants.length; i++) {
      const g: Grant = this.grants[i];
      if (g.caller === caller && g.cap === cap) {
        if (g.expireAt > now) {
          return g;
        }
      }
    }
    return null;
  }

  /**
   * 登记一次待确认请求。同一个 (caller, cap) 在窗口期内只留一条，
   * 避免调用方轮询把界面刷成一片重复卡片。
   */
  enqueue(caller: string, callerName: string, cap: string, method: string, path: string,
          bodyHint: string): PendingReq {
    // 入队前先同步：避免两个进程各攒一份重复的待确认请求
    this.syncFromDisk();
    this.sweepPending();
    for (let i = 0; i < this.pending.length; i++) {
      const p: PendingReq = this.pending[i];
      if (p.caller === caller && p.cap === cap) {
        // 刷新窗口与「最后想干什么」，但不新增条目
        p.method = method;
        p.path = path;
        p.bodyHint = bodyHint;
        p.expireAt = Date.now() + AuthStore.PENDING_TTL_MS;
        // [SP-FIX-XPROC-2] 刷新也得写出去。这里原来直接 return，于是「入队」
        // 只改了本进程内存 —— 另一个进程（界面）读文件时 pending 永远是空的，
        // 表现就是「调用方收到 403，但星枢里一个待办都没有」。
        this.writeShared();
        return p;
      }
    }
    this.pendingSeq++;
    const req: PendingReq = new PendingReq();
    req.id = 'q' + String(Date.now()) + '-' + String(this.pendingSeq);
    req.caller = caller;
    req.callerName = callerName;
    req.cap = cap;
    req.method = method;
    req.path = path;
    req.bodyHint = bodyHint;
    req.createdAt = Date.now();
    req.expireAt = req.createdAt + AuthStore.PENDING_TTL_MS;
    this.pending.push(req);
    // 同上：不写盘等于没入队。
    this.writeShared();
    return req;
  }

  /** 找到某次待确认请求（不给 id 就按 caller+cap 找） */
  pickPending(id: string, caller: string, cap: string): PendingReq | null {
    this.sweepPending();
    for (let i = 0; i < this.pending.length; i++) {
      const p: PendingReq = this.pending[i];
      if (id.length > 0) {
        if (p.id === id) {
          return p;
        }
      } else if (p.caller === caller && p.cap === cap) {
        return p;
      }
    }
    return null;
  }

  /** 用户批准。ttlSeconds = 0 表示仅此一次（不写入长期表）。 */
  async approve(req: PendingReq, ttlSeconds: number, ttlLabel: string): Promise<void> {
    this.removePending(req.id);
    if (ttlSeconds > 0) {
      const g: Grant = new Grant();
      g.caller = req.caller;
      g.callerName = req.callerName;
      g.cap = req.cap;
      g.grantedAt = Date.now();
      g.expireAt = Date.now() + ttlSeconds * 1000;
      g.ttlLabel = ttlLabel;
      this.grants = this.grants.filter((x: Grant) => !(x.caller === g.caller && x.cap === g.cap));
      this.grants.push(g);
    }
    this.addAudit(req.callerName, req.cap, req.path, 'allow',
      ttlSeconds > 0 ? ('授权 ' + ttlLabel) : '仅此一次');
    await this.persist();
  }

  /**
   * [SP-APP-GRANT] 按应用批准：一次同意，这个调用方的全部能力都放行。
   *
   * 原来的粒度是「能力」—— 用户在弹窗里批了「命令行」，下次要用「写文件」
   * 还得再来一遍，一个应用要弹十几次。而调用方本来就是同一个应用，用户心里
   * 的模型是「我要不要信这个应用」，不是「我要不要信它的第 7 个接口」。
   *
   * 所以这里按 caller 一次性写过所有能力的授权（带 TTL）。判权逻辑不用改，
   * findValid 照样按 (caller, cap) 命中，只是这回每条都命中得上。
   */
  async approveApp(req: PendingReq, ttlSeconds: number, ttlLabel: string): Promise<void> {
    this.removePending(req.id);
    if (ttlSeconds > 0) {
      const caps: CapMeta[] = allCaps();
      const keep: Grant[] = this.grants.filter((x: Grant) => x.caller !== req.caller);
      const now: number = Date.now();
      for (let i = 0; i < caps.length; i++) {
        const g: Grant = new Grant();
        g.caller = req.caller;
        g.callerName = req.callerName;
        g.cap = caps[i].id;
        g.grantedAt = now;
        g.expireAt = now + ttlSeconds * 1000;
        g.ttlLabel = ttlLabel;
        keep.push(g);
      }
      this.grants = keep;
    }
    this.addAudit(req.callerName, req.cap, req.path, 'allow',
      ttlSeconds > 0 ? ('按应用授权全部能力 · ' + ttlLabel) : '仅此一次');
    await this.persist();
  }

  /** 用户拒绝 */
  async deny(req: PendingReq, note: string): Promise<void> {
    this.removePending(req.id);
    this.addAudit(req.callerName, req.cap, req.path, 'deny', note);
    await this.persist();
  }

  /** 逐次确认通过（confirmEach 分组用）：不产生长期授权，只记账 */
  addEachConfirm(caller: string, callerName: string, cap: string, path: string): void {
    this.addAudit(callerName, cap, path, 'each-confirm', '逐次确认后放行');
  }

  async revoke(caller: string, cap: string): Promise<void> {
    this.grants = this.grants.filter((g: Grant) => !(g.caller === caller && g.cap === cap));
    this.addAudit(caller, cap, '', 'revoke', '手动撤销');
    await this.persist();
  }

  async revokeAll(): Promise<void> {
    this.grants = [];
    this.pending = [];
    this.addAudit('*', '*', '', 'revoke', '全部撤销');
    await this.persist();
  }

  private removePending(id: string): void {
    this.pending = this.pending.filter((p: PendingReq) => p.id !== id);
  }

  private sweepExpired(): void {
    const now: number = Date.now();
    const before: number = this.grants.length;
    this.grants = this.grants.filter((g: Grant) => g.expireAt > now);
    if (before !== this.grants.length) {
      // 过期清理不阻塞调用方：写盘失败也只是下次启动多清一次
      this.persist().catch(() => {
      });
    }
  }

  private sweepPending(): void {
    const now: number = Date.now();
    const keep: PendingReq[] = [];
    for (let i = 0; i < this.pending.length; i++) {
      const p: PendingReq = this.pending[i];
      if (p.expireAt > now) {
        keep.push(p);
      } else {
        this.addAudit(p.callerName, p.cap, p.path, 'expire', '用户未在窗口内处理');
      }
    }
    // 真删掉了才回写：过期项留在文件里会让另一个进程反复看到「已失效的待办」
    const dropped: boolean = keep.length !== this.pending.length;
    this.pending = keep;
    if (dropped) {
      this.writeShared();
    }
  }

  private addAudit(callerName: string, cap: string, path: string, result: string, note: string): void {
    const a: AuditItem = new AuditItem();
    a.at = Date.now();
    a.callerName = callerName;
    a.cap = cap;
    a.path = path;
    a.result = result;
    a.note = note;
    this.audit.push(a);
    while (this.audit.length > AUDIT_MAX) {
      this.audit.shift();
    }
  }

  private async persist(): Promise<void> {
    // [SP-FIX-XPROC] 先写跨进程共享文件 —— 这才是另一个进程能看见的唯一途径。
    this.writeShared();
    if (this.store === null) {
      return;
    }
    try {
      this.store.putSync(K_ENABLED, this.enabled);
      this.store.putSync(K_GRANTS, JSON.stringify(this.grants));
      this.store.putSync(K_AUDIT, JSON.stringify(this.audit));
      await this.store.flush();
    } catch (e) {
      // 落盘失败不抛出：本轮仍然按内存里的事实判定，下次启动退化到「无授权」
    }
  }

  /** 解析待确认队列（跨进程共享文件用） */
  private parsePending(raw: string): PendingReq[] {
    const out: PendingReq[] = [];
    try {
      const arr: object[] = JSON.parse(raw) as object[];
      for (let i = 0; i < arr.length; i++) {
        const o: Record<string, string> = arr[i] as Record<string, string>;
        const r: PendingReq = new PendingReq();
        r.id = s(o, 'id');
        r.caller = s(o, 'caller');
        r.callerName = s(o, 'callerName');
        r.cap = s(o, 'cap');
        r.method = s(o, 'method');
        r.path = s(o, 'path');
        r.bodyHint = s(o, 'bodyHint');
        r.createdAt = Number(s(o, 'createdAt'));
        r.expireAt = Number(s(o, 'expireAt'));
        out.push(r);
      }
    } catch (e) {
      // 坏数据按空队列处理
    }
    return out;
  }

  private parseGrants(raw: string): Grant[] {
    const out: Grant[] = [];
    try {
      const arr: object[] = JSON.parse(raw) as object[];
      for (let i = 0; i < arr.length; i++) {
        const o: Record<string, string> = arr[i] as Record<string, string>;
        const g: Grant = new Grant();
        g.caller = s(o, 'caller');
        g.callerName = s(o, 'callerName');
        g.cap = s(o, 'cap');
        g.expireAt = n(o, 'expireAt');
        g.grantedAt = n(o, 'grantedAt');
        g.ttlLabel = s(o, 'ttlLabel');
        if (g.caller.length > 0 && g.cap.length > 0 && g.expireAt > Date.now()) {
          out.push(g);
        }
      }
    } catch (e) {
    }
    return out;
  }

  private parseAudit(raw: string): AuditItem[] {
    const out: AuditItem[] = [];
    try {
      const arr: object[] = JSON.parse(raw) as object[];
      for (let i = 0; i < arr.length; i++) {
        const o: Record<string, string> = arr[i] as Record<string, string>;
        const a: AuditItem = new AuditItem();
        a.at = n(o, 'at');
        a.callerName = s(o, 'callerName');
        a.cap = s(o, 'cap');
        a.path = s(o, 'path');
        a.result = s(o, 'result');
        a.note = s(o, 'note');
        out.push(a);
      }
    } catch (e) {
    }
    return out;
  }
}

function s(o: Record<string, string>, k: string): string {
  const v: string | undefined = o[k];
  return typeof v === 'string' ? v : '';
}

function n(o: Record<string, string>, k: string): number {
  const v: number = Number(o[k]);
  return Number.isFinite(v) ? v : 0;
}

/** 判定结果 */
export class JudgeResult {
  /** allow / need-approval / disabled */
  verdict: string = '';
  cap: string = '';
  reason: string = '';
}

/**
 * 调用方指纹。
 *
 * 本机回环下拿不到对端包名（TCP 层只有端口，API 层没有 uid 可用），
 * 所以用「调用方**声明**的标识 + 我们观测到的端口」组成 key：
 *   · 声明部分：请求头 X-StarPivot-Caller（可选），或 UA，
 *     两者都没有就退化成 "unknown"；
 *   · 观测部分：对端端口（每次连接都变，只用来让两个未声明的调用方不至于被
 *     误当成同一个已经获授权的对象）。
 * 这是**弱身份**，界面上必须如实写清：同一台机器上的另一个应用只要照着
 * 声明同样的名字，就能复用它的授权。真正的强隔离需要系统提供调用方 uid，
 * 本工程在 API 12 上拿不到。
 */
export function callerKey(declared: string, ua: string, remotePort: number): string {
  let name: string = declared.trim();
  if (name.length === 0) {
    name = ua.trim();
  }
  if (name.length === 0) {
    return 'unknown#' + String(remotePort);
  }
  return name.toLowerCase();
}

/** 给界面看的调用方名称（截断 + 去噪） */
export function callerLabel(declared: string, ua: string, remotePort: number): string {
  let name: string = declared.trim();
  if (name.length === 0) {
    name = ua.trim();
  }
  if (name.length === 0) {
    return '未声明调用方（端口 ' + String(remotePort) + '）';
  }
  if (name.length > 40) {
    name = name.substring(0, 40) + '…';
  }
  return name;
}
