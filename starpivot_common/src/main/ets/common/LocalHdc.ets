import { socket } from '@kit.NetworkKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { preferences } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';

/**
 * LocalHdc —— 免电脑直连：在本机内直接与 hdcd（uid 2000）握手并执行 shell。
 *
 * 协议要点（全部为实测结论）：
 *   帧头 11 字节：'HW' + 00 00 + 01 00 + protoLen(小端 2B) + 00 + payloadLen(大端 2B)
 *   proto 头：08 <channel> 10 <cmd> 18 00 20 09
 *   payload 为 protobuf：1=OHOS HDC, 2=state, 3=ts, 4=target, 5=auth, 6=Ver
 *   握手：state0(hello) -> 设备 state3 -> state3(带 PEM 公钥) -> 设备 state2(带 nonce)
 *        -> state2(带 base64 签名) -> 设备 state4 authstatus SUCCESS
 *   签名：RSA-3072，PSS（MGF1-SHA512，salt=64），摘要 SHA512，签名输入是 nonce 的 ASCII 串
 *   shell：cmd=1001，payload 直接是命令字符串（不要带 "shell " 前缀）
 */

const VER = 'Ver: 3.2.0f73c487f8b34a2ba5';
let pbComplete: boolean = false;
const HELLO_AUTH = 'authtype        1               1supportfeatures 29              Ver: 3.2.0f,TCP,win,heartbeat';
const HOST_TAG = 'STARPIVOT-PAD';
/** 见过 hdcd 监听的端口，先试这些，省掉全段扫描 */
const KNOWN_PORTS: number[] = [46751, 39594];
const PREFS = 'starpivot';
const K_KEY = 'hdcKeyDer';
const K_PUB = 'hdcPubDer';
const K_PORT = 'hdcPort';
const K_MANUAL = 'hdcManualPort';
const SHARED_AUTH_FILE = 'hdc-shared.json';

interface HdcSharedAuth {
  keyDer?: string;
  pubDer?: string;
  port?: number;
  manualPort?: number;
}

interface PbField {
  f: number;
  num: number;
  str: string;
  bin: Uint8Array;
  isBin: boolean;
}

interface RsaKey {
  n: bigint;
  e: bigint;
  d: bigint;
  pem: string;
}

interface TcpReply {
  fields: PbField[];
  raw: string;
  bin: Uint8Array;
  chn: number;
  cmd: number;
}

function lu(m: string): void {
  console.info('[SP-LH] ' + m);
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => {
      resolve();
    }, ms);
  });
}

// ---------------- protobuf 编解码 ----------------

function varintBytes(v: number): Uint8Array {
  const out: number[] = [];
  let n: number = v;
  while (true) {
    let b: number = n & 0x7F;
    n = n >>> 7;
    if (n !== 0) {
      out.push(b | 0x80);
    } else {
      out.push(b);
      break;
    }
  }
  return new Uint8Array(out);
}

/** 手写 UTF-8 编码，避免依赖 native TextEncoder 的 encodeInto */
function encodeUtf8(text: string): Uint8Array {
  const bytes: number[] = [];
  for (let i = 0; i < text.length; i++) {
    const c: number = text.charCodeAt(i);
    if (c < 0x80) {
      bytes.push(c);
    } else if (c < 0x800) {
      bytes.push(0xC0 | (c >> 6));
      bytes.push(0x80 | (c & 0x3F));
    } else if (c >= 0xD800 && c <= 0xDBFF && i + 1 < text.length) {
      const c2: number = text.charCodeAt(i + 1);
      const pair: number = 0x10000 + (((c & 0x3FF) << 10) | (c2 & 0x3FF));
      bytes.push(0xF0 | (pair >> 18));
      bytes.push(0x80 | ((pair >> 12) & 0x3F));
      bytes.push(0x80 | ((pair >> 6) & 0x3F));
      bytes.push(0x80 | (pair & 0x3F));
      i++;
    } else {
      bytes.push(0xE0 | (c >> 12));
      bytes.push(0x80 | ((c >> 6) & 0x3F));
      bytes.push(0x80 | (c & 0x3F));
    }
  }
  return new Uint8Array(bytes);
}

function pbStr(field: number, text: string): Uint8Array {
  const data: Uint8Array = encodeUtf8(text);
  const head: Uint8Array = varintBytes((field << 3) | 2);
  const len: Uint8Array = varintBytes(data.length);
  const all: Uint8Array = new Uint8Array(head.length + len.length + data.length);
  all.set(head, 0);
  all.set(len, head.length);
  all.set(data, head.length + len.length);
  return all;
}

function pbInt(field: number, v: number): Uint8Array {
  const head: Uint8Array = varintBytes((field << 3) | 0);
  const val: Uint8Array = varintBytes(v);
  const all: Uint8Array = new Uint8Array(head.length + val.length);
  all.set(head, 0);
  all.set(val, head.length);
  return all;
}

function joinBytes(list: Uint8Array[]): Uint8Array {
  let total: number = 0;
  for (let i = 0; i < list.length; i++) {
    total += list[i].length;
  }
  const out: Uint8Array = new Uint8Array(total);
  let off: number = 0;
  for (let i = 0; i < list.length; i++) {
    out.set(list[i], off);
    off += list[i].length;
  }
  return out;
}

function parsePb(buf: Uint8Array, from: number, to: number): PbField[] {
  pbComplete = false;
  const out: PbField[] = [];
  let i: number = from;
  const dec = new util.TextDecoder();
  while (i < to) {
    let key: number = 0;
    let shift: number = 0;
    while (i < to) {
      const b: number = buf[i];
      i++;
      key = key | ((b & 0x7F) << shift);
      shift += 7;
      if ((b & 0x80) === 0) {
        break;
      }
    }
    const fn: number = key >> 3;
    const wt: number = key & 7;
    if (wt === 0) {
      let v: number = 0;
      let s2: number = 0;
      while (i < to) {
        const b: number = buf[i];
        i++;
        v = v | ((b & 0x7F) << s2);
        s2 += 7;
        if ((b & 0x80) === 0) {
          break;
        }
      }
      const f: PbField = { f: fn, num: v, str: '', bin: new Uint8Array(0), isBin: false };
      out.push(f);
    } else if (wt === 2) {
      let ln: number = 0;
      let s3: number = 0;
      while (i < to) {
        const b: number = buf[i];
        i++;
        ln = ln | ((b & 0x7F) << s3);
        s3 += 7;
        if ((b & 0x80) === 0) {
          break;
        }
      }
      if (i + ln > to) {
        break;
      }
      const slice: Uint8Array = buf.slice(i, i + ln);
      i += ln;
      let text: string = '';
      try {
        text = dec.decodeToString(slice);
      } catch (e) {
        text = '';
      }
      const printable: boolean = text.length > 0 || ln === 0;
      const f2: PbField = { f: fn, num: 0, str: text, bin: slice, isBin: !printable };
      out.push(f2);
    } else {
      break;
    }
  }
  if (i >= to) {
    pbComplete = true;
  }
  return out;
}

function fieldStr(fields: PbField[], name: number): string {
  for (let i = 0; i < fields.length; i++) {
    if (fields[i].f === name && !fields[i].isBin) {
      return fields[i].str;
    }
  }
  return '';
}

function fieldNum(fields: PbField[], name: number): number {
  for (let i = 0; i < fields.length; i++) {
    if (fields[i].f === name && !fields[i].isBin) {
      return fields[i].num;
    }
  }
  return -1;
}

/** 去掉控制字符（保留 \n \r \t），避免把 protobuf 包装字节显示出来 */
function cleanText(s: string): string {
  // 快速通道：没有控制字符（base64、普通日志）就直接返回，避免逐字符重建拖慢大输出
  let dirty: boolean = false;
  for (let i = 0; i < s.length; i++) {
    const c: number = s.charCodeAt(i);
    if (c === 9 || c === 10 || c === 13) {
      continue;
    }
    if (c < 32 || c === 127) {
      dirty = true;
      break;
    }
  }
  if (!dirty) {
    return s;
  }
  const codes: number[] = [];
  for (let i = 0; i < s.length; i++) {
    const c: number = s.charCodeAt(i);
    if (c === 9 || c === 10 || c === 13) {
      codes.push(c);
    } else if (c >= 32 && c !== 127) {
      codes.push(c);
    }
  }
  const parts: string[] = [];
  for (let i = 0; i < codes.length; i++) {
    parts.push(String.fromCharCode(codes[i]));
  }
  return parts.join('');
}

