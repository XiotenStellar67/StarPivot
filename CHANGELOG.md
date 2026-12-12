> 面向使用者的完整对比（含行为变化与升级注意）见各版本的 `docs/更新说明-相对X.md`。

## 1.2.7.33 — 2026-12-12

- 基线：上游 v1.2.7.32（commit `b824f414`）
- **新增：调用授权（AuthGrants / AuthGuard）**

  令牌只证明「对方知道口令」，证明不了「对方是谁」——同机任何读到令牌的应用都能冒充星枢自己调全部接口。这一版补上身份维度。

  - 能力分组 16 项（`info` / `screen_read` / `screen_write` / `device_read` / `net_read` / `log_read` / `proc_read` / `proc_kill` / `file_read` / `file_write` / `app_read` / `app_ctrl` / `app_install` / `shell` / `net_fetch` / `auth_admin`），授权粒度 = 调用方 × 分组
  - 端点 → 分组是固定映射（`capOfPath`）。**未分类端点默认拒绝**（fail-closed），避免新增端点忘了分类就默认全开
  - 危险分组（`shell` / `file_write` / `app_install` / `proc_kill` / `net_fetch` / `auth_admin`）即便已授权，**每次调用仍需用户手动批准**
  - 授权有有效期（仅此一次 / 15 分钟 / 1 小时 / 8 小时 / 1 天 / 7 天），过期即失效
  - 未授权请求立刻回 403 并登记待确认队列，**不阻塞串行队列**（不重蹈 #2 一次卡住全员超时的覆辙）；用户 60 秒不处理即作废，作废即拒绝
  - 审计流水 200 条环形记录（allow / deny / expire / revoke / each-confirm）
  - 端点：`/v1/auth/{self,pending,list,audit,approve,deny,revoke,revokeAll}`；`/v1/ping`、`/v1/capabilities`、`/v1/auth/self` 归 `info` 分组，探活不会触发弹窗
  - 授权总开关关闭 = **全部拒绝**（不是全部放行）
- **新增：免责声明（8 条，关于页常显不折叠）**

  自担风险 / 能力边界与越权声明 / 数据与隐私 / 第三方调用与授权 / 不可用于违规用途 / 设备损坏风险 / 无保修与责任限制 / 第三方组件与商标。
- **新增：星枢「授权」页（一级导航第 5 项）**

  总开关、待确认弹窗（显示调用方、能力名、方法路径、请求体摘要、时长档位）、已生效授权列表（可单项撤销 / 全部撤销）、能力分组说明、审计流水。

  同时如实标注身份识别的真实限度：本机回环下拿不到对端包名，判定依据是调用方自报的名字（`X-StarPivot-Caller` 或 `User-Agent`），同机应用冒用同名会继承授权。
- **新增：XS工具箱授权自检**

  「连接」页可一键自检：星枢总开关状态、当前已获得哪些基础能力。请求头自报 `X-StarPivot-Caller: XS工具箱`，403 时把星枢的中文提示原样透传并标注「本次操作未执行」。
- **修复：侧载失败的 3 个根因（1.2.7.32 用户反馈 9568322）**

  - `sign/profile.json` 的 `type: debug` → `release`（配套 `distribution-certificate`）
  - `acls.allowed-acls: [""]` → `[]`、`permissions.restricted-permissions: [""]` → `[]`（空字符串会被当成「申请了名为空的受限权限」直接校验失败）
  - worker 改为独立 HAP 分发，不再内嵌进主包 rawfile（内嵌会打乱 `.app` 容器里 `entry → entry_worker` 的顺序，触发 `checkBundleTypeConsistency` 报错）
- **修复：worker 模块在本地 SDK 上编不出包**

  `sdkMinorApiVersion` / `sdkPatchApiVersion`（@since 26.0.0）与 `backgroundTaskManager.ProgressInfo` / `DataTransferProgress` / `updateDataTransferProgress`（@since 26.0.1）在 API 18 SDK 里没有声明，而 ArkTS 同时禁止 namespace 取下标、结构转换与 `JSON.stringify`。判据改为编译期常量：本构建恒不支持进度上报，长时任务只依赖系统默认策略——与原代码在低版本系统上的分支行为一致。若要恢复高版本路径，需用 API 26.0.1+ SDK 重新编译该模块。
- **修复：`Index.ets` 隐式 `any`**

  `const di = await Gateway.deviceInfo()` 补上 `ExecResult` 类型标注（基线遗留，ArkTS `arkts-no-any-unknown` 拦截）。
- **依赖**：XS工具箱的 `@ohos/hamock` 从 `1.0.1-rc2`（仓库已不存在）改为 `1.0.0`。

## 1.2.7.26 — 2026-12-06

