# 工具链升级说明

## 一、结论先说

**本地这半边已经做成一条命令了；下载那半边需要你的华为账号。**

不是没试。这一节把我试过的东西和结果都写下来，免得下次再走一遍。

## 二、为什么不能自动下载

| 尝试 | 结果 |
|---|---|
| `developer.huawei.com/consumer/cn/download/command-line-tools/` | Angular SPA，下载按钮在前端动态生成 |
| 从前端 bundle 挖出的 API `downloadCenter/getToolVersionDownloadUrl` | 调用返回 302 跳首页 —— 需要登录 cookie |
| DevEco 内部用的 SDK 分发接口 `/sdkmanager/v7/hos/getSdkList` | **接口是通的**（见下），但返回空数组 |
| `repo.harmonyos.com/sdk/`（DevEco Marketplace） | 只是 hpm 包仓库，不含 SDK |
| `repo.huaweicloud.com/harmonyos/` | 只有 OpenHarmony 3.0.x 时代的老镜像 |
| `contentcenter-vali-drcn.dbankcdn.cn` 直链 | 403，需要签名参数 |

SDK 分发接口的具体情况（这条最接近成功）：

```
POST https://devecostudio-drcn.deveco.dbankcloud.com/sdkmanager/v7/hos/getSdkList
Headers: AppId: DevEcoStudio_Lib / Version: 0.0.0.1
Body: {"osType":"linux","osArch":"x64","supportVersion":"<版本标识>","deviceName":"DevEcoStudio"}
```

`osArch` 必须是 `x64`（`x86_64` 会报 invalid params），`osType` 只收 `linux`/`mac`
（`win` 报错）。参数对了就返回 200，但 `supportVersion` 这个过滤条件我试了
`5.1-hos-single-2`（当前工具链自带的值）、`5.0`/`5.2`/`6.0`/`6.1` 各档，
**全部返回空数组** —— 服务器对这个未认证客户端不给数据。

**所以**：SDK 是 login-gated 的整包分发，没有公开直链。这不是配置问题，
也不是找错地方，是设计如此。

## 三、你的操作路径

1. 用华为账号登录 https://developer.huawei.com/consumer/cn/download/command-line-tools/
2. 下载 **linux-x64** 版的 Command Line Tools（`.zip`）
3. 回来执行：

```bash
cd ~/ohos/build/sp-12732
./tools/sdk-upgrade.sh install ~/下载/command-line-tools-linux-x64-<版本>.zip
```

脚本会解包 → 读版本号 → 校验五个关键文件 → 移入版本目录 → 原子切换软链。
**坏包会被拒绝，且不改动现有环境**（已用伪造包验证过）。

4. 验证：

```bash
./tools/sdk-upgrade.sh verify     # 用新 SDK 试编译主包
```

5. 万一编不过，一条命令退回：

```bash
./tools/sdk-upgrade.sh rollback
```

## 四、当前环境

```
整包版本 : 5.1.0.840   （2025-07-01）
SDK API  : 18          （HarmonyOS 5.1.0 Release）
hvigor   : 5.18.5
ohpm     : 5.1.3
```

目录已经版本化：

```
~/ohos/command-line-tools        → 软链，指向下面某个版本
~/ohos/.toolchains/5.1.0.840/    ← 真实目录
~/ohos/.toolchains/.current      ← 记录当前版本，供 rollback
```

**所有现有脚本不需要改**。`DEVECO_SDK_HOME="$HOME/ohos/command-line-tools/sdk"`
照旧可用，因为软链会跟着切换。

## 五、升级前必须知道的三件事

### 1. compatibleSdkVersion 要不要改

现在 `build-profile.json5` 写的是：

```json5
"compatibleSdkVersion": "5.0.0(12)",
"runtimeOS": "HarmonyOS"
```

这表示**最低兼容 API 12**，用 API 18 的 SDK 编出来照样能装在 12 以上设备。
换新 SDK 后这个值**不必跟着改** —— 它管的是兼容下限，不是编译用的版本。

只有想用新 API 时才调高它，比如要用 API 20 才有的接口就把下限提到 `6.0.0(20)`，
代价是老设备装不上。

### 2. runtimeOS 绝对不要动

工具链里有两个 SDK 体系：

- **HarmonyOS SDK**（`sdk/default/openharmony` + `hms`）—— 当前用的，有闭源 API
- **OpenHarmony SDK** —— 开源，可免登录下载，但**签名证书体系不同**

把 `runtimeOS` 从 `HarmonyOS` 改成 `OpenHarmony` 能解锁免登录的 SDK，
但代价是：签名链要整体换掉，产出的包与现有 HarmonyOS 包不兼容，
用户设备装不上。**别为了省一次登录做这个交换。**

### 3. hvigor 跟着整包走，不能单独升

hvigor 5.18.5 是塞在 command-line-tools 里的，`hvigorw` 直接调本地那份，
没有 wrapper 从 registry 拉新版的机制。`@ohos/hvigor` 也不在公共 npm /
ohpm registry 上。**想升级 hvigor 只能换整包。**

## 六、升级后要重跑的东西

SDK 一换，之前编译的产物全部作废，必须完整重发：

```bash
cd ~/ohos/build/sp-12732
./tools/sdk-upgrade.sh verify      # 先确认能编
./build-release.sh                 # 出三包：主包 / worker / XS工具箱
```

`build-release.sh` 会自动打包 `.app` 容器并生成 `SHA256SUMS.txt`，
输出目录跟着版本号走（`dist-<版本数字>`）。

发版后记得同步镜像和 Release，那套流程见 `tools/mirror/README.md`。
