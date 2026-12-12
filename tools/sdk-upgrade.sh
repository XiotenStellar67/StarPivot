#!/usr/bin/env bash
# sdk-upgrade —— HarmonyOS 命令行工具链的版本化管理与升级
#
# 为什么需要它：
#   华为的 command-line-tools 是**整包分发**（SDK + hvigor + ohpm + node 全在一起，
#   6.5 GB），hvigor 版本也由整包决定，不能像 npm 包那样单独升级。而下载入口在
#   developer.huawei.com 的登录墙后面，没有公开直链 —— 所以「自动下载」做不到，
#   能做到的是：拿到包之后，一条命令完成切换，失败了随时退回旧版。
#
# 它不下载任何东西。只负责本地这半边：
#   版本化存放 → 校验 → 原子切换 → 验证 → 回滚
#
# 用法：
#   ./sdk-upgrade.sh check                     看当前用的是哪版
#   ./sdk-upgrade.sh prepare                   把现有目录改成版本化布局（一次性）
#   ./sdk-upgrade.sh install <包.zip|包.tar.gz> 装新版并切换
#   ./sdk-upgrade.sh list                      列出已装的所有版本
#   ./sdk-upgrade.sh switch <版本>              切到指定版本
#   ./sdk-upgrade.sh verify                    用当前版本试编译
#   ./sdk-upgrade.sh rollback                  退回上一个版本
#
# 布局（迁移后）：
#   ~/ohos/command-line-tools              → 符号链接，指向下面某个版本目录
#   ~/ohos/.toolchains/5.1.0.840/          真实目录
#   ~/ohos/.toolchains/6.0.0.xxx/          真实目录
#   ~/ohos/.toolchains/.current            记录当前版本名，供 rollback 用
#
# 所有现有脚本里的 DEVECO_SDK_HOME="$HOME/ohos/command-line-tools/sdk" 不需要改。

set -euo pipefail

ROOT="${HOME}/ohos"
LINK="${ROOT}/command-line-tools"
STORE="${ROOT}/.toolchains"
CURRENT_FILE="${STORE}/.current"

# 验证用的工程（可用 SDK_VERIFY_PROJECT 覆盖）
PROJECT="${SDK_VERIFY_PROJECT:-${ROOT}/build/sp-12732}"

c_ok()   { printf '\033[32m%s\033[0m\n' "$*"; }
c_warn() { printf '\033[33m%s\033[0m\n' "$*" >&2; }
c_err()  { printf '\033[31m%s\033[0m\n' "$*" >&2; }
c_dim()  { printf '\033[2m%s\033[0m\n' "$*"; }
die()    { c_err "$*"; exit 1; }

# ---------------------------------------------------------------- 读版本

# 从工具链目录读出人类可读的版本信息。
# version.txt 是权威来源（华为自己写的），但新版本可能改名，所以还留了从
# oh-uni-package.json 兜底的路子 —— 那个文件每个 SDK 组件都有。
toolchain_version() {
  local dir="$1"
  if [[ -f "$dir/version.txt" ]]; then
    awk '/^# Version:/ {print $3; exit}' "$dir/version.txt"
    return
  fi
  local p="$dir/sdk/default/openharmony/ets/oh-uni-package.json"
  if [[ -f "$p" ]]; then
    python3 -c "import json;print(json.load(open('$p')).get('version','unknown'))" 2>/dev/null
    return
  fi
  echo "unknown"
}

sdk_api() {
  local dir="$1"
  local p="$dir/sdk/default/openharmony/ets/oh-uni-package.json"
  [[ -f "$p" ]] && python3 -c "import json;print(json.load(open('$p')).get('apiVersion','?'))" 2>/dev/null || echo "?"
}

hvigor_version() {
  local dir="$1"
  local p="$dir/hvigor/hvigor/package.json"
  [[ -f "$p" ]] && python3 -c "import json;print(json.load(open('$p')).get('version','?'))" 2>/dev/null || echo "?"
}

