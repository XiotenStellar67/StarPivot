/**
 * InstallVerdict —— 「工作模块装不上」的归因表 + 安装前预判（纯逻辑，不碰设备）。
 *
 * 为什么单独成一个文件：
 *   1) 本次要修的两件事（9568322 判不出、三路降级全是同一段输出）本质上是
 *      「归因」和「决策」两件事，原先是两段内联正则 + 一个 boolean，既装不下
 *      第三条原因，也没法脱离真机验证。拆出来之后 WorkerInstaller 只负责
 *      「传输 → 调这里下结论 → 落库」，规则表能单独迭代。
 *   2) 这里每个函数都是纯的（字符串/字节进，结论出），可以进 ohosTest 单测：
 *      9568322 与 9568257 不再互相串味这件事，不用上真机就能证明。
 *
 * 两条硬规矩（沿用 dshm-boot-rescue-plugin 的工程原则）：
 *   · 判不出就是判不出：归因键只能是 REJECT_* 常量表成员，不在表里一律
 *     REJECT_UNKNOWN，绝不塞一个「大概是签名问题」的默认值。
 *   · 宁可只跑一条命令，也不穷举参数：命令行参数能改变的东西是有边界的
 *     （见 planInstall 的注释），边界之外的重试只是把同一个 60 秒再等一遍。
 */

/** 归因键 —— 只允许是这些常量，规则表之外的结论一律 unknown */
export const REJECT_APP_GALLERY: string = 'app_gallery_sideload';
export const REJECT_TRUST_ROOT: string = 'trust_root';
export const REJECT_PATH_INVALID: string = 'path_invalid';
export const REJECT_ACL_DENIED: string = 'acl_denied';
export const REJECT_VERSION_MISMATCH: string = 'version_mismatch';
export const REJECT_NO_OUTPUT: string = 'no_output';
export const REJECT_UNKNOWN: string = 'unknown';

/** profile 里的分发类型：只有这一个值能确定「侧载必拒」 */
const DIST_APP_GALLERY: string = 'app_gallery';

/** bm install 的成功回显 */
const OK_RE: RegExp = /install\s+bundle\s+successfully/i;
/**
 * 「有失败迹象」的宽判据。刻意保持和旧实现同一套词表：
 * 它的作用只是「别把可疑输出当成功」，真正的权威判据是随后的 bm dump 复核。
 */
const FAIL_HINT_RE: RegExp = /\bfail|error|denied|not\s+allow|9568/i;

/** 设备侧错误码：华为 bm 一律是 9568xxx 六位/七位，这里只认这一族 */
// [SP-FIX-CODE-BOUNDARY] 必须带数字边界。
//
// 旧写法是裸的 /(9568\d{3})/，没有 \b 或前后断言 —— 于是
// 19568322 里能匹配出 9568322、19568257 里能匹配出 9568257、
// 95683220 也能匹配出前 7 位。设备回显里 ls -ln 的文件大小、
// 时间戳、版本号都可能产出这种串，误归因的方向恰恰是最严重的那两条
// （app_gallery / trust_root）。
// 用 (?:^|[^0-9]) 前缀 + (?![0-9]) 后缀，覆盖行首与两侧非数字的情形。
const CODE_RE: RegExp = /(?:^|[^0-9])(9568\d{3})(?![0-9])/;

// ────────────────────────────────────────────────────────────────────────────
// 一、归因表
// ────────────────────────────────────────────────────────────────────────────

export interface RejectRule {
  /** 归因键，必须是 REJECT_* 常量之一 */
  kind: string;
  /** 设备侧错误码（精确匹配）。空串 = 这条规则不看码、只看文本 */
  code: string;
  /**
   * 文本兜底。**只允许写该码独有的短语**：写不出独有短语就必须留空。
   * 反例（本次事故的同款）：9568322 的回显是
   *   "signature verification failed due to not trusted app source"
   * 里面含 "signature verification failed" —— 如果 9568257 那条规则拿这句话当
   * 文本判据，两个码就会互相抢归属，判出来的东西取决于表的顺序而不是事实。
   */
  text: RegExp;
  /** 给用户看的「为什么不行」 */
  why: string;
  /** 给用户看的「该怎么办」 */
  next: string;
  /** true = 换任何命令行参数都不会得到不同结果 → 立刻停，0 次重试 */
  terminal: boolean;
}

