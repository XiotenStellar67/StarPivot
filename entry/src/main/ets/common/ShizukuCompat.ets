import { common, Want, wantConstant } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { fileIo as fs, fileShare, fileUri, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ExecResult, Gateway } from 'starpivot_common';

/**
 * Shizuku 兼容模块（Android 存根）的宿主侧支持。
 *
 * 这里只保留星枢没有的两种能力：
 *   1. 把 rawfile 里的存根 APK 交给卓易通安装器（安装 / 更新）；
 *   2. 接收存根发来的 starpivot://exec 意图，经用户确认后走星枢本机 Gateway 执行，
 *      并把结果写入用户在「中枢」授权的 Download 结果文件。
 *
 * 没有独立令牌、没有独立偏好文件、没有独立后台：偏好统一存 starpivot，
 * 执行统一走星枢 Gateway（只走本机 LocalHdc，不回落到 PC broker），确认浮层与外部调用授权共用同一套视觉。
 */

const TAG: string = 'StarPivot';
const DOMAIN: number = 0x0000;
const PREF_NAME: string = 'starpivot';
const K_STUB_RES_URI: string = 'stubResUri';
const K_SHELL_ON: string = 'apiShell';
const STUB_APK_RAW: string = 'shizuku-stub.apk';
const STUB_APK_FILE: string = 'shizuku-stub.apk';
const RESULT_FILE_NAME: string = 'starpivot_res.json';
const RELAY_SCHEME: string = 'starpivot://exec';
const RELAY_PREFIX: string = 'starpivot://exec?';
const MAX_CMD_CHARS: number = 4096;
const SHELL_TIMEOUT_MS: number = 30000;

export interface StubRelayRequest {
  cmd: string;
  id: string;
}

export interface StubPickResult {
  ok: boolean;
  uri: string;
  msg: string;
}

export class ShizukuCompat {
  /** 解析 starpivot://exec?cmd=...&id=...；参数非法或命令超过 4096 字符返回 null */
  static parseRelay(uri: string): StubRelayRequest | null {
    if (uri.length === 0 || uri.indexOf(RELAY_PREFIX) !== 0) {
      return null;
    }
    let q: string = uri.substring(RELAY_PREFIX.length);
    const hash: number = q.indexOf('#');
    if (hash >= 0) {
      q = q.substring(0, hash);
    }
    let cmd: string = '';
    let id: string = '';
    const parts: string[] = q.split('&');
    for (let i = 0; i < parts.length; i++) {
      const kv: string[] = parts[i].split('=');
      if (kv.length < 2) {
        continue;
      }
      const key: string = ShizukuCompat.decode(kv[0]);
      const val: string = ShizukuCompat.decode(kv.slice(1).join('='));
      if (key === 'cmd') {
        cmd = val;
      } else if (key === 'id') {
        id = val;
      }
    }
    if (cmd.length === 0 || cmd.length > MAX_CMD_CHARS) {
      return null;
    }
    return { cmd: cmd, id: id };
  }

  private static decode(v: string): string {
    try {
      return decodeURIComponent(v.split('+').join(' '));
    } catch (e) {
      return v;
    }
  }

  /** EntryAbility 收到 Want 时调用：把执行请求递给页面上的全局确认浮层 */
  static deliverWant(want: Want): boolean {
    try {
      const uri: string = want.uri === undefined ? '' : want.uri;
      const req: StubRelayRequest | null = ShizukuCompat.parseRelay(uri);
      if (req === null) {
        return false;
      }
      AppStorage.setOrCreate<string>('stubRelay', JSON.stringify(req));
      hilog.info(DOMAIN, TAG, '[STUB-RELAY] 收到执行请求，等待用户确认（长度 %{public}d）', req.cmd.length);
      return true;
    } catch (e) {
      return false;
    }
  }

  private static readReq(raw: string): StubRelayRequest | null {
    try {
      const req: StubRelayRequest = JSON.parse(raw) as StubRelayRequest;
      if (req.cmd === undefined || req.cmd.length === 0 || req.cmd.length > MAX_CMD_CHARS) {
        return null;
      }
      return req;
    } catch (e) {
      return null;
    }
  }