- 基线：上游 v1.2.7.26（commit `c9ed049`，2026-12-06 15:41）
- 迁移的 3 项关键修复：
  - `ApiServer`：字节级 HTTP 请求解析（修中文请求体卡死 15 秒）、16KB `ArrayBuffer` 分片响应（修 >74KB 截断）、按端点分档超时（18/35/50/65/95 秒）
  - `LocalHdc`：`abortSeq` 取消机制、帧头大端解析修正（`protoLen` 5-6 字节、`dataSize` 7-10 字节）、`discover` 清理多余 socket
  - `Gateway`：新增 `reset()` 与 `isQuickAlive()`
- 修复的 6 个上游既有 Bug：
  - `BackgroundHost` 与 `HeadlessWorker` 心跳/停止文件目录错位（统一使用 `getApplicationContext().filesDir`）
  - `WORKER_WAIT` 从 8 秒改为 `MAX_RUN_SECONDS`（43200 秒，避免提前杀死正在重试 `Driver.create()` 的 worker）
  - `HeadlessWorker` 传 `entry_test` 上下文导致 `preferences` 隔离（改用 `createModuleContext('entry')`）
  - `LocalHdc.rawExec` 带 `endMark` 时仍被 700ms `idleLimit` 早退截断
  - `LocalHdc.discover` 多端口命中或 `abort` 时泄漏 `TCPSocket`
  - `ApiServer` 超时后 `routeP` 及异步 `close()` 等未捕获的 Promise rejection
- 新增：
  - 「AI 指南」页（底栏中间突出按钮，tab 索引 3），含鸿蒙 App 接入、卓易通接入、可复制 AI 提示词、skill 说明
  - 「接口」页监听地址开关「允许局域网/容器访问」（默认关 `127.0.0.1`，可开 `0.0.0.0`，存 preferences 键 `listenAll`，切换需重启网关）
  - `.gitignore`
- 变更与发行信息：
  - 包名：`com.starpivot.xs` → `com.starpivot.xs`，`vendor`：`mahaohang`，`versionName`：`1.2.7.26`，`versionCode`：`10020096`
  - 签名：华为 AGC `release` 签名（有效期 2026-12-06 ~ 2029-12-06，1096 天，无设备限制），主包大小 `1,214,214` 字节（含内嵌 worker `768,867 B`），SHA256 `9D588909C1B8684C72C3E407D6B00DCCC68DF971D167E5862A8D3FA6D228890D`（**发布包见 GitHub Releases 附件**，仓库默认忽略 `*.hap`）
- 收尾修复（同日 20:12 重构建）：
  - 「接口」页新增 **「解锁 PIN」** 输入框（存 preferences 键 `unlockPin`，含「保存 / 清除」与「已保存 / 未保存」状态提示），修复 `/v1/screen/unlock` 因主包删除 `UnlockTab` 而无法设置 PIN 的断链
  - AI 指南页「3. 配套 Skill」去掉打不开的占位仓库 URL（形如 github.com/…/starpivot-phone-control），改为中性表述（发布地址待补充，可搜索 GitHub 关键词）
  - `docs/接口调用.md` 全量重写：45 条端点逐条对账（补齐 `/v1/capabilities`、`/v1/device/cluster`、`/v1/file/base64`），补监听地址开关（`listenAll`）说明与超时表
  - README / 常见问题 / 开发者接口文档 / XS工具箱 README 同步 PIN 入口与 XS工具箱「需单独构建、包名非全小写」说明
- 已知限制：
  - 虚拟屏不可用（`ACCESS_VIRTUAL_SCREEN` 为 `system_basic`，个人开发者 `allowed-acls` 恒为空，安装报 `9568289`）
  - 卓易通容器在部分网络模式下即使打开监听开关，容器 NAT 仍可能导致 TCP 只到 `SYN_RECV`
  - `/v1/shell` 默认关闭，需手动打开；主包只保留终端，其余工具在 `XS工具箱`（独立工程，仓库内无构建产物，需自行构建）

## 1.2.7.3 — 2026-12-06

**修掉「worker 装了却没用」的逻辑错误。** 旧版点「激活后台」先跑 `ensure()`，其快速路径要求
`回执哈希 == 清单哈希 && bm dump 的 versionCode == 清单 versionCode`。手动装的 worker
既没有回执、版本号也可能差一位，于是每次都判「没装」→ 去机内自装 → 信任根必拒 → 激活失败。

- `isInstalled()`：只要 `bm dump` 查得到 `entry_test` 就算装着，不看回执、不看 versionCode
- `ensure()` 新增 `allowSelfInstall=false`：没装就直接说清楚，不再搬 750 KB 后被拒
- 后台页只留「激活后台」一个按钮，「安装工作模块」移除
- 机制说明同步改写

## 1.2.7.2 — 2026-12-06