/**
 * 9568322：signature verification failed due to not trusted app source。
 *
 * 真机实测根因：内嵌 worker 的 profile 是 app-distribution-type=app_gallery
 * （应用市场分发），而应用内 bm install 走的是侧载通道 —— bms 按分发类型直接拒，
 * 与证书本身、与 pkcs7 校验规则都无关。这是本次要补上的第一条。
 */
const RULE_APP_GALLERY: RejectRule = {
  kind: REJECT_APP_GALLERY,
  code: '9568322',
  text: /not trusted app source|app-distribution-type|distribution type/i,
  why: '这个 HAP 的签名 profile 是 app-distribution-type=app_gallery（应用市场分发），'
    + '而应用内 bm install 属于侧载通道，bms 按分发类型直接拒绝 —— 与证书本身无关，也与签名块校验规则无关',
  next: '改用你自有证书重签的 worker（tools/resign-hap.py），或电脑上 hdc install worker-<版本>.hap / '
    + '小白调试助手单独装一次；主包与工作模块必须同一套签名',
  terminal: true
};

/**
 * 9568257：fail to verify pkcs7 file。
 * 文本判据只用 "pkcs7" 这个独有词，不用 "signature verification failed"（见 RejectRule.text 的说明）。
 */
const RULE_TRUST_ROOT: RejectRule = {
  kind: REJECT_TRUST_ROOT,
  code: '9568257',
  text: /pkcs7/i,
  why: '签名块（pkcs7）验不过：本机 bms 只信任自有信任根，这个包是 OpenHarmony 社区公链；'
    + '应用内通道（uid 2000）还额外只认 release 规则，debug profile 的 debug-info 在这条路上解析不了',
  next: '主包与工作模块用同一套签名重签后再装（tools/resign-hap.py），或电脑上 hdc install 单独装 worker',
  terminal: true
};

/**
 * 9568269：install file path invalid。
 * 这条**不是终局**：它描述的是文件本身（后缀、属主、权限、路径），跟签名无关，
 * 所以「原地补齐权限再跑同一条命令」是有信息增益的 —— 全表唯一允许重试的一条。
 */
const RULE_PATH_INVALID: RejectRule = {
  kind: REJECT_PATH_INVALID,
  code: '9568269',
  text: /file path invalid|install file path/i,
  why: 'bms 读不到这个路径：/data/local/tmp 下的 .hap 属主是 uid 2000，而 bms 以 system 身份 access()，'
    + '既不是属主也不在同组；后缀不是 .hap 也会落到同一个码',
  next: '已在重试里补 chmod 644 + 打印 ls -ln 核对属主与后缀；若仍为 9568269，把这段 ls 输出贴出来',
  terminal: false
};

/** 9568289：profile 里声明了未获批的受限 ACL 权限（例如 ACCESS_VIRTUAL_SCREEN） */
const RULE_ACL_DENIED: RejectRule = {
  kind: REJECT_ACL_DENIED,
  code: '9568289',
  text: /acl|restricted permission/i,
  why: '工作模块的 module.json5 声明了 profile 未获批的受限 ACL 权限',
  next: '把该权限从 worker 模块里去掉再重新构建（个人开发者 profile 的 allowed-acls 恒为空）',
  terminal: true
};

/** 9568273：版本/包冲突（内嵌 worker 与主包版本号对不上时的实测码） */
const RULE_VERSION_MISMATCH: RejectRule = {
  kind: REJECT_VERSION_MISMATCH,
  code: '9568273',
  text: /$^/,
  why: '包内声明的版本与设备上已装的不兼容（多见于只构建了 entry@default、没重建 entry@ohosTest）',
  next: '重新跑 entry@ohosTest 构建并重新执行 tools/embed-worker.py，让清单里的 versionCode 与包内一致',
  terminal: true
};

/**
 * 规则表。**顺序即优先级**：带码的规则只比对码，不会靠文本跨码串味；
 * 只有 code 为空串的规则才走文本兜底。新增原因就往这里加一条，不要在
 * WorkerInstaller 里再写内联正则 —— 那样下一次又会漏掉一个码。
 */
export const INSTALL_REJECT_RULES: RejectRule[] = [
  RULE_APP_GALLERY,
  RULE_TRUST_ROOT,
  RULE_PATH_INVALID,
  RULE_ACL_DENIED,
  RULE_VERSION_MISMATCH
];

