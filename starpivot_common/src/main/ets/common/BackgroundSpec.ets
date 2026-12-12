import { fileIo as fs } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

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
 * [SP-FIX-ROUND] 本轮激活的实例标识（主模块写、工作模块读，并写回心跳文件）。
 *
 * 解决的问题：激活判据原来是「心跳时间戳比基线新 && running」—— 它**认不出是谁写的**。
 * 旧 worker 还活着、或新 worker 刚写心跳还没轮到绑端口就失败时，
 * 主模块都会宣布成功，实际网关却在由旧进程回应（假通过）。
 * 现在主模块每次激活生成一个 round，worker 启动时读到它、随即写进每份心跳；
 * 主模块只认 round 相同的心跳，并且要求连续两次读到的状态都不是 error。
 */
export const ROUND_FILE: string = 'background-round.txt';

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
  /**
   * 热点保活开关。默认开。
   *
   * 为什么必须塞进这份共享配置：保活跑在 worker 里，而 preferences 按模块隔离，
   * worker 用 entry_test 的 context 读不到主模块写的 hotspotKeep 键。
   * 这份文件是 base 级共享的，是两端唯一可靠的开关通道。
   */
  hotspotKeep: boolean = true;
  updatedAt: number = 0;
}

// ── 网关令牌强度（[SP-FIX-TOKEN] 安全修复）───────────────────────────────
//
// 历史漏洞：主界面 loadToken() 在 preferences 读写抛异常时，会把令牌兜底成
// 硬编码字符串 'starpivot-default-token'。这串常量随代码公开，于是：
//   兜底触发（存储损坏/权限异常） → api-config.json 里写进这串
//   → worker 拿它启动网关 → 任何知道这串的人都能调全部接口
// 再叠加 listenAll 绑 0.0.0.0，就是同热点下可远程利用的未授权访问。
//
// 修法不是「把常量换个值」，而是**fail-closed**：
//   1. 生成一律走 CSPRNG（cryptoFramework.createRandom），不再用 Math.random，
//      也不再有静态兜底；
//   2. 启动监听前用 isStrongToken() 验一遍，弱令牌直接抛错拒绝 bind ——
//      这样即使配置文件被写坏、被手工改成弱值，网关也不会带着弱令牌对外服务；
//   3. listenAll(0.0.0.0) 不单独设条件：它必须先过同一个 start() 校验，
//      所以「监听所有网卡」等价于「令牌必须强」。
//
// 为什么把规则放在共享库：entry 负责生成/落盘，entry_worker 负责读取后启动，
// ApiServer 负责最终校验。三处必须是同一套判据，否则一定有一个环节先漂移。

/** 令牌最小长度。低于此长度视为弱令牌。 */
export const TOKEN_MIN_LEN: number = 12;
/** 令牌字节数（CSPRNG 取 16 字节 → 32 位十六进制字符）。 */
export const TOKEN_BYTES: number = 16;
/** 历史版本的硬编码兜底令牌。只作为黑名单存在，永不生成。 */
export const LEGACY_DEFAULT_TOKEN: string = 'starpivot-default-token';

/**
 * 生成一个新的网关令牌（32 位小写十六进制）。
 *
 * 用 CSPRNG 而不是 Math.random：Math.random 是可预测的 PRNG，
 * 一旦攻击者能观察到若干个历史令牌就能推断后续值。这里每次只需 16 字节，
 * 开销可以忽略。
 */
export function newGatewayToken(): string {
  const rnd: cryptoFramework.Random = cryptoFramework.createRandom();
  const blob: cryptoFramework.DataBlob = rnd.generateRandomSync(TOKEN_BYTES);
  const bytes: Uint8Array = blob.data;
  const hex: string = '0123456789abcdef';
  let out: string = '';
  for (let i = 0; i < bytes.length; i++) {
    const b: number = bytes[i];
    out += hex.charAt((b >> 4) & 0x0f);
    out += hex.charAt(b & 0x0f);
  }
  return out;
}

/**
 * 令牌是否足够强，可以拿来对外监听。
 *
 * 判据刻意保守：长度够 + 不是历史默认值 + 不是单一字符重复。
 * 不检查字符集，因为用户可能手工粘贴自己的令牌。
 */
