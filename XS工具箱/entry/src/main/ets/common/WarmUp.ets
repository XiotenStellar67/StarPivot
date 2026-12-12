/**
 * 内存预热（WarmUp）
 *
 * ── 先说清这个功能是什么、不是什么 ──────────────────────────────
 *
 * 网上流传的「开机刷写几遍内存就会变成旧内存、读取更快」是混了概念：
 *   · RAM 本身没有「新旧」之分，也不存在反复刷写变快/变旧的机制；
 *   · 真正带来「开机后过一阵才变快」的是内核页缓存（page cache）——
 *     系统把常用文件、动态库、dex 读进空闲内存后，再访问就直接命中内存，
 *     不必等闪存。这个「热身」过程平时是靠用户自己操作慢慢攒出来的。
 *
 * 所以能做的、也确实有效的优化是「主动热身」：开机后由本工具按一份清单，
 * 把高频访问的文件顺序读一遍丢弃，让页缓存提前建立。ART 的 dex 与 oat
 * 预热同理——它们也走页缓存。
 *
 * ── 边界 ────────────────────────────────────────────────────────
 *   · 不需要 root：读文件是普通权限，uid 2000（shell）足够；
 *   · 不做 drop_caches：那需要 root，且清缓存与「加速」目标相反；
 *   · 不杀后台进程：那是「进程管理」页的事，这里只处理缓存。
 *
 * 注意预热会和正在启动的应用抢 IO，所以默认串行 + 小间隔，
 * 并且只在开机后窗口期跑。
 */

/** 预热清单里的一条 */
export interface WarmTarget {
  /** 显示名 */
  label: string;
  /** 要预热的路径（可含通配符），读进 /dev/null 不产生输出 */
  path: string;
  /** 这条大概耗时预算，用于进度估算（毫秒） */
  weight: number;
}

/** 一次预热任务的结果 */
export interface WarmResult {
  label: string;
  ok: boolean;
  /** 读取的字节数（来自 wc -c），拿不到填 0 */
  bytes: number;
  /** 耗时毫秒 */
  ms: number;
  /** 失败原因 */
  err: string;
}

/**
 * 默认预热清单。
 *
 * 选取原则：只挑「开机后必然会被访问、且体积可观」的路径。
 * 体积小的文件预热收益低（本来一次 IO 就够），不列入。
 *
 * 这些都是普通可读路径，不需要 root。缺失的路径直接跳过，
 * 不当作错误——不同设备/版本的布局不一样。
 */
export const DEFAULT_TARGETS: WarmTarget[] = [
  {
    label: '应用框架 dex',
    // /system/framework 下的 .jar 里装着 Java 层框架，开机后几乎必然加载
    path: '/system/framework/*.jar',
    weight: 900
  },
  {
    label: '系统动态库',
    path: '/system/lib64/*.so',
    weight: 1200
  },
  {
    label: '厂商动态库',
    path: '/vendor/lib64/*.so',
    weight: 800
  },
  {
    label: '系统配置',
    path: '/system/etc/*',
    weight: 400
  },
  {
    label: '系统字体',
    path: '/system/fonts/*.ttf',
    weight: 300
  },
  {
    label: '应用资源索引',
    path: '/data/app/el1/bundle/public/*/base/resources.index',
    weight: 300
  }
];

/**
 * 生成带字节统计的预热命令。
 *
 * 用 `wc -c` 统计，是为了给用户看到「到底热了多少数据」——
 * 没有这个数字，「预热」就成了一个无法验证的玄学开关。
 * 同时把 stderr 扔掉：清单里有故意写宽松的通配符，部分匹配不到是正常的。
 */
export function buildCmd(target: WarmTarget): string {
  // 形如：cat /system/lib64/*.so 2>/dev/null | wc -c
  //   · 2>/dev/null：清单里有通配符，匹配不到时 cat 会报错，属于预期，丢掉
  //   · wc -c：输出读取到的字节数，让「热了多少」可验证
  // 不加 $( ) 包装：直接管道输出更稳，也避免和算术展开 $(()) 混淆。
  return 'cat ' + target.path + ' 2>/dev/null | wc -c';
}

/**
 * 解析预热命令的输出，取出字节数。
 *
 * 输出形如 "12345678"，偶尔夹杂 done 之类的回显，所以用正则捞纯数字行。
 */
export function parseBytes(out: string): number {
  const lines: string[] = out.split('\n');
  for (let i = lines.length - 1; i >= 0; i--) {
    const t: string = lines[i].trim();
    if (t.length > 0 && /^[0-9]+$/.test(t)) {
      const n: number = Number.parseInt(t, 10);
      if (!Number.isNaN(n) && n > 0) {
        return n;
      }
    }
  }
  return 0;
}