/** 从 shell 回复帧里取真正的文本：优先取 protobuf 文本字段，取不到再退回原始载荷 */
function frameText(rep: TcpReply): string {
  let t: string = '';
  if (pbComplete) {
    for (let i = 0; i < rep.fields.length; i++) {
      const f: PbField = rep.fields[i];
      if (!f.isBin && f.str.length > 0) {
        t += f.str;
      }
    }
    // 纯 varint 控制帧（如 0x08 <chn>）不要回落到 raw，否则 chn>=32 时会漏出 ASCII 字符前缀
    if (t.length === 0 && rep.fields.length > 0) {
      return '';
    }
  }
  if (t.length === 0) {
    t = rep.raw;
  }
  return cleanText(t);
}

// ---------------- 帧 ----------------

function buildFrame(cmd: number, payload: Uint8Array, chn: number): Uint8Array {
  const proto: Uint8Array = joinBytes([pbInt(1, chn), pbInt(2, cmd), pbInt(3, 0), pbInt(4, 9)]);
  const head: Uint8Array = new Uint8Array(11);
  head[0] = 0x48;
  head[1] = 0x57;
  head[2] = 0;
  head[3] = 0;
  head[4] = 1;
  head[5] = 0;
  head[6] = proto.length & 0xFF;
  head[7] = (proto.length >> 8) & 0xFF;
  head[8] = 0;
  head[9] = (payload.length >> 8) & 0xFF;
  head[10] = payload.length & 0xFF;
  return joinBytes([head, proto, payload]);
}

function stateMsg(state: number, auth: string, target: string): Uint8Array {
  const parts: Uint8Array[] = [];
  parts.push(pbStr(1, 'OHOS HDC'));
  parts.push(pbInt(2, state));
  parts.push(pbInt(3, state === 0 ? Math.floor(Date.now() / 1000) : 0));
  parts.push(pbStr(4, target));
  parts.push(pbStr(5, auth));
  parts.push(pbStr(6, VER));
  return joinBytes(parts);
}

// ---------------- DER / RSA ----------------

interface DerItem {
  tag: number;
  start: number;
  end: number;
}

function derItems(buf: Uint8Array, from: number, to: number): DerItem[] {
  const out: DerItem[] = [];
  let i: number = from;
  while (i < to) {
    const tag: number = buf[i];
    i++;
    let len: number = buf[i];
    i++;
    if ((len & 0x80) !== 0) {
      const cnt: number = len & 0x7F;
      len = 0;
      for (let k = 0; k < cnt; k++) {
        len = (len << 8) | buf[i];
        i++;
      }
    }
    const start: number = i;
    const end: number = i + len;
    const it: DerItem = { tag: tag, start: start, end: end };
    out.push(it);
    i = end;
    if (end > to) {
      break;
    }
  }
  return out;
}

function derToBig(buf: Uint8Array, from: number, to: number): bigint {
  let v: bigint = 0n;
  for (let i = from; i < to; i++) {
    v = (v << 8n) | BigInt(buf[i]);
  }
  return v;
}

/** 从 PKCS8 私钥 DER 里取出 n / e / d */
function parseRsaPrivate(der: Uint8Array): RsaKey {
  const top: DerItem[] = derItems(der, 0, der.length);
  // top[0] = SEQUENCE(PKCS8)
  const pkcs8: DerItem[] = derItems(der, top[0].start, top[0].end);
  // 第三个元素是 OCTET STRING，里面是 RSAPrivateKey SEQUENCE
  let inner: DerItem[] = [];
  for (let i = 0; i < pkcs8.length; i++) {
    if (pkcs8[i].tag === 0x04) {
      inner = derItems(der, pkcs8[i].start, pkcs8[i].end);
    }
  }
  const items: DerItem[] = derItems(der, inner[0].start, inner[0].end);
  // items: ver, n, e, d, p, q, ...
  const n: bigint = derToBig(der, items[1].start, items[1].end);
  const e: bigint = derToBig(der, items[2].start, items[2].end);
  const d: bigint = derToBig(der, items[3].start, items[3].end);
  const key: RsaKey = { n: n, e: e, d: d, pem: '' };
  return key;
}

function bigToPem(der: Uint8Array): string {
  const b64 = new util.Base64Helper();
  const s: string = b64.encodeToStringSync(der);
  let body: string = '';
  for (let i = 0; i < s.length; i += 64) {
    body += s.substring(i, Math.min(i + 64, s.length)) + '\n';
  }
  return '-----BEGIN PUBLIC KEY-----\n' + body + '-----END PUBLIC KEY-----\n';
}

function modPow(base: bigint, exp: bigint, mod: bigint): bigint {
  let r: bigint = 1n;
  let b: bigint = base % mod;
  let e: bigint = exp;
  while (e > 0n) {
    if ((e & 1n) === 1n) {
      r = (r * b) % mod;
    }
    b = (b * b) % mod;
    e = e >> 1n;
  }
  return r;
}

async function sha512(data: Uint8Array): Promise<Uint8Array> {
  const md = cryptoFramework.createMd('SHA512');
  await md.update({ data: data });
  const out = await md.digest();
  return out.data as Uint8Array;
}

/** MGF1(SHA512) */
async function mgf1(seed: Uint8Array, len: number): Promise<Uint8Array> {
  const out: Uint8Array = new Uint8Array(len);
  let off: number = 0;
  let counter: number = 0;
  while (off < len) {
    const cat: Uint8Array = new Uint8Array(seed.length + 4);
    cat.set(seed, 0);
    cat[seed.length] = (counter >> 24) & 0xFF;
    cat[seed.length + 1] = (counter >> 16) & 0xFF;
    cat[seed.length + 2] = (counter >> 8) & 0xFF;
    cat[seed.length + 3] = counter & 0xFF;
    const h: Uint8Array = await sha512(cat);
    const take: number = Math.min(h.length, len - off);
    out.set(h.slice(0, take), off);
    off += take;
    counter++;
  }
  return out;
}

/** RSASSA-PSS 签名：SHA512 + MGF1-SHA512 + salt 64 */
async function pssSign(key: RsaKey, msg: string): Promise<Uint8Array> {
  const emLen: number = 384;      // 3072 位 -> 384 字节
  const hLen: number = 64;
  const sLen: number = 64;
  const enc = new util.TextEncoder();
  const mHash: Uint8Array = await sha512(enc.encodeInto(msg));
  // salt：用时间戳派生，PSS 允许确定性盐，避免额外依赖随机源
  const seedStr: string = String(Date.now()) + ':' + String(Math.floor(Math.random() * 1000000)) + msg;
  const saltFull: Uint8Array = await sha512(enc.encodeInto(seedStr));
  const salt: Uint8Array = saltFull.slice(0, sLen);
  const mPrime: Uint8Array = joinBytes([new Uint8Array(8), mHash, salt]);
  const h: Uint8Array = await sha512(mPrime);
  const dbLen: number = emLen - hLen - 1;
  const db: Uint8Array = new Uint8Array(dbLen);
  const psLen: number = dbLen - sLen - 1;
  for (let i = 0; i < psLen; i++) {
    db[i] = 0;
  }
  db[psLen] = 0x01;
  db.set(salt, psLen + 1);
  const mask: Uint8Array = await mgf1(h, dbLen);
  const masked: Uint8Array = new Uint8Array(dbLen);
  for (let i = 0; i < dbLen; i++) {
    masked[i] = db[i] ^ mask[i];
  }
  // 3072 位模数，emBits = 3071 -> 首字节最高位清零
  masked[0] = masked[0] & 0x7F;
  const em: Uint8Array = joinBytes([masked, h, new Uint8Array([0xBC])]);
  const m: bigint = derToBig(em, 0, em.length);
  const s: bigint = modPow(m, key.d, key.n);
  const sig: Uint8Array = new Uint8Array(emLen);
  let v: bigint = s;
  for (let i = emLen - 1; i >= 0; i--) {
    sig[i] = Number(v & 0xFFn);
    v = v >> 8n;
  }
  return sig;
}

