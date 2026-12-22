# 星枢 Shizuku 兼容模块（Android 存根）

> 这不是真正的 Shizuku。它在卓易通这类 Android 兼容容器里占住 `moe.shizuku.privileged.api` 包名，
> 提供 L1 包名兼容与 L2 本地 binder 骨架；可翻译的调用转发给宿主上的星枢，由星枢以 uid=2000(shell) 执行。

## 在星枢里的位置

- 源码：`shizuku-stub/`（本目录），Android 侧只用 Kotlin。
- 预编译 APK：`entry/src/main/resources/rawfile/shizuku-stub.apk`，由星枢「中枢 → 网络与安全 → Shizuku 兼容模块 → 安装 / 更新」解出并交给卓易通安装器（`com.droi.tong/.EntryAbility`，`file://` + `ohos.want.action.viewData`）。
- 宿主侧实现：`entry/src/main/ets/common/ShizukuCompat.ets`；星枢 EntryAbility 注册了 `starpivot://` scheme。
- 模块界面只保留「申请所有文件权限 / 保存并自测」；长按标题 5 次切换开发者模式。

## 执行回传链路

1. 存根发出 `starpivot://exec?cmd=...&id=...`（开发者模式的「端到端测试」）。
2. 星枢 EntryAbility 收到 Want，只把它交给界面上的确认浮层，**不直接执行**。
3. 用户点「允许并执行」后，星枢通过 `Gateway.execMarked` 执行命令，并把
   `{"id","code","out","err"}` 写到用户在「中枢」授权的结果文件（默认 `Download/starpivot_res.json`）；
   点「拒绝」回写 `code=-1, err="用户拒绝"`。
4. 未授权结果文件时命令仍可执行，但存根读不到回执。

## 构建（不需要 Gradle）

    pwsh -File .\build-stub.ps1 -Sdk <Android SDK> -Jbr <JDK/JBR> -Kotlinc <kotlin>\bin\kotlinc.bat -Shrink

也可用环境变量 `ANDROID_SDK_ROOT` / `JAVA_HOME` / `KOTLINC`（或 `KOTLIN_HOME`）提供路径；脚本会做存在性校验。
依赖：Android SDK build-tools 34（aapt2 / aidl / d8 / zipalign / apksigner）+ JDK + Kotlin 2.x。

产物：`build/stub-signed.apk`（首次构建若没有 `stub-debug.keystore` 会自动生成 debug 签名），
把产物复制为 `../entry/src/main/resources/rawfile/shizuku-stub.apk` 即随星枢分发。

## 已实现

- **L1**：包名 + 说明页 + `StubProvider`（`stubVersion` / `stubCaps`）。
- **L2 骨架**：`StubService extends IShizukuService.Stub`（getVersion / getUid / checkPermission / checkSelfPermission 已接星枢 HTTP）、
  `RemoteProcess` 缓冲式 `newProcess`（非流式、stdin 丢弃、32 KB 上限）。
- **本地 binder 自测**：`StubProvider.getBinder` 可取出 binder，App 内「保存并自测」可跑通。

## 未实现 / 边界

- 跨应用投递 binder 需要 `INTERACT_ACROSS_USERS_FULL` 级特权；卓易通 1.0.10.93 下实测被拒。
- 与真 Shizuku 包名冲突，不能共存。
- 本目录代码随星枢以 **MIT** 发布。
- `aidl/moe/shizuku/server/*.aidl` 派生自 [RikkaApps/Shizuku-API](https://github.com/RikkaApps/Shizuku-API)（**MIT**，Copyright (c) 2021 RikkaW）；许可全文与归属见仓库根目录 [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)。
