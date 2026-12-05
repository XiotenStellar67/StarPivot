#!/usr/bin/env bash
# 构建工作模块（entry_test）HAP —— 后台常驻体的本体
#
# 用法: ./scripts/build-worker.sh [工程目录]
#
# 产物: entry/build/default/outputs/ohosTest/entry-ohosTest-unsigned.hap
# 它不会被单独安装，而是由 tools/embed-worker.py 塞进主包 rawfile。
set -euo pipefail

PROJ="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
CT="${CT:-$HOME/ohos/command-line-tools}"
export DEVECO_SDK_HOME="$CT/sdk"
export JAVA_HOME="${JAVA_HOME:-$HOME/.local/share/jdk/current}"
export PATH="$CT/bin:$CT/tool/node/bin:$JAVA_HOME/bin:$PATH"
export NODE_HOME="$CT/tool/node"

cd "$PROJ"
hvigorw --mode module \
  -p module=entry@ohosTest -p product=default -p isOhosTest=true \
  assembleHap --no-daemon

HAP="$PROJ/entry/build/default/outputs/ohosTest/entry-ohosTest-unsigned.hap"
[[ -f "$HAP" ]] || { echo "未产出工作模块 HAP" >&2; exit 1; }
echo "工作模块 -> $HAP ($(du -h "$HAP" | cut -f1))"