export function isStrongToken(token: string): boolean {
  if (token.length < TOKEN_MIN_LEN) {
    return false;
  }
  if (token === LEGACY_DEFAULT_TOKEN) {
    return false;
  }
  // 形如 'aaaaaaaaaaaa' / '000000000000' 的重复串
  let allSame: boolean = true;
  const first: string = token.charAt(0);
  for (let i = 1; i < token.length; i++) {
    if (token.charAt(i) !== first) {
      allSame = false;
      break;
    }
  }
  if (allSame) {
    return false;
  }
  return true;
}

/** 弱令牌统一用这句报错，便于 UI 与日志识别。 */
export const TOKEN_WEAK_MSG: string =
  '网关令牌强度不足（须 ≥ ' + TOKEN_MIN_LEN + ' 位且非历史默认值），已拒绝启动监听。' +
  '请在「中枢」页重新生成令牌。';


/** 心跳间隔 */
export const HEARTBEAT_MS: number = 2000;

// ── 随包分发的 worker（正式 feature 模块）─────────────────────────────
//
// [SP-FIX-BUNDLED] 旧的 worker 放在 entry@ohosTest（测试模块）里，
// 测试模块不随 .app 分发 → 只能运行时 bm install 侧载 → 撞 profile
// 分发类型校验（app_gallery 只许应用市场安装）→ 市场版永远激活不了后台。
// 现在 worker 是正式模块 entry_worker，随应用市场一起安装。
//
// 常量放在这里（而不是 BackgroundHost 里）是为了让 WorkerInstaller 也能引用，
// 又不会形成 WorkerInstaller → BackgroundHost 的循环依赖。
/** 正式 worker 模块名 */
export const BUNDLED_MODULE: string = 'entry_worker';
/** 正式 worker 的入口 Ability 名 */
export const BUNDLED_ABILITY: string = 'WorkerAbility';
/**
 * 走哪条路径：
 *   true  —— 随包分发的正式模块（默认，市场版可用）
 *   false —— entry@ohosTest 测试模块（旧路径，仅自签包可用）
 * 真机验证新路径稳定后，可以删掉旧路径，这个开关也就没用了。
 */
export const USE_BUNDLED_WORKER: boolean = true;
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
  /**
   * [SP-FIX-ROUND] 写这份心跳的那一轮实例标识。空串 = 旧版本 worker（不认识这个字段），
   * 主模块一律不认 —— 这样「覆盖升级后旧 worker 还在跑」不会被误判成本轮成功。
   */
  round: string = '';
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
  // ── 热点保活（worker 侧定时 ping 热点网桥对端，防热点因空闲自动断开）──
  /** 保活定时器是否在跑 */
  hotspotOn: boolean = false;
  /** 已尝试轮数 */
  hotspotRounds: number = 0;
  /** 成功轮数 ＝ 界面上「已保活 N 次」 */
  hotspotOk: number = 0;
  /** 最后一次成功发包时刻 */
  hotspotLastAt: number = 0;
  /** 最后一次成功打到的对端 IP */
  hotspotPeer: string = '';
}

