# StarPivot · 星枢

> 把 HarmonyOS 的 **HDC / hdc shell（设备端 uid=2000 shell）** 能力封装成一套本地 HTTP 接口，
> 供设备上的其它应用调用；自带界面，1.2.2 起本体只保留终端，其余工具能力由配套客户端
> **XS工具箱** 演示并调用（源码在仓库内，**需单独构建**，见 [§XS工具箱](#xs工具箱配套客户端-app)）。

**包名** `com.starpivot.xs` ｜ **vendor** `mahaohang` ｜ **版本** `1.2.7.26`（versionCode `10020096`）｜ **平台** HarmonyOS / OpenHarmony，API 12+，编译 SDK 26

**产物与签名**：主包 `StarPivot-1.2.7.26-signed.hap`（**1,214,214 字节**，含内嵌 worker `768,867 B`），**发布包见 GitHub Releases 附件**（`.gitignore` 已忽略 `*.hap`，仓库源码内不存放 `.hap` 构建产物）；采用华为 AGC `release` 签名（有效期 `2026-12-06 ~ 2029-12-06`，共 1096 天，**无设备限制**）；基线为上游 v1.2.7.26（commit `c9ed049`，2026-12-06 15:41）。配套工具包 `XS工具箱` **只提供源码、仓库内没有构建产物，需自行构建**（详见 §XS工具箱）。

> 上游原版：[v1.2.7.26 Release](https://github.com/XiotenStellar67/StarPivot/releases/tag/v1.2.7.26) ｜ 官网 [starpivot.shoumen.wang](https://starpivot.shoumen.wang/)

### 三条后台承诺，1.2.7.26 起同时成立

| | 场景 | 结果 |
|---|---|---|
| **① 锁屏重开** | 息屏、解锁 | 网关不跟着屏幕一起睡，解锁即刻可用 |
| **② 划掉主界面** | 从任务列表上滑清除 | 网关在自己的进程里继续服务，不受影响 |
| **③ 第三方续用** | 依赖 `127.0.0.1:18790` 的应用 | 不需要重启、不需要重新激活，直接继续调用 |

这三条合起来才是"后台"的产品含义。此前每次划掉都要重点一次激活，等于没有后台。

> 后台工作模块内嵌在主包里，用户仍然只装一个包；首次激活约 2~3 秒（1.2.7.26 起）。
> 长时任务保活（概览页「连接与保活」）仍然保留，但**后台存活不再依赖它**——见下方说明。
> 详见 [`docs/发行说明-1.2.7.26.md`](docs/发行说明-1.2.7.26.md)。

---

## 本版改动（1.2.7.26-hdctool）

基于上游 v1.2.7.26（commit `c9ed049`，2026-12-06 15:41），将包名变更并重新以华为 AGC `release` 证书签名，同时迁移核心链路修复并解决 6 个上游既有 Bug：

### 迁移的 3 项修复
1. **`ApiServer`**：字节级 HTTP 请求解析（修中文请求体卡死 15 秒）、16KB `ArrayBuffer` 分片响应（修 >74KB 大图/列表截断）、按端点分档超时（18 / 35 / 50 / 65 / 95 秒，超时返回 504 并熔断重置网关）。
2. **`LocalHdc`**：`abortSeq` 取消机制、帧头大端解析修正（`protoLen` 5-6 字节、`dataSize` 7-10 字节）、`discover` 清理多余 socket。
3. **`Gateway`**：新增 `reset()` 与 `isQuickAlive()`（支撑超时恢复及 `/v1/ping` 在线瞬回）。

### 修复的 6 个上游既有 Bug
1. `BackgroundHost` 与 `HeadlessWorker` 心跳/停止文件目录错位（统一使用 `getApplicationContext().filesDir`）。
2. `WORKER_WAIT` 从 8 秒改为 `MAX_RUN_SECONDS`（43200 秒），避免 worker 在初始化期间被提前杀死。
3. `HeadlessWorker` 传 `entry_test` 上下文导致 `preferences` 隔离（改用 `createModuleContext('entry')`）。
4. `LocalHdc.rawExec` 带 `endMark` 时仍被 700ms `idleLimit` 早退截断。
5. `LocalHdc.discover` 多端口命中或 `abort` 时泄漏 `TCPSocket`。
6. `ApiServer` 超时后未捕获的 Promise rejection（`routeP` 及异步 `close()` 等统一补 `.catch()`）。

### 新增功能
1. **AI 操控指南页**：底栏中间突出按钮（tab 索引 3），内置「先开网关」状态提醒、鸿蒙 App 接入、卓易通容器接入、可一键复制 AI 提示词与配套 Skill 说明。
2. **监听地址开关**：「接口」页新增「允许局域网/容器访问」（存 preferences 键 `listenAll`），默认关闭（`127.0.0.1`），开启后监听 `0.0.0.0`，切换需重启网关生效。
3. **`.gitignore`**：补全构建产物、签名材料（`*.p12`/`*.p7b`/`*.cer`/`*.hap` 等）与临时报告忽略规则。

---

## 一、它解决什么问题

三方应用跑在自己的沙箱 uid 下，**没有办法**自己以 `shell` 身份执行系统命令。
StarPivot 通过两条路径拿到 `uid=2000(shell)` 的执行能力，再把能力统一成 HTTP + 界面：

1. **本机直连 hdcd（推荐，无需电脑）**：App 内直接与设备上的 `hdcd` 握手（RSA-3072/PSS 签名认证，
   密钥由 App 自行生成并保存在本应用 preferences），握手成功后拿到 shell 通道。
2. **PC broker（可选）**：电脑上跑 `pc-broker/broker.js`，用 `hdc rport` 把设备侧回环端口反向映射到电脑，
   App 通过回环访问 broker，由 broker 调 `hdc shell`。适合 hdcd 直连不可用的机型。

两条路径在 `Gateway` 里统一抽象，界面与 API 调用方无感切换。

> 无论哪条路径，执行身份都是 **uid=2000(shell)**，**不是 root**。读不到 `/data/app`、改不了系统分区。

---

## 二、能力一览

界面含六项入口：**概览 / 终端 / 后台 / AI 指南 / 接口 / 关于**。**1.2.2 起「功能」页只剩「终端」一项**，
其余六个工具页（屏幕 / 进程 / 文件 / 应用 / 解锁 / 诊断）整体下放到独立客户端
**XS工具箱**，走同一套本地 HTTP 接口，网关侧能力一个都没少。

下表列的是**网关能力**，不是界面菜单：

| 子页 | 能力 |
|---|---|
| 屏幕 | 截屏（可指定宽高）、点击、滑动、按键、文本输入、UI dump、保存到相册（走 SaveButton 临时授权） |
| 进程 | 进程列表、详情、强停 |
| 文件 | 目录浏览、读取、写入、删除、base64 拉取 |
| 应用 | 应用列表/详情、启动、强停、安装、卸载、清缓存、共享库、quickfix 状态 |
| 解锁 | 亮屏 → 上滑 → PIN 输入（PIN 只存本机，不接受外部传入；需先在「接口」页填一次 PIN） |
| 诊断 | DFX 固定只读用例、崩溃列表/详情、沙箱隔离对照探测 |
| 终端 | 任意 shell 命令，自带 cwd 维持、历史 50 条、输出上限 200 KB、单条 30 秒超时 |

### XS工具箱（配套客户端 App）

XS工具箱 是一个纯客户端：只有一个 `ohos.permission.INTERNET`，不含任何 shell / hidumper 代码，
所有动作都发给本机 `127.0.0.1` 上的 StarPivot 网关执行。界面与星枢本体同款（无概览页）：
宽屏左侧栏 / 窄屏底栏，一级入口是 功能 / 连接 / 关于，功能页含 屏幕 / 进程 / 文件 / 应用 / 解锁 / 诊断 / 终端。
首次启动没配过令牌时会直接停在「连接」页，填端口 + 令牌即可，配置存在自己的 preferences 里。

**XS工具箱需单独构建**：源码在仓库同级目录 `XS工具箱/`，是独立工程，**仓库里没有它的 HAP 产物**，
主包的 `release/` 只装 StarPivot 自己。要出包请按该目录 `README.md` 的「构建」一节自行编译与签名
（`XS工具箱/build-xs.sh`，产物 `entry/build/default/outputs/default/entry-default-signed.hap`），
装到同一台设备上即可连主包的网关。

**包名注意**：`XS工具箱/AppScope/app.json5` 里的实际 `bundleName` 是 `com.starpivot.tools.xs`（`P` 大写），
不符合 HarmonyOS「全小写」的命名规范。本仓库**不改其源码**；如你要自己发布，建议把该工程包名改为全小写
（如 `com.stpvt.tools.xs`）后重新签名，否则部分工具链/商店校验会报警告。

### Shizuku 兼容模块（原「伴星」并入）

从 Android / Shizuku 迁过来的代码想少改几行，用这套兼容层，全部随星枢一体提供：

- **Android 存根**（`shizuku-stub/`，Kotlin，包名仍占用 `moe.shizuku.privileged.api`）：在卓易通容器里提供 L1 包名兼容与 L2 本地 binder 骨架；预编译 APK 内嵌在 `entry/src/main/resources/rawfile/shizuku-stub.apk`。
- **星桥 SDK**（`starbridge/`，`@starpivot/starbridge`）：Shizuku 形状的 ArkTS API，内部是星枢 HTTP 网关薄封装。
- **宿主安装与回传**：星枢「中枢 → 网络与安全」卡片里提供「Shizuku 兼容模块 · 安装 / 更新」与结果文件授权；存根发来的 `starpivot://exec` 请求必须由用户在星枢前台的确认浮层点「允许并执行」后，才通过星枢本机通道 `Gateway.execLocal` 执行（受 `/v1/shell` 开关约束，不会落到 PC broker）并回写结果。宿主侧没有第二套令牌、偏好或后台。

详见 [`docs/shizuku-compat.md`](docs/shizuku-compat.md) 与 [`shizuku-stub/README.md`](shizuku-stub/README.md)。

**本地 HTTP 网关**：默认关闭，需在「接口」页手动打开；默认监听 `127.0.0.1:18790`（可在「接口」页开启「允许局域网/容器访问」切换为 `0.0.0.0`，preferences 键 `listenAll`，切换后需重启网关生效），除 `/v1/ping` 和 `OPTIONS` 外全部要求请求头 `X-StarPivot-Token`。
令牌首次启动随机生成并持久化，可在「接口」页一键复制。

## AI 接入

打开底部中间突出的 **「AI 指南」**（tab 索引 3）即可查看完整接入说明并复制配置：

1. **前置必做**：先到「接口」页打开 **HTTP 网关**开关（默认关闭，不开则所有请求均会 `connection refused`），按需开启 `/v1/shell`（默认关闭）。
2. **鸿蒙本机 App 接入**：直接请求 `http://127.0.0.1:<端口>`（默认 `18790`），采用 `POST + JSON`，携带 `X-StarPivot-Token` 与 `Connection: close`（网关单连接只处理一个请求且内部串行排队，不要复用连接或并发请求）。
3. **卓易通容器接入**：容器内 `127.0.0.1` 指向容器自身。须先在「接口」页打开 **「允许局域网/容器访问」**（切换为 `0.0.0.0`）并**重启网关**，再探测宿主机虚拟网卡 IP（Wi-Fi `172.17.1.1` / 个人热点 `172.17.11.1` / 蜂窝网络 `172.17.0.1`）。*已知限制*：部分系统/网络模式下容器 NAT 可能导致 TCP 只到 `SYN_RECV`，此时可改用 PC broker + `hdc rport`。
4. **AI 提示词与 Skill**：指南页提供「一键复制 AI 提示词」按钮，包含端点协议、`/v1/capabilities` 探活、参数约定（如应用接口使用 `bundle` 而非 `bundleName`）及 `uid=2000` 边界。配套 Skill 名为 `starpivot-phone-control`（**发布地址待补充，可搜索 GitHub 关键词 starpivot skill**），地址公布前直接复制指南页的提示词模板即可，效果等价。

### 从电脑访问手机接口

设备上的 `127.0.0.1:18790` 默认只在本机回环监听，直接在电脑敲 `curl http://127.0.0.1:18790/v1/ping` 会报 `connection refused`。从电脑访问请选择以下两种方式之一：

- **方式 1（USB 端口转发，推荐）**：先在设备 App「概览」页连接 `hdcd`，再到「接口」页打开 **HTTP 网关** 开关，然后在电脑运行：
  ```powershell
  hdc fport tcp:18790 tcp:18790
  ```
  随后电脑即可访问 `http://127.0.0.1:18790`（例如 `curl -X POST http://127.0.0.1:18790/v1/ping`）。**注意**：返回 JSON 中的 `broker` 字段**必须为 `true`** 才能执行控制接口（`broker: false` 表示设备端还没连上 `hdcd`，此时除 `/v1/ping` 和 `/v1/capabilities` 外均返回 `code: -1`）。
- **方式 2（局域网直连）**：在手机 App「接口」页开启 **「允许局域网/容器访问」**（切换为 `0.0.0.0`）并点 **「立即重启」**（或重新激活后台），电脑与手机处于同一局域网后，通过 `http://<手机局域网IP>:18790` 访问（除 `/v1/ping` 外均需携带请求头 `X-StarPivot-Token`，同样要求 `broker` 为 `true`）。

主要端点（共 45 条，完整列表见 App「接口」页）：

```
/v1/ping                 /v1/capabilities        /v1/device
/v1/shell *              /v1/screen/capture      /v1/screen/tap|swipe|key|text
/v1/ui/dump              /v1/screen/wake|unlock  /v1/process/list|kill|detail
/v1/file/list|read|base64|write|remove
/v1/app/list|detail|start|stop|install|uninstall|clean|shared|patch
/v1/log/events|hilog|crash|crashDetail
/v1/device/params|storage|top|udid|memory|cpu|cpufreq|cluster
/v1/net/sockets|iface|traffic|http
```

`*` `/v1/shell` **默认关闭**，需在「接口」页的「高危端点」开关里显式打开；打开后每次调用都会写审计日志。

`/v1/screen/unlock` 的 PIN 只读本机 preferences 键 `unlockPin`，**必须先在「接口」页的「解锁 PIN」输入框保存一次**，
否则固定返回「本机未保存 PIN」。PIN 不接受任何请求入参。

### 后台存活（1.2.7.26 重写）

这一版把后台从"靠系统施舍"改成"靠自己站住"，机制换了一次。

#### 进程隔离：网关从主界面里拆出来

`entry/src/ohosTest/module.json5` 给后台工作模块声明了独立的 `process`。后台网关
不再是主界面的一部分，两者生命周期解耦：

- 锁屏：屏幕冻结策略作用在 UI 进程上，网关不受牵连；
- 划掉主界面：sceneboard 发 `ClearSession` 清的是 UI 的任务栈，网关在自己的进程里继续跑。

这是"锁屏重开"和"划掉还活"两条承诺的共同底座。

#### `aa test` 的 `-w` 参数：为什么改为 `MAX_RUN_SECONDS`（43200 秒）

后台进程由 `aa test` 拉起。上游曾将 `WORKER_WAIT` 设过三个值，本版已定位并修正为 `MAX_RUN_SECONDS`：

| `-w` | 结果 |
|---|---|
| `3` | 后台进程还没启动完就被判超时，服务起不来 |
| `8` | 上游原取值；但本版 `HeadlessWorker` 启动网关前最多执行 6 次 `Driver.create()` 重试（最长约 42 秒），`8` 秒会**提前强杀 worker** |
| `43200` | `MAX_RUN_SECONDS`（12 小时，**本版当前取值**），避免初始化阶段被提前收走；若框架未自动接管 `uitest start-daemon`，由 `launchCommand` 匹配 `<bundle>:worker` 兜底拉起 |

同时，`BackgroundHost` 与 `HeadlessWorker` 统一使用 `getApplicationContext().filesDir` 读写心跳与停止文件，`HeadlessWorker` 通过 `createModuleContext('entry')` 读取主模块 preferences；激活流程也保留了每 0.5 秒轮询 `pidof`、探到即继续的逻辑。

#### 长时任务保活：仍然保留，但不再是前提

概览页顶部那张**后台保活**卡片还在，打开仍会尝试申请系统的长时任务。

**必须知道的变化**：系统会对反复申请失败的 uid 施加封禁，返回

```
9800005  Malicious long-running tasks are not allowed to continue applying.
CONTINUOUS_TASK: uid: <应用uid> is disable request
```

`taskKeeping` / `multiDeviceConnection` / `dataTransfer` 三种模式全被拒。这是 uid 级
的系统禁用，应用层面无法绕过。开关会如实显示失败原因。

**但这不再影响后台存活**——网关靠进程隔离站住，不依赖长时任务通道。

#### 加强后台

同一张卡片里的**加强后台**开关保留原语义：每 15 秒自检，网关进程掉了就重新拉起；
AbilityStage 启用 `appRecovery`（`ALWAYS_RESTART`），崩溃或冻屏被系统终止后自动重启。

边界照实说：HarmonyOS 不允许第三方应用在被用户手动清除后自行拉起。加强后台覆盖的是
崩溃、冻屏、系统资源管控终止；被手动清除时由下次打开恢复网关。

设置面板底部的**关闭星枢**语义不变：二次确认后依次停长时任务、停本地网关、退出应用。

---

## 三、构建与运行

> **第一次接触鸿蒙 / 没装过 DevEco？** 先看 [`docs/快速开始.md`](docs/快速开始.md)，
> 里面是从「下载 DevEco」到「截图成功」的 8 步手把手流程；本节的步骤假设你已经装好环境。

### 环境

- DevEco Studio（自带 SDK、Node、hvigor、JBR）
- 一台 API 12+ 的 HarmonyOS 设备，或模拟器

### 构建

```powershell
# DevEco 安装路径不在默认位置时先指定
$env:DEVECO_HOME = "D:\Program Files\Huawei\DevEco Studio"

.\build.ps1            # debug
.\build.ps1 -Release   # release（剥调试符号，体积约降 40%）
```

产物：`entry\build\default\outputs\default\entry-default-unsigned.hap`

也可以用 DevEco Studio 直接打开工程、登录华为账号做自动签名后 Run。

### 安装方式

当前主包 `StarPivot-1.2.7.26-signed.hap`（**1,214,214 字节**，包名 `com.starpivot.xs`，内置 `entry_test` 工作模块；**发布包见 GitHub Releases 附件**，仓库 `.gitignore` 已忽略 `*.hap`）已使用华为 AGC **release** 证书签名：

- **签名有效期**：`2026-12-06 ~ 2029-12-06`（1096 天）
- **签名类型**：华为 AGC `release`（**无设备 UDID 绑定限制**）
- **覆盖升级注意**：包名已从 `com.starpivot.xs` 变更为 `com.starpivot.xs`，且换签名链不能覆盖升级，装机前请先卸载旧版（卸载会清掉 token、hdc key、PIN、主题、端口配置，建议先记录）。
- **本次重构建（2026-12-06 20:12）**：为合入「接口」页「解锁 PIN」输入框与 AI 指南页 Skill 文案，主包在 `buildMode=release` 下重编译、重内嵌 worker（签名后实际 **`768,867 B`**，sha256 `2c64b256…`，与包内 `starpivot-worker.json` 清单一致）并重签，`verify-app success`；SHA256 `9D588909C1B8684C72C3E407D6B00DCCC68DF971D167E5862A8D3FA6D228890D`。

按你的条件选择安装方式：

| 方式 | 怎么做 | 能用到什么 |
|---|---|---|
| **直接 `hdc` 安装当前发布包** | 从 GitHub Releases 附件下载 HAP → 先卸载旧版 → `hdc install -r StarPivot-1.2.7.26-signed.hap` → 打开 App →「接口」页开网关 →「后台」页点「激活后台」 | 全部网关功能与独立进程后台 |
| **自备华为签名重签 / 小白调试助手** | 若本机仍报「应用来源不受信任」或应用内自装被拒（`9568257`），用你自己的华为账号通过小白调试助手依次重签安装主包与 worker，或用 `tools/resign-hap.py` 重签 | 主包与工作模块同签名，完整后台常驻 |
| **源码构建直签** | 在 DevEco Studio 登录华为账号自动签名，或 `./scripts/build-all.sh --sign --release --signkit=my-kit` | 从源码自签构建 |

手动换签名链重签（无需重新编译）：

```sh
# A. 只重签独立的后台模块（手动安装 worker 时用）
python3 tools/resign-hap.py --worker-only --hap worker-1.2.7.26.hap \
  --cer debug.cer --p7b debug.p7b --keystore debug.p12 --alias debugKey

# B. 重签主包（含内置 worker，一步完成内外两层重签）
python3 tools/resign-hap.py --hap StarPivot-1.2.7.26-signed.hap \
  --cer debug.cer --p7b debug.p7b --keystore debug.p12 --alias debugKey

# C. 从源码构建时直接用你的材料
./scripts/build-all.sh --sign --release --signkit=my-kit
```

> **后台模块是独立的附加模块**（`entry_test`，签名后实际 **`768,867 B`**，约 751 KB）。若只装主包而不装/不启用 worker，仅靠「概览」页长时任务在部分系统上会被 `9800005`（uid 禁用）拒绝且划卡即停。完整步骤见 [`docs/华为设备签名指引.md`](docs/华为设备签名指引.md)。

### PC broker（可选）

```powershell
cd pc-broker
node broker.js          # 监听 127.0.0.1:18791
.\cli.ps1 status        # 查看状态；详细用法见 cli.ps1 头部注释
```

电脑侧需要 `hdc` 在 PATH 中，且设备已 `hdc list targets` 可见。

---

## 四、目录结构

```
.
├─ AppScope/                 应用级配置与图标
├─ entry/                    主模块（ArkTS / Stage 模型）
│  └─ src/main/ets/
│     ├─ common/ApiServer.ets    本地 HTTP 网关（含令牌校验、体积上限、审计）
│     ├─ common/Gateway.ets      能力封装，PC / 本机两条通道统一
│     ├─ common/LocalHdc.ets     免电脑直连 hdcd 的协议实现
│     ├─ common/Broker.ets       PC broker 客户端
│     ├─ common/KeepAlive.ets    后台保活（multiDeviceConnection / dataTransfer / taskKeeping 三级尝试）
│     ├─ pages/Index.ets         全部界面
│     └─ entryability/           入口 Ability
├─ hvigor/                   构建工具配置
├─ pc-broker/                电脑侧 broker（Node.js）
├─ release/                  发行签名脚本（sign-release.ps1；.hap 发布包见 GitHub Releases 附件）
├─ docs/                     文档（快速开始 / 开发者接口文档 / 后台运行 / 签名指引 / FAQ / 发行说明等）
├─ XS工具箱/                 配套客户端源码（独立工程，需单独构建；包名 com.starpivot.tools.xs，非规范全小写）
├─ shizuku-stub/             Shizuku 兼容模块（Android 存根源码，Kotlin）
├─ starbridge/               星桥 SDK（HAR，Shizuku 形状的 ArkTS API）
├─ build.ps1                 构建脚本（-Release 出发行包）
├─ XS-UI-设计规格文档.md      配色、字号、间距规范
├─ README.md / CHANGELOG.md / SECURITY.md / LICENSE
```

---

## 五、权限

1.2.2 起清单中声明了四条（1.2.1 只有 `INTERNET` 一条）；自 1.2.7.17 起长时任务已移除 `location` 模式，后两条仅为历史保留声明：

| 权限 | 级别 | 说明 |
|---|---|---|
| `ohos.permission.INTERNET` | normal | HTTP 网关、socket 回环、broker 通信 |
| `ohos.permission.KEEP_BACKGROUND_RUNNING` | normal | 申请长时任务，后台保活的前提 |
| `ohos.permission.APPROXIMATELY_LOCATION` | user_grant | 1.2.2 遗留声明（1.2.7.17 起 `KeepAlive.ets` 已不再请求此权限，也不启动定位模式） |
| `ohos.permission.LOCATION` | user_grant | 同上；当前长时任务仅依次尝试 `multiDeviceConnection` → `dataTransfer` → `taskKeeping` |

`EntryAbility` 的 `backgroundModes` 仍保留 `["taskKeeping","location","dataTransfer"]` 声明，但 `common/KeepAlive.ets` 已明确将 `location` 从 `MODES` 移除（实测 `startBackgroundRunning(ctx, ['location'], ...)` 会挂起等待授权弹窗），运行时**不申请定位授权、不调用 `startLocWatch()`，也不读取、存储或上传任何坐标**。相关代码均可在 `common/KeepAlive.ets` 逐行审计。

以下是**刻意没有**声明的：

- `WRITE_IMAGEVIDEO`：保存截图走安全控件 `SaveButton` 的临时授权，不需要受限权限；
- `GET_NETWORK_INFO`：工程内没有 `connection.*` 调用，声明了属于清单不诚实，已移除；
- `READ_PASTEBOARD`：剪切板只写不读。

---

## 六、安全边界与使用范围

- 本工具的全部能力都限制在 **uid=2000(shell)** 的 DAC 权限内，**不具备** root、绕过签名校验、
  修改系统分区、跨应用读私有目录的能力；相关路径实测返回 `EACCES` / `ENOENT`。
- 本地网关默认只监听 `127.0.0.1`（若在「接口」页开启「允许局域网/容器访问」则监听 `0.0.0.0`），靠令牌鉴权；**仍视为高敏感服务**——任何拿到令牌的应用或局域网设备都能调用。
  请勿在不受信任的设备上长期开启，用完关掉。`/v1/shell` 默认关闭。
- 「接口」页的解锁 PIN 存在本应用的 preferences（键 `unlockPin`）里，只用于本机自动化，
  不通过任何接口对外提供；`/v1/screen/unlock` 只读它，不接受请求体传入。
- 请仅在自己的设备上使用。用于他人设备前请取得明确授权，并遵守当地法律与平台条款。

---

## 七、已知限制

1. **虚拟屏不可用**：`ohos.permission.ACCESS_VIRTUAL_SCREEN` 属于 `system_basic` 级别权限，个人开发者签名 profile 的 `allowed-acls` 恒为空，声明后无法安装，系统报错 `9568289`。
2. **卓易通容器网络隔离**：即使开启「允许局域网/容器访问」（`0.0.0.0`），容器 NAT 在部分系统/网络模式下仍可能导致 TCP 握手只停在 `SYN_RECV`，此时可改走 PC broker + `hdc rport`。
3. **`/v1/shell` 默认关闭**：需在「接口」页手动打开才可调用；主包本体只保留「终端」，其余工具界面在 `XS工具箱`（独立工程，**仓库内无构建产物、需自行构建**）。
4. 工程不内置私钥签名材料，自行构建的 HAP 需按自身证书重签；应用图标为占位图（首字色块）。
5. 终端没有 PTY，不支持 `vi`、`top` 这类交互式/持续刷新程序；输出为整段返回，非流式。
6. 接口详细协议以 [`docs/开发者接口文档.md`](docs/开发者接口文档.md) 与 `ApiServer.ets` 为准。
7. 原上游真机仅在 MatePad 11.5 S（SLG-W50，OpenHarmony 7.0.0.111，API 26）上实测；其它机型未全面验证。
8. 后台保活长时任务在部分系统上会被 `9800005`（uid 禁用）拒绝，后台存活应依赖独立 `:worker` 进程。
9. 构建工程的**全路径不能含中文**（hvigor 限制，报 `00306003 Invalid project path`）。放在中文目录里请先改名成纯英文路径再构建。

---

## 八、文档索引

| 文档 | 什么时候看 |
|---|---|
| [`docs/快速开始.md`](docs/快速开始.md) | 第一次跑这个项目，从装 DevEco、开网关到测通接口 |
| [`docs/开发者接口文档.md`](docs/开发者接口文档.md) | 完整 45 条 HTTP 接口协议、`/v1/capabilities`、分档超时与接入细节 |
| [`docs/后台运行.md`](docs/后台运行.md) | 无界面 `entry_test` worker 机制、心跳路径与 `MAX_RUN_SECONDS` 说明 |
| [`docs/华为设备签名指引.md`](docs/华为设备签名指引.md) | 个人开发者 ACL 限制、release 签名与自签重签步骤 |
| [`docs/发行说明-1.2.7.26.md`](docs/发行说明-1.2.7.26.md) | 1.2.7.26-hdctool 完整变更、修复列表与已知限制 |
| [`docs/名词解释.md`](docs/名词解释.md) | 不懂 HDC / hdcd / uid=2000 / HAP / profile 是什么意思 |
| [`docs/常见问题.md`](docs/常见问题.md) | 装不上、连不上、卓易通 `SYN_RECV`、虚拟屏 `9568289`、`/v1/shell` 报错 |
| [`docs/接口调用.md`](docs/接口调用.md) | 常用接口快速示例（curl / ArkTS / Python） |
| [`XS-UI-设计规格文档.md`](XS-UI-设计规格文档.md) | 要改界面配色 / 字号 / 间距 |

---

## 九、许可

MIT，见 [LICENSE](LICENSE)。

第三方组件：仅使用 HarmonyOS 系统 Kit（ArkUI / NetworkKit / CoreFileKit / ArkData / CryptoArchitectureKit 等），
无外部 npm / ohpm 运行时依赖。`pc-broker` 仅使用 Node.js 内置模块。

并入的 `shizuku-stub/` 中，AIDL 接口派生自 RikkaApps/Shizuku-API（MIT，Copyright (c) 2021 RikkaW），
完整的第三方许可与版权声明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
`starbridge/` 与本次新增宿主代码随星枢以 MIT 贡献。

---

*作者：天狼星蚀（GitHub: [XiotenStellar67](https://github.com/XiotenStellar67)）*
