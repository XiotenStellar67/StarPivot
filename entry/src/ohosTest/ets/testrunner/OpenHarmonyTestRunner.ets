import { abilityDelegatorRegistry, TestRunner } from '@kit.TestKit';
import { Hypium } from '@ohos/hypium';
import testsuite from '../test/List.test';
import { run as runWorker, succeeded } from '../worker/HeadlessWorker';
import { BackgroundStatus } from '../../../main/ets/common/BackgroundSpec';

/**
 * 后台会话的入口（entry_test 模块的测试运行器）。
 *
 * 由设备侧 shell 的
 *   aa test -b com.starpivot.hdctool.xs -m entry_test -s unittest OpenHarmonyTestRunner -s mode worker
 * 拉起。文件名与类名必须一致 —— `-s unittest` 就是按类名找的。
 *
 * 支持的模式（`-s mode <x>`）：
 *   worker   —— 无界面后台会话：托管网关 + 写心跳，直到收到停止标记或到期（默认用途）
 *   probe    —— 只打印一次状态就退出，用来确认模块装好了、能跑
 *   （缺省） —— 跑单元测试，保持 `hvigor test` / DevEco 的原有行为
 */

const MODE_WORKER: string = 'worker';
const MODE_PROBE: string = 'probe';

export default class OpenHarmonyTestRunner implements TestRunner {
  onPrepare(): void {
    console.info('[StarPivotWorker] runner onPrepare');
  }

  async onRun(): Promise<void> {
    const delegator: abilityDelegatorRegistry.AbilityDelegator =
      abilityDelegatorRegistry.getAbilityDelegator();
    const args: abilityDelegatorRegistry.AbilityDelegatorArgs =
      abilityDelegatorRegistry.getArguments();
    const mode: string = param(args, 'mode', '');

    if (mode === MODE_WORKER) {
      // 0 = 不限时；真正的时长由主模块在启动命令里给出
      const seconds: number = Number(param(args, 'seconds', '0'));
      delegator.printSync('StarPivotWorker: session start seconds=' + seconds + '\n');
      const status: BackgroundStatus = await runWorker(delegator, seconds);
      delegator.printSync('StarPivotWorker: ' + JSON.stringify(status) + '\n');
      await delegator.finishTest('StarPivot background session ended',
        succeeded(status) ? 0 : 1);
      return;
    }

    if (mode === MODE_PROBE) {
      const ctx = delegator.getAppContext();
      const shell = await delegator.executeShellCommand('id -u', 5000);
      delegator.printSync('StarPivotProbe: filesDir=' + ctx.filesDir +
        ', shellUid=' + shell.stdResult.trim() + '\n');
      await delegator.finishTest('StarPivot probe finished', 0);
      return;
    }

    Hypium.hypiumTest(delegator, args, testsuite);
  }
}

/** aa test 把 `-s k v` 塞进 parameters，键名可能是 'k'，也可能是 '-s k' */
function param(args: abilityDelegatorRegistry.AbilityDelegatorArgs, key: string,
               fallback: string): string {
  const direct: string = args.parameters[key] as string;
  if (direct !== undefined && direct !== null && direct.length > 0) {
    return direct;
  }
  const dashed: string = args.parameters['-s ' + key] as string;
  if (dashed !== undefined && dashed !== null && dashed.length > 0) {
    return dashed;
  }
  return fallback;
}