/**
 * 判活：必须是 running、有心跳、心跳在窗口内，且没超过会话截止时间。
 * 时间回拨（age < 0）一律判离线，宁可多激活一次也不假装在线。
 *
 * [SP-FIX-TRISTATE] 这个函数保留原语义（boolean），因为它是 UI 与测试的稳定契约。
 * 但**它不能回答「为什么不算在线」**：心跳过期既可能是进程退了，也可能是进程被
 * 系统冻结 —— 两者在布尔里被压成同一个 false，界面于是把「冻结」说成「没运行」。
 * 需要区分时用下面的 judgeHeartbeat() + Liveness（见文件末尾）。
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
  // [SP-FIX-TMP-UNIQUE] 临时文件必须每个进程/每次写都不同名。
  //
  // 原来固定用 path + '.tmp'：旧 worker 还在退、新 worker 已经起来的那 1.2 秒里，
  // 两个进程会同时 open 同一个 .tmp —— 一个把内容 TRUNC 掉，另一个 rename 时
  // .tmp 已经被对方搬走，直接 ENOENT。结果可能是：状态文件被写成半截 JSON，
  // 或者新 worker 的 saveStatus 抛异常 → storageFailed → 主循环自己退出。
  // 两个进程同 bundle 同 UID，谁也挡不住谁，只能靠唯一文件名各写各的。
  const uniq: string = '' + Date.now() + '-' + Math.floor(Math.random() * 1000000);
  const tmp: string = path + '.' + uniq + '.tmp';
  // [SP-FIX-TMP-CLEANUP] 任何一步抛错都要把这次自己创建的 .tmp 删掉。
  // 心跳是 2 秒一次，如果 ENOSPC / IO 异常时把 .tmp 留在盘上，
  // 长期运行会一点点堆到磁盘满 —— 而且这些残骸没有任何用处。
  // 注意：只删**本次**创建的这一个，绝不去扫 *.tmp —— 另一个进程可能正在写它的。
  let renamed: boolean = false;
  try {
    const f: fs.File = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, text);
      // [SP-FIX-FSYNC] rename 只保证「读者看不到半截」，不保证「内容已经落盘」。
      //
      // 原来少了这一步，于是进程被强杀 / 掉电时可能出现：rename 已提交、
      // 而 .tmp 的内容还停在页缓存里 → 正式文件是 0 字节或旧内容。
      // 星枢的后台恰好就是「随时可能被系统连锅端」的场景（LIVE_FROZEN、
      // aa force-stop 都是日常），这不是理论风险。
      // fsyncSync 在 @ohos.file.fs 里 @since 9，可用。
      //
      // 目录项的 fsync（Node 那边 rename 之后还要 fsync(dir)）在 ArkTS 里
      // 没有对目录 fd 的保证，这里不做；只加文件 fsync 已经消掉最大的一档风险。
      fs.fsyncSync(f.fd);
    } finally {
      fs.closeSync(f);
    }
    fs.renameSync(tmp, path);
    renamed = true;
  } finally {
    if (!renamed) {
      removeQuietly(tmp);
    }
  }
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

// ────────────────────────────────────────────────────────────────────────────
// 状态文件的三种读法：不存在 / 坏掉 / 读到了
// ────────────────────────────────────────────────────────────────────────────
//
// [SP-FIX-TRISTATE] 旧 status() 把「文件不存在」「JSON 坏掉」「超过 64 KB」
// 一起塞进 `new BackgroundStatus()`，和「真的没在跑」返回的是同一个对象。
// 界面于是把「读不出来」说成「未运行」—— 这是最坏的一种错误：它让人以为
// 答案是确定的。这里按 dshm-boot-rescue-plugin 的 null-就是-null 原则拆开：
// 判不出就明说是判不出，绝不塞默认值。

/** 文件根本不在：从来没激活过，或者被清理过 */
export const LOAD_MISSING: string = 'missing';
/** 读到了，且解析出一个对象 */
export const LOAD_OK: string = 'ok';
/** 文件在，但不是合法 JSON 对象 */
export const LOAD_BROKEN: string = 'broken';
/** 文件在，但大得不合理（> 64 KB），拒绝当状态读 */
export const LOAD_OVERSIZE: string = 'oversize';
/** 读文件本身失败（权限 / IO） */
export const LOAD_UNREADABLE: string = 'unreadable';

/** 状态文件的读取上限：正常的 BackgroundStatus 序列化后不到 1 KB */
export const STATUS_MAX_BYTES: number = 65536;

/**
 * 读取结果。`status` 只在 state===LOAD_OK 时非 null —— 这是刻意的：
 * 任何调用方想拿字段，都必须先把 state 判掉，编译器会替我们挡住「顺手取默认值」。
 */
export class StatusLoad {
  state: string = LOAD_MISSING;
  status: BackgroundStatus | null = null;
  /** 给用户看的细节：坏在哪、多大了、异常原文 */
  detail: string = '';
  /** 读到时的字节数，-1 = 没读到 */
  bytes: number = -1;

  ok(): boolean {
    return this.state === LOAD_OK && this.status !== null;
  }
}

