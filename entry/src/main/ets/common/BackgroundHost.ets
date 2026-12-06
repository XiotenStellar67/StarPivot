import { common, bundleManager } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { ExecResult } from './Broker';
import { Gateway } from './Gateway';
import { InstallProgress, WorkerInstaller, WorkerManifest } from './WorkerInstaller';
import {
  BackgroundStatus, MAX_RUN_SECONDS, STATUS_FILE, STOP_FILE, WORKER_MODE, WORKER_MODULE, WORKER_RUNNER,
  isOnline, removeQuietly, writeTextAtomic
} from './BackgroundSpec';

/**
 * BackgroundHost —— 后台常驻的总入口（主模块侧）。
 *
 * 它只做四件事：
 *   1. 读心跳（STATUS_FILE），判断工作模块是不是还活着；
 *   2. 装工作模块（委托 WorkerInstaller）；
 *   3. 用一条 detached 命令把工作模块拉起来，然后**让自己被杀掉**；
 *   4. 写停止标记，让工作模块自行退出。
 *
 * 关键一点：第 3 步的 `aa force-stop` 会把本应用一起杀掉，所以发起之后
 * 本进程活不过两秒 —— 这是设计的一部分，不是 bug。界面因此不等待心跳，
 * 只提示「即将关闭」；下次打开时靠心跳文件判断是否在线。
 */

/** 工作模块的日志落点（uid 2000 可写，主模块只读） */
const WORKER_LOG: string = '/data/local/tmp/starpivot-worker.log';

/**
 * aa test 的等待上限（秒）。
 *
 * 这个值曾经是 3 —— 而 worker 的 run() 是长期驻留的（seconds=0 表示不限时），
 * 3 秒后 aa test 判定 "user test is not completed within the specified time"，
 * 收尾时把测试进程一并结束，worker 跟着死。
 * 实测日志：`StarPivotWorker: session start seconds=0` 紧跟着 `Timeout: ...`，
 * 服务刚监听上就被收走 —— 用户看到的就是「激活了但不提供服务」。
 *
 * 给到 12 小时（MAX_RUN_SECONDS 的上限也是 12 小时），足够覆盖一个工作日。
 */
/**
 * aa test 的等待秒数。
 *
 * 踩过的坑：参考实现 quietstart 用 -w 3，我照着改成 3 —— 结果 **worker 当场死掉**，
 * XS 工具箱整个连不上。原因是我们这个 worker 的存活依赖 aa test 这条命令本身：
 * quietstart 的 worker 靠 UiTest 事件驱动、能被事件重新唤醒，而我们的 worker 是
 * 一个靠自己事件循环撑着的 HTTP 服务，aa test 一退出，承载它的进程就被收走了。
 *
 * 所以这里必须是一个"足够长"的值。它带来的副作用是 aa test 进程会长期存在，
 * 但它已经被 setsid 摘到独立会话、输出重定向进日志文件，不会在多任务里显示成
 * 可交互窗口 —— 用户在最近任务里看到的那张卡，是主应用自己的 mission，可以放心划掉，
 * 划掉它不会把 worker 带走（worker 不在主应用的任务栈里）。
 */
// [DSH-FIX-P02] 恢复为 MAX_RUN_SECONDS，避免 aa test 在 HeadlessWorker 初始化/长期驻留期间提前超时杀进程
const WORKER_WAIT: number = MAX_RUN_SECONDS;

export class LaunchResult {
  installed: boolean = false;
  /** 命令已交给设备侧 shell 调度 */
  scheduled: boolean = false;
  /** 设备侧回显，失败时贴进界面 */
  echo: string = '';
}

export class BackgroundHost {
  private ctx: common.Context;
  private installer: WorkerInstaller;

  constructor(ctx: common.Context) {
    this.ctx = ctx;
    this.installer = new WorkerInstaller(ctx);
  }

  // [DSH-FIX-P01] 统一使用 base 级 ApplicationContext.filesDir，与 HeadlessWorker 的 delegator.getAppContext().filesDir 对齐
  private dir(): string {
    return this.ctx.getApplicationContext().filesDir;
  }

  private statusPath(): string {
    return this.dir() + '/' + STATUS_FILE;
  }

  private stopPath(): string {
    return this.dir() + '/' + STOP_FILE;
  }

  /** 读心跳。文件不存在 / JSON 坏掉都返回一个「未运行」的空状态，不抛 */
  status(): BackgroundStatus {
    try {
      if (!fs.accessSync(this.statusPath())) {
        return new BackgroundStatus();
      }
      const raw: string = fs.readTextSync(this.statusPath());
      if (raw.length > 65536) {
        return new BackgroundStatus();
      }
      const st: BackgroundStatus = JSON.parse(raw) as BackgroundStatus;
      return st === null || st === undefined ? new BackgroundStatus() : st;
    } catch (e) {
      return new BackgroundStatus();
    }
  }

  /** 心跳是否新鲜（6 秒窗口） */
  online(): boolean {
    return isOnline(this.status());
  }

  manifest(): Promise<WorkerManifest> {
    return this.installer.manifest();
  }

  installedHash(): string {
    return this.installer.installedHash();
  }

