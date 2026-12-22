# 星桥（starpivot/starbridge）

Shizuku 形状的 ArkTS API（HAR），内部是对星枢本地 HTTP 网关（`127.0.0.1:18790`）的薄封装。
给从 Android / Shizuku 迁过来的鸿蒙应用用：保留 `Shizuku.configure / pingBinder / getVersion / getUid / newProcess` 等同名方法，少改业务代码。

- 包名：`@starpivot/starbridge`（`file:../starbridge` 引入）
- 使用方应用需要申请 `ohos.permission.INTERNET`（HAR 自身不声明权限）
- 不持有权限、不绕过星枢的令牌与调用授权；不存令牌到磁盘；`Shizuku.configure({ token })` 需要星枢主令牌（旧伴星的 18792 免令牌转发未迁移）
- 只有只读端点（GET、`/v1/ping`、`/v1/capabilities`）在连接失败时自动重试；`/v1/shell` 不自动重试，避免响应丢失后重复执行有副作用的命令
- 默认 endpoint `http://127.0.0.1:18790`，使用方从星枢「中枢」页复制令牌后 `Shizuku.configure({ endpoint, token })`
- 与 Android 的 Shizuku 不是同一回事：没有 Binder、没有跨进程权限，`newProcess` 是一次性缓冲式 shell 调用

## 用法

    import { Shizuku, Process } from '@starpivot/starbridge';

    Shizuku.configure({ endpoint: 'http://127.0.0.1:18790', token: '<星枢令牌>' });
    if (await Shizuku.pingBinder()) {
      const p: Process = Shizuku.newProcess('id');
      const out: string = await p.getStdout();
    }

## 许可

MIT（与星枢一致），随仓库根目录 [LICENSE](../LICENSE) 发布。

## 边界

- 不支持 ShizukuBinderWrapper、transactRemote、容器内 Android 系统服务代理
- 需要星枢在「中枢」开启 HTTP 网关与 `/v1/shell`；首次调用可能需要在「授权」页按应用批准
