import { FormExtensionAbility, formBindingData, formProvider } from '@kit.FormKit';
import { Want } from '@kit.AbilityKit';
import { AuthStore, PendingReq, capMeta, CapMeta, FormRefresh } from 'starpivot_common';

/**
 * [SP-FORM] 授权卡片的服务端（FormExtensionAbility）。
 *
 * 它跑在桌面的 form 宿主进程里 —— 又一个独立进程。所以读待授权队列还是靠
 * auth-shared.json 那份共享文件，AuthStore.init 会把它当成新进程正常初始化。
 *
 * 生命周期很短：onAddForm 建卡、onFormUpdate 刷新、onRemoveForm 拆卡。
 * 每次进来先把 store 初始化好，再算一个「待授权摘要」交给卡片渲染。
 */
export default class EntryFormAbility extends FormExtensionAbility {
  /** 卡片 ID → formId，更新时要按 id 推 */
  private static formIds: string[] = [];

  /** 算摘要：条数 + 第一条的能力名与调用方 */
  private buildData(): formBindingData.FormBindingData {
    let count: number = 0;
    let capLabel: string = '';
    let caller: string = '';
    let reqId: string = '';
    try {
      const store: AuthStore = AuthStore.get();
      // 同步只读：Form 回调不能 await（见 AuthStore.initRead 注释）
      store.initRead(this.context);
      const list: PendingReq[] = store.listPending();
      count = list.length;
      if (count > 0) {
        const first: PendingReq = list[0];
        const m: CapMeta | null = capMeta(first.cap);
        capLabel = m === null ? first.cap : m.label;
        caller = first.callerName.length > 0 ? first.callerName : first.caller;
        reqId = first.id;
      }
    } catch (e) {
      // 卡片取数失败就显示「无待授权」，不该把卡片搞崩
      count = 0;
    }
    return formBindingData.createFormBindingData({
      pendingCount: count,
      topCap: capLabel,
      topCaller: caller,
      topReqId: reqId
    });
  }

  onAddForm(want: Want): formBindingData.FormBindingData {
    const id: string = want.parameters === undefined ? '' : String(want.parameters['ohos.extra.param.key.form_identity']);
    if (id.length > 0 && EntryFormAbility.formIds.indexOf(id) < 0) {
      EntryFormAbility.formIds.push(id);
      // 落盘给网关/worker 进程看，它们要靠这份清单推即时刷新
      FormRefresh.saveIds(this.context, EntryFormAbility.formIds);
    }
    return this.buildData();
  }

  onFormUpdate(formId: string): formBindingData.FormBindingData {
    return this.buildData();
  }

  onRemoveForm(formId: string): void {
    const i: number = EntryFormAbility.formIds.indexOf(formId);
    if (i >= 0) {
      EntryFormAbility.formIds.splice(i, 1);
      FormRefresh.saveIds(this.context, EntryFormAbility.formIds);
    }
  }

  /**
   * 待授权变化时立刻刷卡片。
   * 由主应用/worker 在入队、批准、拒绝后调用；没有卡片就静默跳过。
   */
  static async refresh(ctx: Object): Promise<void> {
    if (EntryFormAbility.formIds.length === 0) {
      return;
    }
    try {
      const self: EntryFormAbility = new EntryFormAbility();
      const data: formBindingData.FormBindingData = self.buildData();
      for (let i = 0; i < EntryFormAbility.formIds.length; i++) {
        await formProvider.updateForm(EntryFormAbility.formIds[i], data);
      }
    } catch (e) {
      // 卡片刷新失败不影响授权流程
    }
  }
}