  /**
   * 给确认浮层显示的完整命令（不截断）。
   * 对不可见控制字符 / 双向覆盖符 / 零宽字符做转义，避免显示与真实执行内容不一致。
   */
  static describe(raw: string): string {
    const req: StubRelayRequest | null = ShizukuCompat.readReq(raw);
    if (req === null) {
      return '（无法解析的命令请求）';
    }
    let out: string = '';
    const cmd: string = req.cmd;
    for (let i = 0; i < cmd.length; i++) {
      const code: number = cmd.charCodeAt(i);
      const visibleCtrl: boolean = code === 0x09 || code === 0x0A || code === 0x0D;
      const ctrl: boolean = code < 0x20 || code === 0x7F || code === 0x1B;
      const bidi: boolean = (code >= 0x202A && code <= 0x202E) ||
        (code >= 0x2066 && code <= 0x2069) || code === 0x200E || code === 0x200F || code === 0x061C ||
        (code >= 0x200B && code <= 0x200D) || code === 0xFEFF;
      if ((ctrl && !visibleCtrl) || bidi) {
        let hx: string = code.toString(16).toUpperCase();
        while (hx.length < 4) {
          hx = '0' + hx;
        }
        out += '<U+' + hx + '>';
        continue;
      }
      out += cmd.charAt(i);
    }
    return out;
  }

  /** 确认浮层上的命令规模提示 */
  static commandMeta(raw: string): string {
    const req: StubRelayRequest | null = ShizukuCompat.readReq(raw);
    if (req === null) {
      return '';
    }
    let lines: number = 1;
    for (let i = 0; i < req.cmd.length; i++) {
      if (req.cmd.charAt(i) === '\n') {
        lines++;
      }
    }
    return '共 ' + String(req.cmd.length) + ' 字符 · ' + String(lines) + ' 行，以下为完整命令';
  }

