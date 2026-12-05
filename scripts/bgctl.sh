#!/usr/bin/env bash
# 从电脑上激活 / 停止后台常驻会话（不用打开界面）
#
# 用途：CI、或者界面已经关掉但你想重新拉起后台会话。
# 前提：hdc 在 PATH 里，设备已 `hdc list targets` 可见，且已装好带工作模块的包。
#
# 用法:
#   ./scripts/bgctl.sh start [秒]     # 启动，秒=0 表示不限时
#   ./scripts/bgctl.sh stop           # 写停止标记后 force-stop
#   ./scripts/bgctl.sh status         # 读心跳文件
#   ./scripts/bgctl.sh install        # 单独装工作模块（需先解出 rawfile）
set -euo pipefail

BUNDLE="${BUNDLE:-com.starpivot.xs}"
MODULE="entry_test"
RUNNER="OpenHarmonyTestRunner"
STATUS="/data/app/el2/100/base/$BUNDLE/haps/entry/files/background-status.json"
STOP="/data/app/el2/100/base/$BUNDLE/haps/entry/files/background-stop.flag"

need_hdc() { command -v hdc > /dev/null || { echo "PATH 里没有 hdc" >&2; exit 1; }; }

case "${1:-}" in
  start)
    need_hdc
    SECS="${2:-0}"
    echo "== 拉起后台会话（$SECS 秒，0=不限）"
    hdc shell "aa test -b $BUNDLE -m $MODULE -s unittest $RUNNER -s mode worker -s seconds $SECS -w 3" || true
    echo "注：aa test 会因为 -w 超时而返回 Timeout 文案，这是预期行为。"
    sleep 3
    hdc shell "cat $STATUS" || echo "（还读不到心跳，再等几秒）"
    ;;
  stop)
    need_hdc
    echo "== 写停止标记"
    hdc shell "echo \$(date +%s) > $STOP" || true
    sleep 2
    hdc shell "aa force-stop $BUNDLE" || true
    hdc shell "rm -f $STOP" || true
    echo "== 已停止"
    ;;
  status)
    need_hdc
    hdc shell "cat $STATUS" 2>/dev/null || echo "无心跳文件（后台未运行）"
    ;;
  install)
    need_hdc
    echo "从包里解出工作模块要 root 或从桌面解 HAP，这里只做提示：" >&2
    echo "  unzip -p entry-default-signed.hap resources/rawfile/starpivot-worker.hap > /tmp/w.hap" >&2
    echo "  hdc file send /tmp/w.hap /data/local/tmp/w.hap && hdc shell bm install -p /data/local/tmp/w.hap" >&2
    exit 1
    ;;
  *)
    sed -n '1,12p' "$0"
    exit 1
    ;;
esac