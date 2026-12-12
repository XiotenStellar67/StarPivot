#!/usr/bin/env bash
# XS工具箱：主模块构建 + 签名（无 worker 内嵌，单模块应用）
set -euo pipefail
PROJ="$(cd "$(dirname "$0")" && pwd)"
CT="${CT:-$HOME/ohos/command-line-tools}"
LIB="$CT/sdk/default/openharmony/toolchains/lib"
export DEVECO_SDK_HOME="$CT/sdk"
export JAVA_HOME="${JAVA_HOME:-$HOME/.local/share/jdk/current}"
export PATH="$CT/bin:$CT/tool/node/bin:$JAVA_HOME/bin:$PATH"
export NODE_HOME="$CT/tool/node"
OUT="$PROJ/entry/build/default/outputs/default"
MAIN="$OUT/entry-default-unsigned.hap"
BUNDLE=$(python3 -c "import json;print(json.load(open('AppScope/app.json5'))['app']['bundleName'])")
CRT="$PROJ/sign/OpenHarmonyApplication.pem"
TMPL="$PROJ/sign/profile.json"
cd "$PROJ"
echo "== 1/3 构建主模块（release）"
hvigorw --mode module -p module=entry@default -p product=default -p buildMode=release assembleHap --no-daemon | tail -5
[[ -f "$MAIN" ]] || { echo "主模块 HAP 缺失" >&2; exit 1; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
python3 - "$TMPL" "$TMP/profile.json" "$BUNDLE" <<'PY'
import json,sys
src,dst,bundle=sys.argv[1],sys.argv[2],sys.argv[3]
d=json.load(open(src,encoding='utf-8'))
d.setdefault('bundle-info',{})['bundle-name']=bundle
json.dump(d,open(dst,'w',encoding='utf-8'),ensure_ascii=False,indent=2)
PY
echo "== 2/3 签 profile"
java -jar "$LIB/hap-sign-tool.jar" sign-profile -mode localSign \
  -keyAlias "openharmony application profile debug" -signAlg SHA256withECDSA \
  -profileCertFile "$LIB/OpenHarmonyProfileDebug.pem" -inFile "$TMP/profile.json" \
  -keystoreFile "$LIB/OpenHarmony.p12" -outFile "$TMP/profile.p7b" \
  -keyPwd 123456 -keystorePwd 123456 > /dev/null
echo "   profile 已签（$BUNDLE）"
echo "== 3/3 签 HAP"
java -jar "$LIB/hap-sign-tool.jar" sign-app -mode localSign \
  -keyAlias "openharmony application release" -signAlg SHA256withECDSA \
  -appCertFile "$CRT" -profileFile "$TMP/profile.p7b" \
  -inFile "$MAIN" -outFile "$OUT/entry-default-signed.hap" \
  -keystoreFile "$LIB/OpenHarmony.p12" -keyPwd 123456 -keystorePwd 123456 \
  | grep -E "success|ERROR" || true
java -jar "$LIB/hap-sign-tool.jar" verify-app -inFile "$OUT/entry-default-signed.hap" \
  -outCertChain "$TMP/c.cer" -outProfile "$TMP/p.p7b" | tail -2
echo "产物: $OUT/entry-default-signed.hap ($(du -h "$OUT/entry-default-signed.hap" | cut -f1))"