  isInstalled(versionCode: number = 0): Promise<boolean> {
    return this.installer.isInstalled(versionCode);
  }

  /** 只装不启：把工作模块装到设备上，界面不退出 */
  async installOnly(onProgress: (p: InstallProgress) => void): Promise<boolean> {
    return await this.installer.ensure(onProgress);
  }

  /**
   * 一键激活：装模块 → 发 detached 启动命令。
   *
   * 返回后本进程大约还有 2 秒可活（设备侧 `sleep 2` 之后才 force-stop），
   * 调用方应当立刻把界面切到「即将关闭」而不是继续轮询。
   */
  async activate(seconds: number, onProgress: (p: InstallProgress) => void): Promise<LaunchResult> {
    const result: LaunchResult = new LaunchResult();
    result.installed = await this.installer.ensure(onProgress);

    // 清掉上一次的停止标记，否则新会话刚起来就自己退了
    removeQuietly(this.stopPath());

    onProgress(pickProgress('launch', 96, '调度后台会话'));
    const cmd: string = BackgroundHost.launchCommand(this.ownBundle(), clampSeconds(seconds));
    const r: ExecResult = await Gateway.exec(cmd, 15000, 'SP_SCHEDULED');
    result.echo = r.out.trim();
    // ── 这里曾经必假 ─────────────────────────────────────────────────
    // 旧判据是 `r.out.indexOf('SP_SCHEDULED') >= 0`，但 LocalHdc.rawExec 在
    // 命中结束标记后会把标记**连同其后的内容一起截掉**：
    //     out = out.substring(0, out.indexOf(endMark))
    // 于是 r.out 里永远不可能出现 SP_SCHEDULED，判据恒为 false ——
    // 命令明明发出去了，界面却永远报「后台调度命令未回执」。
    //
    // 现在只看通道是否正常返回（code === 0）：endMark 命中会提前正常返回，
    // 未命中则超时返回，两种情况 code 都是 0，而调度命令在 `&` 之前就已下发。
    result.scheduled = r.code === 0;
    if (!result.scheduled) {
      // 回执没回来 ≠ 调度失败。命令是 `& echo SP_SCHEDULED` 发出去的，
      // 通道若在回执到达前被切断（旧版 force-stop 只有 2 秒，正是这种情况），
      // 调度其实已经发生。用「worker 是否在写心跳」复核一次再决定成败。
      await sleep(4000);
      const alive: boolean = this.online();
      if (!alive) {
        throw new Error('后台调度命令未回执，且模块没有起来：'
          + (r.err.length > 0 ? r.err : result.echo.slice(-200)));
      }
      result.scheduled = true;
    }
    onProgress(pickProgress('done', 100, '已调度，界面即将关闭'));
    return result;
  }

  /**
   * 停止后台会话。
   * 先写标记让工作模块自己收尾（它会 api.stop() 并写 finished 状态），
   * 再兜底 force-stop 一次 —— 标记读不到或进程卡死时也能停干净。
   */
  async stop(): Promise<void> {
    try {
      writeTextAtomic(this.stopPath(), '' + Date.now());
    } catch (e) {
    }
    // 给工作模块 1.2 秒读完标记并正常退出
    await sleep(1200);
    try {
      await Gateway.exec('aa force-stop ' + this.ownBundle(), 15000);
    } catch (e) {
    }
    removeQuietly(this.stopPath());
  }

  /** 透传安装器诊断：bm dump 的原始概览，用于判断「识别不到」的真因 */
  async diagnose(): Promise<string> {
    return this.installer.diagnose();
  }

  /** 读工作模块日志尾部，用于排查「命令发出去了但没起来」 */
  async workerLog(tailLines: number = 40): Promise<string> {
    const n: number = tailLines < 1 ? 1 : (tailLines > 200 ? 200 : tailLines);
    const r: ExecResult = await Gateway.exec('tail -n ' + n + ' ' + WORKER_LOG + ' 2>&1', 15000);
    if (r.code !== 0) {
      return '';
    }
    return r.out;
  }

  /** 清掉工作模块日志 */
  async clearWorkerLog(): Promise<void> {
    try {
      await Gateway.exec('rm -f ' + WORKER_LOG, 15000);
    } catch (e) {
    }
  }

