# 更新日志

> 面向使用者的完整对比（含行为变化与升级注意）见
> [`docs/更新说明-相对1.2.0.md`](docs/更新说明-相对1.2.0.md)。

## 1.3.0 — 2026-12-05

新增**后台常驻**：界面被划掉或被系统回收后，本机 HTTP 网关继续在 `127.0.0.1` 上服务。

### 新增

- 「功能」页第八个子页 **后台**：安装工作模块、激活后台、停止、看心跳与日志；
- `entry_test` 无界面工作模块（`entry/src/ohosTest/`），由 `aa test` 托管，
  没有 ability、没有图标、不出现在最近任务里；
- 工作模块以 `rawfile` 内嵌在主包中，首次激活时由 shell（uid 2000）自行 `bm install`，
  用户仍然只装一个包；
- 启动走 `/bin/nohup /bin/setsid` 脱离 hdc 会话 + `aa force-stop` 自杀 + `aa test` 接管，
  所以后台进程不受主应用生命周期影响；
- 心跳文件（2 秒一次、6 秒窗口）是唯一存活信号；停止靠标记文件，不需要 root；
- `tools/embed-worker.py`：内嵌 worker 并回读校验（拒绝递归内嵌）；
- `scripts/build-all.sh` / `build-worker.sh` / `bgctl.sh`：构建与命令行控制；
- `docs/后台运行.md`：机制、构建、用法、限制、排障。

### 变化

- `LocalHdc` / `Gateway` 的上下文类型由 `common.UIAbilityContext` 放宽为 `common.Context` ——
  工作模块只有 `ApplicationContext`，不改这一处它就跑不了同一个网关；
- `ApiServer` 增加 `served` 计数器，后台页据此显示「本次会话服务了多少次」；
- 版本号 1.2.1（1002001）→ 1.3.0（1003000）。工作模块清单里的 `versionCode` 必须与主包一致，
  升级时两个模块要一起重新构建（`build-all.sh` 已自动处理）。

### 构建修复（首次成功出 release 包）

1.3.0 的代码在 `--release` 下**编译不过**，两条：

- `ApiServer.stop()` 调用 `TCPSocketServer.close()`，该类型没有这个方法
  （`10505001 Property 'close' does not exist on type 'TCPSocketServer'`），
  改为 `off('connect')`；
- `XS工具箱/entry/src/main/ets/pages/Index.ets` 的 `probePath()` 用了
  `e as BusinessError` 却没 import（`10505001 Cannot find name 'BusinessError'`），补上。

同时补回重构时漏掉的路由：

- `/v1/file/base64` 在 1.3.0 丢掉了，但 `Gateway.pullBase64()` 一直在，
  属于「能力在、路由没接」。补回后网关恢复到 **45 条端点**。

> 站点此前对外提供的 1.3.0 是 `buildMode: debug` 的产物（`debug: true`），
> 不是正式发行包。本次 `scripts/build-all.sh --sign --release` 是 1.3.0 的
> 第一个成功 release 构建，`hap-sign-tool verify-app` 已验签通过。

### 注意

- 工作模块**必须调试签名**才装得上；AGC 上架包会被系统以「应用来源不受信任」拒装 worker；
- 后台运行的真机行为尚未在有设备的机器上回归，首次使用请按 `docs/后台运行.md` 自查。
- 六个工具页已下放到独立客户端 **XS工具箱**（`XS工具箱/`，`com.StPvt.tools.xs` 1.0.0），
  星枢本体只保留「终端」。

## 1.2.1 — 2026-11-22

首个对外发行版本。相对 1.2.0（1002000），主要变化见下；同时内部测试线（1.2.2–1.2.4）的改动也已合并。

### 界面

- 底栏由 9 个页签合并为 4 个：**概览 / 功能 / 接口 / 关于**；
- 「功能」页新增左侧侧栏，切换屏幕 / 进程 / 文件 / 应用 / 解锁 / 诊断 / 终端七个子页；
- 侧栏宽度自适应：平板 132vp、手机 92vp、超窄 80vp，旋转与分屏时重算；
- 概览页新增六张快捷功能卡片，点击直达对应子页。

### 新增

- **终端子页**：任意 shell 命令，cwd 由页面维持（纯 `cd` 用 `cd && pwd` 回读真实路径），
  历史 50 条、输出上限 200 KB、单条 30 秒超时、`clear` 清屏。

### 安全

- `/v1/shell` 改为**默认关闭**，需在「接口」页「高危端点」开关显式打开；
  关闭时端点直接报错，`/v1/capabilities` 不再列出 `shell`；打开后每次调用写审计日志；
- 移除未使用的 `ohos.permission.GET_NETWORK_INFO`，权限清单只保留 `INTERNET`；
- shell 参数拼接由双引号改为单引号转义（`Gateway.q()`），路径/包名含引号不再拼歪命令。

### 修复

- 界面版本号硬编码 `v1.2.0 / build 1002000`，与包信息不一致 → 改为 `bundleManager` 实时读取；
- `/v1/ping` 返回的版本号同样改为运行时读取；
- API 网关 `Content-Length` 未校验 NaN/负数 → 已校验；
- 请求体无上限、半截连接长期占用句柄 → 3 MB 上限（413）、header 64 KB 断连、15 秒兜底关闭。

### 构建

- release 构建剥调试符号，HAP 1033 KB → 约 625 KB；
- `build.ps1` 支持 `-Release`，可通过 `DEVECO_HOME` 指定 DevEco 安装路径。

### 已知限制

见 README 第七节。

---

## 内部测试线（未对外发布）

- 1.2.4 / 1002004、1.2.3 / 1002003、1.2.2 / 1002002：DFX 探测卡与会话稳定性迭代。
- 更早的 v26–v28.x 为原型阶段，产物不对外提供。