export class InstallReject {
  /** 设备侧错误码（'9568322'）。'' = 没抓到，表示「未知」，不表示「无关」 */
  code: string = '';
  /** 归因键，见 REJECT_* 常量 */
  kind: string = REJECT_UNKNOWN;
  why: string = '';
  next: string = '';
  /** true = 终局，换参数没有意义 */
  terminal: boolean = true;
  /** 是否真的判出了原因（false = 表里没有，只能原样透出回显） */
  classified: boolean = false;
  /** 设备侧原文（已去掉 \r 并 trim） */
  raw: string = '';

  /** 三段式的第二段：带实际错误码，不给读者留「到底哪个码」的悬念 */
  whyLine(): string {
    const head: string = this.code.length > 0 ? ('[code ' + this.code + '] ') : '[无错误码] ';
    if (this.why.length > 0) {
      return head + this.why;
    }
    return head + '规则表里没有这个码/这段话，只能原样贴出设备回显（如需支持请把它加进 INSTALL_REJECT_RULES）';
  }
}

function applyRule(r: InstallReject, rule: RejectRule): void {
  r.kind = rule.kind;
  r.why = rule.why;
  r.next = rule.next;
  r.terminal = rule.terminal;
  r.classified = true;
}

/**
 * 把 bm install 的回显归因到规则表。
 *
 * 走法固定：先抓码 → 带码的规则只认同码 → 都不中才让「无码规则」看文本 → 全不中 = unknown。
 * 这条顺序是本次修 9568322 的核心：旧实现用一个 boolean 装「是不是信任根问题」，
 * 装不下第二类原因，于是拼了空串，用户只看到原始 dump。
 */
export function classifyReject(out: string): InstallReject {
  const r: InstallReject = new InstallReject();
  r.raw = out.split('\r').join('').trim();
  if (r.raw.length === 0) {
    r.kind = REJECT_NO_OUTPUT;
    r.terminal = false;
    r.why = 'bm install 没有返回任何输出（通道被截断 / 命令没真正跑到）';
    r.next = '重跑同一条裸装命令一次（幂等）；两次都空就查网关通道：/v1/ping、hdc 是否在线';
    r.classified = true;
    return r;
  }
  const m: RegExpMatchArray | null = r.raw.match(CODE_RE);
  r.code = m === null ? '' : m[1];
  // [SP-FIX-CLASSIFY-TWOPASS] 两遍匹配，不是一遍混合判断。
  //
  // 旧写法把「带码的规则」和「无码的规则」放在同一个循环里，靠 `if (rule.code.length > 0)
  // { ...continue }` 分流 —— 而规则表里五条规则的 code 全部非空，于是那条
  // `if (rule.text.test(...))` 永远轮不到执行，是彻底的死代码。
  // 后果：只要设备回显里没有 9568xxx（例如某些固件只打一句
  // "not trusted app source" 或 "fail to verify pkcs7 file"），就一律落进
  // classified=false 的「未识别」，明明规则表里写了文本特征却用不上。
  //
  // 第一遍：按码匹配，并且**取出现位置最靠后的那个已识别码**。
  //   bm install 在失败时可能先后输出多个码（例如先 9568257 再 9568269），
  //   终局结论通常在输出的最后 —— 取第一个会把「最终的失败原因」误报成中间阶段的原因。
  //   这里用 lastIndexOf 直接比位置，语义是「最后出现的已识别码赢」，不需要维护正则游标。
  // [SP-FIX-CODE-BOUNDARY] 用与 CODE_RE 相同的边界规则定位，不再裸 lastIndexOf。
  //
  // 裸 lastIndexOf('9568322') 会在 '19568322' 里命中，与正则边界不一致；
  // 统一成「带数字边界的正则 + 遍历匹配位置」，两种写法才不会有分歧。
  // 目标仍是「最后出现的已识别码赢」：终局结论通常在输出末尾。
  let bestRule: RejectRule | null = null;
  let bestAt: number = -1;
  for (let i = 0; i < INSTALL_REJECT_RULES.length; i++) {
    const rule: RejectRule = INSTALL_REJECT_RULES[i];
    if (rule.code.length === 0) {
      continue;
    }
    // 逐该码构造带边界正则，取它在原文中最后一次出现的下标
    const one: RegExp = new RegExp('(?:^|[^0-9])' + rule.code + '(?![0-9])', 'g');
    let at: number = -1;
    let mm: RegExpExecArray | null = one.exec(r.raw);
    while (mm !== null) {
      at = mm.index;
      // 防止零宽匹配死循环：正则至少吃掉 1 个字符（前缀组或数字本身）
      if (mm[0].length === 0) {
        one.lastIndex = one.lastIndex + 1;
      }
      mm = one.exec(r.raw);
    }
    if (at > bestAt) {
      bestAt = at;
      bestRule = rule;
    }
  }
  if (bestRule !== null) {
    r.code = bestRule.code;
    applyRule(r, bestRule);
    return r;
  }
  // 第二遍：没有任何已识别码 → 按文本特征兜底（无码或未知码时才走到这里）
  for (let j = 0; j < INSTALL_REJECT_RULES.length; j++) {
    const byText: RejectRule = INSTALL_REJECT_RULES[j];
    if (byText.text.test(r.raw)) {
      applyRule(r, byText);
      return r;
    }
  }
  return r;
}

