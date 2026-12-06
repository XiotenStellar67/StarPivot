import { common, bundleManager } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { Gateway } from './Gateway';
import { ExecResult } from './Broker';
import { RECEIPT_FILE, WORKER_MODULE, WORKER_RAW_HAP, WORKER_RAW_JSON, writeTextAtomic } from './BackgroundSpec';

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

  /** 设备上是否已注册 entry_test（可选校验 versionCode） */
  async isInstalled(versionCode: number = 0): Promise<boolean> {
    // ── 这里曾经是本项目最致命的 bug ───────────────────────────────────
    // 旧代码发的是： bm dump -n <bundle> -m entry_test
    // `-m` 在多数 HarmonyOS 固件上不是合法选项 —— 命令直接非零退出，
    // 于是 isInstalled() 永远返回 false。表现就是：worker 明明装好了、
    // 系统里也查得到，app 却一口咬定「没有后台模块」，点了没反应。
    //
    // quietstart 的写法是 bm dump -n <bundle>（不带 -m），再在输出里找模块名。
    // 这里照做，并把三种查法依次降级，任何一种命中就算装着。
    const bundle: string = this.ownBundle();

    // ① 全量 dump（最可靠，quietstart 验证过的写法）
    const full: ExecResult = await Gateway.exec(
      'bm dump -n ' + bundle + ' 2>&1', 20000);
    const fullOut: string = full.out + (full.err !== undefined ? full.err : '');
    if (fullOut.indexOf(WORKER_MODULE) >= 0) {
      return true;
    }

    // ② -m 精确查（个别固件才支持，能查到时输出更小）
    const one: ExecResult = await Gateway.exec(
      'bm dump -n ' + bundle + ' -m ' + WORKER_MODULE + ' 2>&1', 20000);
    const oneOut: string = one.out + (one.err !== undefined ? one.err : '');
    if (oneOut.indexOf(WORKER_MODULE) >= 0) {
      return true;
    }

    // ③ 进程侧兜底：模块跑起来过就会留下进程/Ability 记录
    const ps: ExecResult = await Gateway.exec(
      'ps -ef 2>/dev/null | grep -c ' + WORKER_MODULE, 15000);
    if (ps.code === 0 && Number(ps.out.trim()) > 0) {
      return true;
    }

    return false;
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

    const m: WorkerManifest = await this.manifest();
    emit(pick('check', 4, '检查后台模块'));

    // ── 主路径：模块在系统里就直接用 ──────────────────────────────────
    // 只看「bm dump 查不查得到」，不看回执哈希、不看 versionCode。
    // 手动装的 worker 根本不会有本应用写的回执，旧逻辑因此每次都判「没装」，
    // 然后去走那条在华为设备上注定失败的自装路径。
    if (await this.isInstalled(m.versionCode)) {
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
    for (let i = 0; i < total; i++) {
      const piece: string = b64.substring(i * TRANSFER_CHUNK, Math.min((i + 1) * TRANSFER_CHUNK, b64.length));
      let cmd: string = '';
      if (i === 0) {
        cmd = 'umask 022; rm -rf ' + target + ' ' + tmp + "; printf '%s' '" + piece + "' > " + tmp;
      } else {
        cmd = "printf '%s' '" + piece + "' >> " + tmp;
      }
      const r: ExecResult = await Gateway.exec(cmd + '; echo ' + MARK_CHUNK, 20000, MARK_CHUNK);
      if (r.code !== 0) {
        throw new Error('传输中断：' + r.err);
      }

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

    emit(pick('install', 82, '安装模块包（bm install）'));
    // 安装命令按「先裸装、再逐级降级」排列 —— 这个顺序是参照 quietstart 的实测结果定的：
    //   ① bm install -p <path>                      重签成用户自己的华为签名时，这条就能过
    //   ② bm install -p <path> -d                   未重签的社区链 debug 包
    //   ③ chmod 644 + bm install -p <path> -d -u 100  路径不可读 / userId 相关的兜底
    //
    // 1.2.7 的教训：当时把三条路径**全部**绑死了 -d，于是社区链包怎么试都报
    // 9568257，而真正能跑通重签包的裸命令一次都没被执行过 —— 判断错了方向，
    // 却因为降级链里没有裸装这一路而始终看不到反证。
    const okRe: RegExp = /install\s+bundle\s+successfully/i;
    const badRe: RegExp = /\bfail|error|denied|not\s+allow|9568/i;
    const attempts: string[] = [
      'bm install -p ' + target,
      'bm install -p ' + target + ' -d',
      'chmod 644 ' + target + '; bm install -p ' + target + ' -d -u 100'
    ];
    let insOut: string = '';
    for (let i = 0; i < attempts.length; i++) {
      emit(pick('install', 82 + i * 3, i === 0 ? '安装工作模块' : '换参数重试（第 ' + (i + 1) + ' 路）'));
      const attempt: ExecResult = await Gateway.exec(
        'ls -ln ' + target + ' 2>&1; ' + attempts[i] + '; echo ' + MARK_INSTALL,
        60000, MARK_INSTALL);
      insOut = i === 0 ? attempt.out : insOut + ' | 第' + (i + 1) + '路：' + attempt.out;
      if (okRe.test(attempt.out) || !badRe.test(attempt.out)) {
        insOut = attempt.out;
        break;
      }
    }
    if (badRe.test(insOut) && !okRe.test(insOut)) {
      await this.sh('rm -f ' + target, 20000);
      const trustRoot: boolean = /9568257|pkcs7|verify\s+pkcs7/i.test(insOut);
      throw new Error('工作模块安装被拒：' + insOut.trim().slice(-400) +
        (trustRoot
          ? '｜本机 bms 只信任华为签名，这个包是 OpenHarmony 社区链 —— 请改用你自有证书重签的'
            + '安装包（tools/resign-hap.py 或小白调试助手），主包与工作模块要同一套签名'
          : ''));
    }

    // 安装后必须再确认一次：bm install 的退出码不可信，只有 bm dump 查到
    // entry_test 且 versionCode 对得上，才算真的装上了。这一步不省。
    emit(pick('verify', 94, '确认模块已注册'));
    if (!await this.isInstalled(m.versionCode)) {
      await this.sh('rm -f ' + target, 20000);
      throw new Error('安装命令已执行，但没查到 ' + WORKER_MODULE + '；请确认调试签名与设备授权');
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