- **安装工作模块改走 quietstart 的裸装路径**：`bm install -p <path>` 提到第一路，
  `-d` 降为第二路，`-d -u 100` 第三路。1.2.7 把三路全绑死 `-d`，导致能在重签包上
  跑通的裸命令从未被执行，也就看不到反证。
- 判定改用 `/install bundle successfully/i`，无失败关键字则交给 `bm dump` 复核。
- 失败信息区分场景：`9568257 / pkcs7` 直接提示「本机只信任华为签名，需用重签版」。

## 未发布 — 构建链与官网

- `scripts/build-all.sh --signkit=DIR`：用外部签名材料（你自己的华为调试证书）
  从源码直接构建，内外两层同签名。`kit.env` 逐行解析，值带空格无需引号。
- `tools/strip-worker.py --keep-build-mode`：外部调试签名时 worker 保持
  debug，与用户 profile 匹配（社区链模式仍改 release）。
- `tools/resign-hap.py`：拿已发布包 + 三样签名材料，自动取出内置 worker →
  重签 → 更新清单 sha256/size → 重签主包，四步一跑完。
- 官网新增「安装方式」三卡：小白调试助手（推荐，自动重签）/ hdc 命令行 /
  无电脑走长时任务。

## 1.2.7.1 — 2026-12-06

### `-d` 也不是解：bms 按调用方身份决定校验路径

1.2.7 给 `bm install` 加了 `-d`，报错原样不变（`9568257 / fail to verify pkcs7
file`，连「仅 -d」兜底路径同样失败）。

所以卡的不是参数，是**调用方身份**：

| 通道 | 调用方 | bms 的校验路径 |
|---|---|---|
| `hdc install` | hdcd(root) | 允许 debug 签名，debug profile 正常验过 |
| 应用内 `bm install` | uid 2000 | **只认 release 规则**，debug profile 的 `debug-info` 在该路径下解析不了 → 9568257 |

### 改法：worker 本身改成 release 签名

- `tools/strip-worker.py`：worker 的 `module.json` → `app.debug=false`、
  `buildMode=release`（与主包一致）
- `scripts/build-all.sh` 新增 `make_release_profile()` / `sign_hap_release()`：
  worker 用 `type=release` profile 签名（无 debug-info/device-ids，
  `bundle-info.distribution-certificate`，`app-distribution-type=app_gallery`，
  签发链 `OpenHarmonyProfileRelease.pem` + `openharmony application profile release`）
- 主包**保持 debug 签名**：已装用户是 debug 链装上的，`hdc install -r` 覆盖升级
  要求签名链一致，主包换链会被判签名不匹配拒装

## 1.2.7 — 2026-12-06

### 9568257 根因：`bm install` 少了 `-d`

三次都报 `fail to verify pkcs7 file`，但包本身是好的（离线 `verify-app` 一直
success，两包证书指纹 / profile / extra field 逐项对比都对称）。差的是调用方式：

| 通道 | 谁调 bms | debug 标志 |
|---|---|---|
| `hdc install` | hdcd(root) | **自动带**（内部置 isDebug） |
| 应用内 `bm install` | bm 命令行(uid 2000) | **默认不带** |

worker 用 debug 证书链 + `profile.type=debug`。不传 `-d` 时 bms 按 **release**
规则验这份 pkcs7，debug profile 里的 `debug-info`/`device-ids` 在 release 校验
路径下解析不了 → 直接报 pkcs7 失败。这就是「主包（hdc 装）能上、worker（app 内
bm 装）上不去」的真正原因。

```diff
- bm install -p <path>
+ bm install -p <path> -d
```

- 首次安装加 `-d`
- 撞 9568269 的重试：`-d -u 100`
- 新增最后一搏：只 `-d` 不带 `-u`（个别机型 userId 100 会拒），三路输出一起回传

### 附带：release 签名版 worker（备选）

`worker-release-experimental.hap`：`app.debug` 改 `false`、`buildMode` 改
`release`，用 `OpenHarmonyProfileRelease.pem` + `app-distribution-type:
os_integration` 重签。若 `-d` 仍不被认，可走 release 校验路径。

## 1.2.6 — 2026-12-06

### 9568269 → 9568257：后缀修好了，卡到签名校验

补上 `.hap` 后错误码前进了一步：

```
code: 9568257
error: fail to verify pkcs7 file.
```

`9568257` = `0x920001` = `ERR_APPEXECFWK_INSTALL_FAILED_BUNDLE_SIGNATURE_VERIFICATION_FAILURE`。

根因：hvigor 构建 ohosTest 模块时，`pack.info` 的 `summary.modules` 会同时写上
主模块 `entry` 和测试模块 `entry_test`（ohosTest 依赖 main），但 `packages` 只列
`entry-ohosTest`。整包安装时这份 pack.info 是对的；**单独安装这一个 feature HAP
时，bms 会拿它跟包内实际内容核对 —— 声明两个模块却只给一个，判包不完整**。