// ────────────────────────────────────────────────────────────────────────────
// 二、安装前预判：读内嵌 HAP 的 profile 事实
// ────────────────────────────────────────────────────────────────────────────

/**
 * profile 事实。刻意保留成一组语义字段而不是一个 `canSelfInstall: boolean` ——
 * 一个 boolean 丢掉的信息恰好是用户最需要的（到底是分发类型不对，还是证书链不对）。
 */
export class WorkerProfileFacts {
  /** 内嵌字节里有没有 profile 段 */
  found: boolean = false;
  /**
   * 'release' / 'debug' / ''（判不出）。
   * 通常是 profile 自己声明的 type；抓不到时才退回「证书存在性」推断，见 kindFrom。
   * 刻意不产生 'mixed'：schema 允许两张证书同时出现，那种情况判不出类型，
   * 而下游决策只对「确定 release」做拦截，判不出就放行 —— 保守方向是别误杀。
   */
  kind: string = '';
  /** kind 的来源：profile.type / cert / cert-ambiguous / none —— 排障时要能说清算出来的还是猜的 */
  kindFrom: string = '';
  /** 是否锚到了 profile JSON 的起点（"version-name"）。false 表示字段读自近似窗口 */
  anchored: boolean = false;
  /** app_gallery / os_integration / enterprise / none / ''（判不出） */
  distributionType: string = '';
  /** device-ids 的条目数，-1 = 没读到 */
  deviceIdCount: number = -1;
  bundleName: string = '';
  /** found=false 时的原因，带实际字节数 */
  detail: string = '';

  /** 一行摘要，直接进进度条和错误信息 */
  summary(): string {
    if (!this.found) {
      return 'profile 未读出（' + this.detail + '）';
    }
    const k: string = this.kind.length > 0 ? this.kind : '?';
    const d: string = this.distributionType.length > 0 ? this.distributionType : '未声明';
    const ids: string = this.deviceIdCount < 0 ? '?' : (String(this.deviceIdCount) + ' 条');
    return 'type=' + k + (this.kindFrom.length > 0 ? '(' + this.kindFrom + ')' : '')
      + ' · app-distribution-type=' + d + ' · device-ids=' + ids
      + (this.bundleName.length > 0 ? (' · bundle=' + this.bundleName) : '');
  }
}

/**
 * profile 的键名。用带引号的形式做主键：这些串在 HAP 里是唯一的，
 * 不会和被包进签名块的 module.json / pack.info 里的同名键混淆。
 */
const K_APP_DIST: string = '"app-distribution-type"';
const K_DEV_CERT: string = '"development-certificate"';
const K_DIST_CERT: string = '"distribution-certificate"';
const K_BUNDLE: string = '"bundle-name"';
const K_DEVICE_IDS: string = '"device-ids"';
/** profile JSON 的起点。用它当锚点，避免抓到 module.json 里的 "type":"feature" */
const K_PROFILE_HEAD: string = '{"version-name"';
/** 窗口内第一个 "type" —— 只有锚到 profile 起点后才可信 */
const K_TYPE: string = '"type"';

/** 取键名附近的一段可打印文本：profile JSON 在 HAP 里是明文，不需要解 zip */
const PROFILE_WINDOW: number = 8192;