# 健康检查：能跑才是装好了。缺任何一个都算坏包。
validate_toolchain() {
  local dir="$1" bad=0
  for f in bin/hvigorw bin/ohpm tool/node/bin/node \
           sdk/default/openharmony/ets/oh-uni-package.json \
           sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar; do
    if [[ ! -e "$dir/$f" ]]; then
      c_err "  缺文件：$f"
      bad=1
    fi
  done
  return $bad
}

# ---------------------------------------------------------------- 命令

cmd_check() {
  if [[ ! -e "$LINK" ]]; then
    die "找不到 $LINK"
  fi
  local dir ver api hv mode
  dir="$(readlink -f "$LINK")"
  ver="$(toolchain_version "$dir")"
  api="$(sdk_api "$dir")"
  hv="$(hvigor_version "$dir")"
  [[ -L "$LINK" ]] && mode="版本化（可切换）" || mode="实体目录（未迁移）"

  echo "工具链路径 : $LINK"
  echo "实际目录   : $dir"
  echo "布局       : $mode"
  echo "整包版本   : $ver"
  echo "SDK API    : $api"
  echo "hvigor     : $hv"
  if [[ -f "$CURRENT_FILE" ]]; then
    echo "记录为     : $(cat "$CURRENT_FILE")"
  fi
  echo
  if [[ -f "$dir/version.txt" ]]; then
    c_dim "--- version.txt ---"
    sed 's/^/  /' "$dir/version.txt"
  fi
}

cmd_prepare() {
  if [[ -L "$LINK" ]]; then
    c_ok "已经是版本化布局，无需迁移"
    return
  fi
  [[ -d "$LINK" ]] || die "$LINK 不存在"

  local ver
  ver="$(toolchain_version "$LINK")"
  [[ "$ver" == "unknown" ]] && ver="legacy"

  mkdir -p "$STORE"
  local target="$STORE/$ver"
  if [[ -e "$target" ]]; then
    die "目标已存在：$target（请先手工确认）"
  fi

  c_warn "把 $LINK 迁移到 $target"
  c_warn "同一文件系统内改名，瞬间完成，不拷贝数据"
  mv "$LINK" "$target"
  ln -s "$target" "$LINK"
  echo "$ver" > "$CURRENT_FILE"
  c_ok "迁移完成，当前版本 $ver"
  echo
  c_dim "原有的 \$HOME/ohos/command-line-tools 路径继续可用（现在是指向版本目录的软链）"
}

cmd_install() {
  local pkg="${1:-}"
  [[ -n "$pkg" ]] || die "用法：$0 install <包.zip|包.tar.gz>"
  [[ -f "$pkg" ]] || die "包不存在：$pkg"

  if [[ ! -L "$LINK" ]]; then
    c_warn "当前不是版本化布局，先执行 prepare"
    cmd_prepare
  fi

  local tmp
  tmp="$(mktemp -d)"
  # 用展开后的字面量做 trap：$tmp 是 local，函数返回后就没了，
  # 而 set -u 会在 EXIT 触发时对未绑定变量报错。
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT

  c_dim "解包 $pkg"
  case "$pkg" in
    *.zip)          unzip -q "$pkg" -d "$tmp" ;;
    *.tar.gz|*.tgz) tar xzf "$pkg" -C "$tmp" ;;
    *.tar)          tar xf  "$pkg" -C "$tmp" ;;
    *) die "不认识的扩展名：$pkg" ;;
  esac

  # 包里可能直接是工具链根，也可能套了一层目录
  local src="$tmp"
  if [[ ! -d "$tmp/bin" ]]; then
    local inner
    inner="$(find "$tmp" -maxdepth 2 -name version.txt -printf '%h\n' 2>/dev/null | head -1)"
    [[ -n "$inner" ]] || die "包里找不到 version.txt，不像 command-line-tools"
    src="$inner"
  fi

  local ver
  ver="$(toolchain_version "$src")"
  [[ "$ver" == "unknown" ]] && die "读不出包内的版本号"

  c_dim "包内版本 $ver，校验完整性"
  validate_toolchain "$src" || die "包不完整，中止（未改动现有环境）"
  c_ok "校验通过"

  local target="$STORE/$ver"
  if [[ -e "$target" ]]; then
    c_warn "$ver 已存在，直接切换"
    cmd_switch "$ver"
    return
  fi

  c_dim "移动到 $target"
  mv "$src" "$target"

  local prev=""
  [[ -f "$CURRENT_FILE" ]] && prev="$(cat "$CURRENT_FILE")"

  # 原子切换：先建新链再改名，避免中间态
  ln -sfn "$target" "${LINK}.new"
  mv -Tf "${LINK}.new" "$LINK"
  echo "$ver" > "$CURRENT_FILE"

  c_ok "已切换到 $ver"
  [[ -n "$prev" ]] && c_dim "上一个版本 $prev（可用 rollback 退回）"
  echo
  cmd_check
}