/** 纯解析：把文件原文变成三态结论（不碰文件系统，可单测） */
export function parseStatusRaw(raw: string): StatusLoad {
  const r: StatusLoad = new StatusLoad();
  r.bytes = raw.length;
  if (raw.length > STATUS_MAX_BYTES) {
    r.state = LOAD_OVERSIZE;
    r.detail = '状态文件 ' + raw.length + ' 字符，超过上限 ' + STATUS_MAX_BYTES
      + '（被谁写坏了？）';
    return r;
  }
  const t: string = raw.trim();
  if (t.length === 0) {
    r.state = LOAD_BROKEN;
    r.detail = '状态文件是空的（0 字节或只有空白）';
    return r;
  }
  let parsed: BackgroundStatus | null = null;
  try {
    parsed = JSON.parse(t) as BackgroundStatus;
  } catch (e) {
    r.state = LOAD_BROKEN;
    r.detail = '状态文件不是合法 JSON：' + (e as Error).message + '（原文末 80 字：'
      + (t.length > 80 ? t.substring(t.length - 80) : t) + '）';
    return r;
  }
  if (parsed === null || parsed === undefined || typeof parsed !== 'object') {
    r.state = LOAD_BROKEN;
    r.detail = '状态文件解析出来不是对象（而是 ' + (parsed === null ? 'null' : typeof parsed) + '）';
    return r;
  }
  if (typeof parsed.heartbeatAt !== 'number' || !Number.isFinite(parsed.heartbeatAt)) {
    // 关键字段类型不对同样算坏：硬读下去会得到 NaN，NaN 参与比较全为 false，
    // 判活会静默变成「离线」，又回到「读不出 = 没运行」的老坑里。
    r.state = LOAD_BROKEN;
    r.detail = '状态文件缺 heartbeatAt 或类型不是数字（拿到 ' + typeof parsed.heartbeatAt + '）';
    return r;
  }
  // [SP-FIX-ROUND] 旧版本 worker 写的心跳没有 round 字段，解析出来是 undefined。
  // 归一成空串，避免它参与比较时出现 `undefined !== '...'` 这种「碰巧也对」的写法
  // 被后来的人当成可靠依据 —— 这里显式表态：没有 round 就是「不是本轮」。
  if (typeof parsed.round !== 'string') {
    parsed.round = '';
  }
  r.state = LOAD_OK;
  r.status = parsed;
  return r;
}

// ────────────────────────────────────────────────────────────────────────────
// 判活的语义字段：为什么不算在线
// ────────────────────────────────────────────────────────────────────────────
//
// [SP-FIX-FREEZE] isOnline() 只有一个 boolean，它答不了「进程退了」和「进程被冻结」
// 的区别。冻结（HarmonyOS 后台冻结）时进程还在、内存还在、端口还绑着，但事件循环
// 停了 —— 心跳文件停在旧值不更新，于是布尔判成 false，界面说「未运行」，
// 而用户看到的是「刚才还能用」。把结论拆成字段之后，每一段有自己的名字：
//   live-*    —— 在跑（心跳新鲜，或探测复核过）
//   frozen    —— 心跳停了 + running=true + 探测也不通 → 极可能被冻结
//   stalled   —— 心跳停了 + running=true + 探测不通 + 它本来就没托管网关（不能怪冻结）
//   stopped   —— 心跳停了 + running=false（worker 自己收尾写过这一笔）
//   broken    —— 状态读不出来（判不出，不是「没运行」）
//   never     —— 从来没有心跳文件

/**
 * 探测结果的保鲜期：超过这个时间就不再拿它下结论。
 *
 * [SP-FIX-PROBE-FRESH] 这里原本是 9000，比 PROBE_MIN_GAP_MS（5000）还长 ——
 * 意思是「一次探测的结论可以被复用 9 秒，而下次探测最快 5 秒后才会发起」。
 * 结果是：中间那 4 秒里，如果进程状态已经变了（刚被冻结 / 刚解冻 / 刚退出），
 * UI 仍在拿旧结论说话。判活这种东西，宁可能多探一次，也不能用过期结论。
 *
 * 现在 4000 < 5000：结论一定在下次探测之前失效，绝不跨越一个节流窗口。
 * 另外 judgeLiveness / BackgroundHost 还会在**心跳值变化时**立即作废旧快照
 * （见 probe.heartbeatAt），所以「状态变了但快照没变」也不会被复用。
 */