function findAscii(buf: Uint8Array, needle: string): number {
  const n: number = needle.length;
  if (n === 0 || buf.length < n) {
    return -1;
  }
  const first: number = needle.charCodeAt(0);
  const last: number = buf.length - n;
  for (let i = 0; i <= last; i++) {
    if (buf[i] !== first) {
      continue;
    }
    let ok: boolean = true;
    for (let j = 1; j < n; j++) {
      if (buf[i + j] !== needle.charCodeAt(j)) {
        ok = false;
        break;
      }
    }
    if (ok) {
      return i;
    }
  }
  return -1;
}

/** 把 [from, from+span) 的字节转成「可打印 ASCII」字符串，非可打印字节一律留空格 */
function windowText(buf: Uint8Array, from: number, span: number): string {
  const end: number = Math.min(buf.length, from + span);
  let s: string = '';
  for (let i = from; i < end; i++) {
    const b: number = buf[i];
    s += (b === 0x09 || b === 0x0A || b === 0x0D || (b >= 0x20 && b <= 0x7E))
      ? String.fromCharCode(b) : ' ';
  }
  return s;
}

/** 取 `"key":"value"` 的 value；取不到返回 '' */
function stringValueAfter(win: string, key: string): string {
  let i: number = win.indexOf(key);
  if (i < 0) {
    return '';
  }
  i += key.length;
  while (i < win.length && win.charAt(i) !== ':') {
    i++;
  }
  if (i >= win.length) {
    return '';
  }
  i++;
  while (i < win.length && win.charAt(i) === ' ') {
    i++;
  }
  if (i >= win.length || win.charAt(i) !== '"') {
    return '';
  }
  i++;
  let out: string = '';
  while (i < win.length && out.length < 128) {
    const c: string = win.charAt(i);
    if (c === '"') {
      break;
    }
    out += c;
    i++;
  }
  return out;
}

/** 取 `"key":[ ... ]` 的条目数；没读到返回 -1，读到空数组返回 0 */
function arrayCountAfter(win: string, key: string): number {
  let i: number = win.indexOf(key);
  if (i < 0) {
    return -1;
  }
  i += key.length;
  while (i < win.length && win.charAt(i) !== '[') {
    i++;
  }
  if (i >= win.length) {
    return -1;
  }
  i++;
  let depth: number = 1;
  let commas: number = 0;
  let hasItem: boolean = false;
  while (i < win.length) {
    const c: string = win.charAt(i);
    if (c === '"') {
      hasItem = true;
      i++;
      while (i < win.length && win.charAt(i) !== '"') {
        i++;
      }
    } else if (c === '[' || c === '{') {
      depth++;
      hasItem = true;
    } else if (c === ']' || c === '}') {
      depth--;
      if (depth === 0) {
        break;
      }
    } else if (c === ',' && depth === 1) {
      commas++;
    }
    i++;
  }
  return hasItem ? commas + 1 : 0;
}

/**
 * 从内嵌 worker 的字节里读 profile 事实。
 *
 * 为什么不解 zip：HAP 的签名块（含 p7b、provison profile）是**附加在 zip 之后**的
 * 明文块，`"app-distribution-type"` / `"development-certificate"` 这些键名原样躺在
 * 字节里 —— 直接扫字节比在 ArkTS 里手写 zip 解析可靠得多，也快（750 KB 扫几遍是毫秒级）。
 * 这一点和 tools/probe-profile.py 对 p7b 直接 grep 的做法是同一套依据。
 */
