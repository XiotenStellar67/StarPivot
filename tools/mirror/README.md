# 下载镜像同步

`sync-downloads.sh` 把 GitHub Release 的最新产物拉到服务器本地，
用户走国内线路下载。

## 为什么要它

GitHub Releases **拒收 `.app` 扩展名**（当成 macOS 应用包，
报 `name has a file extension that is not allowed`），所以一体化容器
上传时套了层 `.zip`：

```
GitHub:  StarPivot-1.2.7.33-signed.app.zip
本地:    StarPivot-1.2.7.33-signed.app      ← 自动还原
```

脚本里对应两行：

```bash
case "$NAME" in
  *.app.zip) OUT="${NAME%.zip}" ;;
esac
```

用户从 `/dl/mirror/starpivot-latest.app` 下到的就是 `.app`，
**不用改名**，直接 `hdc install -r`。

## 部署

```bash
scp tools/mirror/sync-downloads.sh root@<HOST>:/www/wwwroot/starpivot/
ssh root@<HOST> "chmod +x /www/wwwroot/starpivot/sync-downloads.sh"
```

定时（每 30 分钟）：

```
*/30 * * * * /bin/bash /www/wwwroot/starpivot/sync-downloads.sh >> /www/wwwlogs/starpivot.sync.log 2>&1
```

## 脚本做的事

1. 拉 `/releases/latest` 拿资产清单
2. 逐个下载，**`.app.zip` 存成 `.app`**
3. 跳过 GitHub 的 `SHA256SUMS.txt`（里面写的是 `.app.zip`，
   与本地 `.app` 名字对不上），改为按本地真实文件名重新生成
4. 维护 `*-latest.{hap,app}` 软链接给页面兜底用
5. 清理不属于当前版本的无关文件
6. `chown www:www`

版本没变时跳过下载（靠 `.synced-tag`），删掉该文件可强制刷新。

## 两个踩过的坑

**软链接自引用**：`worker-*.hap` 这个 glob 会匹配到 `worker-latest.hap`
自己，`ls -1t` 又把它排在前面（刚建的软链 mtime 最新），
结果 `worker-latest.hap -> worker-latest.hap`，下载直接失效。
现在用 `grep -v -- '-latest\.hap$'` 排除。

**crontab 被锁**：部分服务器上 `/var/spool/cron/crontabs/root` 加了
`chattr +i`，写 crontab 报 `Operation not permitted`。改之前先
`chattr -i`，改完记得加回去。