`tools/strip-worker.py` 现在会把 pack.info 收敛成只描述 `entry_test`：

```
modules: ['entry_test']
packages: [('entry-ohosTest', 'feature')]
```

### 新增：worker 单独签发包（hdc 直装通道）

Release 里多一个 `worker-1.2.6.hap`（与主包内嵌那份逐字节相同）。有电脑时：

```bash
hdc install worker-1.2.6.hap
```

之后应用内不再需要「安装工作模块」——`doBgInstall()` 会先查 `isInstalled()`，
发现已是当前版本就直接跳过传输安装，点「激活后台」秒开（不再有 20 秒过程）。

这条通道能绕开「应用内以 uid 2000 调 bm install」。`hdc install` 走 hdcd 特权
通道，`bm install` 走 bms 完整校验 —— 若 hdc 能装而应用内不能，说明卡的正是
签名信任那一环，属架构限制而非包缺陷。

## 1.2.5 — 2026-12-06

### 修复：9568269 的真根因是文件名缺 `.hap` 后缀

1.2.4 判断成权限问题，判断错了。真机报错里 `ls -ln` 那行已经写明：

```
-IW-I--I-- 1 2000 2000 755003 ... /data/local/tmp/starpivot-worker-9f6c41bd65db
                                                                          ↑ 无后缀
```

`bm install` 在 `BundleInstallChecker` 里先做 `CheckFileType(path, ".hap")`，
后缀不匹配直接返回 `ERR_APPEXECFWK_INSTALL_FILE_PATH_INVALID`（9568269）。
目标文件名由 sha256 前 12 位拼成且从不带后缀 —— 任何设备上都必然被拒，
不是权限、也不是某台机器的问题。

- 目标文件名补 `.hap`（核心修复）
- 安装成功后 `rm -f /data/local/tmp/starpivot-worker-*`，清掉历史无后缀残留
- 保留 1.2.4 的防御：`umask 022` + 显式 `chmod 644`（bms 以 system/uid 1000
  做 `access(F_OK)`，0600/uid 2000 读不到）、install 前 `ls -ln` 打权限、
  撞 9568269 时自动 `bm install ... -u 100` 重试

## 1.2.4 — 2026-12-06

两个真机问题，接口与界面结构不变。

### 修复：安装工作模块被系统拒绝（9568269）

```
error: failed to install bundle.
code: 9568269
error: install file path invalid.
```

看着像路径错，其实是权限。`9568269` = `0x92000D` =
`ERR_APPEXECFWK_INSTALL_FILE_PATH_INVALID`；`bm install -p <path>` 是让 bms
（`system`，uid 1000）去 `access(path, F_OK)`，而 1.2.3 的传输命令带了 `umask 077`，
解出来的 `.hap` 是 0600 / uid 2000 —— uid 1000 读不到，于是 bms 判「路径无效」。

- `umask 077` → `022`
- 解码后显式 `chmod 644 <hap>`，不依赖 mask 继承
- `bm install` 前 `ls -ln <hap>`，把权限/属主打进输出，失败时可直接判断
- 仍撞 9568269 则自动重试 `chmod 644` + `bm install ... -u 100`，两次输出一起回传

> 这是 1.2.3 引入的回归：为少一条 shell 往返，把「清理 + 建空文件」并进第一条
> 传输命令时顺手写了 `umask 077`，没料到这层 mask 会继承到最终被 bms 读的 .hap。

### 修复：自动扫端口偶发扫不到、且会卡死

- **卡死**：部分版本上 `connect({timeout})` 对 loopback 不生效，对端不回 RST 时
  Promise 永久挂起，而扫描是 `Promise.all` → 整轮不结算 → 界面停住不动。
  现在 `makeSocket` 自己做 `Promise.race`，到点放弃并尽力关 socket。
- **扫不到**：原只扫 32768–61000，而 `ip_local_port_range` 可被改。
  现在三段：`32768-61000` → `61000-65536` → `1024-32768`。
- 并发 64 → 192（轮数 441 → 约 110），单连接超时 260 → 200 ms。
- 加 25 秒总 deadline，到点如实报「扫描超时 25 秒未找到，可在概览页手动填端口」。
- 状态文案带已用秒数：「检测中 · 扫描 32768-32960 · 3s」。

## 1.2.3 — 2026-12-06

在 **1.2.2 正式版**的基础上内建后台常驻：界面被划掉或被系统回收后，本机 HTTP 网关继续服务。
不采用 1.3.0 那条「把六个工具页拆成独立客户端」的线，星枢保持 1.2.2 的形态（底栏 概览/功能/接口/关于
+ 功能页只有终端），后台能力直接长在主包上。

