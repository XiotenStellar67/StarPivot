#!/bin/bash
# 星枢下载镜像同步：从 GitHub Release 拉最新产物到本地，**自动去掉 .zip 外壳**
#
# 背景：GitHub Releases 拒收 .app 扩展名（当 macOS 应用包处理），
#   一体化容器上传时套了层 .zip，用户拿到 StarPivot-x.y.z-signed.app.zip
#   得手动改名才能 hdc install，很别扭。
#   这个脚本拉下来后直接存成 .app，用户从镜像下到的就是能直接装的文件。
#
# 放到服务器：/www/wwwroot/starpivot/sync-downloads.sh
# 定时（每 30 分钟）：
#   crontab -e
#   */30 * * * * /bin/bash /www/wwwroot/starpivot/sync-downloads.sh >> /www/wwwlogs/starpivot.sync.log 2>&1
#
# 手动跑一次： bash /www/wwwroot/starpivot/sync-downloads.sh

set -uo pipefail

REPO="XiotenStellar67/StarPivot"
DEST="/www/wwwroot/starpivot/downloads"
API="https://api.github.com/repos/${REPO}/releases/latest"
UA="StarPivot-Mirror/1.0"

mkdir -p "$DEST"
cd "$DEST" || exit 1

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }

log "===== 同步开始"

# ---- 1) 取最新 release 的资产清单 ----
JSON="$(curl -fsSL --max-time 30 -H "User-Agent: ${UA}" -H "Accept: application/vnd.github+json" "$API")"
if [ -z "$JSON" ]; then
  log "!! 拉取 release 失败（网络或限流），保留现有镜像不动"
  exit 0
fi

TAG="$(printf '%s' "$JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tag_name",""))')"
if [ -z "$TAG" ]; then
  log "!! 解析 tag 失败，退出"
  exit 0
fi
log "最新版本：$TAG"

# 版本没变就不重复下载（省流量）
if [ -f ".synced-tag" ] && [ "$(cat .synced-tag)" = "$TAG" ]; then
  log "版本未变，跳过下载（删 .synced-tag 可强制刷新）"
  # 注意：不 exit —— 下面的别名/校验和仍要跑，否则首次同步后会一直缺
else
  # ---- 2) 逐个资产下载 ----
  printf '%s' "$JSON" | python3 -c '
import json, sys
d = json.load(sys.stdin)
for a in d.get("assets", []):
    print(a["name"] + "\t" + a["browser_download_url"] + "\t" + str(a["size"]))
' | while IFS=$'\t' read -r NAME URL SIZE; do
    [ -z "$NAME" ] && continue

    # ---- 关键：去掉 .zip 外壳 ----
    # StarPivot-1.2.7.33-signed.app.zip  →  StarPivot-1.2.7.33-signed.app
    # 其余（.hap / .txt）原样保留
    OUT="$NAME"
    case "$NAME" in
      *.app.zip) OUT="${NAME%.zip}" ;;
    esac

    # GitHub 的 SHA256SUMS.txt 里写的是 .app.zip，而本地存成 .app，
    # 名字对不上会误导用户。跳过它，下面按本地真实文件名重新生成。
    case "$NAME" in
      SHA256SUMS.txt) log "  跳过 SHA256SUMS.txt（本地重新生成，见第 4 步）"; continue ;;
    esac

    # 大小与本地一致就跳过
    if [ -f "$OUT" ] && [ "$(stat -c%s "$OUT")" = "$SIZE" ]; then
      log "  跳过 $OUT（已有，大小一致）"
      continue
    fi

    log "  下载 $NAME → $OUT ($SIZE B)"
    TMP="${OUT}.part"
    if curl -fsSL --max-time 600 --retry 2 --retry-delay 3 \
            -H "User-Agent: ${UA}" -o "$TMP" "$URL"; then
      mv -f "$TMP" "$OUT"
      log "    ✓ $(stat -c%s "$OUT") B"
    else
      rm -f "$TMP"
      log "    ✗ 下载失败，保留旧文件"
    fi
  done

  printf '%s' "$TAG" > .synced-tag
fi

# ---- 3) 维护「latest」别名（页面兜底用固定文件名）----
for pair in "StarPivot:starpivot-latest.hap" \
            "worker:worker-latest.hap" \
            "XSTools:xstools-latest.hap"; do
  prefix="${pair%%:*}"
  alias="${pair##*:}"
  # 排除 *-latest.hap 自己：worker-latest.hap 也匹配 worker-*.hap，
  # 不加过滤会把软链指向自己，下载直接失效
  src="$(ls -1t ${prefix}-*.hap 2>/dev/null | grep -v -- '-latest\.hap$' | head -1)"
  [ -n "$src" ] && [ -f "$src" ] && ln -sf "$src" "$alias" && log "  别名 $alias → $src"
done

# .app 的 latest 别名（带版本号的那个，排除别名自身）
appsrc="$(ls -1t StarPivot-*.app 2>/dev/null | grep -v 'starpivot-latest' | head -1)"
if [ -n "$appsrc" ]; then
  ln -sf "$appsrc" "starpivot-latest.app"
  log "  别名 starpivot-latest.app → $appsrc"
fi

# 清掉不属于当前版本的历史垃圾文件（test-clean.hap 之类手工放的）
for f in *.hap *.app; do
  [ -f "$f" ] || continue
  case "$f" in
    *-latest.hap|*-latest.app) continue ;;
    StarPivot-*.hap|StarPivot-*.app|worker-*.hap|XSTools-*.hap|xstools-*.hap) continue ;;
  esac
  log "  清理无关文件 $f"
  rm -f "$f"
done

