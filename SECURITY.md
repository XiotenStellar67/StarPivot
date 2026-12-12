# 安全说明

## 设计边界

StarPivot 的全部能力都建立在设备侧 `hdcd` 的 shell 通道上，执行身份是 **uid=2000(shell)**：

- **不具备** root 权限；
- **不具备** 绕过应用签名校验、修改系统分区、注入其它进程的能力；
- 访问其它应用私有目录会得到 `EACCES` / `ENOENT`（挂载命名空间隔离），这一点在「诊断」页有对照探测。

本地 HTTP 网关只监听 `127.0.0.1`，除 `/v1/ping` 外全部要求 `X-StarPivot-Token`。
但**令牌一旦泄露，拿到它的本机应用即可调用全部已开启的能力**，因此网关与令牌按高敏感服务对待。

## 默认收紧项

| 项 | 状态 |
|---|---|
| `/v1/shell` | 默认关闭，需在「接口」页显式打开，调用留审计日志 |
| `/v1/screen/unlock` | PIN 只来自本机 preferences，不接受请求体传入 |
| 剪切板 | 只写不读，不申请 `READ_PASTEBOARD` |
| 相册写入 | 走安全控件 `SaveButton` 临时授权，不申请 `WRITE_IMAGEVIDEO` |

## 权限与隐私（1.2.2 起）

权限清单共四条：`INTERNET`、`KEEP_BACKGROUND_RUNNING`、`APPROXIMATELY_LOCATION`、`LOCATION`。
后三条只为「后台保活」服务，没有一处用于读取用户位置、通讯录、相册或文件。

- 定位订阅的精度为 `LOW_POWER`、间隔 60 秒，**回调体内只有一句计数自增**，
  不读取坐标对象、不落盘、不上传、不写日志；
- 定位 API 全部出现在 `entry/src/main/ets/common/KeepAlive.ets` 一个文件里，可逐行审计；
- 用户拒绝定位授权不影响任何其它功能，保活会自动降级到 `dataTransfer`；
- 保活开关交给用户，默认关闭；关闭时立即 `stopBackgroundRunning` 并解除定位订阅。

## 报告问题

如果你发现安全问题，请不要开公开 Issue。请通过 GitHub 仓库的
**Security → Report a vulnerability**（私有安全公告）提交，附上版本号、设备型号、
复现步骤和期望/实际结果。收到后会先确认影响范围，再决定修复与披露节奏。

## 使用范围

请仅在自己的设备上使用本工具。用于他人设备前请取得设备所有者的明确授权，
并遵守所在地法律与平台服务条款。
