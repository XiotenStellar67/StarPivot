import { common, bundleManager } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { Gateway } from 'starpivot_common';
import { ExecResult } from 'starpivot_common';
import {
  InstallPlan, InstallReject, InstallTarget, REJECT_PATH_INVALID, REJECT_TRUST_ROOT, WorkerProfileFacts,
  classifyReject, looksFailed, looksInstalled, planInstall, rejectMessage, scanProfile
} from './InstallVerdict';
import {BUNDLED_MODULE, USE_BUNDLED_WORKER,  RECEIPT_FILE, WORKER_MODULE, WORKER_RAW_HAP, WORKER_RAW_JSON, writeTextAtomic } from 'starpivot_common';

/**
 * WorkerInstaller —— 把内嵌在 rawfile 里的工作模块装到本机。
 *
 * 为什么要把 worker 塞进 rawfile：
 *   工作模块（entry_test）是测试构建产物，不能随主包上架，也没法要求用户
 *   手动装第二个 HAP。把它当资源内嵌，首次激活时用 shell（uid 2000）自行
 *   `bm install`，用户就只需要装一个包。
 *
 * 全程校验，不信任 rawfile：
 *   包名 / 模块名 / versionCode / sha256 / 体积 五项都过才传输；
 *   传完在设备侧再算一次 sha256，对不上直接放弃 —— 不装来历不明的 HAP。
 *
 * ────────────────────────────────────────────────────────────────────────
 * 性能说明（本次修订）
 * ────────────────────────────────────────────────────────────────────────
 * 旧实现的病根是「命令条数 + 串行往返」：
 *   chunk = 3000 → base64 共 2,268,766 字符 → 757 条传输命令；
 *   加上清理 / 解码 / sha256 / bm install / 确认 / 清尾，一次冷装约 761 条命令。
 *   LocalHdc.exec 全程串行（LocalHdc.acquireLock），单条往返 100–200 ms，
 *   于是 761 条 = 75–150 s 起步，实测常超 2 分钟；而进度每 8 片才推一次，
 *   又按「片数」而不是按「字节/时间」算，数字长时间钉在 10%–66% 之间不动。
 *
 * 现在的做法：
 *   1) 分片 3000 → 8000（TRANSFER_CHUNK），传输命令 757 → 284 条，
 *      命令总数 761 → 288 条（−62%）。
 *   2) 每条命令尾部带哨兵（`; echo @@SPCHUNK@@` + Gateway.exec 的 endMark 参数）：
 *      LocalHdc.rawExec 一旦在输出里看到哨兵就立刻返回（LocalHdc.ets:1097 用
 *      150 ms 轮询、1120-1127 命中即 break），不再靠「700 ms 空闲窗口」猜命令
 *      结束，也不会在 stdout 为空时白等到 timeout。这是省时间的大头。
 *   3) 「清理临时目录 + 建空文件」并进第 0 条传输命令，少 1 条往返。
 *   4) 「base64 -d 解码」和「sha256sum 校验」合成 1 条命令，少 1 条往返；
 *      校验强度不变 —— 仍在设备侧对解码后的文件算 sha256，再和清单逐字符比。
 *   5) 进度改成时间驱动（≥120 ms）或片数驱动（≥8 片）先到者推，并按真实
 *      已传字节 + 速率 + 剩余秒数说话，percent 单调不减。
 *
 *   预估冷装：284 × ~100 ms ≈ 28 s 传输 + 解码/校验 ~2 s + bm install 3–8 s
 *   + 确认与清尾 ~0.4 s ≈ 35–45 s（原 120–180 s，约 3–4 倍）。
 *
 * 为什么分片取 8000（上限取舍）：
 *   - 帧头里 payload 长度只占 2 字节（LocalHdc.ets:297-298，上限 65,535），
 *     8000 个 ASCII base64 字符（≈8 KB）离帧上限还有一个数量级。
 *   - 真正先撞到的是设备侧 hdcd 的 shell 行缓冲（原作者注释就写在这），
 *     它的确切长度没有公开文档，8000 取「明显更大、但仍留一个量级余量」。
 *   - 万一行缓冲真截断，设备侧 sha256 必然对不上 → 直接抛错中止，
 *     不会静默装半个包；错误信息里会提示把 TRANSFER_CHUNK 调小。
 *   - 想更快就把 TRANSFER_CHUNK 提到 12000（190 条）甚至 16000（142 条），
 *     但每档都必须先在某台真机上跑通一次完整安装（sha256 过）再改，别盲调。
 * ────────────────────────────────────────────────────────────────────────
 */

/** 单条传输命令携带的 base64 字符数（取值理由见文件头「性能说明」） */
const TRANSFER_CHUNK: number = 8000;
/** 进度最短推送间隔：太快会把 UI 刷爆，太慢用户以为卡死 */
const PROGRESS_MIN_GAP_MS: number = 120;
/** 即使耗时很短，也每 N 片强行推一次，保证任何设备上都不会长时间静止 */
const PROGRESS_MAX_CHUNKS: number = 8;
/** 传输段占用 10%–66%，留给后面的解码/安装/确认 */
const PCT_TRANSFER_FROM: number = 10;
const PCT_TRANSFER_TO: number = 66;

/** 各阶段命令的结束哨兵：shell 侧最后 echo 一次，rawExec 见到就返回 */
const MARK_CHUNK: string = '@@SPCHUNK@@';
const MARK_SUM: string = '@@SPSUM@@';
const MARK_INSTALL: string = '@@SPINSTALL@@';

export class WorkerManifest {
  bundleName: string = '';
  moduleName: string = '';
  versionCode: number = 0;
  sha256: string = '';
  size: number = 0;
}

