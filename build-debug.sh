#!/bin/bash
# 星枢 debug 包：给 DevEco「运行」或手工侧载调试用。
#
# 和 build-release.sh 的区别：
#   build-release.sh  → buildMode=release + profile-release.p7b（发版、上架）
#   build-debug.sh    → buildMode=debug   + profile-debug.p7b （本机调试）
#
# 为什么不能共用一个 profile：
#   DevEco 点「运行」要求 profile 的 type=debug（配 development-certificate），
#   而 release 包要求 type=release（配 distribution-certificate）。
#   混用会报 11015001 Require build type must be debug or release。
#
# 用法：
#   ./build-debug.sh              # 只出主包
#   ./build-debug.sh --with-worker  # 顺带签 worker
#
set -euo pipefail

PROJ="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CT="${CT:-/home/smr/ohos/command-line-tools}"
export DEVECO_SDK_HOME="$CT/sdk"
export JAVA_HOME="${JAVA_HOME:-$HOME/.local/share/jdk/current}"
export NODE_HOME="$CT/tool/node"
export PATH="$CT/bin:$CT/tool/node/bin:$JAVA_HOME/bin:$PATH"

LIB="$CT/sdk/default/openharmony/toolchains/lib"
SIGN_TOOL="$LIB/hap-sign-tool.jar"
KEYSTORE="$LIB/OpenHarmony.p12"
KEYPWD="123456"
STORE_PWD="123456"
CERT="$PROJ/sign/OpenHarmonyApplication.pem"
PROFILE_JSON="$PROJ/sign/profile-debug.json"
PROFILE_P7B="$PROJ/sign/profile-debug.p7b"
OUT="$PROJ/dist-debug"

VNAME="$(python3 "$PROJ/tools/read-app-json5.py" "$PROJ/AppScope/app.json5" versionName)"
VCODE="$(python3 "$PROJ/tools/read-app-json5.py" "$PROJ/AppScope/app.json5" versionCode)"
BUNDLE="$(python3 "$PROJ/tools/read-app-json5.py" "$PROJ/AppScope/app.json5" bundleName)"

echo "== 星枢 debug $VNAME ($VCODE) · $BUNDLE"

# ---- 1) profile：把 bundle-name 对齐到当前包名，再签成 p7b ----
echo "-- 1/5 签 debug profile"
python3 - "$PROFILE_JSON" "$BUNDLE" <<'PY'
import json, sys
p, bundle = sys.argv[1], sys.argv[2]
d = json.load(open(p, encoding='utf-8'))
d['type'] = 'debug'
d['bundle-info']['bundle-name'] = bundle
d['bundle-info'].pop('distribution-certificate', None)
json.dump(d, open(p, 'w', encoding='utf-8'), ensure_ascii=False, indent=2)
print('   bundle-name -> %s, type=debug' % bundle)
PY
java -jar "$SIGN_TOOL" sign-profile \
  -keyAlias "openharmony application profile debug" \
  -signAlg "SHA256withECDSA" -mode "localSign" \
  -profileCertFile "$LIB/OpenHarmonyProfileDebug.pem" \
  -inFile "$PROFILE_JSON" -keystoreFile "$KEYSTORE" \
  -outFile "$PROFILE_P7B" -keyPwd "$KEYPWD" -keystorePwd "$STORE_PWD" >/dev/null
echo "   profile-debug.p7b ok"

# ---- 2) 编译（debug）----
echo "-- 2/5 编译 entry (buildMode=debug)"
cd "$PROJ"
hvigorw --mode module -p module=entry@default -p product=default \
  -p buildMode=debug assembleHap --no-daemon 2>&1 | tail -3

UNSIGNED="$PROJ/entry/build/default/outputs/default/entry-default-unsigned.hap"
[ -f "$UNSIGNED" ] || { echo "找不到 unsigned 产物"; exit 1; }

mkdir -p "$OUT"
echo "-- 3/5 签主包"
java -jar "$SIGN_TOOL" sign-app \
  -keyAlias "openharmony application release" \
  -signAlg "SHA256withECDSA" -mode "localSign" \
  -appCertFile "$CERT" -inFile "$UNSIGNED" \
  -keystoreFile "$KEYSTORE" \
  -outFile "$OUT/StarPivot-$VNAME-debug.hap" \
  -keyPwd "$KEYPWD" -keystorePwd "$STORE_PWD" \
  -profileFile "$PROFILE_P7B" 2>&1 | tail -1

# ---- 4) worker（可选）----
if [[ "${1:-}" == "--with-worker" ]]; then
  echo "-- 4/5 编译并签 worker"
  hvigorw --mode module -p module=entry_worker@default -p product=default \
    -p buildMode=debug assembleHap --no-daemon 2>&1 | tail -2
  WUNSIGNED="$PROJ/entry_worker/build/default/outputs/default/entry_worker-default-unsigned.hap"
  if [ -f "$WUNSIGNED" ]; then
    java -jar "$SIGN_TOOL" sign-app \
      -keyAlias "openharmony application release" \
      -signAlg "SHA256withECDSA" -mode "localSign" \
      -appCertFile "$CERT" -inFile "$WUNSIGNED" \
      -keystoreFile "$KEYSTORE" \
      -outFile "$OUT/worker-$VNAME-debug.hap" \
      -keyPwd "$KEYPWD" -keystorePwd "$STORE_PWD" \
      -profileFile "$PROFILE_P7B" 2>&1 | tail -1
  else
    echo "   ⚠ worker unsigned 产物缺失，跳过"
  fi
else
  echo "-- 4/5 跳过 worker（加 --with-worker 才出）"
fi

# ---- 5) 校验 ----
echo "-- 5/5 校验"
for f in "$OUT"/*.hap; do
  [ -f "$f" ] || continue
  printf '   %-34s ' "$(basename "$f")"
  java -jar "$SIGN_TOOL" verify-app -inFile "$f" \
    -outCertChain /tmp/_dc.cer -outProfile /tmp/_dp.p7b 2>&1 \
    | grep -q "verify-app success" && echo "签名 OK" || echo "签名失败"
done

echo
echo "产物：$OUT"
ls -la "$OUT"