### 新增

- 底栏第 3 项 **后台**（概览 / 功能 / 后台 / 接口 / 关于）；宽屏左侧栏与概览快捷卡同步多一项；
- `entry_test` 无界面工作模块（`entry/src/ohosTest/`），`type: feature`、无 ability、无图标、
  不出现在最近任务里，由 `aa test` 托管；
- 工作模块以 `rawfile` 内嵌在主包中，首次激活时由 shell（uid 2000）自行 `bm install`，
  用户仍然只装一个包；
- 启动走 `/bin/nohup /bin/setsid` 脱离 hdc 会话 + `aa force-stop` 自杀 + `aa test` 接管，
  后台进程不受主应用生命周期影响；心跳文件（2 秒一次、6 秒窗口）是唯一存活信号；
- 停止靠标记文件，不需要 root。

### 提速（重点）

旧实现要 2 分钟以上、进度条几乎不动，两个独立原因都修了：

| 项 | 旧 | 新 |
|---|---|---|
| worker 体积 | 1,668,926 B（含 953,568 B 的 `ets/sourceMaps.map`） | **748,822 B**（签名后），剥离调试产物 |
| 传输分片 | 3000 字符 → 742 条命令 | **8000** 字符 → 125 条 |
| 命令总数（含解码/校验/安装） | 762 | **129**（−83%） |
| 命令结束判定 | 靠 700 ms 空闲窗口猜 | 尾部哨兵 + `endMark`，见到即返回 |
| 进度刷新 | 每 8 片一次、按片数算 | ≥120 ms 或 ≥8 片先到者，按**真实字节** |
| 进度文案 | 「传输中 3/742」 | 「已传 512 KB / 1.62 MB · 420 KB/s · 剩余约 8 秒」 |
| 预估激活耗时 | 120–180 s | **约 20–25 s** |

`sha256` 设备侧校验完全保留：分片过大导致截断时立刻抛错并提示调小 `TRANSFER_CHUNK`，
不会静默装坏。

### 修复

- `ApiServer.stop()` 调用 `TCPSocketServer.close()`，该类型没有这个方法（`10505001`），
  改为 `off('connect')` —— 1.2.2 源码在 `--release` 下编译不过，这是它一直没出过正式
  release 包的原因；
- `Gateway` / `LocalHdc` 的上下文类型由 `common.UIAbilityContext` 放宽为 `common.Context`：
  工作模块只有 `ApplicationContext`，不放宽它就没法和主应用跑同一个网关；
- `ApiServer` 增加 `served` 计数器，后台页与心跳据此报「这次会话服务了多少次」。

### 保留

- 长时任务保活（`taskKeeping` → `location` → `dataTransfer` 三级降级）完整保留：
  概览页的「连接与保活」照旧可用，与新后台互不干扰；
- 45 条端点不变（含 `/v1/file/base64`，1.3.0 反而漏了这一条）。

### 注意

- 工作模块**必须调试签名**才装得上；AGC 上架包会被系统以「应用来源不受信任」拒装 worker；
- 8000 分片在真机 shell 行缓冲下的上限未实测（本机无设备），失败会被 sha256 拦住；
- 覆盖升级不要先卸载（会清掉令牌、hdc 密钥、PIN、主题、端口）。

## 1.2.2 r15 — 2026-12-05

### 修复

- **「重连」根本没重连**：`LocalHdc.connect()` 只要 `isAlive()` 为真就直接返回，旧 socket 半死、hdcd 重启、授权失效时点重连等于什么都没做。
  现在新增 `LocalHdc.reconnect()`：先 `close()` 丢掉会话、清空本轮端口黑名单，再重新找端口 + 完整握手。
- **重连会重新申请调试授权**：新增 `LocalHdc.resetKey()` 轮换本机 hdc 密钥（删除 preferences 里的私钥/公钥），
  hdcd 会把这台“主机”当新设备重新弹「是否信任此设备」。概览页重连在遇到 `unauthor / 鉴权 / nonce` 类失败时自动走这一步，
  并在提示里告诉用户去平板上点「始终允许」——点过之后就是长期（无限期）授权。
- 概览页新增「重新授权」小入口，任何时候都能手动重发一次授权申请。
- 重连/授权期间按钮置灰防连点，状态点先落「未连接」，不再出现「显示已连接但实际在等授权」的错位。

### 新增

- **端口自定义**：「设置」面板新增端口卡。
  - 网关端口（默认 18790）可直接改，点「应用端口」会重启本地网关；XS工具箱填同一个端口即可。
  - hdcd 端口可手填（0 = 自动）。自动扫描失效或被系统改了端口时，填 `hdcd` 实际监听端口就能连上；
    该值存 preferences（`hdcManualPort`），发现阶段会优先试它。
## 1.2.2 — 2026-12-05

