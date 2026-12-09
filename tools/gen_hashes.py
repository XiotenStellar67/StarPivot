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
    at = wb.find(b'{"version-name"')
    win = wb[at:at + 8192].decode("utf-8", "ignore") if at >= 0 else ""
    mt = re.search(r'"type"\s*:\s*"(debug|release)"', win)
    md = re.search(r'"app-distribution-type"\s*:\s*"([^"]*)"', win)
    return {
        "bytes": len(wb),
        "sha256": hashlib.sha256(wb).hexdigest(),
        "manifestSha256": mj["sha256"],
        "versionCode": mj["versionCode"],
        "profileType": mt.group(1) if mt else "unknown",
        "distributionType": md.group(1) if md else "",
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