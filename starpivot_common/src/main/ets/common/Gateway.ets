import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { display } from '@kit.ArkUI';
import { Broker, ExecResult, HealthInfo, ProcessItem } from './Broker';
import { LocalHdc } from './LocalHdc';

/**
 * Gateway —— 两条通道（电脑 broker / 本机直连 hdcd）的统一门面。
 *
 * mode:
 *   'auto'   —— 电脑 broker 在线就用电脑；否则走本机直连（默认）
 *   'pc'     —— 只用电脑 broker
 *   'local'  —— 只用本机直连
 */

const PREFS = 'starpivot';
const K_MODE = 'connMode';

export class Gateway {
  static mode: string = 'auto';
  static localOk: boolean = false;
  static pcOk: boolean = false;
  static active: string = 'none';   // 'pc' | 'local' | 'none'
  static lastError: string = '';

  private static ctx: common.Context | null = null;
  private static checkedAt: number = 0;
  /** 设备信息缓存：ping 不必每次都跑 param get */
  private static infoCache: HealthInfo | null = null;
  /** [DSH-FIX-P17] 随 Gateway.reset() 单调递增，用于中止 capture / pullBase64 的外层重试循环 */
  private static resetSeq: number = 0;

  /**
   * 把外部传进来的路径 / 包名安全地包成 shell 参数。
   * 之前统一用双引号拼："... \" + path + '\"'，参数里出现一个 " 或 $ 就把命令拼歪，
   * 甚至能让 cat/ls 变成执行别的语句。这里统一走单引号 + 转义。
   */
  private static q(s: string): string {
    return "'" + s.split("'").join("'\\''") + "'";
  }

