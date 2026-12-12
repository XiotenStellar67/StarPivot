#!/usr/bin/env bash
# StarPivot 1.2.7.32 出包：签名 + 生成发布资产
#
# 为什么需要这个脚本：hvigor 的 SignHap 步骤要求 build-profile.json5 里配置
# signingConfigs，而本工程的签名材料是独立管理的（sign/profile.json + PEM），
# 所以走 hvigor 产出 unsigned，再由 hap-sign-tool.jar 本地签名。
#
# 用法: ./build-12732.sh
set -euo pipefail

CT="${CT:-$HOME/ohos/command-line-tools}"
LIB="$CT/sdk/default/openharmony/toolchains/lib"
JAR="$LIB/hap-sign-tool.jar"
KEYSTORE="$LIB/OpenHarmony.p12"
PROFILE_CERT="$LIB/OpenHarmonyProfileDebug.pem"
export DEVECO_SDK_HOME="$CT/sdk"
export JAVA_HOME="${JAVA_HOME:-$HOME/.local/share/jdk/current}"
export PATH="$CT/bin:$CT/tool/node/bin:$JAVA_HOME/bin:$PATH"
export NODE_HOME="$CT/tool/node"

ROOT="$(cd "$(dirname "$0")" && pwd)"
XS="$ROOT/XS工具箱"
OUT="$ROOT/dist-1.2.7.32"
mkdir -p "$OUT"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

log() { printf '\033[1;36m==> %s\033[0m\n' "$*"; }

# ── 用模板 profile 生成指定 bundleName 的 profile.json ──────────────
make_profile() {
  local tmpl="$1" bundle="$2" dst="$3"
  python3 - "$tmpl" "$dst" "$bundle" <<'PY'
import json, sys
src, dst, bundle = sys.argv[1], sys.argv[2], sys.argv[3]
d = json.load(open(src, encoding='utf-8'))
d.setdefault('bundle-info', {})['bundle-name'] = bundle
json.dump(d, open(dst, 'w', encoding='utf-8'), ensure_ascii=False, indent=2)
PY
}

# ── 签名一个 hap：profile → p7b → sign-app → verify ─────────────────
sign_one() {
  local hap="$1" bundle="$2" tmpl="$3" outdir="$4" tag="$5"
  local prof="$WORK/$tag-profile.json"
  local p7b="$WORK/$tag-profile.p7b"
  make_profile "$tmpl" "$bundle" "$prof"

  java -jar "$JAR" sign-profile -mode localSign \
    -keyAlias "openharmony application profile debug" -signAlg SHA256withECDSA \
    -profileCertFile "$PROFILE_CERT" -inFile "$prof" \
    -keystoreFile "$KEYSTORE" -outFile "$p7b" \
    -keyPwd 123456 -keystorePwd 123456 > /dev/null

  # 去掉 -unsigned 后缀再加 -signed，得到 entry-default-signed.hap
  local base
  base="$(basename "$hap")"
  # entry-default-unsigned.hap → entry-default
  base="${base%-unsigned.hap}"
  local out="$outdir/${base}-signed.hap"
  java -jar "$JAR" sign-app -mode localSign \
    -keyAlias "openharmony application release" -signAlg SHA256withECDSA \
    -appCertFile "$ROOT/sign/OpenHarmonyApplication.pem" -profileFile "$p7b" \
    -inFile "$hap" -outFile "$out" \
    -keystoreFile "$KEYSTORE" -keyPwd 123456 -keystorePwd 123456 > /dev/null

  java -jar "$JAR" verify-app -inFile "$out" \
    -outCertChain "$WORK/$tag.c.cer" -outProfile "$WORK/$tag.p.p7b" > /dev/null 2>&1 \
    && echo "    verify OK" >&2
  echo "$out"
}

# ── 1. 主应用（含 entry + entry_worker 的 .app）────────────────────
log "1/3 构建主应用"
cd "$ROOT"
ohpm install --all > /dev/null 2>&1 || true
rm -rf entry/build entry_worker/build build
hvigorw assembleApp -p product=default -p buildMode=release --no-daemon 2>&1 \
  | grep -E 'ERROR|BUILD' | tail -3
