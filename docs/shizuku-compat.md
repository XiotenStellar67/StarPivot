# Shizuku 兼容（原「伴星」并入）

> 这一版把原独立应用「伴星（com.banxing.companion）」中星枢还没有的能力拆开并入星枢本体。
> 不再有第二个应用、第二套令牌/后台/主题：兼容能力是星枢的一个子系统，不是自治领。

## 保留了什么

原伴星里状态卡、一键自检、连接设置、后台保活、容器 TCP 18791 桥接，都已被星枢原生的
HTTP 网关、后台 worker、局域网访问（0.0.0.0）、热点保活覆盖，不再重复维护。
原伴星的 18792 免令牌 HTTP 转发没有迁移：`starbridge` 默认改为直连星枢 18790，由使用方通过 `configure({ token })` 提供星枢令牌。
并入的只有星枢没有的三件：

| 组件 | 位置 | 说明 |
|---|---|---|
| Shizuku 兼容模块（Android 存根） | `shizuku-stub/` | 保留包名 `moe.shizuku.privileged.api`；Kotlin；L1 包名 + L2 本地 binder 骨架 |
| 星桥 SDK | `starbridge/` | 独立 HAR（`@starpivot/starbridge`），Shizuku 形状的 ArkTS API，内部是星枢 HTTP 薄封装 |
| 执行回传宿主支持 | `entry/src/main/ets/common/ShizukuCompat.ets` | 安装/更新存根、结果文件授权、`starpivot://exec` 确认与执行 |

## 交互放在哪

- **入口**：星枢「中枢 → 网络与安全」卡片里（和「局域网访问（卓易通需要）」同一组），不再单开 Tab。
  - 「安装 / 更新」：解出 `rawfile/shizuku-stub.apk` 到应用 filesDir，以 `file://` + `ohos.want.action.viewData` 交给卓易通安装器 `com.droi.tong/.EntryAbility`。
  - 「去授权 / 更换」：DocumentViewPicker 保存 `Download/starpivot_res.json`，持久化 URI 授权；偏好统一写 `starpivot` 的 `stubResUri`。
  - 上次操作结果显示在同一卡片。
- **确认浮层**：与「外部调用授权」同风格的全局浮层（`StubRelayOverlay`）。不管用户停在哪个 Tab 都会出现；`Scroll` 里展示**完整**待执行命令（>4096 字符的请求直接拒绝；控制字符/双向覆盖符/零宽字符转义成 `<U+XXXX>` 显示，并标出字符数与行数），只有点「允许并执行」才走 `Gateway.execLocal`（强制本机 LocalHdc、uid=2000 shell、30 秒，**不会回落到 PC broker**）。点「拒绝」回写 `code=-1, err="用户拒绝"`。

## 安全边界

- EntryAbility 的 `starpivot` scheme 是导出的，任何应用都能发 `starpivot://exec`；因此入口**绝不自动执行**，必须由用户在星枢前台确认。
- 继电器**受 `/v1/shell` 总开关约束**：`apiShell=false` 时直接回写 `code=-1` 的「/v1/shell 端点未开启」，不执行命令。
- 继电器有逐次人工确认（等同按次授权），但**不经过 HTTP 调用授权与 AuthStore 审计记录**；如需要审计流水，后续应把确认结果记入 `AuthStore`。
- 执行强制走手机本机 `Gateway.execLocal → LocalHdc`（uid=2000 shell），即使 `connMode=auto/pc` 且电脑 broker 在线也不会把命令发到电脑。
- 宿主侧没有独立令牌、独立后台、独立 preferences；结果文件 URI 存在星枢自己的 `starpivot` 偏好 `stubResUri`。
- **存根自身**仍保留原伴星行为：L2 `newProcess` 走 HTTP `/v1/shell`，endpoint 与一份星枢令牌存在 Android `SharedPreferences("stub")`（仅用于存根 app 内）；新的 `starpivot://exec` 无令牌继电器目前是逐次确认路径，尚未接到全部 binder 调用。
- 回写结果文件依赖用户通过保存对话框授予的持久 URI（建议保持默认文件名 `starpivot_res.json` 和 Download 目录，存根按该路径轮询）；未授权时命令仍可执行，但不会写回执。

