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
 */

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
      return n !== undefined && n !== null && n.length > 0 ? n : 'com.starpivot.xs';
    } catch (e) {
      return 'com.starpivot.xs';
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
    const r: ExecResult = await Gateway.exec(
      'bm dump -n ' + this.ownBundle() + ' -m ' + WORKER_MODULE, 20000);
    if (r.code !== 0) {
      return false;
    }
    const out: string = r.out;
    if (out.indexOf(WORKER_MODULE) < 0) {
      return false;
    }
    if (versionCode <= 0) {
      return true;
    }
    // bm dump 的模块段里带 versionCode；解析不到就退化成「装着就算过」
    const found: RegExpMatchArray | null = out.match(/"versionCode"\s*:\s*(\d+)/);
    if (found === null) {
      return true;
    }
    return Number(found[1]) === versionCode;
  }

  /**
   * 确保设备上装着与本包一致的工作模块。
   * @returns true = 这次真的传输并安装过；false = 命中回执，直接跳过
   */
  async ensure(onProgress: (p: InstallProgress) => void): Promise<boolean> {
    const m: WorkerManifest = await this.manifest();
    onProgress(pick('check', 4, '校验清单与已装模块'));

    if (this.installedHash() === m.sha256 && await this.isInstalled(m.versionCode)) {
      onProgress(pick('done', 100, '工作模块已是当前版本，跳过传输'));
      return false;
    }

    const hap: Uint8Array = await this.ctx.resourceManager.getRawFileContent(WORKER_RAW_HAP);
    if (hap.byteLength !== m.size) {
      throw new Error('rawfile 体积与清单不符：' + hap.byteLength + ' / ' + m.size);
    }
    onProgress(pick('stage', 8, '准备传输 ' + hap.byteLength + ' 字节'));

    const target: string = '/data/local/tmp/starpivot-worker-' + m.sha256.substring(0, 12);
    const b64: string = new util.Base64Helper().encodeToStringSync(hap);
    const tmp: string = target + '.b64';

    onProgress(pick('stage', 10, '清理临时目录'));
    await this.sh('umask 077; rm -rf ' + target + ' ' + tmp + '; : > ' + tmp, 20000);

    // 分片写入：单条命令别太长，否则 hdcd 的 shell 行缓冲会截断
    const chunk: number = 3000;
    const total: number = Math.ceil(b64.length / chunk);
    for (let i = 0; i < total; i++) {
      const piece: string = b64.substring(i * chunk, Math.min((i + 1) * chunk, b64.length));
      const r: ExecResult = await Gateway.exec("printf '%s' '" + piece + "' >> " + tmp, 20000);
      if (r.code !== 0) {
        throw new Error('传输中断：' + r.err);
      }
      if (i % 8 === 0 || i === total - 1) {
        onProgress(pick('transfer', 10 + Math.round(56 * (i + 1) / total),
          '传输中 ' + (i + 1) + '/' + total));
      }
    }

    onProgress(pick('decode', 70, '解码并校验 sha256'));
    const dec: ExecResult = await Gateway.exec(
      'base64 -d ' + tmp + ' > ' + target + ' && rm -f ' + tmp, 30000);
    if (dec.code !== 0) {
      throw new Error('解码失败：' + dec.err);
    }

    const sum: ExecResult = await Gateway.exec('sha256sum ' + target, 20000);
    const got: string = sum.out.trim().split(/\s+/)[0];
    if (got !== m.sha256) {
      await this.sh('rm -f ' + target, 20000);
      throw new Error('设备侧 sha256 不符，已中止安装：' + got);
    }

    onProgress(pick('install', 82, 'bm install'));
    const ins: ExecResult = await Gateway.exec('bm install -p ' + target, 60000);
    const insOut: string = ins.out;
    // bm 失败时退出码不一定非零，只能看输出关键字
    if (/\bfail|error|denied|not\s+allow|9568/i.test(insOut)) {
      await this.sh('rm -f ' + target, 20000);
      throw new Error('工作模块安装被拒：' + insOut.trim().slice(-300));
    }

    onProgress(pick('verify', 94, '确认模块已注册'));
    if (!await this.isInstalled(m.versionCode)) {
      await this.sh('rm -f ' + target, 20000);
      throw new Error('安装命令已执行，但没查到 ' + WORKER_MODULE + '；请确认调试签名与设备授权');
    }

    // 临时文件即用即删
    await this.sh('rm -f ' + target, 20000);
    try {
      writeTextAtomic(this.receiptPath(), m.sha256);
    } catch (e) {
    }
    onProgress(pick('done', 100, '工作模块安装完成'));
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