APP="$ROOT/build/outputs/default/$(basename "$ROOT")-default-unsigned.app"
[[ -f "$APP" ]] || { echo "找不到 .app：$APP" >&2; exit 1; }

log "1/3 签名主应用（.app 内的 hap 需要一个一个签）"
# 解出两个 hap，分别签名，再重新打包成 .app
mkdir -p "$WORK/app"
unzip -q "$APP" -d "$WORK/app"
ls "$WORK/app"
for hap in "$WORK/app"/*.hap; do
  tag=$(basename "$hap" .hap)
  log "  签 $tag"
  sign_one "$hap" "com.starpivot.xs" "$ROOT/sign/profile.json" "$WORK/app" "$tag"
done

log "1/3 重打包 .app"
# 只留签好名的 hap 和 pack.info，unsigned 的一律清掉
mkdir -p "$WORK/pkg"
for f in "$WORK/app"/*-signed.hap; do cp "$f" "$WORK/pkg/"; done
cp "$WORK/app/pack.info" "$WORK/pkg/" 2>/dev/null || true
# 签名后的 hap 文件名要去掉 -signed 后缀，.app 里必须叫 entry-default.hap
cd "$WORK/pkg"
for f in *-signed.hap; do
  [[ -e "$f" ]] || continue
  # entry-default.hap-signed.hap → entry-default.hap
  mv "$f" "${f%.hap-signed.hap}.hap"
done
rm -f "$OUT/StarPivot-1.2.7.32-signed.app"
zip -q -r "$OUT/StarPivot-1.2.7.32-signed.app" .
ls -la

# ── 2. XS工具箱 ────────────────────────────────────────────────────
log "2/3 构建 XS工具箱"
# XS工具箱是独立工程，但放在主工程子目录里时 hvigor 会向上找到父工程的
# hvigorfile.ts 而报 "Invalid project path"。复制到工程外单独构建。
rm -rf "$WORK/xs"
cp -a "$XS" "$WORK/xs"
rm -rf "$WORK/xs/entry/build"
cd "$WORK/xs"
ohpm install --all > /dev/null 2>&1 || true
hvigorw --mode module -p module=entry@default -p product=default -p buildMode=release \
  assembleHap --no-daemon 2>&1 | grep -E 'ERROR|BUILD' | tail -3
XS_HAP="$WORK/xs/entry/build/default/outputs/default/entry-default-unsigned.hap"
[[ -f "$XS_HAP" ]] || { echo "XS工具箱 hap 缺失" >&2; exit 1; }

log "2/3 签名 XS工具箱"
XS_SIGNED=$(sign_one "$XS_HAP" "com.starpivot.tools.xs" "$ROOT/sign/profile.json" "$OUT" "xs")
mv "$XS_SIGNED" "$OUT/XSTools-1.2.7.32-signed.hap"

# ── 3. 校验清单 ────────────────────────────────────────────────────
log "3/3 生成 SHA256SUMS 与 version.json"
cd "$OUT"
sha256sum *.app *.hap > SHA256SUMS.txt
python3 - "$OUT" <<'PY'
import hashlib, json, os, sys, time
out = sys.argv[1]
def info(name):
    p = os.path.join(out, name)
    if not os.path.exists(p): return None
    h = hashlib.sha256(open(p,'rb').read()).hexdigest()
    return {"file": name, "size": os.path.getsize(p), "sha256": h}
app = info('StarPivot-1.2.7.32-signed.app')
xs  = info('XSTools-1.2.7.32-signed.hap')
d = {
  "version": "1.2.7.32", "versionCode": 10020102,
  "date": time.strftime('%Y-%m-%d'),
  "bundle": "com.starpivot.xs",
  "modules": ["entry", "entry_worker"],
}
if app: d.update(app)
if xs: d["xs"] = dict(xs, name="XS工具箱", version="1.2.7.32",
                      versionCode=10020102, bundle="com.starpivot.tools.xs")
json.dump(d, open(os.path.join(out,'version.json'),'w',encoding='utf-8'),
          ensure_ascii=False, indent=2)
print(json.dumps(d, ensure_ascii=False, indent=2))
PY

log "完成，产物在 $OUT"
ls -la "$OUT"
