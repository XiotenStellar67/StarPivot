#!/usr/bin/env bash
# 一条龙：主模块 → 工作模块 → 签工作模块 → 内嵌 → 签主包
#
# 用法:
#   ./scripts/build-all.sh            # 出未签名主包（工作模块仍会签名，否则装不上）
#   ./scripts/build-all.sh --sign     # 主包也签（OpenHarmony 调试签名，可直接 hdc install）
#   ./scripts/build-all.sh --release  # release 构建模式
#
# 为什么工作模块必须先签名再内嵌：
#   `bm install` 会校验 HAP 签名，未签名的 worker 一定被拒。而内嵌进 rawfile 的
#   是成品字节，所以签名必须在内嵌之前完成 —— 顺序错了功能就是死的。
set -euo pipefail

PROJ="$(cd "$(dirname "$0")/.." && pwd)"
CT="${CT:-$HOME/ohos/command-line-tools}"
LIB="$CT/sdk/default/openharmony/toolchains/lib"
export DEVECO_SDK_HOME="$CT/sdk"
export JAVA_HOME="${JAVA_HOME:-$HOME/.local/share/jdk/current}"
export PATH="$CT/bin:$CT/tool/node/bin:$JAVA_HOME/bin:$PATH"
export NODE_HOME="$CT/tool/node"

SIGN_MAIN=0
MODE_ARGS=(-p buildMode=debug)
for a in "$@"; do
  case "$a" in
    --sign) SIGN_MAIN=1 ;;
    --release) MODE_ARGS=(-p buildMode=release) ;;
    *) echo "未知参数: $a" >&2; exit 1 ;;
  esac
done

OUT="$PROJ/entry/build/default/outputs/default"
MAIN="$OUT/entry-default-unsigned.hap"
WORKER_OUT="$PROJ/entry/build/default/outputs/ohosTest"
WORKER="$WORKER_OUT/entry-ohosTest-signed.hap"

BUNDLE=$(python3 -c "import json;print(json.load(open('AppScope/app.json5'))['app']['bundleName'])")
VERSION_CODE=$(python3 -c "import json;print(json.load(open('AppScope/app.json5'))['app']['versionCode'])")
CRT="$PROJ/sign/OpenHarmonyApplication.pem"
PROFILE_TMPL="$PROJ/sign/profile.json"

[[ -f "$CRT" ]] || { echo "缺少 $CRT（证书链，3 张）" >&2; exit 1; }
[[ -f "$PROFILE_TMPL" ]] || { echo "缺少 $PROFILE_TMPL" >&2; exit 1; }

cd "$PROJ"

echo "== 1/5 构建主模块"
hvigorw --mode module -p module=entry@default -p product=default "${MODE_ARGS[@]}" \
  assembleHap --no-daemon

echo "== 2/5 构建工作模块"
hvigorw --mode module -p module=entry@ohosTest -p product=default -p isOhosTest=true \
  assembleHap --no-daemon

[[ -f "$MAIN" ]] || { echo "主模块 HAP 缺失" >&2; exit 1; }
RAW_WORKER="$WORKER_OUT/entry-ohosTest-unsigned.hap"
[[ -f "$RAW_WORKER" ]] || { echo "工作模块 HAP 缺失" >&2; exit 1; }

# worker 要被逐片 base64 传到设备，体积直接等于安装耗时：先剥离调试产物。
# sourceMaps.map 在 release 包里纯属冗余，实测占整个 worker 的 57%。
echo "== 2b/5 剥离 worker 调试产物"
python3 tools/strip-worker.py "$RAW_WORKER" "$RAW_WORKER.tmp"
mv "$RAW_WORKER.tmp" "$RAW_WORKER"

# profile 里的 bundle-name 必须等于包名，否则签出来的包装不上
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
python3 - "$PROFILE_TMPL" "$TMP/profile.json" "$BUNDLE" <<'PY'
import json,sys
src,dst,bundle=sys.argv[1],sys.argv[2],sys.argv[3]
d=json.load(open(src,encoding='utf-8'))
d.setdefault('bundle-info',{})['bundle-name']=bundle
json.dump(d,open(dst,'w',encoding='utf-8'),ensure_ascii=False,indent=2)
PY

sign_profile() {
  java -jar "$LIB/hap-sign-tool.jar" sign-profile -mode localSign \
    -keyAlias "openharmony application profile debug" -signAlg SHA256withECDSA \
    -profileCertFile "$LIB/OpenHarmonyProfileDebug.pem" -inFile "$TMP/profile.json" \
    -keystoreFile "$LIB/OpenHarmony.p12" -outFile "$TMP/profile.p7b" \
    -keyPwd 123456 -keystorePwd 123456 > /dev/null
  echo "   profile 已签（bundle-name=$BUNDLE）"
}

