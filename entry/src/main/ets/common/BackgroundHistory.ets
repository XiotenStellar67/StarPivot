import { fileIo as fs } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';

/**
 * 后台事件历史（有界、追加式、单写者）。
 *
 * ── 为什么要有这个文件 ────────────────────────────────────────────────
 * `judgeLiveness()` 已经能分出 frozen / stalled / expired / broken 这些状态，
 * 判断做得很细，但那个结论**每 1.5 秒就被下一次覆盖**：
 * 用户来问「刚才怎么断了」的时候，现场早就没了。
 * 这是整条诊断链里唯一一处「算得很细却留不下来」的环节。
 *
 * ── 为什么单独一个文件，不塞进 background-status.json ──────────────────
 * 状态文件由 worker 每 2 秒整份重写一次（HEARTBEAT_MS = 2000），一天 43200 次。
 * 序列化后约 0.7 KB，已经是一天约 30 MB 的写放大。如果再把 120 条历史
 * （约 13 KB）塞进同一个对象里，就变成每天 550 MB ——
 * 为了一件「一天可能只发生几次」的事，把没变的事实重复写四万次。
 *
 * 所以：状态文件保持现状（2 秒一写，语义不动），历史单独用 jsonl 追加。
 * 追加一行是 O(1)，不需要读改写，不需要重写整个数组；
 * 而且即使写坏，也只坏最后一行，前面的都还能读。
 *
 * ── 单写者纪律 ─────────────────────────────────────────────────────
 * 这个文件**只由主模块（host）写**。worker 不碰它。
 * 理由与 background-status.json 相反（那边是 worker 写、主模块只读）：
 * 两个进程都写同一个文件，在没有跨进程锁的前提下必然互相覆盖。
 * 代价是 worker「自己优雅退出」这一刻主模块看不到实时事件 ——
 * 解法是推断式补记：主模块下次判活发现心跳停了/running=false 时补一条，
 * 并显式标记 inferred=true，说明这不是当事人自报的。
 *
 * ── 键值白名单 ─────────────────────────────────────────────────────
 * kind 不在 EV_KINDS 里的一律归 unknown，不原样透传。
 * 这是为了防止「旧版本写的新值」被当前版本当成有效事件解读。
 */

// ── 事件类型白名单 ──────────────────────────────────────────────────
export const EV_ACTIVATED: string = 'activated';
export const EV_STOPPED: string = 'stopped';
export const EV_FROZEN_SUSPECT: string = 'frozen-suspect';
export const EV_HEARTBEAT_STALE: string = 'heartbeat-stale';
export const EV_RECOVERED: string = 'recovered';
export const EV_SERVING_ON: string = 'serving-on';
export const EV_SERVING_OFF: string = 'serving-off';
export const EV_INSTALLED: string = 'installed';
export const EV_INSTALL_FAILED: string = 'install-failed';
export const EV_EXPIRED: string = 'expired';
export const EV_STATUS_CORRUPTED: string = 'status-corrupted';
export const EV_STATUS_REWOUND: string = 'status-rewound';
export const EV_UNKNOWN: string = 'unknown';

export const EV_KINDS: string[] = [
  EV_ACTIVATED, EV_STOPPED, EV_FROZEN_SUSPECT, EV_HEARTBEAT_STALE, EV_RECOVERED,
  EV_SERVING_ON, EV_SERVING_OFF, EV_INSTALLED, EV_INSTALL_FAILED, EV_EXPIRED,
  EV_STATUS_CORRUPTED, EV_STATUS_REWOUND, EV_UNKNOWN
];

// ── 记录者白名单 ────────────────────────────────────────────────────
/** 用户主动操作（点激活/停止） */
export const BY_USER: string = 'user';
/** 主模块根据心跳/探测推断出来的，不是当事人自报 */
export const BY_HOST: string = 'host';
/** 系统层面的观察（状态文件坏、时间回退） */
export const BY_SYSTEM: string = 'system';