  /**
   * 构造 detached 启动命令。
   *
   * 四个要素，缺一个就活不下来：
   *   nohup + setsid —— 脱离当前 hdc shell 会话，hdc 断开 / 会话回收都不会带走它；
   *   </dev/null &    —— 不占 stdin，shell 立刻返回；
   *   sleep 2         —— 留时间让本进程把回执收完、把 socket 关掉；
   *   aa force-stop   —— 杀掉自己，清掉旧进程（含旧网关、旧定时器）。
   *
   * 最后一行 `aa test` 才是真正的后台体：拉起 entry_test 里的无界面 worker。
   */
  static launchCommand(bundle: string, seconds: number): string {
    // ── 退出方式：自己退，不靠被杀 ────────────────────────────────────
    // 以前是 `sleep 2; aa force-stop <bundle>` —— 用强杀来结束自己，代价是：
    //   · 多任务里留下一个已死应用的空白卡片；
    //   · 端口只能等进程被系统回收才释放，和 worker 抢同一个端口。
    //
    // 现在分工是：
    //   t=0     外层立即回执，界面提示「即将退出」
    //   t≈1.2s  主界面自己调 terminateSelf()（正常销毁 UIAbility）
    //           进程随之退出 → 监听 socket 关闭 → 端口释放
    //   t=4s    兜底 aa force-stop（若主界面因故没退干净，这一步收尾；
    //           已经退了的话它就是空操作，不会留下额外痕迹）
    //   t=5s    aa test 拉起 worker，此时端口已经空出来了
    const GRACE: number = 4;
    // ── uitest 守护进程 ────────────────────────────────────────────
    // 这一步是从轻启身上实测挖出来的，也是「后台被系统收走」的关键。
    //
    // uitest start-daemon 是 /system/bin/uitest 提供的命令，注释就写
    // "start the test process"。它接受一个 token：
    //     <bundle>@<pid>@<uid>@<n>
    // 调用后系统会拉起一个独立进程：
    //     shell  44139  1  uitest start-daemon com.starpivot.hdctool.xs@43387@20020427@1
    // 注意 PPID=1 且属 shell uid —— 它不在应用的任务栈里，也不挂在 aa test 下面。
    // 有了它，worker 里的 Driver.create() 才能连上 apiCaller；
    // 没有它，Driver.create() 每次都卡满 5 秒然后抛 17000006 ipc connection is dead。
    //
    // 它依赖 worker 的 pid，所以顺序必须是：aa test 先跑起来 → 取 pid/uid → 再启 daemon。
    // 因此 aa test 必须后台化（&），否则 shell 会阻塞在它上面永远走不到后面那步。
    // 最后用 wait 收住，保证 setsid 会话不会提前散掉。
    const inner: string =
      'echo SP_CHILD_READY; sleep ' + GRACE + '; ' +
      'aa force-stop ' + bundle + '; echo SP_OLD_STOPPED; ' +
      'sleep 1; ' +
      'aa test -b ' + bundle + ' -m ' + WORKER_MODULE +
      ' -s unittest ' + WORKER_RUNNER +
      ' -s mode ' + WORKER_MODE +
      // [DSH-FIX-P02] 记录 aa test 后台 PID 供 wait $AA 使用
      ' -s seconds ' + seconds + ' -w ' + WORKER_WAIT + ' >/dev/null 2>&1 & AA=$!; ' +
      // 等 aa test 自己走完 -w 那 8 秒。关键认知：uitest start-daemon 不是我们
      // 手动拉起来的，而是 aa test 在 -w 到期、命令收尾时自动接管的——
      // 轻启的命令里根本没有 uitest 这一行，它那个 daemon 是框架自己起的
      // （实测时间戳：aa test 01:25:43 启动，daemon 01:25:45 出现，正好 -w:3 到期）。
      // 而 -w 43200 会让 aa test 永远挂着，收尾永远不发生，daemon 也就永远不出现。
      // 之前手动 uitest start-daemon 能成功、自动却不行，就是因为压根没走到那一步。
      'wait $AA; ' +
      'echo SP_TEST_FINISHED; ' +
      // [DSH-FIX-P02] worker 声明了 process=":worker"，进程名为 <bundle>:worker
      // 兜底：万一框架没接管（不同版本行为可能不同），再手动补一次。
      'W=$(pidof ' + bundle + ':worker 2>/dev/null); [ -n "$W" ] || W=$(pidof ' + bundle + ' 2>/dev/null); ' +
      'U=$(ps -o uid -p $W 2>/dev/null | tail -1); ' +
      'if [ -n "$W" ] && [ -n "$U" ]; then ' +
      'if ps -ef 2>/dev/null | grep -q "uitest start-daemon ' + bundle + '"; then ' +
      'echo SP_UITEST_DAEMON_AUTO; ' +
      'else uitest start-daemon ' + bundle + '@$W@$U@1; echo SP_UITEST_DAEMON_MANUAL; fi; ' +
      'fi; ' +
      'echo SP_COMMAND_FINISHED';
    return "/bin/nohup /bin/setsid /bin/sh -c '" + inner + "' </dev/null >" + WORKER_LOG +
      ' 2>&1 & echo SP_SCHEDULED';
  }

  private ownBundle(): string {
    try {
      const info: bundleManager.BundleInfo =
        bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      const n: string = info.name;
      return n !== undefined && n !== null && n.length > 0 ? n : 'com.starpivot.hdctool.xs';
    } catch (e) {
      return 'com.starpivot.hdctool.xs';
    }
  }
}

function clampSeconds(seconds: number): number {
  if (!Number.isFinite(seconds) || seconds <= 0) {
    return 0;
  }
  return Math.min(Math.floor(seconds), MAX_RUN_SECONDS);
}

function pickProgress(stage: string, percent: number, detail: string): InstallProgress {
  const p: InstallProgress = new InstallProgress();
  p.stage = stage;
  p.percent = percent;
  p.detail = detail;
  return p;
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => {
      resolve();
    }, ms);
  });
}