### 新增

- **后台保活**：「概览」页新增卡片。退到后台后进程不再被立刻冻结，网关与已建立的连接得以存活。
  实现为三级降级：`taskKeeping`（PC/2in1）→ `location`（需定位授权，平板/手机实际生效）→
  `dataTransfer`（兜底，每 4 分钟 `updateBackgroundRunning` 续期，规避「10 分钟无进展即撤销」）；
- 新增 `entry/src/main/ets/common/KeepAlive.ets`：`start / stop / reassert / isRunning / currentMode`，
  每条降级路径的失败原因都会拼进返回消息，方便真机排查；
- `EntryAbility.onForeground` 自动对账：回到前台发现长时任务被系统撤销时补申请一次；
- `/v1/ping` 新增 `keepAlive` 字段，回报当前生效的长时任务类型（未开启为空串）。

### 界面（整体重排）

- **导航从「底栏 + 功能页二级侧栏」改成一套扁平导航**：宽屏（>=600vp）左侧栏一次列全
  概览 / 接口 / 屏幕 / 进程 / 文件 / 应用 / 解锁 / 诊断 / 终端 / 关于；窄屏保留底栏四个一级入口，
  「功能」页内部换成顶部横向 chip 选子页。原来内容区被内嵌侧栏顶得一窄一窄的问题没有了；
- **沉浸式铺满整屏**：根容器改为「背景层 + 内容层」两层，背景铺到屏幕物理边缘；状态栏与手势条
  按真实安全区高度让位（`getWindowAvoidArea` → vp），旋转/分屏自动重算，没开成沉浸式时内边距归零；
- 页头固定 64vp，左侧两行显示品牌与当前页名，右侧是连接状态胶囊 + 「设置」按钮，
  设置不再只能从关于页进；页头加一条 1px 分隔线；
- 宽屏正文最大宽度 1040vp 并居中，2K 平板不会把卡片拉成一整条；
- 内容区边距统一为 左右 16 / 上 16 / 下 24，修掉「屏幕」「解锁」「诊断」顶部只有 4vp 的问题；
- 概览快捷功能改为自适应栅格（宽 4 列 / 窄 2 列），补齐「终端」与「接口」两个入口；
- 「设备信息」按钮并入连接操作组，紧跟「启动」。
### 界面（整体重写 / r7 ~ r9）

- **概览页只留三块**：连接状态（连通圆点 + 通道 + SN + 重连按钮 + 可展开的设备信息）、后台保活开关、
  八个直达方格（4×2，一格一个功能）。运行日志、执行身份 `uid=2000(shell)`、hdcd 端口、通道说明等
  常驻信息全部移出概览，不再占首屏；
- **设置页压成一屏**：启动模式三选一、外观四项（背景 / 高亮 / 字号 / 动画，改成「标签 + 一行控件」）、
  一行窗口状态。三行模式解释、重复的「当前状态」「本机接口」两块删除；
- **接口页去掉文档**：只留网关开关、端口、令牌、自测/示例两个按钮；17 条端点清单与 curl/ArkTS
  两段示例删除，改为一行指向 `docs/接口调用.md`；
- **关于页去掉说明书**：只留版本 + 作者 / GitHub / 仓库 / 许可证，加一句能力边界。
  「技术实现」「能力速览」「接口一览」「开源信息」「免责声明长文」「与 Shizuku 的对应关系」全部删除
  （README 与 docs 已有）；
- **上下留白兜底**：不再假设沉浸式一定能开。先把状态栏 / 手势条涂成页面底色（系统拒绝沉浸式时
  上下两条也是页面色，不再是白条），确认 `isLayoutFullScreen` 生效后再改成透明铺满；400ms 后
  再对一次，规避「布局晚一帧」的机型；
- 设置页底部新增一行窗口状态（分辨率 · 沉浸开关 · 上下安全区），真机可直接读出到底有没有开成沉浸式；
- **修：改背景 / 高亮后不重绘**。色值都是模块级变量，赋值不会触发 UI 更新，上一版要切页才变色，
  侧栏更是永远不变。现在 uild() 用 ForEach([this.themeRev], …) 包住整个骨架，
  	hemeRev 一变就把树销毁重建，侧栏、页头、底栏、各页卡片一次换完（设置面板同样吃这个 key）；
- **新增：运行详情开关（设置 → 详情，默认关）**。打开后概览连接状态下面多一行浅色小字
  hdcd 端口 · 执行身份 · 接口端口，页面底部多一块「最近事件」（最近 6 条日志，浅色 9 号字）。
  上一次删掉的运行信息改成可选显示，不占默认首屏。
### 功能页（逐页重做 / r9）

