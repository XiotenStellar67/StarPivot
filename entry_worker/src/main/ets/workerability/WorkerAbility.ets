import { UIAbility, Want, AbilityConstant } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent, WantAgent } from '@kit.AbilityKit';
import { common } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { WorkerCore } from '../core/WorkerCore';

/** 与 AppScope/app.json5 的 bundleName 保持一致：wantAgent 需要它 */
const WORKER_BUNDLE: string = 'com.starpivot.xs';

/** dataTransfer 长时任务的进度更新间隔。
 * 官方规定超过 10 分钟没有进度更新会被系统撤回，这里 5 分钟一次，留一倍余量。 */
const PROGRESS_TICK_MS: number = 5 * 60 * 1000;

/**
 * [SP-FIX-API264-COMPAT] 版本判据改为「编译 SDK 决定」。
 *
 * sdkMinorApiVersion / sdkPatchApiVersion（@since 26.0.0）、
 * backgroundTaskManager.ProgressInfo / DataTransferProgress / updateDataTransferProgress
 * （@since 26.0.1）在本地编译用的 API 18 SDK 里都没有声明。
 *
 * ArkTS 的三条封堵让「运行期探测」在这里全走不通：
 *   · 点号访问未声明字段 → 编译期直接报 Property does not exist；
 *   · namespace 取下标 / 结构转换 / JSON.stringify → arkts-no-ns-as-obj。
 *
 * 于是判据只能落在编译期：用 API 18 编出来的包，其 compatibleSdkVersion 就是 12，
 * 目标设备上即便系统更新到 26.0.1，这个包也没有声明过该权限与接口，
 * 不可能合法调用 updateDataTransferProgress。
 *
 * 结论：本构建恒返回 false —— 长时任务只依赖系统默认策略，不主动上报进度。
 * 行为与原代码在「低版本系统」上的分支完全一致；区别只是不再尝试高版本路径。
 * 若要恢复高版本路径，需用 API 26.0.1+ 的 SDK 重新编译整个模块。
 */
function isProgressApiSupported(): boolean {
  return false;
}

/** 版本串（仅用于日志），只报编译期可知的主版本 */
function sdkVersionText(): string {
  return String(deviceInfo.sdkApiVersion) + '.x.x';
}