  static getResultUri(ctx: common.Context): string {
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(ctx, { name: PREF_NAME });
      return store.getSync(K_STUB_RES_URI, '') as string;
    } catch (e) {
      return '';
    }
  }

  /** 用户在「中枢」里点「去授权 / 更换」：保存对话框选 Download/starpivot_res.json */
  static async pickResultFile(ctx: common.Context): Promise<StubPickResult> {
    try {
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(ctx);
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.newFileNames = [RESULT_FILE_NAME];
      const uris: string[] = await documentPicker.save(options);
      if (uris.length === 0) {
        return { ok: false, uri: '', msg: '未选择结果文件' };
      }
      const uri: string = uris[0];
      let persistFailed: boolean = false;
      try {
        const policy: fileShare.PolicyInfo = {
          uri: uri,
          operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
        };
        await fileShare.persistPermission([policy]);
      } catch (e) {
        persistFailed = true;
        hilog.warn(DOMAIN, TAG, '[STUB-RELAY] persistPermission failed: %{public}s', JSON.stringify(e));
      }
      try {
        const store: preferences.Preferences = await preferences.getPreferences(ctx, PREF_NAME);
        await store.put(K_STUB_RES_URI, uri);
        await store.flush();
      } catch (e) {
        hilog.warn(DOMAIN, TAG, '[STUB-RELAY] 保存结果文件授权失败: %{public}s', JSON.stringify(e));
      }
      return {
        ok: true,
        uri: uri,
        msg: persistFailed ? '已选择结果文件（持久授权未确认，重启后若写回失败请重新授权）' : '已授权结果文件：' + RESULT_FILE_NAME
      };
    } catch (e) {
      return { ok: false, uri: '', msg: '选择结果文件失败：' + JSON.stringify(e) };
    }
  }

  /** 从 rawfile 解出存根 APK，通过 file:// + viewData 交给卓易通安装器 */
  static async installStub(ctx: common.UIAbilityContext): Promise<string> {
    try {
      const data: Uint8Array = ctx.resourceManager.getRawFileContentSync(STUB_APK_RAW);
      const path: string = ctx.filesDir + '/' + STUB_APK_FILE;
      const f: fs.File = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        const exact: ArrayBuffer = data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength) as ArrayBuffer;
        fs.writeSync(f.fd, exact);
      } finally {
        fs.closeSync(f);
      }
      const uri: string = fileUri.getUriFromPath(path);
      const want: Want = {
        bundleName: 'com.droi.tong',
        abilityName: 'EntryAbility',
        action: 'ohos.want.action.viewData',
        uri: uri,
        flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION
      };
      await ctx.startAbility(want);
      return '已调起卓易通安装器：shizuku-stub.apk';
    } catch (e) {
      return '调起安装器失败：' + JSON.stringify(e);
    }
  }

  /**
   * 用户在确认浮层点「允许并执行 / 拒绝」后调用。
   * 允许时受星枢 /v1/shell 总开关（偏好 apiShell）约束；只走本机 LocalHdc，绝不落到 PC broker。
   * 无论批准还是拒绝，只要已授权结果文件就回写一条带 id 的结果，存根能区分两种结局。
   */
  static async answerRelay(ctx: common.Context, raw: string, approve: boolean): Promise<string> {
    const req: StubRelayRequest | null = ShizukuCompat.readReq(raw);
    if (req === null) {
      return '执行请求无效或已失效（命令为空或超过 ' + String(MAX_CMD_CHARS) + ' 字符）';
    }
    if (!approve) {
      const msg: string = await ShizukuCompat.writeResult(ctx, req.id, -1, '', '用户拒绝');
      return msg.length > 0 ? ('已拒绝，' + msg) : '已拒绝（未授权结果文件，存根读不到回执）';
    }
    let shellOn: boolean = false;
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(ctx, { name: PREF_NAME });
      shellOn = store.getSync(K_SHELL_ON, false) as boolean;
    } catch (e) {
      shellOn = false;
    }
    if (!shellOn) {
      const err: string = '/v1/shell 端点未开启：请先在星枢「中枢」打开 /v1/shell';
      const wmsg: string = await ShizukuCompat.writeResult(ctx, req.id, -1, '', err);
      return '未执行：' + err + (wmsg.length > 0 ? '（' + wmsg + '）' : '');
    }
    try {
      Gateway.init(ctx);
      const r: ExecResult = await Gateway.execLocal(req.cmd, SHELL_TIMEOUT_MS);
      const msg: string = await ShizukuCompat.writeResult(ctx, req.id, r.code, r.out, r.err);
      const head: string = '已执行（本机 uid=2000）：code=' + String(r.code) + (r.err.length > 0 ? '，' + r.err.substring(0, 80) : '');
      return msg.length > 0 ? (head + '，' + msg) : (head + '（未授权结果文件，未写回执）');
    } catch (e) {
      const em: string = (e as Error).message;
      await ShizukuCompat.writeResult(ctx, req.id, -1, '', em);
      return '执行异常：' + em;
    }
  }

  /** 写结果文件；返回空串表示未授权结果文件，否则返回提示语 */
  private static async writeResult(ctx: common.Context, id: string, code: number,
                                   out: string, err: string): Promise<string> {
    const uri: string = ShizukuCompat.getResultUri(ctx);
    if (uri.length === 0) {
      return '';
    }
    const payload: string = JSON.stringify({ id: id, code: code, out: out, err: err });
    try {
      try {
        const policy: fileShare.PolicyInfo = {
          uri: uri,
          operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
        };
        await fileShare.activatePermission([policy]);
      } catch (e) {
      }
      const f: fs.File = fs.openSync(uri, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, payload);
      } finally {
        fs.closeSync(f);
      }
      return '结果已写入 ' + RESULT_FILE_NAME;
    } catch (e) {
      hilog.error(DOMAIN, TAG, '[STUB-RELAY] 写结果失败: %{public}s', JSON.stringify(e));
      return '写结果失败：' + JSON.stringify(e);
    }
  }
}