- **屏幕**：加截屏 busy 锁；截图下方支持「点图取点」——在预览图上点一下按等比缩放换算回屏幕像素
  自动填 X/Y 并画标记；触控改成「点击 / 滑动 / 按键」三选一，手机不再挤成一锅；空值默认 0=原分辨率（原来空值会传 1600）；
- **进程**：顶部搜索框（进程名 / PID / uid），刷新加 busy；列表按 PID 排序、uid 缩小成副标题；
  空列表有引导卡片；kill 仍在确认后执行；
- **文件**：整页改为「路径条 → 浏览 → 打开后整块让给内容」。删掉了原来常驻顶部的编辑器
  （它和目录各存一份路径，是最容易出错的地方）；目录按「文件夹优先 + 名称」排序、可切换隐藏文件、
  显示项数；文件面板有类型标签、大小、复制路径、保存 / 删除 / 重读 / 关闭；
  删除前必须确认（原来点一下就删）、图片与二进制不可文本保存、未读原文的路径保存前确认覆盖；
- **应用**：搜索 + 刷新 busy + 计数；列表按显示名排序；底部固定操作条（包名输入 / 启动 / 卸载 / 复制），
  选中应用会填进来并显示「已选：xxx」；卸载加确认并写清包名与数据会被删除，成功后自动刷新列表；
- **解锁**：加执行 busy（防连点）；PIN / 延时 / 间隔 / 先熄屏集中在一张卡；参数说明折叠，默认不占版面；
- **诊断**：8 个 hidumper 能力改成清单行（名称 + 说明 + ›），点哪条跑哪条；URL / 崩溃 id 合成「指定查询」卡；
  输出独立成块，支持复制与清空，带 busy；F-01 / 沙箱 / DFX 收进「高级自查」折叠区；
- **终端**：输出面板挂 Scroller，执行完自动滚到底；输出为空时给 8 条常用命令 chip，有历史时给最近命令；
  加「复制全部」，cwd 可点复制。
### r14：修点击延迟

- `switchTab` 去掉「先淡出 110ms 再换页」的前置等待，改为立即换页 + 130ms 淡入；
- `checkBroker` 的 `id` / `deviceInfo` 由并发改回顺序（底层 shell 通道串行，并发只会互相等）；
- 探活进行中不重入，连点不叠加请求。

### r13：侧栏收窄、两应用尺寸对齐、探活优化

- 侧栏 188 → 160vp；入口行高 44、圆角 12、左右内边距 10（与工具箱一致）；
- 品牌块与页头、底栏、正文宽度在两个应用之间统一；
- `checkBroker` 加防重入标记与 force 参数，`id` / `deviceInfo` 改为 Promise.all 并发，
  已拿到 ident、devInfo 时不再重复起进程；手动重连与切换连接方式才强制刷新。

### r12：侧栏均匀平铺 + 页头细修

- 平板侧栏删除「功能」「其他」分组标签；
- 侧栏四个入口改为按剩余高度等距分布（SpaceEvenly），不再顶部紧凑堆叠；
- 侧栏 188vp、行高 46、圆角 12；页头标题 18、状态胶囊描边、设置按钮高亮底。

### r11：补一条只读端点给 XS工具箱

- 新增 `POST /v1/file/base64`（`{path}` → `{ok,size,base64}`），XS工具箱 文件页用它做图片预览；
- `/v1/capabilities` 增加 `file.base64`，端点总数 45；
- 页头与关于页构建批次改为 `r11`；
- 未新增任何权限，`module.json5` 未改。

### 拆分：功能页瘦身 + XS工具箱（r10）

- **StarPivot 本体功能页只留「终端」**。屏幕 / 进程 / 文件 / 应用 / 解锁 / 诊断六个子页连同
  对应的 1100 多行界面代码一起删除；侧栏从十项收敛为「概览 / 终端 / 接口 / 关于」四项，
  概览的八个直达方格改成「终端 + 接口」两格。网关端点一个没删，老调用方不受影响；
- **新增独立客户端 XS工具箱（`com.starpivot.tools.xs`）**，定位是「星枢 API 调用演示」：
  只申请 `ohos.permission.INTERNET`，不含任何 shell / hidumper 实现，全部动作经
  `127.0.0.1:<端口>` 发给星枢网关；首次启动填端口 + 令牌即可，配置存本应用 preferences；
- XS工具箱 六个页签：屏幕（截屏 + 点图取点 + 点击/滑动/按键/文本 + 唤醒/解锁）、
  进程（过滤 + 详情 + 结束）、文件（浏览 + 读 + 写 + 删，删除二次确认）、
  应用（过滤 + 启动/停止/清理/详情/卸载 + 安装 HAP）、终端（`/v1/shell`）、
  接口（44 条端点清单，每条可「试调用」或复制 curl）；
