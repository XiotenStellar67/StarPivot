# 自签材料

`scripts/build-all.sh --sign` 用这里的文件给包签名，全部来自 HarmonyOS SDK，
**不含任何私钥**（私钥在 SDK 的 `OpenHarmony.p12` 里，口令是公开的 `123456`）。

| 文件 | 说明 |
|---|---|
| `OpenHarmonyApplication.pem` | 证书链（3 张：release → CA → root）。`appCertFile` 必须是链，单张叶子会报 `verify certificate chain failed` |
| `profile.json` | profile 模板。构建脚本会把 `bundle-info.bundle-name` 改成 `AppScope/app.json5` 里的包名，再签成 `.p7b` |

## 这套证书能装到哪

只面向 **OpenHarmony / 开发者板**设备。

装 HarmonyOS NEXT 真机必须去华为 AGC 申请调试证书（`.cer`）+ 调试 profile（`.p7b`，
绑定 bundleName 与设备 UDID），把拿到的那两份替换本目录的文件即可 —— 签名命令不变。

## 为什么必须签名

两个模块（`entry` 与 `entry_test`）会被系统按「同一应用」校验：
签名不一致、或 worker 未签名，`bm install` 都会直接拒绝。
所以构建顺序是「先签 worker → 再内嵌 → 最后签主包」，不能颠倒。