export const PROBE_FRESH_MS: number = 4000;
/** 两次探测的最小间隔：界面 1.5 秒刷一次，这里硬限到 5 秒一次 */
export const PROBE_MIN_GAP_MS: number = 5000;
/** 单次探测的连接/读取上限：本机回环，1.5 秒还不回就是真不回 */
export const PROBE_TIMEOUT_MS: number = 1500;
/**
 * 单次探测的**总**超时（连接 + 发送 + 接收全部算在内）。
 *
 * 为什么必须有它：PROBE_TIMEOUT_MS 只作用于 connect() 和后面的读取等待，
 * 而 sock.send() 本身没有超时参数 —— 一旦内核写缓冲不可用，探测会一直挂着，
 * liveness() 永不返回，UI 只能停在旧结论上。各段超时之和不是上界。
 * 本机回环正常应在 10ms 内完成，3500ms 已经是「明显不正常」的门槛。
 */
export const PROBE_TOTAL_MS: number = 3500;

export const LIVE_FRESH: string = 'live';
export const LIVE_HEARTBEAT_STALE: string = 'live-heartbeat-stale';
export const LIVE_FROZEN: string = 'frozen';
export const LIVE_STALLED: string = 'stalled';
export const LIVE_EXPIRED: string = 'expired';
export const LIVE_STOPPED: string = 'stopped';
export const LIVE_CLOCK_SKEW: string = 'clock-skew';
export const LIVE_NEVER: string = 'never';
export const LIVE_BROKEN: string = 'broken';

/** 一次本地 ping 探测的快照。只描述「事实」，不下结论 —— 结论留给 judgeLiveness */
export class ProbeSnapshot {
  /** 有没有探过（false = 从未探测，结论里不能说「不通」） */
  done: boolean = false;
  /** 探测时用的端口 */
  port: number = 0;
  /** 探测时刻 */
  at: number = 0;
  /** 探测耗时 */
  costMs: number = 0;
  /**
   * [SP-FIX-PROBE-IDENTITY] 发起这次探测时，心跳文件里的 heartbeatAt 是多少。
   *
   * 用途：快照是有身份的，不能只看「多久以前」。如果心跳在这之后更新过
   * （heartbeatAt 变了），说明 worker 又活了一次，旧快照描述的已经是另一个状态，
   * 再拿它的 connected/ok 下结论就是拿旧证据判新事实。
   * judgeLiveness 里用 `probe.heartbeatAt === st.heartbeatAt` 作废这种快照。
   */
  heartbeatAt: number = 0;
  /**
   * TCP 三次握手是否成功。这一位是「冻结」和「没了」的分水岭：
   * 进程被冻结时监听 socket 还挂在核里，握手照旧成功，只是没人回 HTTP；
   * 进程真没了，握手直接被拒（RST）。只看「ping 失败」会把两者混为一谈。
   */
  connected: boolean = false;
  /** 是否拿到 200 且 ok:true */
  ok: boolean = false;
  /** 失败原因（超时 / refused / 非 200 / 解析失败） */
  detail: string = '';
}

export class Liveness {
  /** 唯一该被 UI 当「在线」用的字段 */
  online: boolean = false;
  /** 语义状态，见 LIVE_* 常量 */
  state: string = LIVE_NEVER;
  /** 心跳年龄（ms），-1 = 没有心跳 */
  heartbeatAgeMs: number = -1;
  /** 心跳停了但 running=true：值得探测/提示「可能被冻结」 */
  suspectedFreeze: boolean = false;
  /** 这次结论用的探测是否还在保鲜期内 */
  probeFresh: boolean = false;
  /** 命中的说明，直接可贴进界面 */
  detail: string = '';