/**
 * [SP-FIX-VERMATCH-JSON] `bm dump -n <bundle>` 首行是 `appId: xxx`，之后是**合法 JSON**。
 * 顶层 `hapModuleInfos[]` 里每个模块对象自带 `name` / `moduleName` / `versionCode`。
 *
 * 旧实现用正则扫 ±2500 字符窗口，实测窗口会向前吞进主包 `entry` 的 versionCode：
 * 真机实录（20,277 B）里 `"name": "entry_test"` 在 char 16079，主包 `entry` 的
 * versionCode 在 char 13918 —— 窗口左界 13579 < 13918，主包版本被误吞，
 * 于是 `entry=10020101 / entry_test=10020100` 时仍返回 true，升级时永远跳过重装 worker。
 *
 * 现在直接解析 JSON 精准取模块自身字段；兜底也只向后扫到 `}` 结束，绝不向前回溯。
 */
interface BmHapModuleInfo {
  name?: string;
  moduleName?: string;
  versionCode?: number;
}

interface BmBundleDump {
  hapModuleInfos?: BmHapModuleInfo[];
}

export class InstallProgress {
  stage: string = '';
  percent: number = 0;
  detail: string = '';
}

export class WorkerInstaller {
  private ctx: common.Context;

  constructor(ctx: common.Context) {
    this.ctx = ctx;
  }

  private dir(): string {
    return this.ctx.filesDir;
  }

  private receiptPath(): string {
    return this.dir() + '/' + RECEIPT_FILE;
  }

  private ownBundle(): string {
    try {
      const info: bundleManager.BundleInfo =
        bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      // API 18 的 BundleInfo 上叫 name，新版本才加了 bundleName 字段
      const n: string = info.name;
      return n !== undefined && n !== null && n.length > 0 ? n : 'com.starpivot.hdctool.xs';
    } catch (e) {
      return 'com.starpivot.hdctool.xs';
    }
  }