// ---------------- 会话 ----------------

export class LocalHdc {
  private static key: RsaKey | null = null;
  static port: number = 0;
  private static tcp: socket.TCPSocket | null = null;
  private static rx: Uint8Array = new Uint8Array(0);
  private static rxLen: number = 0;
  private static alive: boolean = false;
  /** [SP-LH-AUTH] 是否已通过 hdcd 鉴权；只有 authed=true 的 socket 才允许发 shell 命令 */
  private static authed: boolean = false;
  private static chn: number = 0;
  private static lock: Promise<void> = Promise.resolve();
  static lastError: string = '';
  static phase: string = '';
  /** 用户手填的 hdcd 端口；0 = 自动探测 */
  static manualPort: number = 0;
  /** 已确认不是 hdcd 的端口，本轮连接内跳过 */
  private static skipPorts: number[] = [];
  /** 单飞：同一时刻只允许一次握手，避免两条请求同时建连把 rx 冲掉 */
  private static connecting: Promise<boolean> | null = null;
  /** 中止序号：每次 abort() 递增，让在途 discover/auth/rawExec 立即退出 */
  private static abortSeq: number = 0;
  /** 由 HeadlessWorker 置 true：worker 进程始终从 hdc-shared.json 读主模块密钥与端口，禁止用空 prefs 反写 */
  static workerMode: boolean = false;

  private static async getPrefs(ctx: common.Context): Promise<preferences.Preferences> {
    return await preferences.getPreferences(ctx, PREFS);
  }

  /** [SP-FIX-SHARED-HDC] entry 与 entry_test 的 preferences 按模块隔离，把密钥与端口同步到 base 级共享文件 */
  private static sharedAuthPaths(ctx: common.Context): string[] {
    const out: string[] = [];
    try {
      const baseDir: string = ctx.getApplicationContext().filesDir;
      if (baseDir && baseDir.length > 0) {
        out.push(baseDir + '/' + SHARED_AUTH_FILE);
      }
    } catch (e) {
    }
    const fallback: string = '/data/app/el2/100/base/com.starpivot.xs/files/' + SHARED_AUTH_FILE;
    if (out.indexOf(fallback) < 0) {
      out.push(fallback);
    }
    return out;
  }

  private static readSharedAuth(ctx: common.Context): HdcSharedAuth | null {
    const paths: string[] = LocalHdc.sharedAuthPaths(ctx);
    for (let i = 0; i < paths.length; i++) {
      try {
        const txt: string = fs.readTextSync(paths[i]);
        if (txt.length > 0) {
          return JSON.parse(txt) as HdcSharedAuth;
        }
      } catch (e) {
      }
    }
    return null;
  }