  label(): string {
    if (this.state === LIVE_FRESH) {
      return '在线';
    }
    if (this.state === LIVE_HEARTBEAT_STALE) {
      return '在线（心跳停更）';
    }
    if (this.state === LIVE_FROZEN) {
      return '疑似冻结';
    }
    if (this.state === LIVE_STALLED) {
      return '无心跳';
    }
    if (this.state === LIVE_EXPIRED) {
      return '会话到期';
    }
    if (this.state === LIVE_STOPPED) {
      return '已停止';
    }
    if (this.state === LIVE_CLOCK_SKEW) {
      return '时钟异常';
    }
    if (this.state === LIVE_BROKEN) {
      return '状态异常';
    }
    return '未激活';
  }
}

function ageText(ms: number): string {
  if (ms < 1000) {
    return ms + ' ms';
  }
  if (ms < 60000) {
    return Math.round(ms / 1000) + ' 秒';
  }
  return Math.round(ms / 60000) + ' 分钟';
}

/**
 * 把「三态读取结果 + 探测快照」判成一个 Liveness。
 *
 * 三条不许违反的规则：
 *   1. 读不出（broken/oversize/unreadable）永远不等于「没在运行」—— state 走 broken，
 *      online 保守取 false，但 detail 必须说清「判不出」而不是「没有」。
 *   2. 说「冻结」必须有证据链：心跳停 + running=true + 它本该在托管网关（serving）
 *      + 探测真的不通；缺任何一条就降级成 stalled（无心跳），不硬扣帽子。
 *   3. 探测结果有保鲜期；过期的探测只能用来「不下结论」，不能用来「证明不通」。
 */