  private ownVersionCode(): number {
    try {
      return bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).versionCode;
    } catch (e) {
      return 0;
    }
  }

  /** 读取并严格校验 rawfile 清单；任何一项不符直接抛，不做「尽力而为」 */
  async manifest(): Promise<WorkerManifest> {
    const rawJson: Uint8Array = await this.ctx.resourceManager.getRawFileContent(WORKER_RAW_JSON);
    const text: string = util.TextDecoder.create('utf-8').decodeToString(rawJson);
    const m: WorkerManifest = JSON.parse(text) as WorkerManifest;
    if (m === null || m === undefined) {
      throw new Error('工作模块清单为空');
    }
    if (m.bundleName !== this.ownBundle()) {
      throw new Error('工作模块包名与主包不一致：' + m.bundleName);
    }
    if (m.moduleName !== WORKER_MODULE) {
      throw new Error('工作模块名不匹配：' + m.moduleName);
    }
    if (m.versionCode !== this.ownVersionCode()) {
      throw new Error('工作模块版本 ' + m.versionCode + ' 与主包 ' + this.ownVersionCode() + ' 不一致，请重新构建');
    }
    if (!/^[a-f0-9]{64}$/.test(m.sha256)) {
      throw new Error('工作模块 sha256 格式非法');
    }
    if (m.size < 1024 || m.size > 16777216) {
      throw new Error('工作模块体积超出支持范围：' + m.size);
    }
    return m;
  }

  /** 上次成功安装留下的 sha256；没有就返回空串 */
  installedHash(): string {
    try {
      if (!fs.accessSync(this.receiptPath())) {
        return '';
      }
      return fs.readTextSync(this.receiptPath()).trim();
    } catch (e) {
      return '';
    }
  }

  /**
   * 设备上是否已注册 entry_test，且版本与期望一致。
   *
   * ────────────────────────────────────────────────────────────────────────
   * [SP-FIX-ISINSTALLED] 2026-12-08 实测修复，两个独立缺陷
   * ────────────────────────────────────────────────────────────────────────
   * 缺陷 A：用裸 exec 读 20 KB 输出，被「700 ms 空闲窗口」截断。
   *   实测 `bm dump -n com.starpivot.hdctool.xs` 输出 20277 字节、执行 0.09 秒，
   *   `"moduleName": "entry_test"` 在第 129 行（约第 4 KB 处之后仍继续增长）。
   *   Gateway.exec 不传 endMark 时，LocalHdc.rawExec 靠「输出静默 700 ms」判断
   *   命令结束 —— 大 JSON 中途只要停顿一次就提前返回半截，`entry_test` 被截在
   *   窗口外，indexOf 返回 -1，于是界面报「设备上还没有后台模块（entry_test）」，
   *   而同一屏上方又显示「模块 entry_test · 1739 KB」，自相矛盾。
   *   修法：改用 Gateway.execMarked()，命令尾部带哨兵 @@SPEND@@，见到才返回，
   *   不会截断（Gateway.bundleDump 一直就是这么写的，这里之前漏了）。
   *
   * 缺陷 B：versionCode 参数从头到尾没被使用。
   *   签名有 versionCode，函数体里零引用 —— 只要系统里存在任意版本的 entry_test
   *   就判定「已就绪」，永不重装。实测后果：AGC 包内嵌 worker 是
   *   1.2.7.26 / 10020096，主模块是 1.2.7.28 / 10020098，版本不一致却判 true，
   *   坏 worker 永远不会被替换。
   *   修法：从 dump 里抠出模块自身的 versionCode 逐字比对；<=0 时保持旧语义。
   * ────────────────────────────────────────────────────────────────────────
   *
   * 另：旧代码曾发 `bm dump -n <bundle> -m entry_test`，`-m` 在多数固件上不是
   * 合法选项，命令非零退出导致恒判 false。这里保留三种查法降级，但都改用带哨兵的
   * 通道，避免同一个截断问题在别的分支上复现。
   */
  async isInstalled(versionCode: number = 0, onStep?: (pct: number, detail: string) => void): Promise<boolean> {
    const bundle: string = this.ownBundle();
    // [SP-FIX-ENSURE-BUDGET] 三路查法共享 35 秒总预算，避免串行 30+30+20=80 秒卡死在 4%
    const deadline: number = Date.now() + 35000;
    const budget = (cap: number): number => {
      const left: number = deadline - Date.now();
      return left < 4000 ? 4000 : (left < cap ? left : cap);
    };

    // ① 全量 dump（最可靠）。必须用 execMarked：输出 20 KB，裸 exec 会被截断。
    const full: ExecResult = await Gateway.execMarked(
      'bm dump -n ' + bundle + ' 2>&1', budget(20000));
    const fullOut: string = full.out + (full.err !== undefined ? full.err : '');
    if (fullOut.indexOf(WORKER_MODULE) >= 0) {
      return WorkerInstaller.versionMatches(fullOut, versionCode);
    }
    if (Date.now() >= deadline) {
      throw new Error('检查后台模块超时（网关忙或 hdcd 未就绪），请稍后或重启星枢再试');
    }

    // ② -m 精确查（个别固件才支持，能查到时输出更小）
    // [SP-FIX-BM-DUMP] `-m` 不是 bm dump 的合法选项，多数固件上直接非零退出。
    // 这里保留它只为兼容极少数能识别该选项的固件：① 若已命中就不会走到这里，
    // 走不到就意味着 ① 没查到，此时 ② 失败也只是降级信号，不改变任何判断。
    // 随包分发路径（USE_BUNDLED_WORKER=true）根本不会进入本函数。
    if (onStep) {
      onStep(5, '精简查询后台模块');
    }
    const one: ExecResult = await Gateway.execMarked(
      'bm dump -n ' + bundle + ' -m ' + WORKER_MODULE + ' 2>&1', budget(15000));
    const oneOut: string = one.out + (one.err !== undefined ? one.err : '');
    if (oneOut.indexOf(WORKER_MODULE) >= 0) {
      return WorkerInstaller.versionMatches(oneOut, versionCode);
    }
    if (Date.now() >= deadline) {
      throw new Error('检查后台模块超时（网关忙或 hdcd 未就绪），请稍后或重启星枢再试');
    }

    // ③ 进程侧兜底：模块跑起来过就会留下进程/Ability 记录（[e] 避免 grep 自身命令行误命中）
    //    [SP-FIX-VERMATCH-JSON] 只有在「不知道期望版本」（versionCode <= 0）时才允许这条兜底放行。
    //    有明确期望版本时，进程存在只能证明「装过」，证明不了「版本对」——放行会让旧 worker 永远残留。
    if (versionCode <= 0) {
      if (onStep) {
        onStep(6, '核对后台模块进程');
      }
      const ps: ExecResult = await Gateway.execMarked(
        "ps -ef 2>/dev/null | grep -c '[e]ntry_test'", budget(10000));
      if (ps.code === 0 && Number(ps.out.trim()) > 0) {
        return true;
      }
    }

    return false;
  }

  /**
   * 从 bm dump 输出里比对 entry_test 模块**自身**的 versionCode。
   *
   * [SP-FIX-VERMATCH-JSON] 三个版本迭代的教训：
   *   v1 扫全文「任意一处等于期望值即通过」→ 主包升级后必然命中主包字段，恒 true。
   *   v2 锚点 ±2500 字符窗口 → 真机实录证明窗口左界会吞进主包 versionCode
   *      （`"name": "entry_test"` 在 char 16079，主包 versionCode 在 char 13918，
   *       16079-2500=13579 < 13918），依然恒 true。
   *   v3（当前）直接 JSON.parse 取 hapModuleInfos 里对应模块对象自身的 versionCode。
   *      实测 `bm dump` 首行是 `appId: ...`，从第一个 `{` 起是合法 JSON，可解析。
   *      解析失败才退回「只向后扫到 `}`」的兜底，绝不向前回溯跨模块。
   */
  private static versionMatches(dump: string, expect: number): boolean {
    if (expect <= 0) {
      return true;
    }
    // ① 主路径：JSON.parse 精准定位
    //    [SP-FIX-VER-TRAILING] `bm dump ... 2>&1` 尾部可能夹带告警文本，直接 parse 到末尾会抛错。
    //    截到最后一个 `}` 为止，把尾部噪声剔掉。
    const braceIdx: number = dump.indexOf('{');
    const lastBrace: number = dump.lastIndexOf('}');
    if (braceIdx >= 0 && lastBrace > braceIdx) {
      try {
        const parsed: BmBundleDump = JSON.parse(dump.substring(braceIdx, lastBrace + 1)) as BmBundleDump;
        const mods: BmHapModuleInfo[] | undefined = parsed.hapModuleInfos;
        if (mods !== undefined && Array.isArray(mods)) {
          for (let i = 0; i < mods.length; i++) {
            const hm: BmHapModuleInfo = mods[i];
            if (hm.moduleName === WORKER_MODULE || hm.name === WORKER_MODULE) {
              const v: number = typeof hm.versionCode === 'number' ? hm.versionCode : 0;
              if (v !== expect) {
                console.info('[SP-VER] 已装 worker 版本 ' + String(v) + ' != 期望 ' + String(expect));
              }
              return v === expect;
            }
          }
          // hapModuleInfos 解析成功但没有 entry_test → 就是没装
          console.info('[SP-VER] hapModuleInfos 中未找到 ' + WORKER_MODULE);
          return false;
        }
      } catch (e) {
        console.info('[SP-VER] bm dump 不是合法 JSON，退回文本兜底：' + (e as Error).message);
      }
    }
    // ② 兜底：从锚点向后扫，遇到下一个模块起点就截断。
    //    [SP-FIX-VER-FALLBACK] 不能用「第一个 `}`」当对象结束：真机实录里
    //    `"name": "entry_test"` 在 char 16079，第一个 `}` 是 `"requiredDeviceFeatures": {}`
    //    的收尾（char 16499，距锚点仅 420），而真正的 `"versionCode"` 在 char 16931（距 852）
    //    —— 按 `}` 截断必然扫不到 versionCode，恒返回 false。
    const anchor: string = '"name": "' + WORKER_MODULE + '"';
    const pos: number = dump.lastIndexOf(anchor);
    if (pos < 0) {
      return false;
    }
    // 窗口给足 1500 字符，遇到下一个模块的起始键就提前截断
    let tailEnd: number = Math.min(dump.length, pos + 1500);
    const nextMod: number = dump.indexOf('"hapPath"', pos);
    if (nextMod > pos && nextMod < tailEnd) {
      tailEnd = nextMod;
    }
    const tail: string = dump.substring(pos, tailEnd);
    const m: RegExpMatchArray | null = tail.match(/"versionCode"\s*:\s*(\d+)/);
    if (m === null) {
      return false;
    }
    const got: number = Number(m[1]);
    if (got !== expect) {
      console.info('[SP-VER] 兜底匹配：已装 worker 版本 ' + String(got) + ' != 期望 ' + String(expect));
    }
    return got === expect;
  }

  /**
   * 诊断用：把 bm dump 的原始概览返回给界面。
   * 「识别不到」时唯一能判断「到底装没装」的证据，直接展示给用户/日志。
   */
  async diagnose(): Promise<string> {
    const bundle: string = this.ownBundle();
    const r: ExecResult = await Gateway.exec(
      'echo "== bundle: ' + bundle + ' =="; '
      + 'bm dump -n ' + bundle + ' 2>&1 | head -c 1200; echo; '
      + 'echo "== 模块名出现次数 =="; '
      + 'bm dump -n ' + bundle + ' 2>&1 | grep -o ' + WORKER_MODULE + ' | wc -l',
      30000);
    return (r.out + (r.err !== undefined ? r.err : '')).trim();
  }

  /**
   * 确认随包分发的 worker 模块是否已在系统里。
   *
   * 只查 `bm dump`，不传输、不安装。查不到时返回 false 由调用方报错，
   * **不尝试补救安装** —— 随包模块装不上说明安装包本身有问题，
   * 这时强行 bm install 只会把「包不完整」伪装成「安装失败」，掩盖真因。
   */
  private async ensureBundledPresent(emit: (p: InstallProgress) => void): Promise<boolean> {
    const bundle: string = this.ownBundle();
    emit(pick('check', 55, '确认随包模块在册'));
    // [SP-FIX-BM-DUMP] 只用全量 `bm dump -n`，去掉不合法的 `-m` 兜底。
    // `bm dump` 没有 `-m` 参数，带它会报语法错误，精确查反而失败。
    const r: ExecResult = await Gateway.execMarked(
      'bm dump -n ' + bundle + ' 2>&1', 20000);
    const out: string = r.out + (r.err !== undefined ? r.err : '');
    const found: boolean = out.indexOf(BUNDLED_MODULE) >= 0;
    if (found) {
      console.info('[SP-INSTALL] 随包模块 ' + BUNDLED_MODULE + ' 已在册');
    } else {
      console.warn('[SP-INSTALL] 随包模块不在册，dump 输出：' + out.substring(0, 200));
    }
    return found;
  }

  /**
   * 确保设备上装着与本包一致的工作模块。
   * @returns true = 这次真的传输并安装过；false = 命中回执，直接跳过
   */
  async ensure(onProgress: (p: InstallProgress) => void,
              allowSelfInstall: boolean = false): Promise<boolean> {
    // percent 单调兜底：任何阶段的估算抖动都不许让界面进度条往回缩
    let lastPct: number = 0;
    const emit = (p: InstallProgress): void => {
      if (p.percent < lastPct) {
        p.percent = lastPct;
      } else {
        lastPct = p.percent;
      }
      onProgress(p);
    };

    // [SP-FIX-BUNDLED-FASTPATH] 随包分发的模块不需要安装，一步都不做。
    //
    // 走这条路径时 worker 是正式 feature 模块，由应用市场在装主包时一并装上，
    // 所以在系统里**一定已经在册**。这里只需要确认一下它真的在（防止极端情况下
    // 市场只装了主 HAP），然后直接返回 —— 不传输、不 bm install、不校验哈希。
    //
    // 这也正是「市场版也能用后台托管」的关键：整条失败的侧载链路被绕过去了。
    if (USE_BUNDLED_WORKER) {
      emit(pick('check', 50, '随包模块，无需安装'));
      const present: boolean = await this.ensureBundledPresent(emit);
      if (!present) {
        throw new Error('随包工作模块 ' + BUNDLED_MODULE + ' 不在系统里：'
          + '这通常意味着安装包不完整（只装了主 HAP 而没装 worker HAP）。'
          + '请从应用市场重新安装，或用 hdc install 装完整的 .app / 两个 HAP。');
      }
      emit(pick('done', 100, '随包模块已就绪'));
      return false;
    }

    const m: WorkerManifest = await this.manifest();
    emit(pick('check', 4, '探测网关通道'));

    // [SP-FIX-ENSURE-PROBE] 先用轻量探活确认 shell 通道畅通，避免队列已被大图堵死时在 4% 空等 80 秒
    const probe: ExecResult = await Gateway.execMarked('echo SP_PROBE_OK', 5000);
    if (probe.code !== 0 || probe.out.indexOf('SP_PROBE_OK') < 0) {
      const why: string = probe.err.length > 0 ? probe.err : '无响应';
      throw new Error('网关通道未就绪或已被大请求阻塞，请稍候或重启星枢后再试（' + why + '）');
    }
    emit(pick('check', 5, '检查后台模块'));

    // ── 主路径：模块在系统里且版本对得上就直接用 ──────────────────────
    // 不看回执哈希（手动装的 worker 根本不会有本应用写的回执，旧逻辑因此每次都
    // 判「没装」，然后去走那条在华为设备上注定失败的自装路径）。
    //
    // [SP-FIX-ISINSTALLED] 但**要看 versionCode**：1.2.7.28 之前这里只判「存不存在」，
    // 结果主包升级后旧 worker 永远不会被替换（实测 AGC 包内嵌 1.2.7.26 而主模块
    // 1.2.7.28，坏 worker 一直留着）。现在版本不符会落到下面的重装分支。
    if (await this.isInstalled(m.versionCode, (pct: number, detail: string) => {
      emit(pick('check', pct, detail));
    })) {
      emit(pick('done', 100, '模块已就绪，直接连接'));
      return false;
    }

    // ── 没装：不在这里替用户装 ────────────────────────────────────────
    // 应用自己签不了名，机内 bm install 会被 bms 的信任根拒（9568257）。
    // 与其白等 40 秒再报一个看不懂的错，不如把该做的事直接说清楚。
    if (!allowSelfInstall) {
      throw new Error('设备上还没有后台模块（' + WORKER_MODULE + '）。'
        + '请先手动装一次 worker HAP —— 主包先装、worker 后装，两者签名要一致；'
        + '装好后再点「激活后台」，它会直接连上（不再需要等待安装）。');
    }

    emit(pick('stage', 6, '读取内嵌模块'));
    const hap: Uint8Array = await this.ctx.resourceManager.getRawFileContent(WORKER_RAW_HAP);
    if (hap.byteLength !== m.size) {
      throw new Error('rawfile 体积与清单不符：' + hap.byteLength + ' / ' + m.size);
    }
    const sizeTotal: number = hap.byteLength;
    emit(pick('stage', 8, '编码 ' + humanBytes(sizeTotal) + ' 待传输'));

    // 后缀 .hap 是硬性要求，不是命名习惯：
    // bm install 在 BundleInstallChecker 里会用 CheckFileType(path, ".hap") 校验后缀，
    // 不匹配直接返回 ERR_APPEXECFWK_INSTALL_FILE_PATH_INVALID（9568269 /
    // "install file path invalid"）。这个错看着像路径或权限问题，实际是后缀问题 ——
    // 之前用 sha256 前 12 位做文件名且不带后缀，任何设备上都必然被拒。
    const target: string = '/data/local/tmp/starpivot-worker-' + m.sha256.substring(0, 12) + '.hap';
    const b64: string = new util.Base64Helper().encodeToStringSync(hap);
    const tmp: string = target + '.b64';
    const total: number = Math.ceil(b64.length / TRANSFER_CHUNK);

    // 传输：每片一条命令，尾部带哨兵，rawExec 见到哨兵立刻返回。
    // 第 0 条顺手把「清理旧临时文件 + 建空文件」做掉，省一条独立往返；
    // 权限说明（踩过坑）：这里**不能**用 umask 077。
    // 同一 shell 里 `base64 -d > target` 建出来的 .hap 会继承 mask 变成 0600、属主 uid 2000，
    // 而 bm install 是让 bms（system，uid 1000）去 access(F_OK) 这个路径的 —— 1000 既不是
    // owner 也不是 group，读不到 → 直接报 ERR_APPEXECFWK_INSTALL_FILE_PATH_INVALID
    // （9568269 / "install file path invalid"），看起来像路径错，其实是权限。
    // 临时 .b64 用 022 也够（它只在本 shell 内被读），最终 .hap 下面还会显式 chmod 644。
    const t0: number = Date.now();
    let lastEmitAt: number = 0;
    let lastEmitIdx: number = -PROGRESS_MAX_CHUNKS;
    let writtenBytes: number = 0;
    for (let i = 0; i < total; i++) {
      const piece: string = b64.substring(i * TRANSFER_CHUNK, Math.min((i + 1) * TRANSFER_CHUNK, b64.length));
      let cmd: string = '';
      if (i === 0) {
        cmd = 'umask 022; rm -rf ' + target + ' ' + tmp + "; printf '%s' '" + piece + "' > " + tmp;
      } else {
        cmd = "printf '%s' '" + piece + "' >> " + tmp;
      }
      let r: ExecResult = await Gateway.exec(cmd + '; echo ' + MARK_CHUNK, 20000, MARK_CHUNK);
      // [SP-FIX-CHUNK-RETRY] 单片偶发超时/断连时做幂等重试 1 次：
      // 第 0 片直接重覆写；>0 片先用 stat 核对设备侧实际长度，已写入则直接续传下一片，未写入再重发 >>，绝不重复追加
      if (r.code !== 0) {
        if (i === 0) {
          r = await Gateway.exec(cmd + '; echo ' + MARK_CHUNK, 20000, MARK_CHUNK);
        } else {
          const szRes: ExecResult = await Gateway.execMarked(
            'stat -c %s ' + tmp + ' 2>/dev/null || wc -c < ' + tmp, 5000);
          const szMatch: RegExpMatchArray | null = szRes.out.match(/(\d+)\s*$/);
          const curSz: number = szMatch !== null ? Number(szMatch[1]) : -1;
          if (curSz === writtenBytes + piece.length) {
            r.code = 0;
          } else if (curSz === writtenBytes) {
            r = await Gateway.exec(cmd + '; echo ' + MARK_CHUNK, 20000, MARK_CHUNK);
          }
        }
      }
      if (r.code !== 0) {
        throw new Error('传输中断：' + r.err);
      }
      writtenBytes += piece.length;

      const doneBytes: number = Math.min(sizeTotal, Math.round(Math.min((i + 1) * TRANSFER_CHUNK, b64.length) * 3 / 4));
      const now: number = Date.now();
      const byTime: boolean = now - lastEmitAt >= PROGRESS_MIN_GAP_MS;
      const byChunk: boolean = i - lastEmitIdx >= PROGRESS_MAX_CHUNKS;
      if (byTime || byChunk || i === total - 1) {
        const elapsed: number = Math.max(1, now - t0);
        const rate: number = Math.round(doneBytes * 1000 / elapsed);
        const pct: number = sizeTotal > 0
          ? PCT_TRANSFER_FROM + Math.round((PCT_TRANSFER_TO - PCT_TRANSFER_FROM) * doneBytes / sizeTotal)
          : PCT_TRANSFER_TO;
        let tail: string = '';
        if (rate > 0 && doneBytes < sizeTotal) {
          tail = ' · 剩余约 ' + Math.max(1, Math.round((sizeTotal - doneBytes) / rate)) + ' 秒';
        }
        emit(pick('transfer', pct, '已传 ' + humanBytes(doneBytes) + ' / ' + humanBytes(sizeTotal) +
          ' · ' + humanBytes(rate) + '/s' + tail));
        lastEmitAt = now;
        lastEmitIdx = i;
      }
    }

    // 解码 + 设备侧 sha256 合成一条命令（省一条往返）。
    // 安全性不变：哈希仍由设备对被解码出来的那份文件现算，仍与清单逐字符比对。
    // 若 base64 被截断，解码产物就是残的，sha256 必然对不上；即便 base64 -d 直接报错，
    // 也拿不到可用的哈希 → 一样落到下面的中止分支。删除独立的那条 sha256sum 只少了
    // 一次往返，没有少任何一项比较。
    emit(pick('decode', 70, '解码并校验 sha256'));
    const dec: ExecResult = await Gateway.exec(
      'base64 -d ' + tmp + ' > ' + target + '; chmod 644 ' + target + '; rm -f ' + tmp +
      '; sha256sum ' + target + '; echo ' + MARK_SUM,
      30000, MARK_SUM);
    // 从输出里抓 64 位十六进制哈希本身，而不是取第一个空白词：这样即使
    // 某条通道把命令回显或哨兵混进 stdout，也不会把比对对象搞错。
    const hashFound: RegExpMatchArray | null = dec.out.match(/[a-f0-9]{64}/);
    const got: string = hashFound === null ? '' : hashFound[0];
    if (dec.code !== 0 || got !== m.sha256) {
      await this.sh('rm -f ' + target + ' ' + tmp, 20000);
      const seen: string = got.length > 0 ? got : '解码失败或哈希为空';
      throw new Error('设备侧 sha256 不符，已中止安装：' + seen +
        '（若反复出现，多为单条命令超过 shell 行缓冲被截断，请把 TRANSFER_CHUNK 调小）');
    }

    // ── 第 5 步：bm install ──────────────────────────────────────────────
    // [SP-FIX-9568322] 这一步的决策依据从「先试三路再说」改成「先读包内 profile 再决定」。
    //
    // 旧实现是三条命令的降级链（裸装 / -d / chmod+-d -u 100），判定却只有一个
    // trustRoot 布尔（/9568257|pkcs7/）。真机报的是 9568322
    // （signature verification failed due to not trusted app source），这个布尔判不出来，
    // 于是拼了个空串，用户只看到一段原始 dump；同时三路在 profile=app_gallery 时
    // 输出完全相同 —— 白等 3 × 60 秒，还得不到任何新信息。
    //
    // 判据（为什么可以不穷举）：
    //   ① -d   只切换 **pkcs7 校验规则**，作用域是 hdcd(root) 通道；应用内 uid 2000
    //           另有一套判定（1.2.7 实测：三路全绑 -d，输出一字不变）。
    //   ② -u N 只改目标 userId，不动校验路径、不动分发类型。
    //   ③ -p   只是路径参数。
    //   profile 的 app-distribution-type 是**包内属性**，①②③ 一个都改不了 →
    //   app_gallery 场景下三路必然同输出，这不是运气问题，是可推导的，所以不试。
    // 反向边界同样明确：9568269 讲的是文件本身（后缀/属主/权限），与签名无关，
    // 是全表唯一允许「原地补权限再跑同一条命令」的原因，且只重跑一次。
    emit(pick('install', 82, '核对包内签名 profile'));
    const facts: WorkerProfileFacts = scanProfile(hap);
    const tgt: InstallTarget = new InstallTarget();
    tgt.bundle = this.ownBundle();
    tgt.moduleName = WORKER_MODULE;
    tgt.versionCode = m.versionCode;
    tgt.sha256 = m.sha256;
    tgt.size = m.size;
    const plan: InstallPlan = planInstall(facts, target, tgt);
    if (!plan.allow) {
      // 写路径（安装）拒绝、辅助路径（诊断/读日志）降级：这里不做「尽力而为」的重试，
      // 因为已知结果必然失败，重试只会制造一次虚假的「正在努力」。
      await this.sh('rm -f ' + target, 20000);
      emit(pick('install', 82, '已拦下：' + plan.reason));
      throw new Error(plan.reject);
    }
    emit(pick('install', 84, '安装工作模块 · ' + plan.reason));
    // ls -ln 与安装同一条命令发出：失败时属主/权限/后缀的证据就在回显里，不用再补一次往返。
    const runInstall = async (prefix: string): Promise<ExecResult> => {
      return await Gateway.exec(
        'ls -ln ' + target + ' 2>&1; ' + prefix + plan.command + '; echo ' + MARK_INSTALL,
        60000, MARK_INSTALL);
    };
    // [SP-FIX-CHAN-HISTORY] 记录每次尝试「是否送达」，而不是只留最后一次。
    //
    // 原实现只保留一个 chanErr，被每次重试覆盖。于是出现这种情况时会说错话：
    // 第一次已送达并被拒（它其实执行过）、第二次 -d 复核通道断掉 →
    // 最终 chanErr 非空 → 文案说「无法判断 bm install 到底有没有执行」，
    // 而第一次明明执行了并被明确拒绝。把「送没送达」按顺序记下来，文案才能说准。
    let attempts: number = 1;
    const delivered: boolean[] = [];
    // [SP-FIX-CHANERR] 保留完整 ExecResult，不再只取 .out。
    //
    // Gateway.exec 在超时 / 断链 / 缺上下文时返回 { code: -1, out: '', err: 真实原因 }。
    // 旧代码只取 out，于是「命令根本没送达」被折叠成一段空输出 —— 后面 classifyReject('')
    // 得到 no_output，looksFailed('') 又是 false，最终落到
    // 「安装命令已执行，但没查到…请确认调试签名」：既把没执行说成已执行，又把用户往签名上带。
    // 通道是否正常，必须和「bm 回了什么」分开保存，报错时能各说各的。
    let first: ExecResult = await runInstall('');
    let insOut: string = first.out;
    let chanErr: string = first.code === 0 ? '' : (first.err.length > 0 ? first.err : '（无错误详情，exit ' + first.code + '）');
    delivered.push(first.code === 0);
    let verdict: InstallReject = classifyReject(insOut);
    // 唯一的重试方向：路径类拒绝（9568269）。签名类、分发类型类一律不重试。
    if (plan.retryOnPathError && verdict.kind === REJECT_PATH_INVALID && !looksInstalled(insOut)) {
      emit(pick('install', 89, '9568269 属文件权限/后缀问题 → 补 chmod 644 后原地重跑同一条命令'));
      attempts = 2;
      first = await runInstall('chmod 644 ' + target + '; ');
      insOut = first.out;
      chanErr = first.code === 0 ? '' : (first.err.length > 0 ? first.err : '（无错误详情，exit ' + first.code + '）');
      // [SP-FIX-DELIVERED-CHMOD] chmod 这一路也必须记进送达历史。
      // 漏了它会让 delivered 少一项，于是「前 2 次送达、最后 1 次中断」
      // 会被错说成「前 1 次送达、最后 2 次中断」—— 归因正好反了。
      delivered.push(first.code === 0);
      verdict = classifyReject(insOut);
    }
    // 重试链的判据只看「有没有明确成功回显」；失败迹象留到重试全部结束再取一次
    const okEcho: boolean = looksInstalled(insOut);

    // [SP-FIX-UNKNOWN-PROFILE] profile 读不到时，给 debug 包留唯一一次定向复核。
    //
    // 为什么需要这一步：`planInstall` 在 facts.found=false 时按保守策略走裸装
    // （判不出类型就不乱加 -d）。但 debug profile 的 pkcs7 里带 debug-info，
    // 应用内 bm 默认按 release 规则验 → 必然 9568257，而该码 terminal=true。
    // 于是「读不到 profile」从「可能盲试」变成了「直接失败」，debug 用户被卡死。
    //
    // 现在的补法严格由**错误码**驱动，不是穷举参数：
    //   前提三条同时成立才补一次 —— ① profile 确实没读到 ② 恰好收到 9568257 ③ 回显没说装上了
    //   动作只有一条：同一份包加 -d 再跑一次。不做 -u / -r / userId 之类的组合遍历。
    // 收到 9568257 本身就说明「校验规则与 profile 类型很可能不匹配」，加 -d 是针对性反证，
    // 而不是碰运气。跑完仍由下面那次 bm dump 裁决，不靠回显下结论。
    if (!facts.found && verdict.kind === REJECT_TRUST_ROOT && !okEcho && chanErr.length === 0) {
      emit(pick('install', 91, 'profile 未读出且收到 9568257 → 加 -d 定向复核一次'));
      attempts = attempts + 1;
      first = await Gateway.exec(
        'ls -ln ' + target + ' 2>&1; bm install -p ' + target + ' -d; echo ' + MARK_INSTALL,
        60000, MARK_INSTALL);
      insOut = first.out;
      chanErr = first.code === 0 ? '' : (first.err.length > 0 ? first.err : '（无错误详情，exit ' + first.code + '）');
      delivered.push(first.code === 0);
      verdict = classifyReject(insOut);
    }
    const okEcho2: boolean = looksInstalled(insOut);
    const badEcho2: boolean = looksFailed(insOut);

    // [SP-FIX-ONE-DUMP] 安装后**无条件**做且只做一次系统复核。
    //
    // 旧代码是「okEcho 为真 → installedNow = true → 跳过 bm dump」，与下面那句
    // 「只有 bm dump 查到才算真的装上了」自相矛盾：成功回显文案不是稳定契约，
    // 一旦某固件把成功和告警混排、或命令被截断后残留了半句回显，就会绕过唯一的**系统级**证据。
    // 现在回显只用于分类原因，装机与否一律由 bm dump 裁决。一次复核，不是两次。
    emit(pick('verify', 92, '向系统核实安装结果（回显仅作辅助）'));
    const registered: boolean = await this.isInstalled(m.versionCode);
    if (!registered) {
      await this.sh('rm -f ' + target, 20000);
      // 四类失败各说各话，不把一种伪装成另一种
      if (chanErr.length > 0) {
        // [SP-FIX-CHAN-HISTORY] 按「已送达过的次数」分两种说法，不能一律说成「不知有没有执行」。
        const okCount: number = delivered.filter((ok: boolean) => ok).length;
        const head: string = okCount > 0
          ? ('安装未能确认完成（前 ' + okCount + ' 次已送达并被拒，最后 ' + (attempts - okCount) + ' 次通道中断）：')
          : '安装命令未能确认送达：';
        const why: string = okCount > 0
          ? ('前 ' + okCount + ' 次 bm install 确实送达了、并已被 bms 拒绝（见下方归因）；'
            + '之后的重试在回执到达前通道中断，因此最后一次是否执行未知。'
            + '真正的拦点在前面的拒绝，不在通道')
          : ('网关/hdcd 通道在回执到达前中断，bm install 是否执行未知 —— '
            + '这不是签名问题，也不是安装被拒');
        throw new Error(head + chanErr
          + '\n· 做了什么：把 ' + m.sha256.substring(0, 12) + '（' + m.size + ' B）传到 ' + target
          + '，执行 bm install 共 ' + attempts + ' 次（送达 ' + okCount + ' 次）'
          + '\n· 为什么不行：' + why
          + '\n· 该怎么办：先确认 /v1/ping 与 /v1/shell 可用（echo 1），再点一次「激活后台」；'
          + '失败时把这段通道错误与设备回显一并贴出来'
          + (insOut.length > 0 ? ('\n· 设备侧残存回显：' + insOut.trim().slice(-200)) : ''));
      }
      if (verdict.classified && verdict.terminal) {
        throw new Error(rejectMessage(verdict, facts, tgt, target, attempts));
      }
      if (okEcho2) {
        // [SP-FIX-ECHO-VS-DUMP] 回显说成功、系统却没登记 —— 这是一类独立故障，
        // 不能说成「没有返回任何可判读内容」（那句话暗示回显是空的，与实际相反）。
        throw new Error('bm install 返回了成功回显，但系统未登记 ' + WORKER_MODULE
          + ' v' + m.versionCode + '：回执与系统状态不一致'
          + '\n· 做了什么：把 ' + m.sha256.substring(0, 12) + '（' + m.size + ' B）传到 ' + target
          + '，执行 bm install 共 ' + attempts + ' 次（送达 '
          + delivered.filter((ok: boolean) => ok).length + ' 次），随后 bm dump 查不到目标模块'
          + '\n· 为什么不行：命令回显与系统登记矛盾，可能装到了别的 userId、'
          + '被系统随即回滚，或 dump 命令本身没读到（通道问题）'
          + '\n· 该怎么办：点「诊断」手工执行 bm dump -n ' + tgt.bundle
          + ' 看 entry_test 是否在册；若在册但 versionCode 不符，说明装的是旧模块');
      }
      if (!badEcho2) {
        // 通道正常、回显里既没有成功也没有明确失败、系统也查不到
        throw new Error('安装无可信回执，且系统未登记 ' + WORKER_MODULE + '：'
          + '通道正常（code=0）但 bm install 没有返回任何可判读内容'
          + '\n· 做了什么：把 ' + m.sha256.substring(0, 12) + '（' + m.size + ' B）传到 ' + target
          + '，执行 bm install 共 ' + attempts + ' 次，随后 bm dump 查不到 v' + m.versionCode
          + '\n· 为什么不行：bm install 的输出为空或不可解析，无法归因；'
          + '这与签名、分发类型都无直接关系'
          + '\n· 该怎么办：手动执行一次 `bm install -p ' + target + '` 看真实回显，再把原文贴出来');
      }
      throw new Error(rejectMessage(verdict, facts, tgt, target, attempts));
    }
    // 走到这里：系统已确认 entry_test 在册且 versionCode 对齐
    if (!okEcho2) {
      console.info('[SP-INSTALL] 回显未命中成功文案，但 bm dump 查到 '
        + WORKER_MODULE + ' v' + m.versionCode + '：以系统为准，按成功处理');
    }

    // 临时文件即用即删。这一步没有折进上一条 bm dump：isInstalled 的返回语义就是
    // 「装没装」，把 rm 混进去会污染它的输出解析，省下的 100 ms 不值得。
    // 清本次目标，外加历史遗留：早期版本写的临时文件没有 .hap 后缀，
    // 名字全是 starpivot-worker-<sha前12>，装成功后一并扫掉，别留在 /data/local/tmp。
    await this.sh('rm -f ' + target + ' /data/local/tmp/starpivot-worker-*', 20000);
    try {
      writeTextAtomic(this.receiptPath(), m.sha256);
    } catch (e) {
    }
    emit(pick('done', 100, '工作模块安装完成'));
    return true;
  }

  private async sh(cmd: string, timeout: number): Promise<void> {
    const r: ExecResult = await Gateway.exec(cmd, timeout);
    if (r.code !== 0) {
      throw new Error('命令执行失败：' + r.err);
    }
  }
}

function pick(stage: string, percent: number, detail: string): InstallProgress {
  const p: InstallProgress = new InstallProgress();
  p.stage = stage;
  p.percent = percent;
  p.detail = detail;
  return p;
}

/** 人类可读字节数：512 KB / 1.62 MB 这种，别在进度条上甩裸字节 */
function humanBytes(n: number): string {
  if (n >= 1048576) {
    return (n / 1048576).toFixed(2) + ' MB';
  }
  if (n >= 1024) {
    return Math.round(n / 1024) + ' KB';
  }
  return n + ' B';
}