/** 人类可读的体积 */
export function humanBytes(n: number): string {
  if (n <= 0) {
    return '0 B';
  }
  const units: string[] = ['B', 'KB', 'MB', 'GB'];
  let v: number = n;
  let i: number = 0;
  while (v >= 1024 && i < units.length - 1) {
    v = v / 1024;
    i++;
  }
  return (i === 0 ? String(Math.round(v)) : v.toFixed(1)) + ' ' + units[i];
}

/**
 * 从 hidumper 内存输出里抽出「已用 / 总量 / 可用」。
 *
 * 不同 HarmonyOS 版本格式不一，所以不强解析某一行，
 * 而是按关键字找 token，找到就近的数字。找不到就返回 -1，
 * 由调用方显示「未知」而不是显示一个编出来的 0。
 */
export interface MemStat {
  totalKB: number;
  usedKB: number;
  availKB: number;
  /** 缓存占用（page cache + buffers），这项才是预热在影响的量 */
  cacheKB: number;
}

export function parseMemDump(out: string): MemStat {
  const r: MemStat = { totalKB: -1, usedKB: -1, availKB: -1, cacheKB: -1 };
  const lines: string[] = out.split('\n');
  for (const raw of lines) {
    // 先把千分位逗号去掉：hidumper 常见写法是 7,800,000 kB，
    // 带逗号会被数字正则切成 "7" 和 "800"，解析出来的值完全不对。
    const line: string = raw.replace(/,/g, '');
    const low: string = line.toLowerCase();
    // 取这一行里所有数字（可能是 1234 或 1234KB）
    const nums: number[] = [];
    const re: RegExp = /([0-9]+)\s*(kb|k|mb|m|gb|g)?/g;
    let m: RegExpExecArray | null = re.exec(low);
    while (m !== null && nums.length < 32) {
      let v: number = Number.parseInt(m[1], 10);
      const unit: string = m[2] === undefined ? '' : m[2];
      if (unit === 'mb' || unit === 'm') {
        v = v * 1024;
      } else if (unit === 'gb' || unit === 'g') {
        v = v * 1024 * 1024;
      }
      if (!Number.isNaN(v)) {
        nums.push(v);
      }
      m = re.exec(low);
    }
    if (nums.length === 0) {
      continue;
    }
    const pick = (): number => nums[nums.length - 1];
    if (r.totalKB < 0 && /\btotal\b|总/.test(low)) {
      r.totalKB = pick();
    } else if (r.availKB < 0 && /available|free|空闲|可用/.test(low)) {
      r.availKB = pick();
    } else if (r.usedKB < 0 && /\bused\b|已用|使用/.test(low)) {
      r.usedKB = pick();
    } else if (r.cacheKB < 0 && /cache|缓存|buffers/.test(low)) {
      r.cacheKB = pick();
    }
  }
  // 有总量和可用时，已用可以推出来，不必依赖 dump 里有没有那一行
  if (r.usedKB < 0 && r.totalKB > 0 && r.availKB > 0) {
    r.usedKB = r.totalKB - r.availKB;
  }
  return r;
}

/**
 * 预热计划：给一个「开机后多久之内跑」的判断。
 *
 * 为什么不一直跑：开机窗口过了之后，缓存早就自己建好了，
 * 再跑一遍纯属浪费电和 IO。返回 true 表示值得跑。
 */
export function shouldRunOnBoot(uptimeSec: number): boolean {
  // 开机 3 分钟内跑，超过就没意义了
  return uptimeSec >= 0 && uptimeSec <= 180;
}

/**
 * 组装一份可读的预热报告。
 *
 * 之所以要报告而不是只弹个「完成」：用户需要能判断
 * 这次到底热了没有、热了多少。没有数字就无从验证。
 */
export function report(results: WarmResult[]): string {
  if (results.length === 0) {
    return '还没有预热记录。';
  }
  let totalBytes: number = 0;
  let totalMs: number = 0;
  let okCount: number = 0;
  const lines: string[] = [];
  for (const r of results) {
    totalBytes += r.bytes;
    totalMs += r.ms;
    if (r.ok) {
      okCount++;
    }
    const state: string = r.ok ? humanBytes(r.bytes) : ('跳过' + (r.err.length > 0 ? '（' + r.err + '）' : ''));
    lines.push('  ' + r.label + '  ' + state + '  ' + r.ms + 'ms');
  }
  const head: string = '预热 ' + okCount + '/' + results.length + ' 项 · 共 ' +
    humanBytes(totalBytes) + ' · ' + (totalMs / 1000).toFixed(1) + ' 秒';
  return head + '\n' + lines.join('\n');
}