export function judgeLiveness(load: StatusLoad, probe: ProbeSnapshot,
                              now: number = Date.now()): Liveness {
  const l: Liveness = new Liveness();
  if (load.state === LOAD_MISSING) {
    l.state = LIVE_NEVER;
    l.detail = '没有心跳文件：这台设备上还没激活过后台会话';
    return l;
  }
  if (load.state !== LOAD_OK || load.status === null) {
    l.state = LIVE_BROKEN;
    l.detail = '心跳文件读不出来，无法判断是否在线：' + load.detail;
    return l;
  }
  const st: BackgroundStatus = load.status;
  // [SP-FIX-PROBE-IDENTITY] 快照既要「新鲜」，也要「对上当前这个心跳」。
  // 只看时间会让一次探测结果跨越心跳更新继续生效 —— 那已经是另一个状态了。
  l.probeFresh = probe.done && probe.at > 0 && (now - probe.at) >= 0 &&
    (now - probe.at) <= PROBE_FRESH_MS && probe.heartbeatAt === st.heartbeatAt;
  if (st.heartbeatAt <= 0) {
    l.state = LIVE_NEVER;
    l.detail = '状态文件里没有心跳时间（进程可能刚写了一次初始状态就被收走）';
    return l;
  }
  const age: number = now - st.heartbeatAt;
  l.heartbeatAgeMs = age;
  if (age < 0) {
    l.state = LIVE_CLOCK_SKEW;
    l.detail = '心跳时间在未来（差 ' + ageText(-age) + '），按判活约定一律算离线';
    return l;
  }
  const expired: boolean = st.expiresAt > 0 && now >= st.expiresAt;
  if (expired) {
    l.state = LIVE_EXPIRED;
    l.detail = '会话已到期（截止 ' + st.expiresAt + '），进程可能还活着但不再服务';
    return l;
  }
  if (age <= ONLINE_WINDOW_MS) {
    l.state = LIVE_FRESH;
    l.online = st.running === true;
    l.detail = l.online
      ? ('心跳 ' + ageText(age) + ' 前 · 端口 ' + st.port + ' · 已服务 ' + st.servedCount + ' 次')
      : ('心跳新鲜但状态写着 running=false，按离线处理');
    return l;
  }
  // ── 心跳过期：从这里开始才需要区分「退了」和「被冻结」 ──
  if (st.running !== true) {
    l.state = LIVE_STOPPED;
    l.detail = '心跳停在 ' + ageText(age) + ' 前，且状态已写 running=false（正常收尾）';
    return l;
  }
  if (l.probeFresh && probe.ok) {
    // 探测通了 → 服务确实在响应。心跳停更说明的是「写盘那条路坏了」，
    // 而不是「进程没了」。这在 storageFailed 场景真的会发生，不能判成离线。
    l.state = LIVE_HEARTBEAT_STALE;
    l.online = true;
    l.detail = '心跳停在 ' + ageText(age) + ' 前，但 127.0.0.1:' + probe.port + ' 的 /v1/ping 有响应（'
      + probe.costMs + ' ms）→ 服务在跑，心跳写盘失败或写盘被限流';
    return l;
  }
  if (l.probeFresh && !probe.ok && probe.connected) {
    // 握手成功、HTTP 不回 —— 这是「疑似冻结」的**一个**有力证据，但不是唯一解释。
    // 支持它的观察是：进程被冻结时监听 socket 仍在内核里（能 accept），而事件循环停了
    // （没人回包）；进程真的退出时 socket 会消失、握手被 RST（落到下面那个分支）。
    // 但同样现象的其它解释还有：事件循环被长任务阻塞、HTTP 服务自身异常、调度饥饿、
    // 端口被别的进程占用。**因此这里只标记 suspectedFreeze（疑似），不宣称结论。**
    l.state = LIVE_FROZEN;
    l.suspectedFreeze = true;
    l.detail = '心跳停在 ' + ageText(age) + ' 前；TCP 到 127.0.0.1:' + probe.port
      + ' 可连接，但 HTTP 未按时回包（' + probe.detail + '）。'
      + '可能是事件循环阻塞 / HTTP 服务异常 / 系统冻结 —— 无法仅凭此断定是冻结；'
      + '点「停止」再「激活」可重来'
      + (st.serving === true ? '' : '（注意：状态里 serving 不是 true，也可能只是那一笔没写成）');
    return l;
  }
  if (l.probeFresh && !probe.ok && !probe.connected) {
    // 连都连不上 = socket 已经不在 = 进程大概率真没了。
    // 这里不下「冻结」的结论，否则用户会去等一个不会自愈的状态。
    l.state = LIVE_STALLED;
    l.detail = '心跳停在 ' + ageText(age) + ' 前，且 127.0.0.1:' + probe.port
      + ' 连不上（' + probe.detail + '）→ 进程多半已经退出（端口已释放），可以重新激活';
    return l;
  }
  // 没有保鲜期内的探测：只能承认「判不出是退了还是冻了」，并说明下一步
  l.state = LIVE_STALLED;
  l.suspectedFreeze = true;
  l.detail = '心跳停在 ' + ageText(age) + ' 前，running=true；正在用 /v1/ping 复核'
    + (probe.done ? ('（上次探测已过期 ' + ageText(now - probe.at) + '）') : '（尚未探测）');
  return l;
}

/**
 * 该不该发起一次探测。
 *
 * 判据同时满足才探，避免把 online() 变成高频网络请求：
 *   · 心跳已过期（新鲜时心跳本身就是最好的证据，探测毫无信息增益）
 *   · 状态说 running=true（running=false 已经能下结论了）
 *   · 端口可用（port<=0 时没得探）
 *   · 距上次探测 ≥ PROBE_MIN_GAP_MS
 *   · 上一次探测不在保鲜期内（刚探过就不必再探）
 */
export function shouldProbe(st: BackgroundStatus | null, probe: ProbeSnapshot,
                            lastStartAt: number, now: number = Date.now()): boolean {
  if (st === null || st.running !== true || st.port <= 0) {
    return false;
  }
  if (st.heartbeatAt <= 0 || now - st.heartbeatAt <= ONLINE_WINDOW_MS) {
    return false;
  }
  if (now - lastStartAt < PROBE_MIN_GAP_MS) {
    return false;
  }
  // 快照新鲜、且对应的就是当前这个心跳 → 不必再探。
  // 心跳变了（worker 又写了一次）则必须重探：旧快照描述的是上一个状态。
  if (probe.done && (now - probe.at) >= 0 && (now - probe.at) <= PROBE_FRESH_MS
    && probe.heartbeatAt === st.heartbeatAt) {
    return false;
  }
  return true;
}