export function scanProfile(hap: Uint8Array): WorkerProfileFacts {
  const f: WorkerProfileFacts = new WorkerProfileFacts();
  if (hap.length === 0) {
    f.detail = '内嵌 HAP 是 0 字节';
    return f;
  }
  const atDist: number = findAscii(hap, K_APP_DIST);
  const atDev: number = findAscii(hap, K_DEV_CERT);
  const atDistCert: number = findAscii(hap, K_DIST_CERT);
  if (atDist < 0 && atDev < 0 && atDistCert < 0) {
    f.detail = '扫了 ' + hap.length + ' 字节，没找到 profile 的键名（可能被去签名了，或签名块不是明文）';
    return f;
  }
  f.found = true;

  // [SP-FIX-PROFILE-ANCHOR] 先定位 profile 的**起点**，再在窗口里读字段。
  //
  // 为什么必须这样做：profile JSON 是追加在 HAP 尾部的签名块里的明文，但它前后
  // 还夹着 module.json / pack.info 等同样含 "type" / "bundle-name" 的 JSON。
  // 实测：在内嵌 HAP 里直接搜第一个 `"type"` 命中的是 **module.json 的 "feature"**，
  // 不是 profile 的 "release"/"debug" —— 所以「解析顶层 type」不能盲目搜。
  //
  // profile JSON 以 `{"version-name"` 开头（本机两份真实 profile 都是），
  // 用它当锚点，往后 PROFILE_WINDOW 字节内同时能拿到 type / app-distribution-type /
  // bundle-name / device-ids / 两张证书键名。锚不到时才退回「按证书存在性推断」。
  const atProfile: number = findAscii(hap, K_PROFILE_HEAD);
  let win: string = '';
  if (atProfile >= 0) {
    win = windowText(hap, atProfile, PROFILE_WINDOW);
    f.anchored = true;
  } else {
    const anchor: number = atDist >= 0 ? atDist : (atDev >= 0 ? atDev : atDistCert);
    win = windowText(hap, anchor, PROFILE_WINDOW);
    f.anchored = false;
  }

  // profile 自己的 type：锚到起点后这个值是准的（窗口内第一个 "type" 就是 profile 的）
  const declared: string = stringValueAfter(win, K_TYPE).trim().toLowerCase();
  if (declared === 'debug' || declared === 'release') {
    f.kind = declared;
    f.kindFrom = 'profile.type';
  } else {
    // 退回证书存在性推断。注意：schema 允许两张证书同时出现，
    // 真实包里通常互斥，但一旦同时出现就判不出 —— 保持 '' 比硬猜 'mixed' 安全，
    // 因为下面的决策只对「确定 release」做拦截。
    const hasDev: boolean = win.indexOf(K_DEV_CERT) >= 0;
    const hasDist: boolean = win.indexOf(K_DIST_CERT) >= 0;
    if (hasDist && !hasDev) {
      f.kind = 'release';
      f.kindFrom = 'cert';
    } else if (hasDev && !hasDist) {
      f.kind = 'debug';
      f.kindFrom = 'cert';
    } else {
      f.kind = '';
      f.kindFrom = hasDev && hasDist ? 'cert-ambiguous' : 'none';
    }
  }
  f.distributionType = stringValueAfter(win, K_APP_DIST).trim();
  f.bundleName = stringValueAfter(win, K_BUNDLE).trim();
  f.deviceIdCount = arrayCountAfter(win, K_DEVICE_IDS);
  return f;
}

// ────────────────────────────────────────────────────────────────────────────
// 三、决策：只跑一条命令
// ────────────────────────────────────────────────────────────────────────────

/**
 * 待装包的标识。写成 class 而不是 interface：ArkTS 里 `new` 一个 class 是最稳的，
 * 也不依赖「对象字面量必须匹配已声明类型」这条限制。
 */
export class InstallTarget {
  bundle: string = '';
  moduleName: string = '';
  versionCode: number = 0;
  sha256: string = '';
  size: number = 0;
}

export class InstallPlan {
  /** 该不该执行机内安装 */
  allow: boolean = false;
  /** allow=true 时**唯一**要执行的命令，不存在降级链 */
  command: string = '';
  /** allow=false 时的三段式说明（做了什么 / 为什么不行 / 该怎么办） */
  reject: string = '';
  /** 人类可读的判据，进进度条 */
  reason: string = '';
  /** 是否允许「路径类错误」上原地重跑同一条命令（全表唯一的重试方向） */
  retryOnPathError: boolean = true;
}

/**
 * 规划安装命令。
 *
 * ── 为什么不再穷举三路 ──────────────────────────────────────────────
 * 命令行参数能动的东西有边界，把边界列出来就无需穷举：
 *   · `-d`     只切换 **pkcs7 校验规则**（文档里就是 "debug 包" 开关），
 *              而且它的作用域是 hdcd(root) 通道；应用内 uid 2000 通道
 *              另有一套判定（1.2.7 实测：三路全绑 -d，输出一字不变）。
 *   · `-u N`   只改目标 userId，不动校验路径与分发类型。
 *   · `-p`     路径参数。
 * profile 的 app-distribution-type 是**包内属性**，上面三个参数一个都改不了，
 * 所以 9568322 场景下三路必然输出相同 —— 这不是「运气不好」，是可推导的。
 * 判据因此只有一句：**先看包内 profile 的分发类型，再决定要不要试**。
 *
 * 反过来，能靠重试解决的东西也有明确边界：9568269 讲的是文件本身（后缀/权限/属主），
 * 与签名无关，所以只有它允许原地重跑同一条命令，且只重跑一次。
 */
