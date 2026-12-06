# StarPivot · 星枢

> 把 HarmonyOS 的 **HDC / hdc shell（设备端 uid=2000 shell）** 能力封装成一套本地 HTTP 接口，
> 供设备上的其它应用调用；自带界面，1.2.2 起本体只保留终端，其余工具能力由随版本发布的
> **XS工具箱（`com.StPvt.tools.xs`）** 演示并调用。

**包名** `com.starpivot.xs` ｜ **版本** 1.2.7.26（versionCode 10020096）｜ **平台** HarmonyOS / OpenHarmony，API 12+，编译 SDK 26

**下载**：[v1.2.7.26 Release](https://github.com/XiotenStellar67/StarPivot/releases/tag/v1.2.7.26) ｜
`StarPivot-1.2.7.26-signed.hap`（1.14 MB）+ `XSTools-1.0.0-signed.hap`（659 KB，配套界面） ｜
官网 [starpivot.shoumen.wang](https://starpivot.shoumen.wang/)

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

界面底栏四项：**概览 / 功能 / 接口 / 关于**。**1.2.2 起「功能」页只剩「终端」一项**，
其余六个工具页（屏幕 / 进程 / 文件 / 应用 / 解锁 / 诊断）整体下放到独立客户端
**XS工具箱（`com.StPvt.tools.xs`）**，走同一套本地 HTTP 接口，网关侧能力一个都没少。

下表列的是**网关能力**，不是界面菜单：

| 子页 | 能力 |
|---|---|
| 屏幕 | 截屏（可指定宽高）、点击、滑动、按键、文本输入、UI dump、保存到相册（走 SaveButton 临时授权） |
| 进程 | 进程列表、详情、强停 |
| 文件 | 目录浏览、读取、写入、删除 |
| 应用 | 应用列表/详情、启动、强停、安装、卸载、清缓存、共享库、quickfix 状态 |
| 解锁 | 亮屏 → 上滑 → PIN 输入（PIN 只存本机，不接受外部传入） |
| 诊断 | DFX 固定只读用例、崩溃列表/详情、沙箱隔离对照探测 |
| 终端 | 任意 shell 命令，自带 cwd 维持、历史 50 条、输出上限 200 KB、单条 30 秒超时 |

### XS工具箱（同版本发布的第二个 App）

XS工具箱 是一个纯客户端：只有一个 `ohos.permission.INTERNET`，不含任何 shell / hidumper 代码，
所有动作都发给本机 `127.0.0.1` 上的 StarPivot 网关执行。界面与星枢本体同款（无概览页）：
宽屏左侧栏 / 窄屏底栏，一级入口是 功能 / 连接 / 关于，功能页含 屏幕 / 进程 / 文件 / 应用 / 解锁 / 诊断 / 终端。
首次启动没配过令牌时会直接停在「连接」页，填端口 + 令牌即可，配置存在自己的 preferences 里。

源码与发行包在仓库同级目录 `XS工具箱/`，说明见该目录的 `README.md`。

**本地 HTTP 网关**：默认 `127.0.0.1:18790`，除 `/v1/ping` 外全部要求请求头 `X-StarPivot-Token`。
令牌首次启动随机生成并持久化，可在「接口」页查看/复制。

主要端点（共 45 条，完整列表见 App「接口」页）：

```
/v1/ping                 /v1/capabilities        /v1/device
/v1/shell *              /v1/screen/capture      /v1/screen/tap|swipe|key|text
/v1/ui/dump              /v1/process/list|kill|detail
/v1/file/list|read|base64|write|remove
/v1/app/list|detail|start|stop|install|uninstall|clean|shared|patch
/v1/log/events|hilog|crash|crashDetail
/v1/device/params|storage|top|udid|memory|cpu|cpufreq|cluster
/v1/net/sockets|iface|traffic|http
```

`*` `/v1/shell` **默认关闭**，需在「接口」页的「高危端点」开关里显式打开；打开后每次调用都会写审计日志。

### 后台存活（1.2.7.26 重写）

这一版把后台从"靠系统施舍"改成"靠自己站住"，机制换了一次。

#### 进程隔离：网关从主界面里拆出来

`entry/src/ohosTest/module.json5` 给后台工作模块声明了独立的 `process`。后台网关
不再是主界面的一部分，两者生命周期解耦：

- 锁屏：屏幕冻结策略作用在 UI 进程上，网关不受牵连；
- 划掉主界面：sceneboard 发 `ClearSession` 清的是 UI 的任务栈，网关在自己的进程里继续跑。

这是"锁屏重开"和"划掉还活"两条承诺的共同底座。

#### `aa test` 的 `-w` 参数：为什么是 8 秒

后台进程由 `aa test` 拉起。这个值改过三次：

| `-w` | 结果 |
|---|---|
| `3` | 后台进程还没启动完就被判超时，服务起不来 |
| `8` | 后台进程约 5 秒就绪，留 3 秒余量刚够收尾 —— **当前取值** |
| `43200` | `aa test` 挂 12 小时永不收尾，`uitest start-daemon` 永不接管 |

`8` 是两个失败模式之间唯一可用的窗口。

配套地，激活流程从固定 `sleep 6` 改成每 0.5 秒轮询 `pidof`，探到立刻继续。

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

### 安装

发布包是 **OpenHarmony 社区签名**（`com.starpivot.xs`）。它能通过 `hdc` 调试通道
装上，但**华为商用设备的 bms 只信任华为 CA** —— 应用内「安装工作模块」这条路要求
主包与工作模块用**同一套你自己的华为签名**，社区链必然被拒（`9568257`）。

三种装法，按你的条件选：

| 方式 | 怎么做 | 能用到什么 |
|---|---|---|
| **小白调试助手**（推荐） | 登录你自己的华为账号 →「选择 HAP」装主包 → 再装 `worker-x.y.z.hap`（顺序不能反）。自动重签，不用 DevEco/SDK/命令行 | 全部功能，含「后台常驻」 |
| **hdc 命令行** | `hdc install -r StarPivot-x.y.z-signed.hap`，再 `hdc install worker-x.y.z.hap` | 大部分机型可用；worker 被拒则按下面重签它 |
| **长时任务** | 只装主包，「概览」页打开后台常驻 | 后台不被冻结；**划卡即停** |

换签名链（用你自己的证书重签内外两层）有两种做法，都不需要重新编译：

```sh
# A. 只重签独立的后台模块（手动安装 worker 的场景，最常见）
python3 tools/resign-hap.py --worker-only --hap worker-1.2.7.2.hap \
  --cer debug.cer --p7b debug.p7b --keystore debug.p12 --alias debugKey

# B. 重签主包（含内置 worker，不手动装 worker 时用）
python3 tools/resign-hap.py --hap StarPivot-1.2.7.2-signed.hap \
  --cer debug.cer --p7b debug.p7b --keystore debug.p12 --alias debugKey

# C. 从源码构建时直接用你的材料
./scripts/build-all.sh --sign --release --signkit=my-kit
```

> **后台模块是独立的附加模块**（`worker-x.y.z.hap`，约 740 KB），可以单独下载、单独
> 重签、单独安装 —— 不必让 app 自己在机内搬运。应用没法给自己签名，这条路才是
> 一次成功的：主包先装，worker 后装，两者签名一致。

> ⚠️ 换签名链等于换应用身份：新包**不能覆盖升级**社区签名的旧包，必须先卸载，
> 卸载会清掉 token、hdc key、PIN、主题、端口配置。完整步骤见
> [`docs/华为设备签名指引.md`](docs/华为设备签名指引.md)。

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
│     ├─ common/KeepAlive.ets    后台保活（taskKeeping / location / dataTransfer 三级降级）
│     ├─ pages/Index.ets         全部界面
│     └─ entryability/           入口 Ability
├─ hvigor/                   构建工具配置
├─ pc-broker/                电脑侧 broker（Node.js）
├─ release/                  1.2.2 发行产物（HAP + 发行说明）
├─ docs/                     零基础文档（快速开始 / 名词解释 / FAQ / 接口调用 / 更新说明）
├─ build.ps1                 构建脚本（-Release 出发行包）
├─ XS-UI-设计规格文档.md      配色、字号、间距规范
├─ README.md / CHANGELOG.md / SECURITY.md / LICENSE
```

---

## 五、权限

1.2.2 起共四条（1.2.1 只有 `INTERNET` 一条）：

| 权限 | 级别 | 用途 |
|---|---|---|
| `ohos.permission.INTERNET` | normal | HTTP 网关、socket 回环、broker 通信 |
| `ohos.permission.KEEP_BACKGROUND_RUNNING` | normal | 申请长时任务，后台保活的前提 |
| `ohos.permission.APPROXIMATELY_LOCATION` | user_grant | 仅用于拿到 `location` 类型长时任务 |
| `ohos.permission.LOCATION` | user_grant | 同上；用户拒绝时保活自动降级到 `dataTransfer` |

后两条只在 `EntryAbility` 的 `backgroundModes: ["taskKeeping","location","dataTransfer"]` 下使用，
定位精度设为 `LOW_POWER`、间隔 60 秒，**回调里只累加计数，不读取、不存储、不上传任何坐标**。
相关代码只有 `common/KeepAlive.ets` 一个文件，可逐行审计。

以下是**刻意没有**声明的：

- `WRITE_IMAGEVIDEO`：保存截图走安全控件 `SaveButton` 的临时授权，不需要受限权限；
- `GET_NETWORK_INFO`：工程内没有 `connection.*` 调用，声明了属于清单不诚实，已移除；
- `READ_PASTEBOARD`：剪切板只写不读。

---

## 六、安全边界与使用范围

- 本工具的全部能力都限制在 **uid=2000(shell)** 的 DAC 权限内，**不具备** root、绕过签名校验、
  修改系统分区、跨应用读私有目录的能力；相关路径实测返回 `EACCES` / `ENOENT`。
- 本地网关只监听 `127.0.0.1`，靠令牌鉴权；**仍视为高敏感服务**——任何拿到令牌的本机应用都能调用。
  请勿在不受信任的设备上长期开启，用完关掉。`/v1/shell` 默认关闭。
- 「解锁」页的 PIN 存在本应用的 preferences 里，只用于本机自动化，不通过任何接口对外提供。
- 请仅在自己的设备上使用。用于他人设备前请取得明确授权，并遵守当地法律与平台条款。

---

## 七、已知限制

1. 工程不内置签名材料，HAP 需自行签名。
2. 应用图标为占位图（首字色块）。
3. 终端没有 PTY，不支持 `vi`、`top` 这类交互式/持续刷新程序；输出为整段返回，非流式。
4. `targetSdkVersion` 未显式配置（沿用 compatible 值），构建会有一条 hvigor 提示。
5. 接口文档以 `docs/接口调用.md` 与 `ApiServer.ets` 为准；接口页的内联说明为速查版。
6. 仅在 MatePad 11.5 S（SLG-W50，OpenHarmony 7.0.0.111，API 26）上实测；其它机型未验证。
7. 后台保活在平板上走的是 `location` 类型长时任务，必须有定位授权；`taskKeeping` 在非 PC 设备上缺少 ACL 权限，属正常失败，不是 Bug。
8. 构建工程的**全路径不能含中文**（hvigor 限制，报 0306003 Invalid project path）。放在中文目录里请先改名成纯英文路径再构建。

---

## 八、文档索引

| 文档 | 什么时候看 |
|---|---|
| [`docs/快速开始.md`](docs/快速开始.md) | 第一次跑这个项目，从装 DevEco 开始 |
| [`docs/名词解释.md`](docs/名词解释.md) | 不懂 HDC / hdcd / uid=2000 / HAP / profile 是什么意思 |
| [`docs/常见问题.md`](docs/常见问题.md) | 装不上、连不上、401、`Permission denied`、签名报错 |
| [`docs/接口调用.md`](docs/接口调用.md) | 要在自己的应用或脚本里调它的接口 |
| [`docs/更新说明-相对1.2.0.md`](docs/更新说明-相对1.2.0.md) | 想知道 1.2.1 相对上一版改了什么 |
| [`docs/更新说明-相对1.2.1.md`](docs/更新说明-相对1.2.1.md) | 想知道 1.2.2 相对上一版改了什么（后台保活） |
| [`XS-UI-设计规格文档.md`](XS-UI-设计规格文档.md) | 要改界面配色 / 字号 / 间距 |
| [`docs/更新说明-相对1.2.1.md`](docs/更新说明-相对1.2.1.md)「一之四」 | 为什么功能页只剩终端、XS工具箱 怎么连 |

---

## 九、许可

MIT，见 [LICENSE](LICENSE)。

第三方组件：仅使用 HarmonyOS 系统 Kit（ArkUI / NetworkKit / CoreFileKit / ArkData / CryptoArchitectureKit 等），
无外部 npm / ohpm 运行时依赖。`pc-broker` 仅使用 Node.js 内置模块。

---

*作者：天狼星蚀（GitHub: [XiotenStellar67](https://github.com/XiotenStellar67)）*
