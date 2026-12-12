/**
 * starpivot_common 的公开出口。
 *
 * 主应用(entry) 和 后台模块(entry_worker) 都从这里取公共代码。
 * 以前 worker 用 `../../../../../entry/src/main/ets/common/xxx` 直接跨模块
 * 相对导入，ArkTS 会报 "Cannot import files outside of the current module
 * using relative paths"。收进 HAR 后这条诊断消失，两个模块共用同一份源码，
 * 不存在「两份拷贝各自漂移」的问题。
 */

export { ApiServer } from './src/main/ets/common/ApiServer';
// [SP-FIX-NOTIFY] 待授权提醒（通知栏）
export { Notifier } from './src/main/ets/common/Notifier';
// [SP-FORM] 卡片刷新（跨进程）
export { FormRefresh } from './src/main/ets/common/FormRefresh';
export { ExecResult, HealthInfo, ProcessItem, Broker } from './src/main/ets/common/Broker';
export { Gateway } from './src/main/ets/common/Gateway';
export { LocalHdc } from './src/main/ets/common/LocalHdc';
export { HotspotStats, HotspotKeepAlive } from './src/main/ets/common/HotspotKeepAlive';
// [SP-AUTH] 调用授权：能力分组、授权表、待确认队列、审计
export { AuthStore, Cap, CapMeta, Grant, GrantTtl, TtlOption, TTL_OPTIONS, PendingReq, AuditItem,
  JudgeResult, allCaps, capMeta, capOfPath, isClassified, classifiedCount, callerKey, callerLabel } from './src/main/ets/common/AuthGrants';
export { TOKEN_MIN_LEN, TOKEN_BYTES, LEGACY_DEFAULT_TOKEN, TOKEN_WEAK_MSG, newGatewayToken, isStrongToken, WORKER_MODULE, WORKER_RUNNER, WORKER_MODE, WORKER_RAW_HAP, WORKER_RAW_JSON, RECEIPT_FILE, STATUS_FILE, STOP_FILE, ROUND_FILE, API_CONFIG_FILE, HEARTBEAT_MS, BUNDLED_MODULE, BUNDLED_ABILITY, USE_BUNDLED_WORKER, ONLINE_WINDOW_MS, MAX_RUN_SECONDS, LOAD_MISSING, LOAD_OK, LOAD_BROKEN, LOAD_OVERSIZE, LOAD_UNREADABLE, STATUS_MAX_BYTES, PROBE_FRESH_MS, PROBE_MIN_GAP_MS, PROBE_TIMEOUT_MS, PROBE_TOTAL_MS, LIVE_FRESH, LIVE_HEARTBEAT_STALE, LIVE_FROZEN, LIVE_STALLED, LIVE_EXPIRED, LIVE_STOPPED, LIVE_CLOCK_SKEW, LIVE_NEVER, LIVE_BROKEN, ApiConfig, BackgroundStatus, StatusLoad, ProbeSnapshot, Liveness, isOnline, writeTextAtomic, removeQuietly, parseStatusRaw, judgeLiveness, shouldProbe } from './src/main/ets/common/BackgroundSpec';
