#!/usr/bin/env bash
# 1.2.7.34 签名与打包：三件产物
#   StarPivot-<ver>-signed.hap   星枢主包（含授权页 + 免责声明）
#   worker-<ver>.hap             后台 worker（独立分发，不再内嵌）
#   XSTools-<ver>-signed.hap     XS工具箱（含授权自检 + 403 提示）
#
# 与 1.2.7.32 的区别：worker 不再内嵌进主包 rawfile，改为独立 HAP 分发。
# 原因：1.2.7.32 起的 entry_worker 是真正的独立模块（process ":worker"），
# 内嵌方案会在安装时因 bundleType 一致性问题被判 9568322。
set -euo pipefail

PROJ="$(cd "$(dirname "$0")" && pwd)"
CT="${CT:-$HOME/ohos/command-line-tools}"
LIB="$CT/sdk/default/openharmony/toolchains/lib"
export DEVECO_SDK_HOME="$CT/sdk"
export JAVA_HOME="${JAVA_HOME:-$HOME/.local/share/jdk/current}"
export PATH="$CT/bin:$CT/tool/node/bin:$JAVA_HOME/bin:$PATH"
export NODE_HOME="$CT/tool/node"

BUNDLE=$(python3 "$PROJ/tools/read-app-json5.py" "$PROJ/AppScope/app.json5" bundleName)
VCODE=$(python3 "$PROJ/tools/read-app-json5.py" "$PROJ/AppScope/app.json5" versionCode)
VNAME=$(python3 "$PROJ/tools/read-app-json5.py" "$PROJ/AppScope/app.json5" versionName)
XS_BUNDLE=$(python3 "$PROJ/tools/read-app-json5.py" "$PROJ/XS工具箱/AppScope/app.json5" bundleName)

CRT="$PROJ/sign/OpenHarmonyApplication.pem"
TMPL="$PROJ/sign/profile.json"
DIST="$PROJ/dist-${VNAME//./}"
mkdir -p "$DIST"

[[ -f "$CRT" ]] || { echo "缺少证书链：$CRT" >&2; exit 1; }
[[ -f "$TMPL" ]] || { echo "缺少 profile 模板：$TMPL" >&2; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# 按目标 bundleName 生成 profile，再签成 p7b
make_profile() {
  local bundle="$1" out="$2"
  python3 - "$TMPL" "$out" "$bundle" <<'PY'
import json,sys
src,dst,bundle=sys.argv[1],sys.argv[2],sys.argv[3]
d=json.load(open(src,encoding='utf-8'))
d.setdefault('bundle-info',{})['bundle-name']=bundle
json.dump(d,open(dst,'w',encoding='utf-8'),ensure_ascii=False,indent=2)
PY
}

sign_profile() {
  local bundle="$1" p7b="$2"
  make_profile "$bundle" "$TMP/prof_$bundle.json"
  java -jar "$LIB/hap-sign-tool.jar" sign-profile -mode localSign \
    -keyAlias "openharmony application profile debug" -signAlg SHA256withECDSA \
    -profileCertFile "$LIB/OpenHarmonyProfileDebug.pem" \
    -inFile "$TMP/prof_$bundle.json" \
    -keystoreFile "$LIB/OpenHarmony.p12" -outFile "$p7b" \
    -keyPwd 123456 -keystorePwd 123456 > /dev/null
  echo "   profile 已签（$bundle）"
}

sign_hap() {
  local in="$1" out="$2" p7b="$3"
  java -jar "$LIB/hap-sign-tool.jar" sign-app -mode localSign \
    -keyAlias "openharmony application release" -signAlg SHA256withECDSA \
    -appCertFile "$CRT" -profileFile "$p7b" \
    -inFile "$in" -outFile "$out" \
    -keystoreFile "$LIB/OpenHarmony.p12" -keyPwd 123456 -keystorePwd 123456 \
    | grep -E "success|ERROR" || true
}

echo "== 0/5 版本：$VNAME ($VCODE) / $BUNDLE"

echo "== 1/5 构建主模块"
cd "$PROJ"
hvigorw --mode module -p module=entry@default -p product=default \
  -p buildMode=release assembleHap --no-daemon | tail -2

echo "== 2/5 构建 worker 模块"
hvigorw --mode module -p module=entry_worker@default -p product=default \
  -p buildMode=release assembleHap --no-daemon | tail -2

MAIN="$PROJ/entry/build/default/outputs/default/entry-default-unsigned.hap"
WORKER_SRC="$PROJ/entry_worker/build/default/outputs/default/entry_worker-default-unsigned.hap"
[[ -f "$MAIN" ]] || { echo "主包缺失：$MAIN" >&2; exit 1; }
[[ -f "$WORKER_SRC" ]] || { echo "worker 缺失：$WORKER_SRC" >&2; exit 1; }

echo "== 3/5 签主包"
sign_profile "$BUNDLE" "$TMP/main.p7b"
MAIN_OUT="$DIST/StarPivot-$VNAME-signed.hap"
sign_hap "$MAIN" "$MAIN_OUT" "$TMP/main.p7b"

echo "== 4/5 签 worker（独立分发，仍需签名：bm install 强制校验）"
sign_profile "$BUNDLE" "$TMP/worker.p7b"
WORKER_OUT="$DIST/worker-$VNAME.hap"
sign_hap "$WORKER_SRC" "$WORKER_OUT" "$TMP/worker.p7b"

echo "== 5/5 签 XS工具箱"
XS_UNSIGNED=$(find "$PROJ/XS工具箱" -name "entry-default-unsigned.hap" | head -1)
if [[ -n "$XS_UNSIGNED" ]]; then
  sign_profile "$XS_BUNDLE" "$TMP/xs.p7b"
  XS_OUT="$DIST/XSTools-$VNAME-signed.hap"
  sign_hap "$XS_UNSIGNED" "$XS_OUT" "$TMP/xs.p7b"
else
  echo "   ⚠ 未找到 XS工具箱未签名产物（在 ASCII 路径下构建后需拷回）" >&2
fi

echo "== 6/6 打 .app 容器（中枢 + 后台模块一次装完）"
APP_OUT="$DIST/StarPivot-$VNAME-signed.app"
if [[ -f "$DIST/worker-$VNAME.hap" ]]; then
  python3 "$PROJ/tools/pack-app.py" \
    --entry  "$MAIN_OUT" \
    --worker "$DIST/worker-$VNAME.hap" \
    --out    "$APP_OUT"
else
  echo "   ⚠ worker 缺失，跳过 .app" >&2
fi

echo
echo "== 校验"
for f in "$DIST"/StarPivot-"$VNAME"-signed.hap "$DIST"/worker-"$VNAME".hap; do
  echo "-- $(basename "$f") ($(du -h "$f" | cut -f1))"
  java -jar "$LIB/hap-sign-tool.jar" verify-app -inFile "$f" \
    -outCertChain "$TMP/v.cer" -outProfile "$TMP/v.p7b" 2>&1 | tail -1
done

echo
echo "== 生成 SHA256SUMS"
cd "$DIST" && sha256sum *.hap *.app > SHA256SUMS.txt && cat SHA256SUMS.txt
echo
echo "产物目录：$DIST"