## 验证状态

- 已通过（静态/构建）：Android 存根 Kotlin 重建（APK 57,830 B，sha256 `714a3fd215a4f4a2133c…75a29f`）；entry / entry_worker 调试构建（签名验证通过）；`starbridge` HAR 独立编译成功（`starbridge.har` 7,304 B）；HAP 内含 rawfile 存根与 `starpivot` scheme。
- 已通过（2026-12-22 真机 `com.banxing.companion` 1.2.7.43 调试包，`hdc` 安装）：
  - `install -r` 安装 entry + worker 成功，启动正常；
  - 「安装 / 更新」拉起卓易通安装器，覆盖安装新版存根成功（显示「星枢 Shizuku 存根」）；
  - DocumentViewPicker 授权 `Download/starpivot_res.json` 成功（`persistPermission` 需要 `ohos.permission.FILE_ACCESS_PERSIST`，已补入 `module.json5`）；
  - `starpivot://exec?cmd=id&id=...` 到达宿主，全局确认浮层显示完整命令与字符/行数；
  - `/v1/shell` 关闭时点「允许并执行」：拒绝执行，回写 `code=-1`、`err=/v1/shell 端点未开启…`；
  - 开启 `/v1/shell` 后点「允许并执行」：经 `Gateway.execLocal` 执行并成功回写结果文件（实测写入 `id=verify_on3`、`code=-1`、`err=命令执行超时`）。
- **尚未通过的正路径**：真机上 `id` 经 `Gateway.execLocal` 会超时（结果文件 `err:"命令执行超时"`）。日志显示 LocalHdc 在 `auth 回复 state=3 text=STARPIVOT-PAD…` 后可能长时间等待鉴权/连接不稳定，重连后偶发成功执行健康检查命令但后续命令无回包——这是星枢现有 LocalHdc 与 hdcd 鉴权/连接稳定性的问题（与 issue #5 同域），不是确认浮层或继电器绕过了开关。`uid=2000` 的成功回传结果尚未在合并版上取得，需先解决 LocalHdc 连接稳定性后复测。

## 许可与归属

- 星枢本体与本次并入的宿主代码、`starbridge`、`shizuku-stub` 均以 **MIT** 发布（见根目录 `LICENSE`）。
- `shizuku-stub/aidl/moe/shizuku/server/*.aidl` 派生自 RikkaApps/Shizuku-API（MIT，Copyright (c) 2021 RikkaW），原始许可全文收录在根目录 `THIRD_PARTY_NOTICES.md`。
- 原『伴星』工程没有独立顶层 LICENSE；其中 `starbridge` 包声明从 Apache-2.0 调整为与星枢一致的 MIT（代码为本次自研，无第三方复制）。
- 未发现 MPL 或其它 copyleft 代码/声明；MIT 与 MIT/Apache-2.0 均为宽松许可，合并无冲突。

## 协议变更（相对原伴星）

- Want scheme：`banxing://exec` → `starpivot://exec`
- 结果文件：`Download/banxing_res.json` → `Download/starpivot_res.json`
- 偏好：不再使用独立的 `banxing` preferences；统一写 `starpivot` 的 `stubResUri`
- 存根界面标题：`星枢 Shizuku 兼容模块`；应用名：`星枢 Shizuku 存根`

## 构建

- 主包：按星枢原有方式（`build.ps1` / `build-debug.sh` / DevEco 运行）。
- 存根：见 `shizuku-stub/README.md`；重建后把 `build/stub-signed.apk` 覆盖到 `entry/src/main/resources/rawfile/shizuku-stub.apk`。
- SDK：`starbridge/` 是独立 HAR 模块，根 `build-profile.json5` 已登记；外部应用通过 `file:../starbridge` 或 HAR 产物引入。
