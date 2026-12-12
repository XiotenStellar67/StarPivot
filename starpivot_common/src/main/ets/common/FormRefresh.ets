import { formProvider, formBindingData } from '@kit.FormKit';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';

/**
 * [SP-FORM] 卡片刷新的跨进程通道。
 *
 * 麻烦点在于：formId 只有桌面的 form 宿主知道，它是在 onAddForm 里发给
 * FormExtensionAbility 的；而「入队/批准/拒绝」发生在网关进程或 worker 进程。
 * 两者不是同一个进程，内存里的 formId 数组传不过去。
 *
 * 所以 FormAbility 每次并入卡片都把 formId 落到 files/form-ids.json，这里读它，
 * 再调 formProvider.updateForm —— updateForm 本身是 IPC 到 form 服务，任意进程可调。
 *
 * 失败一律静默：卡片刷不刷新绝不该影响授权判定本身。
 */
export class FormRefresh {
  private static readonly FILE: string = '/form-ids.json';

  /** 读 formId 列表（不存在就是没卡片） */
  static ids(ctx: common.Context): string[] {
    try {
      const p: string = ctx.getApplicationContext().filesDir + FormRefresh.FILE;
      const raw: string = fs.readTextSync(p);
      if (raw.length === 0) {
        return [];
      }
      const arr: string[] = JSON.parse(raw) as string[];
      return Array.isArray(arr) ? arr : [];
    } catch (e) {
      return [];
    }
  }

  /** 写 formId 列表（FormAbility 侧调用） */
  static saveIds(ctx: common.Context, ids: string[]): void {
    try {
      const p: string = ctx.getApplicationContext().filesDir + FormRefresh.FILE;
      // fileIo 没有 writeTextSync，只能 open → writeSync → close
      const f: fs.File = fs.openSync(p, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, JSON.stringify(ids));
      } finally {
        fs.closeSync(f);
      }
    } catch (e) {
      // 落盘失败只影响即时刷新，卡片仍会按 updateDuration 定时刷新
    }
  }

  /**
   * 推一次最新摘要给所有卡片。
   * count/capLabel/caller 由调用方算好传进来（调用方本来就持有队列）。
   */
  static async push(ctx: common.Context, count: number, capLabel: string, caller: string): Promise<void> {
    const list: string[] = FormRefresh.ids(ctx);
    if (list.length === 0) {
      return;
    }
    try {
      const data: formBindingData.FormBindingData = formBindingData.createFormBindingData({
        pendingCount: count,
        topCap: capLabel,
        topCaller: caller
      });
      for (let i = 0; i < list.length; i++) {
        await formProvider.updateForm(list[i], data);
      }
    } catch (e) {
      // 同上：静默
    }
  }
}
