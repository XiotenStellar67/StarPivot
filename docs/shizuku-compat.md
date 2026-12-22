# Shizuku 兼容（原「伴星」并入）

> 这一版把原独立应用「伴星（com.banxing.companion）」中星枢还没有的能力拆开并入星枢本体。
> 不再有第二个应用、第二套令牌/后台/主题：兼容能力是星枢的一个子系统，不是自治领。

## 保留了什么

原伴星里状态卡、一键自检、连接设置、后台保活、容器 TCP 桥接与令牌转发，都已被星枢原生的
HTTP 网关、后台 worker、局域网访问（0.0.0.0）、热点保活覆盖，不再重复维护。并入的只有星枢没有的三件：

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
- **确认浮层**：与「外部调用授权」同风格的全局浮层（`StubRelayOverlay`）。不管用户停在哪个 Tab 都会出现；显示待执行命令原文，只有点「允许并执行」才走 `Gateway.execMarked`（uid=2000 shell，30 秒）。点「拒绝」回写 `code=-1, err="用户拒绝"`。

## 安全边界

- EntryAbility 的 `starpivot` scheme 是导出的，任何应用都能发 `starpivot://exec`；因此入口**绝不自动执行**，必须由用户在星枢前台确认。
- 不新增令牌、不绕过 `/v1/shell` 与调用授权：命令走星枢现有 Gateway/LocalHdc；结果是 uid=2000(shell) 的权限，不是 root。
- 回写结果文件依赖用户通过保存对话框授予的持久 URI；未授权时命令仍可执行，但不会写回执。

## 协议变更（相对原伴星）

- Want scheme：`banxing://exec` → `starpivot://exec`
- 结果文件：`Download/banxing_res.json` → `Download/starpivot_res.json`
- 偏好：不再使用独立的 `banxing` preferences；统一写 `starpivot` 的 `stubResUri`
- 存根界面标题：`星枢 Shizuku 兼容模块`；应用名：`星枢 Shizuku 存根`

## 构建

- 主包：按星枢原有方式（`build.ps1` / `build-debug.sh` / DevEco 运行）。
- 存根：见 `shizuku-stub/README.md`；重建后把 `build/stub-signed.apk` 覆盖到 `entry/src/main/resources/rawfile/shizuku-stub.apk`。
- SDK：`starbridge/` 是独立 HAR 模块，根 `build-profile.json5` 已登记；外部应用通过 `file:../starbridge` 或 HAR 产物引入。