export function planInstall(facts: WorkerProfileFacts, target: string, t: InstallTarget): InstallPlan {
  const plan: InstallPlan = new InstallPlan();
  // [SP-FIX-DEBUG-FLAG] 裸装还是带 -d，**由 profile 类型决定**，不是由「上一条失败」决定。
  //
  // 这段是最容易退化的地方，写清楚为什么：
  //   · profile.type=debug 时，pkcs7 里带 debug-info/device-ids。应用内 bm 命令行
  //     默认按 **release 规则** 验这份 pkcs7，debug 字段在那条路径下解析不了，
  //     必然报 9568257（fail to verify pkcs7）。必须传 -d 才会切到 debug 规则。
  //     这就是 1.2.7 那次「三路全绑 -d」的来由 —— 那三路在 debug 场景下是对的，
  //     只是把它们也套到 release/app_gallery 上才变成无意义的重试。
  //   · profile.type=release（或判不出）时不能传 -d：release profile 里没有
  //     debug-info，-d 会让 bms 按 debug 规则去要那个字段，反而把自己搞失败。
  //
  // 所以正确的组合只有一个：debug → 带 -d；其余 → 裸装。不是"先裸装再试 -d"。
  //
  // [需真机复核] 有外部意见指出 `bm install -d` 在部分文档里是「允许降级安装」而非
  // 「按 debug 规则验签」。本仓 1.2.7 的实测记录是「debug profile 不传 -d 报 9568257，
  // 传 -d 才过」——两者不冲突（降级安装同样只对 debug 包有意义），但语义表述存疑。
  // 因此这里**保留** -d 的既有行为（改了没有别处可依据），但把它收缩到「确定 debug」，
  // 判不出类型时不传 —— 宁可让 debug 用户报一次可读错误，也不要对 release 包乱加参数。
  const debugSign: boolean = facts.found && facts.kind === 'debug';
  plan.command = 'bm install -p ' + target + (debugSign ? ' -d' : '');
  // [SP-FIX-APPGALLERY-NARROW] 拦截条件必须同时满足「确定 release」+「app_gallery」。
  //
  // 旧写法只看 distributionType === 'app_gallery' 就拦。这会把
  // 「debug profile 但带 app_gallery」也一起拦掉 —— 而 type 与 app-distribution-type
  // 在 profile schema 里是两个独立维度，debug 包也可能声明 app_gallery。
  // 那种包是可以侧载安装的（debug profile 自带 device-ids），提前拦就是误杀。
  //
  // 所以：type 必须是确定的 'release'。判不出（kind=''）一律放行去试，
  // 让 bm install 自己给回执码，再由规则表归因 —— 不猜。
  const definitelyRelease: boolean = facts.found && facts.kind === 'release';
  if (definitelyRelease && facts.distributionType === DIST_APP_GALLERY) {
    plan.allow = false;
    plan.retryOnPathError = false;
    plan.reason = 'release 签名 + app_gallery 分发 → 侧载通道必拒，不试降级';
    plan.reject = '工作模块安装未执行（前置判据拦下）。'
      + '\n· 做了什么：读内嵌 HAP 的签名 profile —— ' + facts.summary()
      + '；包 ' + t.bundle + ' / 模块 ' + t.moduleName + ' / versionCode ' + t.versionCode
      + ' / ' + t.size + ' B，目标路径 ' + target
      + '\n· 为什么不行：app-distribution-type=app_gallery 表示这个包只允许经应用市场安装，'
      + '而应用内 bm install 走侧载通道，bms 按分发类型直接拒（9568322 signature verification '
      + 'failed due to not trusted app source）。这一步与 -d / -u 100 无关，重试只会再等 60 秒拿到同一段输出'
      // [SP-FIX-APPGALLERY-HONEST] 从应用市场装的版本，这条路本来就走不通 —— 直说，
      // 并把用户真正的替代方案给出来。留一句"请重签"对普通用户没有可操作性，
      // 反而会让人反复点「激活后台」。
      + '\n· 为什么从市场装的版本必然如此：应用市场下发的这个包是市场签名的，'
      + 'resources/rawfile 里的 worker 仍是原始字节、签名不会跟着变，所以侧载通道永远不认它。'
      + '这不是本机出问题，也不是可以调参数绕过的'
      + '\n· 该怎么办（按你的身份选一条）：'
      + '\n   ① 普通用户：不需要这个功能 —— 「系统后台保活」已覆盖日常场景'
      + '（切出去 45 秒内不冻结）。跨应用长任务确实拿不到，这是平台分发策略的边界，不是配置问题'
      + '\n   ② 开发者/自签包：用你自有证书重签 worker（tools/resign-hap.py，'
      + 'profile 改 type=debug + 绑定本机 UDID），或在电脑上 hdc install worker-<版本>.hap '
      + '/ 小白调试助手单独装一次；主包与工作模块必须同一套签名';
    return plan;
  }
  plan.allow = true;
  plan.retryOnPathError = true;
  if (facts.found) {
    const d: string = facts.distributionType.length > 0 ? facts.distributionType : '未声明';
    plan.reason = 'profile ' + (facts.kind.length > 0 ? facts.kind : '?') + ' / ' + d
      + (debugSign ? ' → 按 debug 规则装（带 -d）' : ' → 按 release 规则装（裸装）');
  } else {
    plan.reason = 'profile 段没读到，无法预判 → 按 release 规则裸装一条，失败按错误码归因';
  }
  return plan;
}

