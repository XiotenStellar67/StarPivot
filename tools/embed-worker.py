#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
embed-worker —— 把 ohosTest 构建出来的工作模块 HAP 内嵌进主模块 HAP 的 rawfile。

为什么需要它：
  HarmonyOS 一个应用只能有一个入口 ability 的 HAP 随主包上架，
  entry_test 这种测试模块没法让用户手动装第二个包。把它当资源塞进
  rawfile，首次运行时用 shell（uid 2000）自行 bm install，用户只装一个包。

做的事（顺序固定，任何一步失败都不写产物）：
  1. 读主包 HAP，校验它不已经内嵌过 worker（防递归内嵌）；
  2. 读 worker HAP，算 sha256 / size；
  3. 生成 starpivot-worker.json 清单（包名 / 模块名 / versionCode / sha256 / size）；
  4. 把 worker.hap 与清单一起写进主包 rawfile；
  5. 落盘主包，打印清单摘要。

用法：
  python3 tools/embed-worker.py \
      --main entry/build/default/outputs/default/entry-default-unsigned.hap \
      --worker entry/build/default/outputs/ohosTest/entry-ohosTest-unsigned.hap \
      --bundle com.starpivot.hdctool.xs --module entry_test --version-code 1002001 \
      --out entry/build/default/outputs/default/entry-default-unsigned.hap
"""

import argparse
import hashlib
import json
import os
import shutil
import sys
import tempfile
import zipfile

WORKER_HAP_NAME = 'starpivot-worker.hap'
WORKER_JSON_NAME = 'starpivot-worker.json'
RAW_DIR = 'resources/rawfile'


def die(msg: str) -> None:
    print('[embed-worker] 失败：' + msg, file=sys.stderr)
    sys.exit(1)


def sha256_of(path: str) -> str:
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument('--main', required=True, help='主模块未签名 HAP')
    ap.add_argument('--worker', required=True, help='ohosTest 未签名 HAP')
    ap.add_argument('--bundle', required=True, help='bundleName')
    ap.add_argument('--module', required=True, help='worker 模块名，须为 entry_test')
    ap.add_argument('--version-code', required=True, type=int)
    ap.add_argument('--out', required=True, help='输出 HAP 路径')
    a = ap.parse_args()

    for p in (a.main, a.worker):
        if not os.path.isfile(p):
            die('找不到文件 ' + p)
    if a.module != 'entry_test':
        die('worker 模块名必须是 entry_test，当前 ' + a.module)

    size = os.path.getsize(a.worker)
    if size < 1024 or size > 16 * 1024 * 1024:
        die('worker HAP 体积 %d 不在 1KB~16MB 之间' % size)

    # ── [SP-FIX-EMBED-VERIFY] 校验 worker HAP 内部真实元数据 ──────────
    # 历史事故：只构建 entry@default、没构建 entry@ohosTest，主包升到 1.2.7.31 而
    # 内嵌 worker 还是 1.2.7.30，manifest 里却按命令行参数写了新版本号 —— 两张表对不上，
    # 应用内 uid 2000 的 bm install 直接报 9568273。这里必须拿 worker 自己 module.json 说话。
    with zipfile.ZipFile(a.worker) as zw:
        if 'module.json' not in zw.namelist():
            die('worker HAP 缺少 module.json')
        wmj = json.loads(zw.read('module.json').decode('utf-8'))
        w_app = wmj.get('app', {})
        w_mod = wmj.get('module', {})
        if w_app.get('bundleName') != a.bundle:
            die('worker bundleName 不符：期望 %s，实际 %s'
                % (a.bundle, w_app.get('bundleName')))
        if w_mod.get('name') != a.module:
            die('worker moduleName 不符：期望 %s，实际 %s'
                % (a.module, w_mod.get('name')))
        if w_app.get('versionCode') != a.version_code:
            die('worker versionCode 不符：期望 %s，实际 %s\n'
                '  → 多半是只构建了 entry@default、没构建 entry@ohosTest。\n'
                '  → 先跑：node hvigorw.js assembleHap -p product=default -p module=entry@ohosTest'
                % (a.version_code, w_app.get('versionCode')))
        if 'ets/sourceMaps.map' in zw.namelist():
            die('worker 仍含 ets/sourceMaps.map，请先运行 tools/strip-worker.py')
        if 'pack.info' in zw.namelist():
            wpi = json.loads(zw.read('pack.info').decode('utf-8'))
            wmods = [m.get('distro', {}).get('moduleName')
                     for m in wpi.get('summary', {}).get('modules', [])]
            if wmods != [a.module]:
                die('worker pack.info 包含多模块或模块名不符：%s（须先运行 tools/strip-worker.py）' % wmods)

    with zipfile.ZipFile(a.main) as z:
        names = z.namelist()
        for n in names:
            if n.startswith(RAW_DIR + '/') and n.endswith(WORKER_HAP_NAME):
                die('主包已内嵌过 worker（%s），拒绝递归内嵌' % n)
        if 'module.json' not in names:
            die('主包里没有 module.json，不像一个 HAP')
        # 主包版本与 debug 标志也要对得上
        mmj = json.loads(z.read('module.json').decode('utf-8'))
        m_app = mmj.get('app', {})
        if m_app.get('versionCode') != a.version_code:
            die('主包 versionCode 不符：期望 %s，实际 %s'
                % (a.version_code, m_app.get('versionCode')))
        if m_app.get('debug') != w_app.get('debug'):
            die('主包与 worker 的 debug 标志不一致（main=%s, worker=%s），release 包请先用 strip-worker.py 处理 worker'
                % (m_app.get('debug'), w_app.get('debug')))

    digest = sha256_of(a.worker)
    manifest = {
        'bundleName': a.bundle,
        'moduleName': a.module,
        'versionCode': a.version_code,
        'sha256': digest,
        'size': size,
    }
    manifest_bytes = json.dumps(manifest, ensure_ascii=False, indent=2).encode('utf-8')

    tmpdir = tempfile.mkdtemp(prefix='embed-worker-')
    try:
        staged = os.path.join(tmpdir, os.path.basename(a.out))
        with zipfile.ZipFile(a.main) as zin, zipfile.ZipFile(staged, 'w', zipfile.ZIP_DEFLATED) as zout:
            for item in zin.infolist():
                data = zin.read(item.filename)
                # HAP 必须是 store 方式存 resources.index 之类；这里统一保序重写
                zout.writestr(item, data)
            zout.writestr(RAW_DIR + '/' + WORKER_HAP_NAME, open(a.worker, 'rb').read())
            zout.writestr(RAW_DIR + '/' + WORKER_JSON_NAME, manifest_bytes)

        with zipfile.ZipFile(staged) as z:
            got = z.read(RAW_DIR + '/' + WORKER_JSON_NAME)
            if json.loads(got.decode('utf-8'))['sha256'] != digest:
                die('回读校验失败，清单 sha256 不一致')
            if hashlib.sha256(z.read(RAW_DIR + '/' + WORKER_HAP_NAME)).hexdigest() != digest:
                die('回读校验失败，内嵌 worker 字节与源文件不一致')

        shutil.move(staged, a.out)
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)

    print('[embed-worker] 已内嵌 %s (%d 字节, sha256=%s)' % (WORKER_HAP_NAME, size, digest[:16] + '…'))
    print('[embed-worker] 清单：' + json.dumps(manifest, ensure_ascii=False))
    print('[embed-worker] 产物：' + a.out)


if __name__ == '__main__':
    main()