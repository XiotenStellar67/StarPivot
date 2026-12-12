# XS工具箱 · StarPivot 配套客户端

> 星枢（StarPivot）网关的图形化调用端。星枢本体只保留终端，其余六个工具页（屏幕 / 进程 / 文件 / 应用 / 解锁 / 诊断）全部搬到这里，走同一套 HTTP 接口。

**包名** `com.starpivot.tools.xs` ｜ **版本** 1.0.1（versionCode 1000001）｜ **平台** HarmonyOS / OpenHarmony，API 12+ ｜ **许可** MIT

需要先装 **星枢 StarPivot ≥ 1.2.2**（当前发布版 1.2.7.1）。

---

## 一、它和星枢是什么关系

星枢负责「拿到能力」，XS工具箱负责「把能力摆到界面上」。

```
XS工具箱 ──HTTP 127.0.0.1:18790 + Token──> 星枢网关 ──> hdcd(uid 2000)
```

两个应用相互独立，可以只装星枢用 curl 调接口，也可以只把 XS工具箱当星枢的遥控器。XS工具箱自己**不具备**任何系统权限，所有能力都由星枢提供。

---

## 二、代码结构

按职责分四层，界面层不再直接碰网络：

```
entry/src/main/ets/
├── api/
│   └── Client.ets      网关客户端：callApi（唯一网络出口）+ Gateway 的 48 个静态方法 + 接口类型
├── common/
│   ├── Theme.ets       色板、字号、背景/强调色预设、导航常量
│   ├── Utils.ets       16 个纯函数：路径、扩展名、ls 解析、大小格式化
│   └── WarmUp.ets      内存预热
├── entryability/
│   └── EntryAbility.ets
└── pages/
    └── Index.ets       只剩 struct Index：状态与九个工具页的界面
```

几个约定：

- **端点只能通过 `Api.setEndpoint(port, token)` 改**。`Api.port` / `Api.token`
  是静态字段，直接赋值能编译但绕过了默认值兜底（端口填空会变成半截地址）。
- **换肤调 `applyThemeColors()`，改字号调 `setFontScale()`**。色板是
  `export let` 活引用，外面只读；跨模块给它赋值不会生效。
- **界面层不直接 `import { http }`**。要加接口就在 `Client.ets` 里加
  `Gateway` 的静态方法，一个出口好排查。

---

## 三、首次配置

1. 打开星枢 → 底部「接口」页，复制 **端口** 和 **令牌**；
2. 打开 XS工具箱 → 「连接」页，填端口（默认 18790）和令牌；
3. 点「测试连接」，看到 `{"ok":true}` 即通。

配置只存在本机 preferences，不上传。令牌变了（星枢清数据/重装会换）需要重新填一次。

---

## 四、六个工具页

| 页面 | 能做什么 |
|---|---|
| 屏幕 | 截屏、点击、滑动、按键、文本输入、UI dump、点亮/解锁 |
| 进程 | 列表、详情、强停 |
| 文件 | 目录浏览、读取、base64 读取、写入、删除 |
| 应用 | 列表/详情、启动、强停、安装、卸载、清缓存、共享库、quickfix |
| 解锁 | PIN 保存在星枢侧，这里只触发 |
| 诊断 | 内存/CPU/频率/网络/崩溃记录/hilog |

长列表最多渲染 240 行，避免上百个进程把界面拖卡。

---

## 五、构建

```bash
# 需要 DevEco command-line-tools 在 ~/ohos/command-line-tools
./build-xs.sh          # 出未签名包 + 自签
```

> 路径不能含中文：hvigor 会报 `0306003 Invalid project path`。

产物：`entry/build/default/outputs/default/entry-default-signed.hap`

安装：`hdc install -r <hap>`

---

## 六、已知限制

1. 依赖星枢在跑，星枢被系统杀掉后工具页全部报连接失败；
2. 没有离线模式，所有操作都是实时 HTTP 调用；
3. 只在 MatePad 11.5 S（SLG-W50，API 26）上实测。

---

MIT，见 [LICENSE](LICENSE)。作者：天狼星蚀（[XiotenStellar67](https://github.com/XiotenStellar67)）