- 发行包：`StarPivot-v1.2.2-r10-unsigned.hap`（579,888 字节）+
  `XS工具箱-v1.0.0-r1-unsigned.hap`（445,571 字节）。
### 变更

- 权限清单 1 条 → 4 条：新增 `KEEP_BACKGROUND_RUNNING`（normal）、
  `APPROXIMATELY_LOCATION` + `LOCATION`（user_grant）。后两条只用于换取 `location` 类型长时任务，
  拒绝授权不影响其它功能，保活自动降级到 `dataTransfer`；
- `module.json5` 的 `EntryAbility` 声明 `backgroundModes: ["taskKeeping","location","dataTransfer"]`；
- 版本号 1.2.1 / 1002001 → **1.2.2 / 1002002**；界面副标题 `r4` → `r5`，关于页「构建批次」同步更新。

### 隐私

- 定位回调精度设为 `LOW_POWER`、间隔 60 秒，回调体内**只累加计数**，不读取、不存储、不上传坐标，
  也不写日志。相关代码仅 `common/KeepAlive.ets` 一个文件。

### 已知限制

- 开启保活后通知栏会有一条常驻通知，这是长时任务的系统规定，无法隐藏；
- `taskKeeping` 在平板/手机上缺少 ACL 权限 `KEEP_BACKGROUND_RUNNING_SYSTEM`，必然失败，属预期行为；
- 保活不是「永不死」：系统极端内存压力、用户手动「强行停止」、省电模式清理时仍会被终止。

---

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

- 1.2.4 / 1002004、1.2.3 / 1002003：DFX 探测卡与会话稳定性迭代。
- 更早的 v26–v28.x 为原型阶段，产物不对外提供## 1.2.7.8 — 2026-12-06

**自己让位，不是被杀。**

旧逻辑 `sleep 2; aa force-stop <bundle>` 用强杀结束自己：多任务里留下死掉的空白卡片，
端口也只能等系统回收进程才释放，于是和 worker 抢同一个端口。

- 主界面改为 `api.stop()` + `terminateSelf()`：正常销毁 UIAbility，进程退出即释放端口
- `aa force-stop` 降级为 4 秒后的兜底（主界面没退干净时才需要）
- worker 的 `listen()` 12 秒重试此时才有意义 —— 等的是真正空出来的端口

## 1.2.7.7 — 2026-12-06

**调度通了，但后台不提供服务：端口没重试。**

主界面被 force-stop 时它的监听 socket 才随进程消失，端口仍在释放过程中；
`ApiServer.start()` 只调一次 `listen()`，失败即抛，worker 状态置 error 而界面已退出。

- `listen()` 加 12 秒重试窗口（500ms × 24）
- `saveApi()` 的 `flush()` 改 `await`（异步落盘，强杀前可能没写完）
- 点「激活后台」时再强制落盘一次，确保 worker 读到「此刻」的配置

## 1.2.7.6 — 2026-12-06

**「未回执」的判据本身写错了。** `LocalHdc.rawExec` 命中结束标记后会
`out = out.substring(0, out.indexOf(endMark))` —— 标记连同其后内容一起被截掉，
而调用方却在问 `r.out.indexOf('SP_SCHEDULED') >= 0`，**恒为 false**。
命令早就发出去，界面必然报未回执。

- 判据改为 `r.code === 0`（只看通道是否正常返回）
- 降级复核等待 2.5s → 4s（`aa test -w 3` 本身要 3 秒）
- 激活失败时同时展示 worker 日志（`SP_CHILD_READY` / `SP_OLD_STOPPED` /
  `SP_COMMAND_FINISHED` 三标记停在哪）与 `bm dump` 原文

## 1.2.7.5 — 2026-12-06

**修掉「后台调度命令未回执 + 闪退」—— 这两件事同一次自杀。**

`launchCommand` 原本是 `sleep 2; aa force-stop <bundle>; aa test ...`。`aa force-stop`
杀的正是当前正在点按钮的 app：命令通道先于回执被切断（报未回执），进程同时被硬杀（闪退）。

- 自杀延迟 `2s → 6s`，回执与界面提示都有时间送达
- 未回执不再直接判失败：等 2.5 秒查心跳，模块活着就算调度成功
- 界面文案改为「已调度：6 秒后本界面自动退出（不是崩溃）」

## 1.2.7.4 — 2026-12-06

**修掉「装完识别不到 worker」—— `bm dump` 没有 `-m` 参数。**

判定命令写成 `bm dump -n <bundle> -m entry_test`，`-m` 在多数固件上非法，
命令非零退出 → `isInstalled()` 恒为 false → 不管装得多正确都判「没有后台模块」。

- `isInstalled()` 三路降级：全量 dump（quietstart 写法）/ `-m` 精确 / `ps` 兜底
- 新增 `diagnose()`，激活失败时把 `bm dump` 原文摊到界面

。