export const HISTORY_FILE: string = 'background-history.jsonl';
/** 磁盘上限。超过它之后整份重写收缩一次 */
export const MAX_HISTORY: number = 120;
/** 界面展示上限（存与显分离：存 120、显 12） */
export const SHOW_HISTORY: number = 12;
/** 单条 detail 上限，防止一条错误把整行撑爆 */
export const MAX_DETAIL: number = 160;
/** 同一种事件在这个窗口内只记一条，避免每 1.5 秒轮询写几十条一样的 */
const DEDUP_MS: number = 30000;
/** 历史文件读取上限：正常 120 行约 20 KB，超过这个数说明被写坏了 */
const MAX_FILE_BYTES: number = 512 * 1024;
/** 行数超过上限 + 这个余量才触发收缩，避免每追加一条都重写 */
const TRIM_SLACK: number = 8;

/** 一条后台事件 */
export class BgEvent {
  /** 发生时刻（毫秒） */
  at: number = 0;
  /** 事件类型，取值见 EV_* */
  kind: string = EV_UNKNOWN;
  /** 谁记的，取值见 BY_* */
  by: string = BY_SYSTEM;
  /** 人话说明，界面直接显示 */
  detail: string = '';
  /** true = 这条不是当事人自报，而是从心跳/探测推断出来的 */
  inferred: boolean = false;
  // ── 事件发生时的最小事实快照：判「几点被冻结」只需要这几项 ──
  port: number = 0;
  state: string = '';
  heartbeatAt: number = 0;
}

/** 解析结果 */
export class HistoryLoad {
  events: BgEvent[] = [];
  /** 坏行数；-1 表示整份文件读不了（不是「没有事件」） */
  badLines: number = 0;
  bytes: number = -1;
}

/** 把一条外来对象归一成合法事件：不认识的值一律落到安全默认，绝不透传 */
function normalizeEvent(raw: BgEvent): BgEvent {
  const e: BgEvent = new BgEvent();
  e.at = (typeof raw.at === 'number' && Number.isFinite(raw.at) && raw.at > 0) ? raw.at : 0;
  e.kind = EV_KINDS.indexOf(raw.kind) >= 0 ? raw.kind : EV_UNKNOWN;
  e.by = (raw.by === BY_USER || raw.by === BY_HOST || raw.by === BY_SYSTEM) ? raw.by : BY_SYSTEM;
  e.detail = typeof raw.detail === 'string' ? raw.detail.substring(0, MAX_DETAIL) : '';
  e.inferred = raw.inferred === true;
  e.port = (typeof raw.port === 'number' && Number.isFinite(raw.port)) ? raw.port : 0;
  e.state = typeof raw.state === 'string' ? raw.state.substring(0, 32) : '';
  e.heartbeatAt = (typeof raw.heartbeatAt === 'number' && Number.isFinite(raw.heartbeatAt))
    ? raw.heartbeatAt : 0;
  return e;
}

/**
 * 逐行解析 jsonl。
 *
 * 坏行只丢这一行并计数，绝不因为一行坏掉就把整份当空 ——
 * 上一轮写盘被强杀时，坏掉的只会是最后一行，前面的历史仍然有效。
 * 这与「状态文件读不出来就说读不出来」是同一套诚实策略：
 * 既不做无根据的修复，也不假装干净。
 */
export function parseHistory(raw: string): HistoryLoad {
  const out: HistoryLoad = new HistoryLoad();
  out.bytes = raw.length;
  const lines: string[] = raw.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const t: string = lines[i].trim();
    if (t.length === 0) {
      continue;
    }
    try {
      const o: BgEvent = JSON.parse(t) as BgEvent;
      if (o === null || o === undefined || typeof o !== 'object') {
        out.badLines = out.badLines + 1;
        continue;
      }
      out.events.push(normalizeEvent(o));
    } catch (e) {
      out.badLines = out.badLines + 1;
    }
  }
  return out;
}