  static init(ctx: common.Context): void {
    Gateway.ctx = ctx;
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(ctx, { name: PREFS });
      Gateway.mode = store.getSync(K_MODE, 'auto') as string;
    } catch (e) {
    }
  }

  static async setMode(ctx: common.Context, mode: string): Promise<void> {
    Gateway.mode = mode;
    Gateway.checkedAt = 0;
    try {
      const store: preferences.Preferences = await preferences.getPreferences(ctx, PREFS);
      await store.put(K_MODE, mode);
      await store.flush();
    } catch (e) {
    }
    if (mode === 'local') {
      Gateway.closePc();
    }
    if (mode === 'pc') {
      LocalHdc.close();
    }
  }

  private static closePc(): void {
  }

  /**
   * [SP-FIX-RESET] 强制丢弃当前所有连接状态。
   * 供 API 网关在某次请求超时(504)时调用：底层 hdcd 会话若已经僵死，
   * 不主动 close 会让在途 readFrame 空等到自己的 20s timeout，
   * 多个超时请求叠加就把串行队列彻底堵死（拔 USB / hdcd 重启后的现象）。
   * close 之后下一次 exec 会走"未存活 -> 重连"路径，拿到全新会话。
   */
  /**
   * [SP-FIX-RESET] 带 seq 校验的空闲重置（默认路径）。
   * 超时熔断时用：把发起时刻的 resetSeq 传进来，只有在我们等锁期间没人推进过会话时才 abort。
   * 防止"下一个请求已经拿到锁、正在跑新会话"时被旧请求的超时误杀。
   * 立即清 UI 侧状态；hdcd 会话的 abort 异步做（resetIfIdle 内部拿锁 + 校验 seq）。
   */
  static reset(seq?: number): void {
    // [SP-FIX-SEQ-UNIFY] 关键修复：seq 必须在同一个计数器上比较。
    // 之前用 Gateway.resetSeq 传给 LocalHdc.resetIfIdle(s)，但后者比对的是 LocalHdc.abortSeq，
    // 两个独立计数器永远不可能相等（除非都恰好是 0），于是 resetIfIdle 每次都直接 return，
    // 僵死会话永远清不掉，「10 分钟后全部超时」必然复现，而日志只显示「已 reset」。
    // 现在统一用 LocalHdc 的计数器做校验：调用方取 seq 时应取 LocalHdc.currentSeq()。
    const s: number = seq === undefined ? LocalHdc.currentSeq() : seq;
    Gateway.resetSeq++;
    LocalHdc.resetIfIdle(s);
    Gateway.active = 'none';
    Gateway.checkedAt = 0;
    Gateway.localOk = false;
    Gateway.pcOk = false;
    Gateway.infoCache = null;
  }

  /**
   * [SP-FIX-RESET-FORCE] 无条件强制重置：worker 自探活确认通道死透时用。
   * 此时会话已僵死，没有"误杀新会话"的顾虑（根本没有活会话可杀）。
   */
  static forceReset(): void {
    Gateway.resetSeq++;
    LocalHdc.abort();
    Gateway.active = 'none';
    Gateway.checkedAt = 0;
    Gateway.localOk = false;
    Gateway.pcOk = false;
    Gateway.infoCache = null;
  }

  private static context(): common.Context | null {
    return Gateway.ctx;
  }

  /** 判定当前该用哪条通道 */
  static async resolve(force: boolean): Promise<string> {
    if (!force && Gateway.active !== 'none' && Date.now() - Gateway.checkedAt < 60000) {
      return Gateway.active;
    }
    if (!force && Gateway.mode === 'auto' && Gateway.active === 'local' && LocalHdc.isAlive()) {
      Gateway.checkedAt = Date.now();
      return 'local';
    }
    Gateway.checkedAt = Date.now();
    if (Gateway.mode === 'local') {
      Gateway.active = 'local';
      Gateway.pcOk = false;
      return 'local';
    }
    if (Gateway.mode === 'pc') {
      Gateway.active = 'pc';
      Gateway.pcOk = true;
      return 'pc';
    }
    const h: HealthInfo | null = await Broker.health();
    if (h !== null && h.ok === true) {
      Gateway.pcOk = true;
      Gateway.active = 'pc';
      return 'pc';
    }
    Gateway.pcOk = false;
    Gateway.active = 'local';
    return 'local';
  }

  /**
   * [SP-FIX-SEQ-UNIFY] 供 ApiServer 在请求发起时取当前序号，超时 reset 时带回去做校验。
   *
   * **必须返回 LocalHdc.currentSeq() 而不是 Gateway.resetSeq**：
   * reset() 内部会把 seq 传给 LocalHdc.resetIfIdle()，而后者比对的是 LocalHdc.abortSeq。
   * 若这里返回 Gateway.resetSeq，两套独立计数器永远对不上（除非都恰好为 0），
   * resetIfIdle 会每次都判「seq 已过时」直接 return —— 僵死会话永远清不掉，
   * 「10 分钟后全部超时」必然复现，且日志只会显示「已 reset」，极具误导性。
   * 用同一计数器后，resetIfIdle 才能真正判定「等锁期间有没有新请求推进会话」。
   */
  static getResetSeq(): number {
    return LocalHdc.currentSeq();
  }

  static isQuickAlive(): boolean {
    if (Gateway.active === 'local') {
      return LocalHdc.isAlive();
    }
    if (Gateway.active === 'pc') {
      return Gateway.pcOk;
    }
    return false;
  }

  static async health(fastOnly: boolean = false): Promise<HealthInfo | null> {
    const ch: string = await Gateway.resolve(false);
    if (ch === 'pc') {
      const h: HealthInfo | null = await Broker.health();
      Gateway.pcOk = h !== null;
      if (h !== null) {
        return h;
      }
      Gateway.active = 'local';
    }
    const ctx: common.Context | null = Gateway.context();
    if (ctx === null) {
      Gateway.lastError = '缺少上下文';
      return null;
    }
    let ok: boolean = false;
    try {
      // 已存活就复用，绝不在 exec 进行中另起一次握手（那会把在途请求的回包冲掉）
      ok = LocalHdc.isAlive() ? true : await LocalHdc.connectLocked(ctx, fastOnly);
    } catch (e) {
      Gateway.lastError = '本机连接异常：' + (e as Error).message;
      LocalHdc.close();
      ok = false;
    }
    Gateway.localOk = ok;
    if (!ok) {
      if (LocalHdc.lastError.length > 0) {
        Gateway.lastError = LocalHdc.lastError;
      }
      if (Gateway.lastError.length === 0) {
        Gateway.lastError = '本机 hdcd 不可达';
      }
      Gateway.active = 'none';
      return null;
    }
    Gateway.active = 'local';
    if (Gateway.infoCache !== null) {
      return Gateway.infoCache;
    }
    let sn: string = '';
    try {
      const r: string = await LocalHdc.exec(ctx,
        'echo @@1@@; param get const.product.sn; echo @@2@@; param get const.product.model', 15000);
      const i2: number = r.indexOf('@@2@@');
      const i1: number = r.indexOf('@@1@@');
      let snRaw: string = i1 >= 0 ? r.substring(i1 + 5, i2 >= 0 ? i2 : r.length) : '';
      let mdRaw: string = i2 >= 0 ? r.substring(i2 + 5) : '';
      snRaw = snRaw.trim();
      mdRaw = mdRaw.trim();
      if (snRaw.length > 0 && snRaw.indexOf('fail') < 0 && snRaw.indexOf('errNum') < 0) {
        sn = snRaw;
      }
      if (sn.length === 0 && mdRaw.length > 0 && mdRaw.indexOf('fail') < 0 &&
        mdRaw.indexOf('errNum') < 0) {
        // uid 2000 读不到 SN，退回显示本机型号
        sn = '本机 · ' + mdRaw;
      }
    } catch (e) {
    }
    if (sn.length === 0) {
      sn = '127.0.0.1';
    }
    const info: HealthInfo = { ok: true, sn: sn, version: 'local', hdc: '127.0.0.1' };
    Gateway.infoCache = info;
    return info;
  }

  static async exec(cmd: string, timeout: number = 20000, endMark: string = ''): Promise<ExecResult> {
    // [SP-FIX-ZERO-OUTPUT-V2] 哨兵只在**本机**通道补。
    //
    // 根因：LocalHdc.rawExec 的半死判据是「一帧都没收到 + 静默超过 10 秒」。
    // 零输出命令（aa force-stop / rm -f / printf >> / base64 -d >）永远不出帧 →
    // 被误判会话半死 → 断连 → 重连后**把同一条命令再跑一遍**（白等 20 秒 + >> 写坏文件）。
    //
    // 为什么不能顺手给 PC 通道也补：
//   · broker 侧用 shell 的退出状态码，末尾多一条 echo 会把退出码洗成 0；
    //   · 以 & 结尾的命令拼上 '; echo' 在 sh 下是语法错误；
    //   · 以 # 注释结尾的命令会把哨兵吞掉。
    // 所以 PC 通道原样返回，保留真实退出码与语义。
    const ch: string = await Gateway.resolve(false);
    if (ch === 'pc') {
      const r: ExecResult = await Broker.exec(cmd, timeout);
      if (r.code !== -1) {
        // 调用方自带 endMark（例如 launchCommand 的 SP_SCHEDULED）时，
        // PC 通道不会像本机那样在哨兵处截断，这里替它截掉，保持两条通道一致。
        // 注意：自动补的哨兵不走这条分支 —— 那是本机专属，不能给 PC 拼 echo。
        return endMark.length > 0 ? Gateway.stripMark(r, endMark) : r;
      }
      Gateway.modDropToLocal();
    }
    return await Gateway.execLocalInner(cmd, timeout, endMark);
  }

  /**
   * [SP-SHIZUKU-RELAY] 强制只走手机本机 LocalHdc，不解析/不回落到 PC broker。
   *
   * 供 Shizuku 兼容继电器等对用户承诺「在手机本机以 uid=2000(shell) 执行」的调用方；
   * 自动补随机哨兵并截断，语义与 exec() 的本机分支一致。
   */
  static async execLocal(cmd: string, timeout: number = 20000): Promise<ExecResult> {
    Gateway.active = 'local';
    Gateway.pcOk = false;
    Gateway.checkedAt = Date.now();
    return await Gateway.execLocalInner(cmd, timeout, '');
  }

  private static async execLocalInner(cmd: string, timeout: number, endMark: string): Promise<ExecResult> {
    // [SP-FIX-RAND-MARK] 自动哨兵每次随机：固定串一旦出现在命令输出里
    // （读文件、hilog、shell 回显都会），indexOf 就会在那里腰斩。
    // 调用方自带 endMark 的保持原样，不动它的语义。
    const mark: string = endMark.length > 0
      ? endMark
      : ('@@SPEND' + Math.floor(Math.random() * 1000000000) + '@@');
    // [SP-FIX-ECHO-MARK] 设备侧 shell 会把命令**回显**回来（pty），而哨兵字面量
    // 就写在命令里 —— 回显那一份会先被 indexOf 命中，真实输出被腰斩。
    // 实测：bm dump 的输出变成了「命令本身」，随包模块被误判「不在册」。
    // 解法：命令里把哨兵拆成两段相邻字符串 —— shell 执行时拼成同一个串输出，
    // 回显里出现的却是 @@SP""END<id>@@，不构成连续匹配。
    const echoExpr: string = (endMark.length > 0)
      ? ('echo ' + mark)
      : ('echo "@@SP""' + mark.substring(4) + '"');
    const useCmd: string = endMark.length > 0 ? cmd : (cmd + '\n' + echoExpr);
    const ctx: common.Context | null = Gateway.context();
    if (ctx === null) {
      const fail: ExecResult = { code: -1, out: '', err: '缺少上下文' };
      return fail;
    }
    try {
      const out: string = await LocalHdc.exec(ctx, useCmd, timeout, mark);
      const ok: ExecResult = { code: 0, out: out, err: '' };
      return ok;
    } catch (e) {
      const m: string = (e as Error).message;
      Gateway.lastError = m;
      const fail: ExecResult = { code: -1, out: '', err: m };
      return fail;
    }
  }

  /** 大输出命令统一带结束标记：收到哨兵就立刻返回，不靠空闲窗口猜 */
  static async execMarked(cmd: string, timeout: number = 20000): Promise<ExecResult> {
    let c: string = cmd.trim();
    while (c.endsWith(';')) {
      c = c.substring(0, c.length - 1).trim();
    }
    while (c.startsWith(';')) {
      c = c.substring(1).trim();
    }
    if (c.length === 0) {
      const empty: ExecResult = { code: 0, out: '', err: '' };
      return empty;
    }
    // [SP-FIX-ZERO-OUTPUT-V2] 哨兵与分隔符统一由 exec() 决定，这里不再拼：
    // 额外插入一条裸 echo 会让零输出命令的 out 从 '' 变成 '\n'，
    // 从而骗过调用方的 out.length > 0 判断（空日志文件会被当成有内容）。
    return await Gateway.exec(c, timeout);
  }

  private static modDropToLocal(): void {
    if (Gateway.mode === 'auto') {
      Gateway.active = 'local';
    }
  }

  /** 在调用方给定的哨兵处截断（仅 PC 通道需要；本机通道由 LocalHdc 负责） */
  private static stripMark(r: ExecResult, endMark: string): ExecResult {
    if (endMark.length === 0) {
      return r;
    }
    const i: number = r.out.indexOf(endMark);
    if (i < 0) {
      return r;
    }
    const ok: ExecResult = { code: r.code, out: r.out.substring(0, i), err: r.err };
    return ok;
  }


  // ---------- 能力封装（与 Broker 同名，UI 无感切换） ----------

  static async identify(): Promise<string> {
    const r: ExecResult = await Gateway.exec('id; param get const.product.model 2>/dev/null');
    return r.code === 0 ? r.out.trim() : (r.err.length > 0 ? r.err.trim() : ('exit ' + r.code));
  }

  /**
   * [SP-FIX-CAPTURE-FASTFAIL] 截屏。
   *
   * 旧实现的三个致命问题（用户反馈「截图还是会挂」）：
   *   1. 三次失败重试每次 30 秒超时 → 最坏要等 90 秒，界面看起来就是卡死；
   *   2. 设备侧错误被 `>/dev/null 2>&1` 吞掉，失败只知道「截屏失败」，无从排查；
   *   3. 只走缩放路径，缩放一旦不被支持（或参数越界）就永远失败，没有退回原分辨率。
   *
   * 现在的策略：
   *   · 总预算 CAPTURE_BUDGET_MS，超预算立刻收手返回失败，绝不拖住 UI；
   *   · 第 1 轮：按 720 宽等比缩放宽高各传 -w/-h；
   *   · 第 2 轮：完全不带 -w/-h（原分辨率，实测 1280×2832 稳定可用）；
   *   · 设备侧 stderr 带回来，失败原因写进 lastCaptureError，ApiServer 原样透出；
   *   · base64 头部校验 JPEG 魔数（/9j/），截断/空文件当场识别。
   */
  static lastCaptureError: string = '';

  static async capture(width: number = 720, height: number = 0): Promise<string> {
    const shot: string = '/data/local/tmp/.sp_shot.jpeg';
    const MAX_SHOT_BYTES: number = 192 * 1024;
    const MAX_B64_CHARS: number = 280 * 1024;
    /** 整次 capture 的硬预算：超过就返回失败，UI 最多等这么久 */
    const BUDGET_MS: number = 20000;
    const t0: number = Date.now();
    Gateway.lastCaptureError = '';

    let dw: number = 1280;
    let dh: number = 2832;
    try {
      const d: display.Display = display.getDefaultDisplaySync();
      if (d.width > 0 && d.height > 0) {
        dw = d.width;
        dh = d.height;
      }
    } catch (e) {
    }

    // [SP-FIX-CAPTURE-CLAMP] 宽高都要钳到真实屏幕范围内。
    // 旧代码 Math.max(480, width) 不设上限：Index.ets 的 shotW 默认 '1600'，
    // 比 Mate 80 的 1280 还大，snapshot_display 拿放大参数白耗一轮预算。
    // height 参数则被完全忽略 —— 调用方传了也无效。
    const wantW: number = width > 0 ? Math.min(dw, Math.max(480, Math.round(width))) : 0;
    const wantH: number = height > 0 ? Math.min(dh, Math.max(400, Math.round(height))) : 0;
    // [SP-FIX-CAPTURE-RETRY] 两轮都保留：即使 wantW === 0（调用方要原分辨率），
    // 也必须有第二轮 —— snapshot_display 偶发瞬时失败很常见，一轮定生死太脆。
    // 旧实现 wantW===0 时 plans=[0] 只剩一轮，是相对更早版本的退化。
    const plans: number[] = [];
    plans.push(wantW);
    plans.push(0);

    const seq: number = Gateway.resetSeq;
    for (let attempt = 0; attempt < plans.length; attempt++) {
      if (Gateway.resetSeq !== seq) {
        Gateway.lastCaptureError = '网关会话已重置';
        return '';
      }
      const budgetLeft: number = BUDGET_MS - (Date.now() - t0);
      if (budgetLeft < 4000) {
        Gateway.lastCaptureError = '截屏超时（预算耗尽）：' + (Gateway.lastCaptureError.length > 0
          ? Gateway.lastCaptureError : '设备未在预期时间内产出图像');
        return '';
      }
      const curW: number = plans[attempt];
      // 第 1 轮若调用方给了 height 就用它，否则按屏幕比例推；第 2 轮是原图不带参数
      const curH: number = curW > 0
        ? (attempt === 0 && wantH > 0 ? wantH : Math.round(curW * dh / dw))
        : 0;
      const geo: string = curW > 0
        ? (' -w ' + String(curW) + ' -h ' + String(curH))
        : '';
      const perTry: number = Math.min(12000, budgetLeft);
      // stderr 不再丢弃：设备侧的真实报错要能带回来
      const cmd: string = 'rm -f ' + shot + ';'
        + ' OUT=$(snapshot_display' + geo + ' -f ' + shot + ' 2>&1); RC=$?;'
        + ' echo @@RC@@$RC; echo @@OUT@@$OUT;'
        + ' echo @@SZ@@; stat -c %s ' + shot + ' 2>/dev/null || wc -c < ' + shot + ';'
        + ' echo @@END@@';
      let r: ExecResult;
      try {
        r = await Gateway.exec(cmd, perTry, '@@END@@');
      } catch (e) {
        Gateway.lastCaptureError = '命令通道异常：' + (e as Error).message;
        continue;
      }
      if (Gateway.resetSeq !== seq) {
        Gateway.lastCaptureError = '网关会话已重置';
        return '';
      }
      const devOut: string = r.out;

      const iSz: number = devOut.indexOf('@@SZ@@');
      const szRaw: string = iSz >= 0 ? devOut.substring(iSz + 6).trim() : '';
      const size: number = Number.parseInt(szRaw, 10);
      if (!(size > 1024)) {
        // 把设备侧原始回显抖出来，这是唯一能定位「为什么拍不出来」的线索
        let detail: string = '';
        const iOut: number = devOut.indexOf('@@OUT@@');
        if (iOut >= 0) {
          const endOut: number = iSz >= 0 ? iSz : devOut.length;
          detail = devOut.substring(iOut + 7, endOut).trim();
        }
        if (detail.length === 0 && r.err.length > 0) {
          detail = r.err.trim();
        }
        Gateway.lastCaptureError = '设备侧未产出图像'
          + (size >= 0 && !isNaN(size) ? ('（文件 ' + String(size) + ' 字节）') : '')
          + (detail.length > 0 ? ('：' + detail.substring(0, 200)) : '');
        console.info('[SP-GW] 截屏第 ' + String(attempt + 1) + ' 轮失败：' + Gateway.lastCaptureError);
        continue;
      }
      if (size > MAX_SHOT_BYTES) {
        // 只有第 1 轮还有降档空间；第 2 轮已是原图，超限也照发（宁可慢也不要失败）
        console.info('[SP-GW] 截图文件偏大 (' + String(size) + 'B)');
      }
      // [SP-FIX-CAPTURE-BUDGET] pullBase64 内部是 60s/90s × 2 次重试，必须把剩余预算传进去，
      // 否则它能单独跑满两分钟，把 ApiServer 的 35s 超时和单条 hdcd 会话一起拖死。
      const pullBudget: number = BUDGET_MS - (Date.now() - t0);
      if (pullBudget < 3000) {
        Gateway.lastCaptureError = '截屏后剩余预算不足（' + String(pullBudget) + 'ms），放弃回传';
        return '';
      }
      const b64: string = await Gateway.pullBase64(shot, size, pullBudget);
      if (Gateway.resetSeq !== seq) {
        Gateway.lastCaptureError = '网关会话已重置';
        return '';
      }
      if (b64.length === 0) {
        Gateway.lastCaptureError = '图像回传失败（base64 为空或长度校验不过）';
        console.info('[SP-GW] ' + Gateway.lastCaptureError);
        continue;
      }
      // JPEG 魔数的 base64 前缀一定是 /9j/
      if (b64.indexOf('/9j/') !== 0) {
        Gateway.lastCaptureError = '回传内容不是合法 JPEG（头部 ' + b64.substring(0, 8) + '）';
        console.info('[SP-GW] ' + Gateway.lastCaptureError);
        continue;
      }
      if (b64.length > MAX_B64_CHARS) {
        console.info('[SP-GW] base64 偏大 (' + String(b64.length) + ')，仍按原图返回');
      }
      Gateway.lastCaptureError = '';
      return b64;
    }
    if (Gateway.lastCaptureError.length === 0) {
      Gateway.lastCaptureError = '截屏失败（未知原因）';
    }
    return '';
  }

  /**
   * 取回文件的 base64；expectSize 已知时严格校验长度，长度不符视为传输截断并重试。
   *
   * [SP-FIX-PULL-BUDGET] 新增 maxMs：调用方（capture）给一个硬预算，内部所有重试
   * 共享这个预算。旧实现每次重试各自 60s/90s，两次就能跑满两分钟。
   */
  static async pullBase64(remotePath: string, expectSize: number = 0, maxMs: number = 0): Promise<string> {
    const seq: number = Gateway.resetSeq;
    const pullT0: number = Date.now();
    const ch: string = await Gateway.resolve(false);
    if (Gateway.resetSeq !== seq) {
      return '';
    }
    if (ch === 'pc') {
      const b: string = await Broker.pullBase64(remotePath);
      if (Gateway.resetSeq !== seq) {
        return '';
      }
      if (b.length > 0) {
        return b;
      }
      Gateway.modDropToLocal();
    }
    const want: number = expectSize > 0 ? Math.ceil(expectSize / 3) * 4 : 0;
    const baseTimeout: number = expectSize > 262144 ? 90000 : 60000;
    for (let attempt = 0; attempt < 2; attempt++) {
      if (Gateway.resetSeq !== seq) {
        return '';
      }
      // [SP-FIX-PULL-BUDGET] 有硬预算时：剩余不足 3 秒直接放弃，单次超时取 min(基础值, 剩余)
      let tryTimeout: number = baseTimeout;
      if (maxMs > 0) {
        const left: number = maxMs - (Date.now() - pullT0);
        if (left < 3000) {
          console.info('[SP-GW] pullBase64 预算耗尽（剩 ' + String(left) + 'ms），放弃回传');
          return '';
        }
        tryTimeout = left < baseTimeout ? left : baseTimeout;
      }
      const qp: string = Gateway.q(remotePath);
      const r: ExecResult = await Gateway.exec(
        'base64 -w 0 ' + qp + ' 2>&1; echo; echo @@B64@@',
        tryTimeout, '@@B64@@');
      if (Gateway.resetSeq !== seq || r.err.indexOf('中止') >= 0) {
        return '';
      }
      if (r.code !== 0) {
        continue;
      }
      let txt: string = r.out.split('\n').join('').split('\r').join('').trim();
      if (txt.indexOf('No such') >= 0 || txt.indexOf('Permission denied') >= 0) {
        return '';
      }
      if (want > 0 && txt.length !== want) {
        console.info('[SP-GW] base64 长度不符 ' + String(txt.length) + ' != ' + String(want) + '，重试');
        continue;
      }
      if (txt.length > 0 && txt.indexOf('=') === 0) {
        continue;
      }
      return txt;
    }
    return '';
  }

  static async pushBase64(remotePath: string, b64: string, timeout: number = 90000): Promise<boolean> {
    const ch: string = await Gateway.resolve(false);
    if (ch === 'pc') {
      const ok: boolean = await Broker.push(remotePath, b64, timeout);
      if (ok) {
        return true;
      }
      Gateway.modDropToLocal();
    }
    const tmp: string = remotePath + '.spb64';
    const qTmp: string = Gateway.q(tmp);
    const qRemote: string = Gateway.q(remotePath);
    await Gateway.exec('rm -f ' + qTmp, 15000);
    // [SP-FIX-CHUNK] 3000 太小：传 1MB 要 350 次 shell 往返。
    // 本机 shell 的单条命令长度上限远高于 8KB，8000 与 WorkerInstaller 的分片对齐。
    const chunk: number = 8000;
    for (let i = 0; i < b64.length; i += chunk) {
      const piece: string = b64.substring(i, Math.min(i + chunk, b64.length));
      const r: ExecResult = await Gateway.exec('printf %s ' + Gateway.q(piece) + ' >> ' + qTmp, 20000);
      if (r.code !== 0) {
        return false;
      }
    }
    const r2: ExecResult = await Gateway.exec(
      'base64 -d ' + qTmp + ' > ' + qRemote + ' && rm -f ' + qTmp, 30000);
    return r2.code === 0;
  }

  static async tap(x: number, y: number): Promise<ExecResult> {
    return Gateway.execMarked('uitest uiInput click ' + Math.round(x) + ' ' + Math.round(y), 15000);
  }

  static async swipe(x1: number, y1: number, x2: number, y2: number, duration: number): Promise<ExecResult> {
    const dx: number = x2 - x1;
    const dy: number = y2 - y1;
    const dist: number = Math.sqrt(dx * dx + dy * dy);
    const sec: number = duration > 0 ? duration / 1000 : 0.3;
    let v: number = Math.round(dist / sec);
    if (v < 200) {
      v = 200;
    }
    if (v > 40000) {
      v = 40000;
    }
    return Gateway.execMarked('uitest uiInput swipe ' + Math.round(x1) + ' ' + Math.round(y1) + ' '
      + Math.round(x2) + ' ' + Math.round(y2) + ' ' + v, 15000);
  }

  static async keyEvent(name: string): Promise<ExecResult> {
    if (!/^[A-Za-z0-9_]+$/.test(name)) {
      const fail: ExecResult = { code: -1, out: '', err: '非法按键名' };
      return fail;
    }
    return Gateway.execMarked('uitest uiInput keyEvent ' + name, 15000);
  }

  /** 向当前获得焦点的输入框注入文本（uid 2000 通过 uitest 实现） */
  static async inputText(text: string): Promise<ExecResult> {
    const safe: string = text.split("'").join("'\\''");
    return Gateway.execMarked("uitest uiInput text '" + safe + "'", 15000);
  }

  /** 仅点亮屏幕（power-shell wakeup，非切换，比 Power 键稳） */
  static async wake(): Promise<ExecResult> {
    return Gateway.execMarked('power-shell wakeup 2>&1', 15000);
  }

  /** 本机保存的锁屏 PIN：只在本进程内使用，任何 API 入参都不接受 PIN */
  static localPin(): string {
    const c: common.Context | null = Gateway.ctx;
    if (c === null) {
      return '';
    }
    try {
      const store = preferences.getPreferencesSync(c, { name: PREFS });
      return store.getSync('unlockPin', '') as string;
    } catch (e) {
      return '';
    }
  }

  /** 从屏幕中部上滑（用于锁屏露出 PIN 键盘） */
  static async swipeUp(w: number, h: number): Promise<ExecResult> {
    return Gateway.exec('uitest uiInput swipe ' + Math.round(w * 0.5) + ' ' + Math.round(h * 0.54)
      + ' ' + Math.round(w * 0.5) + ' ' + Math.round(h * 0.24) + ' 12000', 15000);
  }

  /**
   * 一键解锁：亮屏 → 中部上滑 → 按 PIN 点数字键。
   * 整条序列放进一次 shell 里跑，避免每条命令单独起进程把屏幕拖黑。
   * 键盘坐标按真机实测比例换算（2800×1840 下三列 x=0.394/0.5/0.605，
   * 三行 y=0.421/0.566/0.712，0 键 y=0.857）。
   */
  static async unlock(pin: string, wakeDelayMs: number, gapMs: number,
                      w: number, h: number, offFirst: boolean = false): Promise<ExecResult> {
    const p: string = pin.split("'").join('');
    if (p.length === 0) {
      return Gateway.exec('echo no-pin', 10000);
    }
    const delay: number = wakeDelayMs > 0 ? Math.min(wakeDelayMs, 5000) / 1000 : 0.8;
    const gap: number = gapMs > 0 ? Math.min(gapMs, 2000) / 1000 : 0.3;
    const ds: string = delay.toFixed(2);
    const gs: string = gap.toFixed(2);
    let cmd: string = '';
    if (offFirst) {
      // 测试用：先用 Power 把屏按灭，等锁屏状态稳定，再走完整解锁序列
      cmd = 'uitest uiInput keyEvent Power >/dev/null 2>&1; sleep 1.2; ';
    }
    cmd += 'power-shell wakeup >/dev/null 2>&1; sleep ' + ds
      + '; uitest uiInput swipe ' + Math.round(w * 0.5) + ' ' + Math.round(h * 0.54)
      + ' ' + Math.round(w * 0.5) + ' ' + Math.round(h * 0.24) + ' 12000 >/dev/null 2>&1; sleep 0.55';
    for (let i = 0; i < p.length; i++) {
      const ch: string = p.charAt(i);
      let cx: number = 0.5;
      let cy: number = 0.857;
      if (ch === '1' || ch === '4' || ch === '7') {
        cx = 0.394;
      } else if (ch === '3' || ch === '6' || ch === '9') {
        cx = 0.605;
      }
      if (ch === '1' || ch === '2' || ch === '3') {
        cy = 0.421;
      } else if (ch === '4' || ch === '5' || ch === '6') {
        cy = 0.566;
      } else if (ch === '7' || ch === '8' || ch === '9') {
        cy = 0.712;
      }
      cmd += '; uitest uiInput click ' + Math.round(w * cx) + ' ' + Math.round(h * cy)
        + ' >/dev/null 2>&1; sleep ' + gs;
    }
    cmd += '; echo @@SPUNLOCK@@';
    return Gateway.exec(cmd, 30000, '@@SPUNLOCK@@');
  }

  /** 导出当前界面布局树（uitest dumpLayout），返回 JSON 原文 */
  static async dumpUi(): Promise<ExecResult> {
    const p: string = '/data/local/tmp/.sp_ui.json';
    const prep: ExecResult = await Gateway.exec(
      'rm -f ' + p + '; uitest dumpLayout -p ' + p + ' >/dev/null 2>&1; ' +
        'echo @@SZ@@; stat -c %s ' + p + ' 2>/dev/null; echo @@END@@',
      30000, '@@END@@');
    if (prep.code !== 0) {
      return prep;
    }
    const i: number = prep.out.indexOf('@@SZ@@');
    const szRaw: string = i >= 0 ? prep.out.substring(i + 6).trim() : '';
    const size: number = Number.parseInt(szRaw, 10);
    if (!(size > 0)) {
      const fail: ExecResult = { code: -1, out: '', err: '布局导出失败' };
      return fail;
    }
    return await Gateway.readFile(p);
  }

  /** netstat 全量套接字（uid 2000 读不了 /proc/net/tcp，但 netstat 可以） */
  static async sockets(): Promise<ExecResult> {
    return Gateway.execMarked('netstat -an 2>&1', 20000);
  }

  /** 单个应用的完整 bundle 信息（bm dump -n），含权限、UID、主 Ability */
  static async appDetail(bundle: string): Promise<ExecResult> {
    return Gateway.execMarked('bm dump -n ' + Gateway.q(bundle) + ' 2>&1', 30000);
  }

  /** 安装 HAP（必须已签名；replace=true 覆盖安装） */
  static async install(path: string, replace: boolean): Promise<ExecResult> {
    return Gateway.execMarked('bm install ' + (replace ? '-r ' : '') + '-p ' + Gateway.q(path) + ' 2>&1', 60000);
  }

  /** 强停应用（kill -9 对非本 uid 进程无效，这条才管用） */
  static async forceStop(bundle: string): Promise<ExecResult> {
    return Gateway.execMarked('aa force-stop ' + Gateway.q(bundle) + ' 2>&1', 15000);
  }

  /** 系统参数里 uid 2000 可读的那几个 */
  static async sysParams(): Promise<ExecResult> {
    return Gateway.execMarked(
      'for p in const.product.brand const.product.model const.product.name ' +
        'const.ohos.apiversion const.product.software.version const.product.cpu.abilist; ' +
        'do echo "$p=$(param get $p 2>/dev/null)"; done', 20000);
  }

  static async storage(): Promise<ExecResult> {
    return Gateway.execMarked('df -h /data 2>&1', 20000);
  }

  static async topSnapshot(): Promise<ExecResult> {
    return Gateway.execMarked('top -n 1 2>&1', 30000);
  }

  /** 设备 UDID（bm get -u，uid 2000 可读，比 param get sn 可靠） */
  static async udid(): Promise<ExecResult> {
    return Gateway.exec('bm get -u 2>&1', 20000);
  }

  /** 清指定应用的缓存（mode=data 时才清数据，默认只清缓存） */
  static async cleanBundle(bundle: string, mode: string): Promise<ExecResult> {
    const flag: string = mode === 'data' ? '-d' : '-c';
    return Gateway.execMarked('bm clean -n ' + Gateway.q(bundle) + ' ' + flag + ' 2>&1', 30000);
  }

  /** 系统事件历史（hisysevent）：可查崩溃、性能、安全、行为四类 */
  static async sysEvents(type: string, domain: string, name: string, count: number): Promise<ExecResult> {
    let cmd: string = 'hisysevent -l';
    if (type.length > 0) {
      cmd += ' -g ' + Gateway.q(type);
    }
    if (domain.length > 0) {
      cmd += ' -o ' + Gateway.q(domain);
    }
    if (name.length > 0) {
      cmd += ' -n ' + Gateway.q(name);
    }
    const n: number = count > 0 ? Math.min(count, 500) : 20;
    cmd += ' -m ' + String(n);
    return Gateway.execMarked(cmd + ' 2>&1', 30000);
  }

  /** 日志缓冲区尾部 N 行（hilog -x -z） */
  static async hilogTail(count: number): Promise<ExecResult> {
    const n: number = count > 0 ? Math.min(count, 2000) : 200;
    return Gateway.execMarked('hilog -x -z ' + String(n) + ' 2>&1', 30000);
  }

  /** 崩溃/异常退出记录列表（hidumper -e --list，绕开被拒的 /data/log） */
  static async crashList(): Promise<ExecResult> {
    return Gateway.execMarked('hidumper -e --list 2>&1', 30000);
  }

  /** 按 record_id 读崩溃日志全文（含设备信息、堆栈） */
  static async crashDetail(id: string): Promise<ExecResult> {
    let safe: string = '';
    for (let i = 0; i < id.length; i++) {
      const c: string = id.charAt(i);
      if (c >= '0' && c <= '9') {
        safe += c;
      }
    }
    if (safe.length === 0) {
      return Gateway.exec('echo no-record-id', 10000);
    }
    return Gateway.execMarked('hidumper -e --print ' + safe + ' 2>&1', 30000);
  }

  /**
   * F-01 双路径对照：直接访问崩溃日志目录，预期被 DAC 拒绝。
   * 只做 ls，不读正文，用于和 crashList / crashDetail 形成对照证据。
   */
  static async catFaultlogDenied(): Promise<ExecResult> {
    return Gateway.execMarked('ls -l /data/log/faultlog/faultlogger 2>&1 | head -3', 20000);
  }

  /**
   * 内存概览：`free -m` + `/proc/meminfo` 摘要。
   *
   * ── [SP-FIX-MEM] 2026-12-08 实测：不能再用 `hidumper --mem` ────────────
   * 原实现是 `hidumper --mem 2>&1`，在 HarmonyOS NEXT 7.0.0.111 上**永远不返回**：
   *   · 直接走 shell 跑，30 秒超时（没有任何输出）
   *   · 走这个端点（超时 45 秒），也是超时、out 为空
   * 这个端点还占着 worker 的串行队列，越调用越拖。
   * 实测可用的替代（都是 0.1 秒级）：
   *   · `free -m`        → 0.14s，total/used/free/swap 齐全
   *   · `cat /proc/meminfo` → 0.15s，MemTotal/MemFree/MemAvailable/Cached 等
   * 两者都跑，拼成一份可读的概览。要逐进程 PSS 明细请用 `/v1/process/detail`。
   */
  static async memDump(): Promise<ExecResult> {
    return Gateway.execMarked(
      'free -m 2>/dev/null; echo; echo "--- /proc/meminfo (head) ---"; '
      + 'head -8 /proc/meminfo 2>/dev/null', 20000);
  }

  /** 全局 CPU 负载 + 进程占用（hidumper --cpuusage） */
  static async cpuDump(): Promise<ExecResult> {
    return Gateway.execMarked('hidumper --cpuusage 2>&1', 30000);
  }

  /** 网卡信息：IP / MAC / 收发字节 / 丢包（ifconfig） */
  static async ifaces(): Promise<ExecResult> {
    return Gateway.execMarked('ifconfig 2>&1', 20000);
  }

  /**
   * 全局网络流量（hidumper --net）。
   *
   * ── [SP-FIX-NET] 2026-12-08 实测：必须带 `head` 消费输出 ──────────────
   * 裸跑 `hidumper --net 2>&1` 会一直吐数据、永不结束，端点 30 秒超时，
   * 而且**占着 worker 的串行队列**，连带把后面 `/v1/shell` 也拖成「鉴权无响应」。
   * 加了输出消费者之后实测 2.88 秒正常返回。
   * 这份数据我们只用到「收到/发出总字节」那两行，后面几百行明细本来就是垃圾。
   */
  static async netTraffic(): Promise<ExecResult> {
    return Gateway.execMarked('hidumper --net 2>&1 | head -12', 30000);
  }

  /** 单进程详情：线程、FD、挂载（hidumper -p pid） */
  static async procDetail(pid: number): Promise<ExecResult> {
    return Gateway.execMarked('hidumper -p ' + Math.round(pid) + ' 2>&1', 30000);
  }

  /** 每核实时频率（hidumper --cpufreq） */
  static async cpuFreq(): Promise<ExecResult> {
    return Gateway.execMarked('hidumper --cpufreq 2>&1', 20000);
  }

  /** 系统基础信息集群：BuildId / OsVersion / 机型（hidumper -c base） */
  static async sysCluster(): Promise<ExecResult> {
    return Gateway.execMarked('hidumper -c base 2>&1', 30000);
  }

  /** 全系统 HSP 共享库清单（bm dump-shared -a） */
  static async sharedLibs(): Promise<ExecResult> {
    return Gateway.execMarked('bm dump-shared -a 2>&1', 30000);
  }

  /** 某应用的补丁(quickfix)状态（bm quickfix -q -b） */
  static async quickFix(bundle: string): Promise<ExecResult> {
    return Gateway.execMarked('bm quickfix -q -b ' + Gateway.q(bundle) + ' 2>&1', 30000);
  }

  /**
   * 用 shell 里的 openssl 直接发 HTTPS 请求（uid 2000 有 netsys_socket 组，网络可用）。
   * 只允许字母数字和少量 URL 字符，避免命令注入。
   */
  static async httpFetch(url: string): Promise<ExecResult> {
    let u: string = url;
    if (u.startsWith('https://')) {
      u = u.substring(8);
    } else if (u.startsWith('http://')) {
      u = u.substring(7);
    }
    let hostPort: string = u;
    let path: string = '/';
    const slash: number = u.indexOf('/');
    if (slash >= 0) {
      hostPort = u.substring(0, slash);
      path = u.substring(slash);
    }
    let host: string = hostPort;
    let port: string = '443';
    const colon: number = hostPort.indexOf(':');
    if (colon > 0) {
      host = hostPort.substring(0, colon);
      port = hostPort.substring(colon + 1);
    }
    const okChars: string = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_';
    for (let i = 0; i < host.length; i++) {
      if (!okChars.includes(host.charAt(i))) {
        return Gateway.exec('echo bad-host', 10000);
      }
    }
    const okPort: string = '0123456789';
    for (let i = 0; i < port.length; i++) {
      if (!okPort.includes(port.charAt(i))) {
        return Gateway.exec('echo bad-port', 10000);
      }
    }
    const okPath: string = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_/?=&%';
    let safePath: string = '';
    for (let i = 0; i < path.length; i++) {
      const c: string = path.charAt(i);
      if (okPath.includes(c)) {
        safePath += c;
      }
    }
    if (safePath.length === 0) {
      safePath = '/';
    }
    if (port === '80') {
      // 明文 HTTP 走不了 s_client，这里统一按 443 处理会失败，直接提示
      return Gateway.exec('echo only-https', 10000);
    }
    const cmd: string = "echo -e 'GET " + safePath + " HTTP/1.0\\r\\nHost: " + host
      + "\\r\\nUser-Agent: StarPivot\\r\\nConnection: close\\r\\n\\r\\n'"
      + ' | openssl s_client -quiet -connect ' + host + ':' + port + ' 2>/dev/null | head -c 20000';
    return Gateway.execMarked(cmd, 30000);
  }

  static async processText(): Promise<ExecResult> {
    return Gateway.execMarked('ps -ef', 20000);
  }

  static parseProcess(text: string): ProcessItem[] {
    return Broker.parseProcess(text);
  }

  static async listDir(path: string): Promise<ExecResult> {
    // 大目录的 ls 输出可能上百 KB：带哨兵，避免多等 2.5 秒或被截断
    return Gateway.execMarked('ls -lA ' + Gateway.q(path) + ' 2>&1', 30000);
  }

  static async readFile(path: string): Promise<ExecResult> {
    return Gateway.execMarked('cat ' + Gateway.q(path) + ' 2>&1', 30000);
  }

  /** 带体积上限的读取（给 HTTP /v1/file/read 兜底，单次 RTT 兼防伪文件无限输出） */
  static async readFileLimited(path: string, maxBytes: number = 524288): Promise<ExecResult> {
    const qp: string = Gateway.q(path);
    const limit: number = maxBytes + 1;
    const r: ExecResult = await Gateway.execMarked('head -c ' + limit + ' ' + qp + ' 2>&1', 30000);
    if (r.code === 0 && r.out.length > 0) {
      const byteLen: number = new util.TextEncoder().encodeInto(r.out).length;
      if (byteLen > maxBytes) {
        const fail: ExecResult = {
          code: -1,
          out: '',
          err: '文件过大（> ' + maxBytes + ' B），请改用 /v1/file/base64 或分段读取'
        };
        return fail;
      }
    }
    return r;
  }

  static async writeFile(path: string, content: string): Promise<ExecResult> {
    return Gateway.execMarked('printf %s ' + Gateway.q(content) + ' > ' + Gateway.q(path) + ' 2>&1', 20000);
  }

  static async removeFile(path: string): Promise<ExecResult> {
    return Gateway.execMarked('rm -f ' + Gateway.q(path) + ' 2>&1', 10000);
  }

  static async killProcess(pid: number): Promise<ExecResult> {
    const safePid: number = Math.floor(pid);
    if (!Number.isFinite(safePid) || safePid <= 0) {
      const fail: ExecResult = { code: -1, out: '', err: 'pid 必须为正整数' };
      return fail;
    }
    return Gateway.execMarked('kill -9 ' + safePid + ' 2>&1', 15000);
  }

  static async uninstall(bundle: string): Promise<ExecResult> {
    return Gateway.execMarked('bm uninstall -n ' + Gateway.q(bundle) + ' 2>&1', 30000);
  }

  static async startApp(bundle: string): Promise<ExecResult> {
    // aa start 只给 -b 会报"找不到可隐式启动的应用"，必须带 -a 主 Ability。
    // 主 Ability 名从 bundle dump 里的 "mainAbility" 字段取，取不到再退回 EntryAbility。
    let ab: string = '';
    try {
      const d: ExecResult = await Gateway.execMarked('bm dump -n ' + Gateway.q(bundle) + ' 2>/dev/null', 30000);
      const key: string = '"mainAbility": "';
      const i: number = d.out.indexOf(key);
      if (i >= 0) {
        const j: number = d.out.indexOf('"', i + key.length);
        if (j > i) {
          ab = d.out.substring(i + key.length, j);
        }
      }
    } catch (e) {
    }
    if (ab.length === 0) {
      ab = 'EntryAbility';
    }
    return Gateway.execMarked('aa start -a ' + ab + ' -b ' + Gateway.q(bundle) + ' 2>&1', 20000);
  }

  static async appList(): Promise<ExecResult> {
    // bm dump -a -l 在装满应用的机器上能到几百 KB，必须带哨兵
    return Gateway.execMarked('bm dump -a -l', 90000);
  }

  static async deviceInfo(): Promise<ExecResult> {
    return Gateway.execMarked(
      'echo model=$(param get const.product.model); ' +
      'echo brand=$(param get const.product.brand); ' +
      'echo api=$(param get const.ohos.apiversion); ' +
      'echo ver=$(param get const.product.software.version)', 20000);
  }
}