  private static writeSharedAuth(ctx: common.Context, keyDer: string, pubDer: string,
                                  port: number, manualPort: number): void {
    const data: HdcSharedAuth = {
      keyDer: keyDer,
      pubDer: pubDer,
      port: port,
      manualPort: manualPort
    };
    const json: string = JSON.stringify(data);
    const paths: string[] = LocalHdc.sharedAuthPaths(ctx);
    for (let i = 0; i < paths.length; i++) {
      try {
        const f = fs.openSync(paths[i], fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        fs.writeSync(f.fd, json);
        fs.closeSync(f);
        return;
      } catch (e) {
      }
    }
  }

  /** 载入（或首次生成）本机密钥，RSA-3072 */
  static async ensureKey(ctx: common.Context): Promise<boolean> {
    if (LocalHdc.key !== null) {
      return true;
    }
    try {
      const store: preferences.Preferences = await LocalHdc.getPrefs(ctx);
      LocalHdc.manualPort = store.getSync(K_MANUAL, 0) as number;
      const isWorker: boolean = LocalHdc.workerMode ||
        (ctx.filesDir !== undefined && ctx.filesDir.indexOf('entry_test') >= 0);
      const shared: HdcSharedAuth | null = LocalHdc.readSharedAuth(ctx);
      if (isWorker && shared !== null && shared.keyDer && shared.pubDer &&
        shared.keyDer.length > 100 && shared.pubDer.length > 100) {
        const b64 = new util.Base64Helper();
        const der: Uint8Array = b64.decodeSync(shared.keyDer);
        const key: RsaKey = parseRsaPrivate(der);
        key.pem = bigToPem(b64.decodeSync(shared.pubDer));
        LocalHdc.key = key;
        LocalHdc.port = typeof shared.port === 'number' ? shared.port : 0;
        if (typeof shared.manualPort === 'number' && shared.manualPort > 0) {
          LocalHdc.manualPort = shared.manualPort;
        }
        return true;
      }
      const saved: string = store.getSync(K_KEY, '') as string;
      const savedPub: string = store.getSync(K_PUB, '') as string;
      if (saved.length > 100 && savedPub.length > 100) {
        const b64 = new util.Base64Helper();
        const der: Uint8Array = b64.decodeSync(saved);
        const key: RsaKey = parseRsaPrivate(der);
        key.pem = bigToPem(b64.decodeSync(savedPub));
        LocalHdc.key = key;
        LocalHdc.port = store.getSync(K_PORT, 0) as number;
        if (!isWorker && (shared === null || shared.keyDer !== saved || shared.port !== LocalHdc.port)) {
          LocalHdc.writeSharedAuth(ctx, saved, savedPub, LocalHdc.port, LocalHdc.manualPort);
        }
        return true;
      }
      if (shared !== null && shared.keyDer && shared.pubDer &&
        shared.keyDer.length > 100 && shared.pubDer.length > 100) {
        const b64 = new util.Base64Helper();
        const der: Uint8Array = b64.decodeSync(shared.keyDer);
        const key: RsaKey = parseRsaPrivate(der);
        key.pem = bigToPem(b64.decodeSync(shared.pubDer));
        LocalHdc.key = key;
        LocalHdc.port = typeof shared.port === 'number' ? shared.port : 0;
        if (typeof shared.manualPort === 'number' && shared.manualPort > 0) {
          LocalHdc.manualPort = shared.manualPort;
        }
        await store.put(K_KEY, shared.keyDer);
        await store.put(K_PUB, shared.pubDer);
        if (LocalHdc.port > 0) {
          await store.put(K_PORT, LocalHdc.port);
        }
        if (LocalHdc.manualPort > 0) {
          await store.put(K_MANUAL, LocalHdc.manualPort);
        }
        await store.flush();
        return true;
      }
      const gen = cryptoFramework.createAsyKeyGenerator('RSA3072');
      const kp: cryptoFramework.KeyPair = await gen.generateKeyPair();
      const prv = kp.priKey.getEncodedDer('PKCS8');
      const pub = kp.pubKey.getEncodedDer('X509');
      const derBytes: Uint8Array = prv.data as Uint8Array;
      const key: RsaKey = parseRsaPrivate(derBytes);
      key.pem = bigToPem(pub.data as Uint8Array);
      LocalHdc.key = key;
      const b64 = new util.Base64Helper();
      const prvStr: string = b64.encodeToStringSync(derBytes);
      const pubStr: string = b64.encodeToStringSync(pub.data as Uint8Array);
      await store.put(K_KEY, prvStr);
      await store.put(K_PUB, pubStr);
      await store.flush();
      LocalHdc.writeSharedAuth(ctx, prvStr, pubStr, LocalHdc.port, LocalHdc.manualPort);
      return true;
    } catch (e) {
      const err = e as BusinessError;
      LocalHdc.lastError = '密钥初始化失败：' + err.message;
      return false;
    }
  }

  static async publicKeyPem(ctx: common.Context): Promise<string> {
    const ok: boolean = await LocalHdc.ensureKey(ctx);
    if (!ok || LocalHdc.key === null) {
      return '';
    }
    return LocalHdc.key.pem;
  }

  /** 从 /proc/net/tcp(6) 里找 uid 2000 的监听端口 */
  private static guessFromProc(): number[] {
    const ports: number[] = [];
    const files: string[] = ['/proc/net/tcp', '/proc/net/tcp6'];
    for (let f = 0; f < files.length; f++) {
      try {
        const txt: string = fs.readTextSync(files[f]);
        const lines: string[] = txt.split('\n');
        for (let i = 1; i < lines.length; i++) {
          const parts: string[] = lines[i].trim().split(/\s+/);
          if (parts.length < 8) {
            continue;
          }
          const local: string = parts[1];
          const state: string = parts[3];
          const uid: string = parts[7];
          if (state !== '0A' || uid !== '2000') {
            continue;
          }
          const hexPort: string = local.substring(local.lastIndexOf(':') + 1);
          const p: number = parseInt(hexPort, 16);
          if (p > 0 && p < 65536 && ports.indexOf(p) < 0) {
            ports.push(p);
          }
        }
      } catch (e) {
        lu('读取 ' + files[f] + ' 失败: ' + (e as BusinessError).message);
      }
    }
    lu('proc 候选端口: ' + ports.join(','));
    return ports;
  }

  /**
   * 建一个到 127.0.0.1:port 的 TCP socket；失败返回 null（任何异常都不外抛）。
   *
   * 为什么不能只依赖 `connect({timeout})`：
   * 部分 HarmonyOS 版本上，这个 timeout 对 loopback 目标并不生效 —— 对端既不
   * 回 RST 也不回 SYN-ACK 时，connect 的 Promise 会一直挂着。扫描器是 200 路
   * 并发 + Promise.all，只要有一个挂住，整轮永远不会结算，界面就表现为
   * 「扫端口卡死、进度停在某一段不动」。
   *
   * 所以这里自己做一次竞速：不管底层 connect 什么状态，到点就放弃并尽力关掉
   * socket。宁可把一个真端口当失败，也不能让整个扫描停摆。
   */
  private static async makeSocket(port: number, timeout: number): Promise<socket.TCPSocket | null> {
    let tcp: socket.TCPSocket | null = null;
    try {
      tcp = socket.constructTCPSocketInstance();
    } catch (e) {
      lu('construct socket 失败: ' + (e as BusinessError).message);
      return null;
    }
    const sock: socket.TCPSocket = tcp;
    const connectTask: Promise<boolean> = sock.connect({
      address: { address: '127.0.0.1', port: port, family: 1 },
      timeout: timeout
    }).then(() => {
      return true;
    }).catch(() => {
      return false;
    });
    const timeoutTask: Promise<boolean> = new Promise<boolean>((resolve: (v: boolean) => void) => {
      setTimeout(() => {
        resolve(false);
      }, timeout);
    });
    let ok: boolean = false;
    try {
      ok = await Promise.race<boolean>([connectTask, timeoutTask]);
    } catch (e) {
      ok = false;
    }
    if (!ok) {
      // 底层 connect 可能还在后台跑，close 尽力而为；关不掉也不会污染后续扫描
      try {
        // [DSH-FIX-P06] close() 返回 Promise，加 .catch 避免未捕获 rejection
        sock.close().catch(() => {});
      } catch (e2) {
      }
      return null;
    }
    // 注意：connect 之后才挂回调，否则回调会被 connect 覆盖，收到的帧全部丢失
    try {
      sock.on('message', (info: socket.SocketMessageInfo) => {
        try {
          LocalHdc.appendRx(new Uint8Array(info.message));
        } catch (e) {
        }
      });
      sock.on('close', () => {
        LocalHdc.alive = false;
      });
      sock.on('error', (e: BusinessError) => {
        LocalHdc.alive = false;
        lu('socket error: ' + e.message);
      });
    } catch (e) {
      lu('挂回调失败: ' + (e as BusinessError).message);
    }
    return sock;
  }

  /** 把一条候选连接装进会话，并发 hello 验证；只有真 hdcd 才算命中 */
  private static async adoptAndProbe(sock: socket.TCPSocket, port: number): Promise<boolean> {
    LocalHdc.port = port;
    LocalHdc.tcp = sock;
    LocalHdc.resetRx();
    LocalHdc.alive = true;
    LocalHdc.chn = 0;
    const target: string = '127.0.0.1:' + String(port);
    lu('已连上 ' + target + '，探测 hello');
    let ok: boolean = false;
    try {
      ok = await LocalHdc.probeHello(target);
    } catch (e) {
      const err = e as BusinessError;
      const m: string = err !== null && err.message !== undefined ? err.message : String(e);
      lu('hello 阶段异常: ' + m);
      ok = false;
    }
    if (!ok) {
      lu('端口 ' + String(port) + ' 不是 hdcd，跳过');
      LocalHdc.skipPorts.push(port);
      LocalHdc.close();
    }
    return ok;
  }

  /** 找 hdcd 端口：已知端口 -> 缓存端口 -> /proc -> 扫临时端口段；每条命中都先 hello 验证 */
  static async discover(ctx: common.Context, fast: boolean): Promise<socket.TCPSocket | null> {
    const mySeq: number = LocalHdc.abortSeq;
    const cand: number[] = [];
    if (LocalHdc.manualPort > 0) {
      cand.push(LocalHdc.manualPort);
    }
    for (let i = 0; i < KNOWN_PORTS.length; i++) {
      cand.push(KNOWN_PORTS[i]);
    }
    if (LocalHdc.port > 0 && cand.indexOf(LocalHdc.port) < 0) {
      cand.push(LocalHdc.port);
    }
    const procPorts: number[] = LocalHdc.guessFromProc();
    for (let i = 0; i < procPorts.length; i++) {
      if (cand.indexOf(procPorts[i]) < 0) {
        cand.push(procPorts[i]);
      }
    }
    LocalHdc.phase = '尝试候选端口 ' + String(cand.length) + ' 个';
    for (let i = 0; i < cand.length; i++) {
      if (mySeq !== LocalHdc.abortSeq) {
        LocalHdc.phase = '连接已中止';
        return null;
      }
      if (LocalHdc.skipPorts.indexOf(cand[i]) >= 0) {
        continue;
      }
      const sock: socket.TCPSocket | null = await LocalHdc.makeSocket(cand[i], 1500);
      if (mySeq !== LocalHdc.abortSeq) {
        if (sock !== null) {
          // [DSH-FIX-P06] close() 返回 Promise，加 .catch 避免未捕获 rejection
          try { sock.close().catch(() => {}); } catch (e) {}
        }
        LocalHdc.phase = '连接已中止';
        return null;
      }
      if (sock !== null) {
        if (await LocalHdc.adoptAndProbe(sock, cand[i])) {
          await LocalHdc.savePort(ctx, cand[i]);
          return LocalHdc.tcp;
        }
      }
    }
    if (fast) {
      LocalHdc.phase = '候选端口均不可用';
      return null;
    }
    // 扫端口。hdcd 是 bind(0) 拿端口的，落在内核临时端口段，
    // 但 ip_local_port_range 是可以被改的（也见过从 1024 起、或到 65535 的机器），
    // 所以分三段扫：默认临时段优先，其次高端，最后低端兜底。
    //
    // 所有段受同一个 deadline 约束：到点就停，宁可报「没扫到，请手填端口」，
    // 也不让用户对着不动的进度条干等。单连接的挂起问题由 makeSocket 的竞速兜住，
    // 所以这里可以放心用高并发（192 路）。
    const DEADLINE_MS: number = 25000;
    const STEP: number = 192;
    const SOCK_TIMEOUT: number = 200;
    const t0: number = Date.now();
    const ranges: number[][] = [
      [32768, 61000],
      [61000, 65536],
      [1024, 32768]
    ];
    for (let ri = 0; ri < ranges.length; ri++) {
      const LO: number = ranges[ri][0];
      const HI: number = ranges[ri][1];
      for (let base = LO; base < HI; base += STEP) {
        if (mySeq !== LocalHdc.abortSeq) {
          LocalHdc.phase = '连接已中止';
          return null;
        }
        if (Date.now() - t0 > DEADLINE_MS) {
          LocalHdc.phase = '扫描超时 ' + String(Math.round(DEADLINE_MS / 1000)) +
            ' 秒未找到，可在右上角「设置」手动填端口';
          return null;
        }
        LocalHdc.phase = '扫描 ' + String(base) + '-' + String(Math.min(base + STEP, HI)) +
          ' · ' + String(Math.round((Date.now() - t0) / 1000)) + 's';
        const tasks: Promise<socket.TCPSocket | null>[] = [];
        for (let k = 0; k < STEP; k++) {
          const p: number = base + k;
          if (p >= HI) {
            break;
          }
          tasks.push(LocalHdc.makeSocket(p, SOCK_TIMEOUT));
        }
        const hits: socket.TCPSocket[] = [];
        const hitPorts: number[] = [];
        try {
          const all: (socket.TCPSocket | null)[] = await Promise.all(tasks);
          for (let i = 0; i < all.length; i++) {
            const candP: number = base + i;
            if (all[i] === null) {
              continue;
            }
            if (mySeq !== LocalHdc.abortSeq || LocalHdc.skipPorts.indexOf(candP) >= 0) {
              try {
                // [DSH-FIX-P06] close() 返回 Promise，加 .catch 避免未捕获 rejection
                (all[i] as socket.TCPSocket).close().catch(() => {});
              } catch (e) {
              }
              continue;
            }
            hits.push(all[i] as socket.TCPSocket);
            hitPorts.push(candP);
          }
        } catch (e) {
        }
        // [DSH-FIX-P05] 统一关闭未被采用的候选 socket，避免多端口命中或 abort 时泄漏
        const closeRest = (fromIdx: number): void => {
          for (let m = fromIdx; m < hits.length; m++) {
            try {
              hits[m].close().catch(() => {});
            } catch (e) {
            }
          }
        };
        if (mySeq !== LocalHdc.abortSeq) {
          closeRest(0);
          LocalHdc.phase = '连接已中止';
          return null;
        }
        // 本段内逐个验证：本机其它服务也会接受 connect，只有 hello 通过才是 hdcd
        for (let j = 0; j < hits.length; j++) {
          if (mySeq !== LocalHdc.abortSeq) {
            closeRest(j);
            LocalHdc.phase = '连接已中止';
            return null;
          }
          const ok: boolean = await LocalHdc.adoptAndProbe(hits[j], hitPorts[j]);
          if (ok) {
            closeRest(j + 1);
            await LocalHdc.savePort(ctx, hitPorts[j]);
            return LocalHdc.tcp;
          }
        }
      }
    }
    LocalHdc.phase = '扫描完毕，未找到监听端口';
    return null;
  }

  private static async savePort(ctx: common.Context, p: number): Promise<void> {
    try {
      LocalHdc.phase = '端口 ' + String(p);
      const store: preferences.Preferences = await LocalHdc.getPrefs(ctx);
      await store.put(K_PORT, p);
      await store.flush();
      const keyStr: string = store.getSync(K_KEY, '') as string;
      const pubStr: string = store.getSync(K_PUB, '') as string;
      if (keyStr.length > 100 && pubStr.length > 100) {
        LocalHdc.writeSharedAuth(ctx, keyStr, pubStr, p, LocalHdc.manualPort);
      }
    } catch (e) {
    }
  }

  private static async send(bytes: Uint8Array): Promise<void> {
    if (LocalHdc.tcp === null) {
      throw new Error('socket 未连接');
    }
    const buf: ArrayBuffer = new ArrayBuffer(bytes.length);
    const view: Uint8Array = new Uint8Array(buf);
    view.set(bytes);
    await LocalHdc.tcp.send({ data: buf });
    lu('已发送 ' + String(bytes.length) + ' 字节');
  }

  /** 追加入缓冲：容量翻倍扩容，避免每块都整段拷贝 */
  private static appendRx(chunk: Uint8Array): void {
    if (LocalHdc.rxLen + chunk.length > LocalHdc.rx.length) {
      let cap: number = LocalHdc.rx.length > 0 ? LocalHdc.rx.length : 4096;
      while (cap < LocalHdc.rxLen + chunk.length) {
        cap = cap * 2;
      }
      const grown: Uint8Array = new Uint8Array(cap);
      if (LocalHdc.rxLen > 0) {
        grown.set(LocalHdc.rx.subarray(0, LocalHdc.rxLen), 0);
      }
      LocalHdc.rx = grown;
    }
    LocalHdc.rx.set(chunk, LocalHdc.rxLen);
    LocalHdc.rxLen += chunk.length;
  }

  private static resetRx(): void {
    LocalHdc.rx = new Uint8Array(0);
    LocalHdc.rxLen = 0;
  }

  /** 读一帧，超时返回 null */
  private static async readFrame(timeoutMs: number): Promise<TcpReply | null> {
    const end: number = Date.now() + timeoutMs;
    while (true) {
      if (LocalHdc.rxLen >= 11) {
        if (LocalHdc.rx[0] !== 0x48 || LocalHdc.rx[1] !== 0x57) {
          lu('帧头魔数异常，重置连接');
          LocalHdc.close();
          return null;
        }
        // PayloadHead: headSize(uint16 BE @ 5..6), dataSize(uint32 BE @ 7..10)
        const protoLen: number = (LocalHdc.rx[5] << 8) + LocalHdc.rx[6];
        const payLen: number = ((LocalHdc.rx[7] << 24) >>> 0) + (LocalHdc.rx[8] << 16) +
          (LocalHdc.rx[9] << 8) + LocalHdc.rx[10];
        if (protoLen > 65535 || payLen > 16 * 1024 * 1024) {
          lu('帧长度异常 proto=' + String(protoLen) + ' pay=' + String(payLen));
          LocalHdc.close();
          return null;
        }
        const total: number = 11 + protoLen + payLen;
        if (LocalHdc.rxLen >= total) {
          const frame: Uint8Array = LocalHdc.rx.subarray(0, total).slice(0);
          // 消费掉这一帧：剩余内容前移
          const rest: number = LocalHdc.rxLen - total;
          if (rest > 0) {
            LocalHdc.rx.copyWithin(0, total, LocalHdc.rxLen);
          }
          LocalHdc.rxLen = rest;
          const protoFields: PbField[] = protoLen > 0 ? parsePb(frame, 11, 11 + protoLen) : [];
          const frameChn: number = fieldNum(protoFields, 1);
          const frameCmd: number = fieldNum(protoFields, 2);
          const fields: PbField[] = parsePb(frame, 11 + protoLen, total);
          const dec = new util.TextDecoder();
          let raw: string = '';
          try {
            raw = dec.decodeToString(frame.slice(11 + protoLen, total));
          } catch (e) {
            raw = '';
          }
          const rep: TcpReply = {
            fields: fields,
            raw: raw,
            bin: frame.slice(11 + protoLen, total),
            chn: frameChn,
            cmd: frameCmd
          };
          return rep;
        }
      }
      if (!LocalHdc.alive) {
        return null;
      }
      if (Date.now() > end) {
        return null;
      }
      await sleep(6);
    }
  }

  /** 建立连接 + 握手鉴权（socket 由 discover 命中时直接复用） */
  /** 串行锁：取锁后必须 release */
  private static async acquireLock(): Promise<() => void> {
    const prev: Promise<void> = LocalHdc.lock;
    let release: () => void = () => {
    };
    LocalHdc.lock = new Promise<void>((resolve: () => void) => {
      release = () => {
        resolve();
      };
    });
    await prev;
    return release;
  }

  /** 已存活就直接复用；否则全局单飞建连，绝不再并发握手 */
  static async connect(ctx: common.Context, fast: boolean): Promise<boolean> {
    if (LocalHdc.isAlive()) {
      return true;
    }
    if (LocalHdc.connecting !== null) {
      return await LocalHdc.connecting;
    }
    const p: Promise<boolean> = LocalHdc.connectOnce(ctx, fast);
    LocalHdc.connecting = p;
    let ok: boolean = false;
    try {
      ok = await p;
    } finally {
      LocalHdc.connecting = null;
    }
    return ok;
  }

  /** 建连一定要在全局锁里做：任何在途 exec 都不该被换 socket */
  static async connectLocked(ctx: common.Context, fast: boolean): Promise<boolean> {
    const release: () => void = await LocalHdc.acquireLock();
    try {
      return await LocalHdc.connect(ctx, fast);
    } finally {
      release();
    }
  }

  private static async connectOnce(ctx: common.Context, fast: boolean): Promise<boolean> {
    LocalHdc.lastError = '';
    LocalHdc.phase = '准备密钥';
    try {
      return await LocalHdc.connectInner(ctx, fast);
    } catch (e) {
      const err = e as BusinessError;
      const msg: string = err !== null && err.message !== undefined && err.message.length > 0
        ? err.message : String(e);
      LocalHdc.lastError = '连接异常：' + msg;
      lu('connect 抛出异常: ' + msg);
      if (err !== null && err.stack !== undefined) {
        lu('stack: ' + err.stack.split('\n').slice(0, 4).join(' | '));
      }
      LocalHdc.close();
      return false;
    }
  }

  private static async connectInner(ctx: common.Context, fast: boolean): Promise<boolean> {
    const keyOk: boolean = await LocalHdc.ensureKey(ctx);
    if (!keyOk || LocalHdc.key === null) {
      return false;
    }
    lu('密钥就绪, pem 长度 ' + String(LocalHdc.key.pem.length));
    LocalHdc.phase = '查找端口';
    // discover 内部已对每条命中做完 hello 验证，返回的连接一定是真 hdcd
    const sock: socket.TCPSocket | null = await LocalHdc.discover(ctx, fast);
    if (sock === null) {
      LocalHdc.lastError = LocalHdc.phase;
      lu('未找到端口: ' + LocalHdc.phase);
      LocalHdc.skipPorts = [];
      return false;
    }
    if (LocalHdc.tcp === null) {
      LocalHdc.tcp = sock;
      LocalHdc.alive = true;
    }
    lu('端口 ' + String(LocalHdc.port) + ' 已通过 hello 验证，开始鉴权');
    // [SP-LH-AUTH] 鉴权失败/超时必须释放 socket 并清掉 alive；
    // 旧实现直接 return false，adoptAndProbe 留下的 alive=true 会让下一次 exec
    // 误判「已连接」，在未鉴权的 socket 上发命令并静默超时（issue #7）。
    let ok: boolean = false;
    try {
      ok = await LocalHdc.authFlow();
    } catch (e) {
      LocalHdc.close();
      throw new Error((e as Error).message);
    }
    if (!ok) {
      LocalHdc.close();
      return false;
    }
    LocalHdc.authed = true;
    return true;
  }

  /** hello 探测：发 hello 帧并等第一帧；能收到 hdcd 的握手横幅才算这个端口上是 hdcd */
  private static async probeHello(target: string): Promise<boolean> {
    LocalHdc.phase = '发送 hello';
    const helloFrame: Uint8Array = buildFrame(1, stateMsg(0, HELLO_AUTH, target), 0);
    await LocalHdc.send(helloFrame);
    const hello: TcpReply | null = await LocalHdc.readFrame(2000);
    if (hello === null) {
      return false;
    }
    if (hello.fields.length === 0) {
      return false;
    }
    const st: number = fieldNum(hello.fields, 2);
    const banner: string = hello.raw;
    lu('hello 回复: state=' + String(st) + ' len=' + String(banner.length)
      + ' head=' + banner.substring(0, 60).split('\n').join(' '));
    // hdcd 的 hello 回复里必带版本横幅（Ver: x.x.x）或 authtype/supportfeatures；
    // 注意 state 不是 3——真实设备这里返回 0，不能按 state 判断。
    if (banner.indexOf('Ver:') >= 0 || banner.indexOf('authtype') >= 0
      || banner.indexOf('supportfeatures') >= 0) {
      return true;
    }
    // 兜底：老固件可能只回一个 state 帧、横幅字段被裁掉
    return st >= 1 && st <= 4;
  }

  private static async authFlow(): Promise<boolean> {
    const mySeq: number = LocalHdc.abortSeq;
    // 鉴权请求
    LocalHdc.phase = '等待设备授权';
    let step: string = 'read-pem';
    try {
      const pem: string = LocalHdc.key === null ? '' : LocalHdc.key.pem;
      lu('pem 再次读取长度 ' + String(pem.length));
      step = 'build-text';
      const authText: string = HOST_TAG + '\x0c' + pem;
      lu('auth 文本长度 ' + String(authText.length));
      step = 'build-payload';
      const authPayload: Uint8Array = stateMsg(3, authText, '');
      lu('auth payload 长度 ' + String(authPayload.length));
      step = 'build-frame';
      const authFrame: Uint8Array = buildFrame(1, authPayload, 0);
      lu('auth 帧长度 ' + String(authFrame.length));
      step = 'send';
      await LocalHdc.send(authFrame);
      lu('已发鉴权请求');
    } catch (e) {
      const err = e as BusinessError;
      lu('鉴权请求阶段 [' + step + '] 异常: ' + (err !== null && err.message !== undefined ? err.message : String(e)));
      throw new Error(step);
    }
    let nonce: string = '';
    let sawUnauth: boolean = false;
    let sawState3: boolean = false;
    const endA: number = Date.now() + 40000;
    while (Date.now() < endA) {
      if (mySeq !== LocalHdc.abortSeq) {
        return false;
      }
      const rep: TcpReply | null = await LocalHdc.readFrame(6000);
      if (mySeq !== LocalHdc.abortSeq) {
        return false;
      }
      if (rep === null) {
        if (LocalHdc.alive) {
          continue;      // 只是等弹窗，连接还在
        }
        lu('等待 nonce 时连接断开');
        break;
      }
      const st: number = fieldNum(rep.fields, 2);
      const txt: string = fieldStr(rep.fields, 5);
      lu('auth 回复 state=' + String(st) + ' text=' + txt.substring(0, 80).split('\n').join(' '));
      if (st === 2 && txt.length > 0) {
        nonce = txt;
        break;
      }
      // [SP-LH-AUTH] state=3 是 hdcd 的首个握手/等待用户确认阶段：不当作失败，
      // 继续等待用户点「始终允许」后设备回 state=2 nonce；超时后由 connectInner 统一 close。
      if (st === 3 && !sawState3) {
        sawState3 = true;
        LocalHdc.phase = '等待设备授权（如设备弹窗请点「始终允许」）';
        lu('收到 state=3，等待设备授权/下一握手帧');
      }
      if (txt.indexOf('unauthor') >= 0 || txt.indexOf('E000002') >= 0) {
        sawUnauth = true;
        LocalHdc.lastError = '等待设备授权：请在平板的授权弹窗上点「始终允许」';
        continue;
      }
      if (st === 4) {
        LocalHdc.lastError = txt.length > 0 ? txt : '设备未授权';
        return false;
      }
    }
    if (nonce.length === 0) {
      LocalHdc.lastError = (sawUnauth || sawState3)
        ? '等待设备授权超时：请在设备弹窗/通知上点「始终允许」后重试'
        : '未拿到 nonce：设备未返回鉴权挑战';
      return false;
    }
    lu('拿到 nonce: ' + nonce);
    LocalHdc.phase = '签名中';
    const sigKey: RsaKey | null = LocalHdc.key;
    if (sigKey === null) {
      LocalHdc.lastError = '密钥丢失';
      return false;
    }
    const sig: Uint8Array = await pssSign(sigKey, nonce);
    lu('签名完成长度 ' + String(sig.length));
    const b64 = new util.Base64Helper();
    await LocalHdc.send(buildFrame(1, stateMsg(2, b64.encodeToStringSync(sig), ''), 0));
    LocalHdc.phase = '等待鉴权结果';
    const endB: number = Date.now() + 12000;
    while (Date.now() < endB) {
      if (mySeq !== LocalHdc.abortSeq) {
        return false;
      }
      const rep: TcpReply | null = await LocalHdc.readFrame(6000);
      if (mySeq !== LocalHdc.abortSeq) {
        return false;
      }
      if (rep === null) {
        break;
      }
      const txt: string = fieldStr(rep.fields, 5);
      lu('after-sign state=' + String(fieldNum(rep.fields, 2)) + ' text=' + txt.substring(0, 80));
      if (txt.indexOf('SUCCESS') >= 0) {
        LocalHdc.phase = '已连接';
        lu('鉴权成功');
        // 握手阶段的残留帧（hello 横幅、devname 之类）不能漏进第一条命令的输出
        LocalHdc.resetRx();
        LocalHdc.chn = 0;
        return true;
      }
      if (txt.indexOf('Auth failed') >= 0 || txt.indexOf('unauth') >= 0) {
        LocalHdc.lastError = '签名被拒：' + txt;
        return false;
      }
    }
    LocalHdc.lastError = '鉴权无响应';
    return false;
  }

  /** 强制丢掉当前会话，下一次 connect 一定重新建连 + 握手（重连按钮用） */
  static async reconnect(ctx: common.Context, fast: boolean): Promise<boolean> {
    LocalHdc.close();
    LocalHdc.skipPorts = [];
    LocalHdc.lastError = '';
    LocalHdc.phase = '重新连接';
    return await LocalHdc.connectLocked(ctx, fast);
  }

  /**
   * 轮换本机 hdc 密钥：hdcd 会把这台“主机”当成新设备，重新弹「是否信任此设备」，
   * 用户点「始终允许」即拿到长期（无限期）调试授权。
   */
  static async resetKey(ctx: common.Context): Promise<void> {
    LocalHdc.close();
    LocalHdc.skipPorts = [];
    LocalHdc.key = null;
    LocalHdc.lastError = '';
    try {
      const store: preferences.Preferences = await LocalHdc.getPrefs(ctx);
      await store.delete(K_KEY);
      await store.delete(K_PUB);
      await store.flush();
      LocalHdc.writeSharedAuth(ctx, '', '', LocalHdc.port, LocalHdc.manualPort);
      lu('已清除本机 hdc 密钥，下次握手会重新申请授权');
    } catch (e) {
      lu('清除密钥失败: ' + (e as BusinessError).message);
    }
  }

  /** 手动指定 hdcd 端口；0 = 自动。返回是否发生变化 */
  static async setManualPort(ctx: common.Context, p: number): Promise<boolean> {
    const v: number = p > 0 && p < 65536 ? p : 0;
    const changed: boolean = v !== LocalHdc.manualPort;
    LocalHdc.manualPort = v;
    try {
      const store: preferences.Preferences = await LocalHdc.getPrefs(ctx);
      await store.put(K_MANUAL, v);
      await store.flush();
      const keyStr: string = store.getSync(K_KEY, '') as string;
      const pubStr: string = store.getSync(K_PUB, '') as string;
      if (keyStr.length > 100 && pubStr.length > 100) {
        LocalHdc.writeSharedAuth(ctx, keyStr, pubStr, LocalHdc.port, v);
      }
    } catch (e) {
    }
    if (changed) {
      LocalHdc.close();
      LocalHdc.skipPorts = [];
    }
    return changed;
  }
  static isAlive(): boolean {
    // [SP-LH-AUTH] 只有走完 hello + state3→state2→SUCCESS 的会话才算活着
    return LocalHdc.alive && LocalHdc.authed && LocalHdc.tcp !== null;
  }

  static close(): void {
    if (LocalHdc.tcp !== null) {
      try {
        // [DSH-FIX-P06] close() 返回 Promise，加 .catch 避免未捕获 rejection
        LocalHdc.tcp.close().catch(() => {});
      } catch (e) {
      }
    }
    LocalHdc.tcp = null;
    LocalHdc.alive = false;
    LocalHdc.authed = false;
    LocalHdc.resetRx();
  }

  /** [SP-FIX-ABORT] 网关超时时强制中断：递增中止序号 + 关连接 + 清掉单飞建连标记 + 清空接收缓冲。
   * 让在途 discover/auth/rawExec 立即退出，不再空等或阻塞串行锁。 */
  static abort(): void {
    LocalHdc.abortSeq++;
    LocalHdc.connecting = null;
    LocalHdc.close();
    LocalHdc.skipPorts = [];
  }

  /**
   * [SP-FIX-SEQ-UNIFY] 读取当前中止序号。
   * Gateway.reset() 与 resetIfIdle() 必须用同一个计数器做校验，
   * 否则两边的 seq 永远对不上，resetIfIdle 会每次都直接 return，
   * 僵死会话永远清不掉。调用方在发起请求时取这个值，超时 reset 时带回来。
   */
  static currentSeq(): number {
    return LocalHdc.abortSeq;
  }

  /**
   * [SP-FIX-HALFDEAD-V2] 半死判定阈值（毫秒）：按命令特征分档。
   *
   * 之前固定 8 秒会误杀合法静默长命令（bm install 65s、bm dump -a -l、hidumper --mem、
   * snapshot_display 在首帧前都可能静默十几秒）。误杀后 exec 会重跑命令，
   * 而 pushBase64 用 >> 追加，重跑就会写出重复数据。
   *
   * 这里列举已知长静默命令放宽到 25 秒，其余保持 8 秒。
   * 判据仍然是「frames === 0（从未收到业务帧）」，收到过帧的命令一律交给总超时。
   */
  private static halfDeadMs(cmd: string, hasEndMark: boolean): number {
    const c: string = cmd.toLowerCase();
    // [SP-FIX-HALFDEAD-V3] 极重命令：可能静默 60 秒以上才开始出帧（bm install 实测 65 秒）。
    // 这类命令绝不能按 8/25 秒判死——判死后 exec 会重跑，而 pushBase64 用 >> 追加，
    // 重跑就会写出重复数据。这里给到 70 秒，覆盖最长的合法静默。
    if (c.indexOf('bm install') >= 0 || c.indexOf('install bundle') >= 0 ||
      c.indexOf('bm uninstall') >= 0 || c.indexOf('uninstall bundle') >= 0 ||
      c.indexOf('bm clean') >= 0 || c.indexOf('bm dump') >= 0 ||
      c.indexOf('aa test') >= 0) {
      return 70000;
    }
    // 重命令：首帧前可能静默十几到二十几秒
    if (c.indexOf('hidumper') >= 0 || c.indexOf('snapshot_display') >= 0 ||
      c.indexOf('snapshot -') >= 0 || c.indexOf('aa start') >= 0 ||
      c.indexOf('uitest dump') >= 0 || c.indexOf('uitest screencap') >= 0 ||
      c.indexOf('tar ') >= 0 || c.indexOf('zip ') >= 0 || c.indexOf('unzip ') >= 0 ||
      c.indexOf('openssl') >= 0 || c.indexOf('base64 ') >= 0 ||
      c.indexOf('md5sum') >= 0 || c.indexOf('sha256sum') >= 0 ||
      c.indexOf('find ') >= 0 || c.indexOf('du ') >= 0) {
      return 25000;
    }
    // 滑动/长按类 uitest 操作，单次 12 秒左右
    if (c.indexOf('uitest uiinput swipe') >= 0 || c.indexOf('uitest uiinput drag') >= 0 ||
      c.indexOf('uitest uiinput longclick') >= 0) {
      return 20000;
    }
    // 其余：带 endMark 的确定性短命令从严，裸命令略宽
    return hasEndMark ? 8000 : 10000;
  }

  /**
   * [SP-FIX-RESET-SEQ] 带 seq 校验的空闲重置：只有"拿到锁且 abortSeq 没被推进过"才真正 abort。
   *
   * 解决"误杀新会话"：Gateway.reset() 可能在下一个请求已经拿到锁、正在跑新会话时被调用。
   * 旧实现无脑 abort，把别人刚建好的连接也关了，等于自己人打自己人。
   *
   * 判定逻辑：
   *   1. await acquireLock() —— 能拿到锁，说明此刻没有任何 exec 在跑（队列真的空了）；
   *   2. 拿到锁后比对 seq：若 abortSeq 已变，说明在我们等锁的这段时间里，
   *      已经有别的请求进来并推进了会话，本次重置作废（避免误杀）。
   * 两条都满足才 abort；任一不满足都原样返回，不动现场。
   */
  static async resetIfIdle(seq: number): Promise<void> {
    const release: () => void = await LocalHdc.acquireLock();
    try {
      if (LocalHdc.abortSeq !== seq) {
        // 等锁期间已有新请求推进了会话，本次重置目标已过时，放弃
        return;
      }
      LocalHdc.abortSeq++;
      LocalHdc.connecting = null;
      LocalHdc.close();
      LocalHdc.skipPorts = [];
    } finally {
      release();
    }
  }

  /** 在已鉴权连接上执行一条 shell 命令；必须带结束标记，收到该标记才返回 */
  static async rawExec(cmd: string, timeout: number, endMark: string, seq: number = -1): Promise<string> {
    if (endMark.length === 0) {
      throw new Error('rawExec 需要显式结束标记（由 exec 自动补齐）');
    }
    const mySeq: number = seq >= 0 ? seq : LocalHdc.abortSeq;
    LocalHdc.chn++;
    if (LocalHdc.chn > 1000000) {
      LocalHdc.chn = 1;
    }
    const chn: number = LocalHdc.chn;
    await LocalHdc.send(buildFrame(1001, encodeUtf8(cmd), chn));
    const parts: string[] = [];
    const end: number = Date.now() + timeout;
    // [SP-LH-MARK-ALL] 所有命令都有显式 endMark：空闲不再是「成功收尾」的理由。
    // 只有命中本通道的结束标记才返回成功；断连/总超时都按失败处理，绝不返回半截输出。
    let lastBizAt: number = Date.now();
    let frames: number = 0;
    let rawBytes: number = 0;
    let tail: string = '';
    let hitMark: boolean = false;
    let droppedFrames: number = 0;
    while (Date.now() < end) {
      if (mySeq !== LocalHdc.abortSeq) {
        throw new Error('hdcd 请求已中止');
      }
      const silentTop: number = Date.now() - lastBizAt;
      if (frames === 0 && silentTop >= LocalHdc.halfDeadMs(cmd, true)) {
        lu('命令静默 ' + String(silentTop) + 'ms 一帧未收，判会话半死，主动断开重连');
        LocalHdc.close();
        throw new Error('hdcd 会话无响应，已断开');
      }
      const rep: TcpReply | null = await LocalHdc.readFrame(150);
      if (mySeq !== LocalHdc.abortSeq) {
        throw new Error('hdcd 请求已中止');
      }
      if (rep === null) {
        if (!LocalHdc.alive) {
          // [SP-LH-NO-PARTIAL] 旧实现 frames>0 时 break 后会把半截输出当成功返回；
          // 现在一律抛「已断开」，由 exec() 统一处理重连/报错，绝不成功返回不完整输出。
          throw new Error(frames === 0 ? 'hdcd 连接已断开' : 'hdcd 连接已断开（输出不完整）');
        }
        continue;
      }
      if (rep.chn !== chn) {
        // [SP-LH-CHANNEL] 严格通道归属：只接受本条命令的 channel。
        // chn=0 是设备控制/心跳帧，旧实现放行 rep.chn==0 可能把控制文本拼进短命令输出（issue #5）；
        // 现在所有非本通道帧一律丢弃。
        droppedFrames++;
        continue;
      }
      if (rep.raw.length === 0) {
        continue;
      }
      if (rep.raw === '\x01' || rep.raw === '$') {
        continue;
      }
      // 真实业务帧到达：刷新最后业务帧时间戳（心跳/控制帧不刷新）
      lastBizAt = Date.now();
      const txt: string = frameText(rep);
      if (txt.length === 0) {
        continue;
      }
      frames++;
      rawBytes += rep.raw.length;
      parts.push(txt);
      const probe: string = tail + txt;
      if (probe.indexOf(endMark) >= 0) {
        hitMark = true;
        break;
      }
      tail = probe.length > 64 ? probe.substring(probe.length - 64) : probe;
    }
    if (!hitMark) {
      if (frames === 0) {
        lu('命令超时且 0 帧业务数据，判会话半死，主动断开');
        LocalHdc.close();
        throw new Error('hdcd 会话无响应（0 帧），已断开');
      }
      throw new Error('命令执行超时');
    }
    let out: string = parts.join('');
    const mu: number = out.indexOf(endMark);
    if (mu >= 0) {
      out = out.substring(0, mu);
    }
    const tail30: string = out.length > 30 ? out.substring(out.length - 30) : out;
    lu('exec 结束，输出 ' + String(out.length) + '/' + String(rawBytes) + ' 字节，帧 ' +
      String(frames) + '，丢弃异通道帧 ' + String(droppedFrames) +
      (hitMark ? '，命中结束标记' : '') + ' 尾部[' + tail30 + ']');
    return out;
  }

  /** 串行执行：内部保证同一时刻只有一个会话在用，断链自动重连一次 */
  static async exec(ctx: common.Context, cmd: string, timeout: number,
                    endMark: string = ''): Promise<string> {
    // [SP-LH-MARK-ALL] 所有走 LocalHdc 的命令都强制带结束标记，不再允许用空闲窗口
    // 把「已收到的半截输出」当成功返回（issue #5 的裸命令路径）。
    // Gateway.exec 已自行带了拆分写法的哨兵时（endMark 非空），沿用它的 mark/cmd；
    // Gateway.health 等直接调 LocalHdc.exec 的裸命令在这里自动补哨兵。
    let useCmd: string = cmd;
    let mark: string = endMark;
    if (mark.length === 0) {
      mark = '@@SPEND' + Math.floor(Math.random() * 1000000000) + '@@';
      useCmd = cmd + '\necho "@@SP""' + mark.substring(4) + '"';
    }
    const release: () => void = await LocalHdc.acquireLock();
    const mySeq: number = LocalHdc.abortSeq;
    try {
      if (!LocalHdc.isAlive()) {
        const ok: boolean = await LocalHdc.connect(ctx, true);
        if (!ok) {
          throw new Error(LocalHdc.lastError);
        }
      }
      try {
        return await LocalHdc.rawExec(useCmd, timeout, mark, mySeq);
      } catch (e) {
        if (mySeq !== LocalHdc.abortSeq) {
          throw new Error((e as Error).message);
        }
        const m: string = (e as Error).message;
        // [SP-FIX-HALFDEAD] 半死检测的补强：超时但会话仍标 alive 时，不再盲目保留现场。
        // 老逻辑是"消息含超时且 alive 就直接 rethrow"，等于把可能已被污染的会话留给下一条命令。
        // 现在：区分「真慢命令」和「会话已死」——只有确认会话死了才 close。
        //
        // 判据：
        //   1. rawExec 已判死并 close（错误消息含"已断开"）→ 直接走重连
        //   2. 错误消息含"命令执行超时"且我们从未收到过任何帧 → 会话很可能是尸体 → close
        //   3. 其余超时（长命令如 bm install 65s 正常跑满）→ 保留会话，只 rethrow，不 close
        if (m.indexOf('已断开') >= 0) {
          lu('会话已被 rawExec 判死，走重连');
          LocalHdc.close();
          const okR: boolean = await LocalHdc.connect(ctx, true);
          if (!okR) {
            throw new Error(LocalHdc.lastError);
          }
          return await LocalHdc.rawExec(useCmd, timeout, mark, mySeq);
        }
        if (m.indexOf('超时') >= 0 && LocalHdc.isAlive()) {
          // 会话还标记为活：不贸然 close（避免误杀长命令并在 pushBase64 的 >> 追加下写出重复数据）。
          // 真正的半死由 rawExec 的 8 秒一帧未收判据负责，这里只透传。
          throw new Error(m);
        }
        // 设备侧把会话断了（hdcd 重启/休眠回收）：关掉重连一次再发
        lu('exec 异常，尝试重连: ' + m);
        LocalHdc.close();
        const ok2: boolean = await LocalHdc.connect(ctx, true);
        if (!ok2) {
          throw new Error(LocalHdc.lastError);
        }
        return await LocalHdc.rawExec(useCmd, timeout, mark, mySeq);
      }
    } finally {
      release();
    }
  }
}