/** 按 at 倒序保留最新 N 条。按时间排序而不是按写入顺序，所以乱序写也正确 */
export function trimEvents(list: BgEvent[]): BgEvent[] {
  if (list.length <= MAX_HISTORY) {
    return list;
  }
  const sorted: BgEvent[] = list.slice(0);
  sorted.sort((a: BgEvent, b: BgEvent): number => b.at - a.at);
  return sorted.slice(0, MAX_HISTORY);
}

/**
 * 带随机后缀的临时文件名。
 *
 * 固定 `.tmp` 名只在「只有一个写者」时才安全。当前确实是单写者，
 * 但把这层假设隐藏起来会让将来加第二个写者时出现最难查的那类问题：
 * 两个进程互相截断 tmp，产出坏文件，症状是「界面偶尔显示状态异常」。
 * 加一个随机后缀的成本是零。
 */
function tmpName(path: string): string {
  const tag: string = Date.now().toString(36) + Math.floor(Math.random() * 1e6).toString(36);
  return path + '.' + tag + '.tmp';
}

/**
 * 整份重写（只用于收缩/轮转，不是常态路径）。
 * 先 fsync 再 rename：rename 只保证读者看不到半截，不保证内容已落盘。
 */
export function writeHistoryAtomic(path: string, list: BgEvent[]): void {
  let body: string = '';
  for (let i = 0; i < list.length; i++) {
    body += JSON.stringify(list[i]) + '\n';
  }
  const tmp: string = tmpName(path);
  const f: fs.File = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(f.fd, body);
    fs.fsyncSync(f.fd);
  } catch (e) {
    try {
      fs.closeSync(f);
    } catch (e2) {
    }
    try {
      fs.unlinkSync(tmp);
    } catch (e3) {
    }
    throw e as Error;
  }
  fs.closeSync(f);
  fs.renameSync(tmp, path);
}

/** 追加一行（常态路径，O(1)） */
export function appendEventRaw(path: string, e: BgEvent): void {
  const line: string = JSON.stringify(e) + '\n';
  const f: fs.File = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.APPEND);
  try {
    fs.writeSync(f.fd, line);
    fs.fsyncSync(f.fd);
  } finally {
    try {
      fs.closeSync(f);
    } catch (e) {
    }
  }
}

/**
 * 事件记录器。对外只有 record / load / recent 三个方法。
 *
 * 所有写操作都包在 try 里、失败只 console.warn：
 * 记历史是**辅助能力**，它失败绝不能拖垮判活。
 * 这正是「写路径拒绝、辅助路径降级」的分界线 —— 历史不属于写路径。
 */
export class HistoryRecorder {
  private path: string = '';
  private lastKind: string = '';
  private lastAt: number = 0;

  constructor(path: string) {
    this.path = path;
  }

  /**
   * 记一条。同 kind 在 DEDUP_MS 内只记一次。
   * 失败静默（只 warn），返回 void —— 调用方不需要处理它。
   */
  record(kind: string, by: string, detail: string, inferred: boolean,
         port: number, state: string, heartbeatAt: number): void {
    const now: number = Date.now();
    if (kind === this.lastKind && now - this.lastAt < DEDUP_MS) {
      return;
    }
    const e: BgEvent = new BgEvent();
    e.at = now;
    e.kind = EV_KINDS.indexOf(kind) >= 0 ? kind : EV_UNKNOWN;
    e.by = by;
    e.inferred = inferred;
    e.detail = detail.length > MAX_DETAIL ? detail.substring(0, MAX_DETAIL) : detail;
    e.port = port;
    e.state = state;
    e.heartbeatAt = heartbeatAt;
    try {
      appendEventRaw(this.path, e);
      this.lastKind = e.kind;
      this.lastAt = now;
      // 收缩：只在行数明显超过上限时做，所以一天至多几次。
      // force=true：即使文件超 512KB 也要读出来，否则 load() 返回
      // badLines=-1，收缩条件恒假，文件会持续膨胀。
      if (this.countLines() > MAX_HISTORY + TRIM_SLACK) {
        const load: HistoryLoad = this.load(true);
        if (load.badLines >= 0) {
          writeHistoryAtomic(this.path, trimEvents(load.events));
        }
      }
    } catch (err) {
      console.warn('[SP-HISTORY] 事件未落盘（不影响判活）：' + (err as BusinessError).message);
    }
  }