# ---- 4) 校验和（对最终文件名，不带 .zip）----
if command -v sha256sum >/dev/null 2>&1; then
  : > SHA256SUMS.txt
  for f in *.hap *.app; do
    [ -f "$f" ] || continue
    case "$f" in *-latest.hap|*-latest.app) continue ;; esac   # 别名别进校验和
    sha256sum "$f" >> SHA256SUMS.txt
  done
  log "  已生成 SHA256SUMS.txt（$(wc -l < SHA256SUMS.txt) 行）"
fi

# ---- 4.5) 生成 version.json ----
#
# 以前这个文件是手工维护的，于是每次发版它都落后一截：站点主按钮读的正是它，
# 结果就是「包已经发到 GitHub 了，首页还指着上一个版本」。
# 手工更新迟早会忘，所以改成从 Release 元数据 + 本地实际下载的文件算出来。
if [ -n "${JSON:-}" ]; then
  printf '%s' "$JSON" | python3 -c '
import json, sys, os, hashlib

rel = json.load(sys.stdin)
tag = rel.get("tag_name", "")
ver = tag[1:] if tag.startswith("v") else tag
assets = {a.get("name"): a for a in rel.get("assets", [])}

def sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()

def pick(pattern_prefix, pattern_suffix, exclude=""):
    """在当前目录找最新的匹配文件（跳过 latest 软链与排除项）"""
    best, best_t = None, -1
    for n in os.listdir("."):
        if not (n.startswith(pattern_prefix) and n.endswith(pattern_suffix)):
            continue
        # 注意：exclude 默认是空串，而任何字符串都 startswith("")，
        # 所以必须先判 exclude 非空 —— 否则整个匹配会被跳过，一个都选不出来。
        if (exclude and n.startswith(exclude)) or "-latest" in n:
            continue
        if not os.path.isfile(n):
            continue
        t = os.path.getmtime(n)
        if t > best_t:
            best, best_t = n, t
    return best

def version_code(hap_name):
    """从主包里的 module.json 读 versionCode，读不到就退 0"""
    try:
        import zipfile
        with zipfile.ZipFile(hap_name) as z:
            m = json.loads(z.read("module.json"))
        return int(m.get("app", {}).get("versionCode", 0))
    except Exception:
        return 0

out = {
    "version": ver,
    "versionCode": 0,
    "date": (rel.get("published_at") or "")[:10],
    "bundleName": "com.starpivot.xs",
}

# 一体化容器：GitHub 名是 .app.zip，本地存成 .app
app = pick("StarPivot-", ".app")
if app:
    gh = app + ".zip"                      # GitHub 那边的真实资产名
    a = assets.get(gh) or assets.get(app) or {}
    # bundle.target 就是「下载后应该叫什么」，站点用它拼镜像地址
    out["bundle"] = {
        "file": gh,
        "target": app,
        "size": os.path.getsize(app),
        "sha256": sha(app),
        "url": a.get("browser_download_url", ""),
    }

main = pick("StarPivot-", ".hap")
if main:
    a = assets.get(main) or {}
    out["file"] = main
    out["size"] = os.path.getsize(main)
    out["sha256"] = sha(main)
    out["url"] = a.get("browser_download_url", "")
    out["versionCode"] = version_code(main)

worker = pick("worker-", ".hap")
if worker:
    a = assets.get(worker) or {}
    out["worker"] = {
        "file": worker,
        "size": os.path.getsize(worker),
        "sha256": sha(worker),
        "url": a.get("browser_download_url", ""),
    }

xs = pick("XSTools-", ".hap")
if xs:
    a = assets.get(xs) or {}
    out["xs"] = {
        "name": "XS\u5de5\u5177\u7bb1",
        "version": ver,
        "file": xs,
        "size": os.path.getsize(xs),
        "sha256": sha(xs),
        "url": a.get("browser_download_url", ""),
        "bundleName": "com.starpivot.tools.xs",
    }

if out.get("bundle"):
    json.dump(out, open("version.json", "w", encoding="utf-8"),
              ensure_ascii=False, indent=2)
    print("  version.json 已生成：" + ver)
    # /api/mirror.json 也是手工维护的同一个毛病：站点虽然优先读 /api/latest.json，
    # 但 mirror.json 落后会误导任何直接看它的人（包括排查问题时的我自己）。
    # 顺手一起写，反正数据都在手上了。
    import os as _os
    api_dir = _os.path.join(_os.path.dirname(_os.getcwd()), "api")
    if _os.path.isdir(api_dir):
        mirror = {
            "tag": tag,
            "name": rel.get("name") or tag,
            "published": rel.get("published_at") or "",
            "html_url": rel.get("html_url") or "",
            "body": rel.get("body") or "",
            "assets": [
                {
                    "name": a.get("name"),
                    "size": a.get("size"),
                    "url": a.get("browser_download_url"),
                }
                for a in rel.get("assets", [])
            ],
        }
        json.dump(mirror, open(_os.path.join(api_dir, "mirror.json"), "w",
                              encoding="utf-8"), ensure_ascii=False, indent=2)
        print("  /api/mirror.json 已同步：" + tag)
else:
    print("  version.json 跳过：没找到 .app 产物")
'
else
  log "  version.json 跳过：本轮没拿到 Release 元数据"
fi

# ---- 5) 权限 ----
chown -R www:www "$DEST" 2>/dev/null || true
find "$DEST" -maxdepth 1 -type f -name '*.hap' -exec chmod 644 {} \; 2>/dev/null
find "$DEST" -maxdepth 1 -type f -name '*.app' -exec chmod 644 {} \; 2>/dev/null
chmod 644 SHA256SUMS.txt 2>/dev/null

log "===== 同步完成"
ls -la "$DEST" | tail -n +2