cmd_list() {
  [[ -d "$STORE" ]] || { c_warn "还没迁移，先执行 prepare"; return; }
  local cur=""
  [[ -f "$CURRENT_FILE" ]] && cur="$(cat "$CURRENT_FILE")"
  printf '  %-18s %-6s %-12s %s\n' "版本" "API" "hvigor" ""
  for d in "$STORE"/*/; do
    [[ -d "$d" ]] || continue
    local name ver api hv mark=""
    name="$(basename "$d")"
    ver="$(toolchain_version "$d")"
    api="$(sdk_api "$d")"
    hv="$(hvigor_version "$d")"
    [[ "$name" == "$cur" ]] && mark="← 当前"
    printf '  %-18s %-6s %-12s %s\n' "$ver" "$api" "$hv" "$mark"
  done
}

cmd_switch() {
  local ver="${1:-}"
  [[ -n "$ver" ]] || die "用法：$0 switch <版本>"
  local target="$STORE/$ver"
  [[ -d "$target" ]] || die "没装这个版本：$ver"

  validate_toolchain "$target" || die "该版本不完整，拒绝切换"

  local prev=""
  [[ -f "$CURRENT_FILE" ]] && prev="$(cat "$CURRENT_FILE")"

  ln -sfn "$target" "${LINK}.new"
  mv -Tf "${LINK}.new" "$LINK"
  echo "$ver" > "$CURRENT_FILE"
  c_ok "已切换到 $ver"
  [[ -n "$prev" && "$prev" != "$ver" ]] && c_dim "上一个版本 $prev"
}

cmd_rollback() {
  local cur
  [[ -f "$CURRENT_FILE" ]] || die "没有当前版本记录，无法回滚"
  cur="$(cat "$CURRENT_FILE")"

  # 找与当前不同的最新一个
  local target=""
  for d in $(ls -1dt "$STORE"/*/ 2>/dev/null); do
    local name
    name="$(basename "$d")"
    if [[ "$name" != "$cur" ]]; then
      target="$name"
      break
    fi
  done
  [[ -n "$target" ]] || die "没有其他可用版本可退回"

  c_warn "从 $cur 退回 $target"
  cmd_switch "$target"
}

cmd_verify() {
  [[ -d "$PROJECT" ]] || die "验证工程不存在：$PROJECT"
  local dir ver api
  dir="$(readlink -f "$LINK")"
  ver="$(toolchain_version "$dir")"
  api="$(sdk_api "$dir")"

  echo "用 $ver (API $api) 编译 $PROJECT"
  echo

  local CT="$LINK"
  (
    cd "$PROJECT"
    export DEVECO_SDK_HOME="$CT/sdk"
    export JAVA_HOME="$HOME/.local/share/jdk/current"
    export NODE_HOME="$CT/tool/node"
    export PATH="$CT/bin:$CT/tool/node/bin:$JAVA_HOME/bin:$PATH"
    timeout 1200 hvigorw --mode module -p module=entry@default -p product=default \
      -p buildMode=release assembleHap --no-daemon 2>&1 | tail -20
  )
}

# ---------------------------------------------------------------- 入口

case "${1:-}" in
  check)    cmd_check ;;
  prepare)  cmd_prepare ;;
  install)  shift; cmd_install "${1:-}" ;;
  list)     cmd_list ;;
  switch)   shift; cmd_switch "${1:-}" ;;
  rollback) cmd_rollback ;;
  verify)   cmd_verify ;;
  *)
    sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
    ;;
esac