make_release_profile() {
  # release 签名需要一份 type=release 的 profile：没有 debug-info/device-ids，
  # bundle-info 用 distribution-certificate（而不是 development-certificate）。
  # 为什么必须走 release：bms 按调用方权限决定校验级别，应用内 bm install
  # 是 uid 2000，不被允许安装 debug 签名的包，于是按 release 规则去验 debug
  # profile 的 pkcs7 —— debug-info 字段在 release 路径下解析不了，直接报
  # 9568257 "fail to verify pkcs7 file"。加 -d 也改不了这个判定。
  java -jar "$LIB/hap-sign-tool.jar" -version >/dev/null 2>&1 || true
  keytool -exportcert -alias "openharmony application release" \
    -keystore "$LIB/OpenHarmony.p12" -storepass 123456 -rfc \
    -file "$TMP/leaf.pem" > /dev/null 2>&1
  python3 - "$PROFILE_TMPL" "$TMP/profile_rel.json" "$BUNDLE" "$TMP/leaf.pem" <<'PY'
import json, sys, time
tmpl, out, bundle, leaf = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
d = json.load(open(tmpl, encoding='utf-8'))
now = int(time.time())
d['type'] = 'release'
d['app-distribution-type'] = 'app_gallery'
d['validity'] = {'not-before': now - 86400, 'not-after': now + 10 * 365 * 86400}
d.pop('debug-info', None)
cert = open(leaf, encoding='utf-8').read()
bi = {
    'developer-id': 'OpenHarmony',
    'distribution-certificate': cert,
    'bundle-name': bundle,
    'apl': 'normal',
    'app-feature': 'hos_normal_app',
}
d['bundle-info'] = bi
d.setdefault('acls', {'allowed-acls': ['']})
d.setdefault('permissions', {'restricted-permissions': []})
json.dump(d, open(out, 'w', encoding='utf-8'), ensure_ascii=False, indent=2)
print(f"   release profile: bundle={bundle} type=release dist=app_gallery")
PY
  java -jar "$LIB/hap-sign-tool.jar" sign-profile -mode localSign \
    -keyAlias "openharmony application profile release" -signAlg SHA256withECDSA \
    -profileCertFile "$LIB/OpenHarmonyProfileRelease.pem" -inFile "$TMP/profile_rel.json" \
    -keystoreFile "$LIB/OpenHarmony.p12" -outFile "$TMP/profile_rel.p7b" \
    -keyPwd 123456 -keystorePwd 123456 > /dev/null
  echo "   release profile 已签"
}

sign_hap() {   # $1=in $2=out   （用 debug profile，主包走 hdc 通道用）
  java -jar "$LIB/hap-sign-tool.jar" sign-app -mode localSign \
    -keyAlias "openharmony application release" -signAlg SHA256withECDSA \
    -appCertFile "$CRT" -profileFile "$TMP/profile.p7b" \
    -inFile "$1" -outFile "$2" \
    -keystoreFile "$LIB/OpenHarmony.p12" -keyPwd 123456 -keystorePwd 123456 \
    | grep -E "Sign Hap success|sign-app success|ERROR" || true
}

sign_hap_release() {   # $1=in $2=out   （worker 专用，release 签名）
  java -jar "$LIB/hap-sign-tool.jar" sign-app -mode localSign \
    -keyAlias "openharmony application release" -signAlg SHA256withECDSA \
    -appCertFile "$CRT" -profileFile "$TMP/profile_rel.p7b" \
    -inFile "$1" -outFile "$2" \
    -keystoreFile "$LIB/OpenHarmony.p12" -keyPwd 123456 -keystorePwd 123456 \
    | grep -E "Sign Hap success|sign-app success|ERROR" || true
}

echo "== 3/5 签工作模块（release 签名：bms 对 uid 2000 只认 release 规则）"
make_release_profile
sign_hap_release "$RAW_WORKER" "$WORKER"
[[ -f "$WORKER" ]] || { echo "工作模块签名失败" >&2; exit 1; }

echo "== 4/5 内嵌工作模块（$BUNDLE / entry_test / $VERSION_CODE）"
python3 tools/embed-worker.py \
  --main "$MAIN" --worker "$WORKER" \
  --bundle "$BUNDLE" --module entry_test --version-code "$VERSION_CODE" \
  --out "$MAIN"

echo "== 5/5 主包签名"
if [[ "$SIGN_MAIN" == "1" ]]; then
  # 主包继续用 debug 签名：已装用户是 debug 签名装上的，hdc install -r
  # 覆盖升级要求签名链一致，换 release 会被判签名不匹配拒绝覆盖。
  sign_profile
  SIGNED="$OUT/entry-default-signed.hap"
  sign_hap "$MAIN" "$SIGNED"
  java -jar "$LIB/hap-sign-tool.jar" verify-app -inFile "$SIGNED" \
    -outCertChain "$TMP/c.cer" -outProfile "$TMP/p.p7b" | tail -2
  HAP="$SIGNED"
else
  echo "   跳过（加 --sign 可自签，签完才能 hdc install）"
  HAP="$MAIN"
fi

echo
echo "产物: $HAP ($(du -h "$HAP" | cut -f1))"
echo "安装: hdc install -r \"$HAP\""