// ────────────────────────────────────────────────────────────────────────────
// 四、报错文案：做了什么 → 为什么不行 → 该怎么办 → 封堵旁路
// ────────────────────────────────────────────────────────────────────────────

function tailText(s: string, max: number): string {
  const t: string = s.trim();
  return t.length <= max ? t : ('…' + t.substring(t.length - max));
}

/**
 * 组装终局错误信息。
 *
 * 三段式是硬要求：用户拿到这句话就应该知道「刚才发生了什么、为什么、下一步做什么」，
 * 不需要再回来问。最后一段「已封堵的旁路」是本次专门加的 —— 1.2.7 那次把三条命令
 * 全绑 -d，正是因为没人明确写下「-d 改不了什么」，于是同一个方向被试了三遍。
 */
export function rejectMessage(r: InstallReject, facts: WorkerProfileFacts,
                              t: InstallTarget, target: string, attempts: number): string {
  const did: string = '把 ' + t.sha256.substring(0, 12) + '（' + t.size + ' B）传到 ' + target
    + '，用 `bm install -p` 装 ' + t.moduleName + '（versionCode ' + t.versionCode + '），共尝试 '
    + attempts + ' 次';
  const bypass: string = r.kind === REJECT_APP_GALLERY
    ? '已封堵的旁路：-d 只切换 pkcs7 校验规则、-u 100 只改目标 userId，两者都不改变 app-distribution-type，'
      + '所以没有第 2、3 路可试（1.2.7 三路全绑 -d、输出一字不变，就是这么来的）'
    : (r.terminal
      ? '已封堵的旁路：本码与命令行参数无关，已停止重试，不再追加 -d / -u 组合'
      : '只重试了一条与签名无关的路径（chmod 644 + 同一条裸装命令），没有叠加任何校验类参数');
  return '工作模块安装被拒（第 5 步 · bm install）'
    + '\n· 做了什么：' + did
    + '\n· 为什么不行：' + r.whyLine()
    + '\n· 该怎么办：' + (r.next.length > 0 ? r.next : '把下面这段设备回显贴出来')
    + '\n· ' + bypass
    + '\n· 包内 profile：' + facts.summary()
    + (r.raw.length > 0 ? ('\n· 设备侧原文（末 400 字）：' + tailText(r.raw, 400)) : '');
}

/** 供 WorkerInstaller 复用：是否命中「安装成功」回显 */
export function looksInstalled(out: string): boolean {
  return OK_RE.test(out);
}

/** 供 WorkerInstaller 复用：是否出现失败迹象 */
export function looksFailed(out: string): boolean {
  return FAIL_HINT_RE.test(out);
}