  /** 读整份。与状态文件同一纪律：先按字节判上限，再决定读不读。
   *  [SP-FIX-HIST-TRIM] force=true 时忽略 512KB 上限直接读，用于收缩：
   *  否则文件一旦超限，load() 返回 badLines=-1，record() 的收缩条件
   *  `badLines >= 0` 恒为假，文件会持续膨胀、永远缩不下来。 */
  load(force: boolean = false): HistoryLoad {
    try {
      if (!fs.accessSync(this.path)) {
        return new HistoryLoad();
      }
      const size: number = fs.statSync(this.path).size;
      if (!force && size > MAX_FILE_BYTES) {
        const big: HistoryLoad = new HistoryLoad();
        big.badLines = -1;
        big.bytes = size;
        return big;
      }
      return parseHistory(fs.readTextSync(this.path));
    } catch (e) {
      const bad: HistoryLoad = new HistoryLoad();
      bad.badLines = -1;
      bad.bytes = -1;
      return bad;
    }
  }

  /** 界面用：最近 N 条，倒序 */
  recent(n: number = SHOW_HISTORY): BgEvent[] {
    const load: HistoryLoad = this.load();
    if (load.badLines < 0) {
      return [];
    }
    const list: BgEvent[] = load.events.slice(0);
    list.sort((a: BgEvent, b: BgEvent): number => b.at - a.at);
    return list.slice(0, n > 0 ? n : SHOW_HISTORY);
  }

  /** 供界面区分「没有事件」与「读不出来」 */
  loadIssue(): string {
    const load: HistoryLoad = this.load();
    if (load.badLines < 0) {
      return '历史文件读不出来（' + load.bytes + ' 字节）';
    }
    if (load.badLines > 0) {
      return '历史里有 ' + load.badLines + ' 行损坏已跳过';
    }
    return '';
  }

  private countLines(): number {
    try {
      const raw: string = fs.readTextSync(this.path);
      const parts: string[] = raw.split('\n');
      let n: number = 0;
      for (let i = 0; i < parts.length; i++) {
        if (parts[i].trim().length > 0) {
          n = n + 1;
        }
      }
      return n;
    } catch (e) {
      return 0;
    }
  }
}

/** 事件类型的界面文案。未知类型原样显示 kind，不猜意思 */
export function kindLabel(kind: string): string {
  if (kind === EV_ACTIVATED) {
    return '激活后台';
  }
  if (kind === EV_STOPPED) {
    return '停止后台';
  }
  if (kind === EV_FROZEN_SUSPECT) {
    return '疑似冻结';
  }
  if (kind === EV_HEARTBEAT_STALE) {
    return '心跳停更但在线';
  }
  if (kind === EV_RECOVERED) {
    return '恢复正常';
  }
  if (kind === EV_SERVING_ON) {
    return '开始托管网关';
  }
  if (kind === EV_SERVING_OFF) {
    return '停止托管网关';
  }
  if (kind === EV_INSTALLED) {
    return '工作模块安装完成';
  }
  if (kind === EV_INSTALL_FAILED) {
    return '工作模块安装失败';
  }
  if (kind === EV_EXPIRED) {
    return '会话到期';
  }
  if (kind === EV_STATUS_CORRUPTED) {
    return '状态文件损坏';
  }
  if (kind === EV_STATUS_REWOUND) {
    return '心跳时间回退';
  }
  return kind;
}

/** 记录者文案；inferred 的额外标注，避免让人误以为是当事人自报 */
export function byLabel(by: string, inferred: boolean): string {
  let s: string = '系统';
  if (by === BY_USER) {
    s = '用户';
  } else if (by === BY_HOST) {
    s = '主模块';
  }
  return inferred ? (s + '（推断）') : s;
}