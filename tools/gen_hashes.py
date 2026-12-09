# -*- coding: utf-8 -*-
"""生成 1.2.7.32 产物哈希清单（含内嵌 worker 的 profile 事实）。"""
import hashlib
import io
import json
import os
import re
import sys
import zipfile

sys.stdout.reconfigure(encoding="utf-8", errors="replace")

REL_DIR = r"D:\Work\StarPivot_gh\release"
VNAME, VCODE = "1.2.7.32", 10020102

FILES = {
    "release": "StarPivot-%s-release.hap" % VNAME,
    "debug": "StarPivot-%s-debug.hap" % VNAME,
    "app": "StarPivot-%s.app" % VNAME,
}


def sha256_of(path):
    h = hashlib.sha256()
    with io.open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def worker_facts(hap_path):
    with zipfile.ZipFile(hap_path) as z:
        wb = z.read("resources/rawfile/starpivot-worker.hap")
        mj = json.loads(z.read("resources/rawfile/starpivot-worker.json").decode("utf-8"))
    # [SP-FIX-TRISTATE] 三态，不要把「没读到」和「读到空值」都写成 ""。
    # 前者说明锚点/窗口可能失效（需要人看），后者是 profile 真的没声明该字段
    # （某些 debug profile 就是不带 app-distribution-type）。两者混在一起，
    # 清单就失去了「这次解析到底成功没有」的信息。
    at = wb.find(b'{"version-name"')
    anchor_found = at >= 0
    win = wb[at:at + 8192].decode("utf-8", "ignore") if anchor_found else ""
    mt = re.search(r'"type"\s*:\s*"(debug|release)"', win)
    md = re.search(r'"app-distribution-type"\s*:\s*"([^"]*)"', win)
    return {
        "bytes": len(wb),
        "sha256": hashlib.sha256(wb).hexdigest(),
        "manifestSha256": mj["sha256"],
        "versionCode": mj["versionCode"],
        "anchorFound": anchor_found,
        "profileType": mt.group(1) if mt else None,
        "distributionType": md.group(1) if md else None,
    }


out = {"version": VNAME, "versionCode": VCODE, "artifacts": {}}
for kind, fn in FILES.items():
    p = os.path.join(REL_DIR, fn)
    if not os.path.exists(p):
        print("MISSING", fn)
        continue
    rec = {"file": fn, "bytes": os.path.getsize(p), "sha256": sha256_of(p)}
    if kind in ("release", "debug"):
        rec["embeddedWorker"] = worker_facts(p)
    elif kind == "app":
        # .app 里同样有一份 entry-default.hap（内嵌 worker），一并记录，
        # 否则「市场包里的 worker 是不是 release/app_gallery」这件事无从核对
        with zipfile.ZipFile(p) as za:
            inner = [n for n in za.namelist() if n.endswith(".hap")]
            if inner:
                tmp_inner = os.path.join(REL_DIR, "_inner_".join("") + inner[0])
                io.open(tmp_inner, "wb").write(za.read(inner[0]))
                try:
                    rec["embeddedWorker"] = worker_facts(tmp_inner)
                    rec["innerHap"] = inner[0]
                finally:
                    try:
                        os.remove(tmp_inner)
                    except Exception:
                        pass
    out["artifacts"][kind] = rec
    print("%-32s %9d B  sha256=%s" % (fn, rec["bytes"], rec["sha256"][:16]))
    if "embeddedWorker" in rec:
        w = rec["embeddedWorker"]
        print("%-32s %9d B  profile=%s/%s" % (
            "  └ embedded worker", w["bytes"], w["profileType"],
            w["distributionType"] or "(未声明)"))

dst = os.path.join(REL_DIR, "StarPivot-%s-hashes.json" % VNAME)
io.open(dst, "w", encoding="utf-8", newline="\n").write(
    json.dumps(out, ensure_ascii=False, indent=2))
print()
print("哈希清单 ->", dst)