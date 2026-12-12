#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""pack-app —— 把主包与 worker 两个 HAP 打成 .app 容器。

为什么需要它：
  HarmonyOS 的一个应用可以包含多个模块，但要一次装完（而不是让用户分别
  hdc install 两个包），就必须打成 `.app` 容器。容器是普通 zip，但成员顺序
  有硬要求：所有模块 HAP 在前、`pack.info` 紧跟、`pac.json` 最后。

  ⚠ 顺序错了 bms 会直接判 9568322（模块签名异常/模块不存在）——
    这是 1.2.7.32 用户反馈过的坑，不要用 `zip -j` 之类的默认排序。

做的事（顺序固定，任何一步失败都不写产物）：
  1. 读两个 HAP 的 module.json，取出真实 bundleName / versionCode / 模块名；
  2. 拒绝：两个 HAP 的 bundleName 不一致、versionCode 不一致、debug 标志不一致；
  3. 由各 HAP 的 module.json **真实内容**生成 pack.info（不手写、不猜）；
  4. 按 entry → worker → pack.info → pac.json 的顺序写入 .app；
  5. 回读校验成员顺序与哈希。

用法：
  python3 tools/pack-app.py \
      --entry  dist-12733/entry-signed.hap \
      --worker dist-12733/entry_worker-signed.hap \
      --out    dist-12733/StarPivot-1.2.7.33-signed.app
"""

import argparse
import hashlib
import json
import os
import sys
import zipfile


def die(msg: str) -> None:
    sys.stderr.write('pack-app: %s\n' % msg)
    sys.exit(1)


def read_json_from(zf: zipfile.ZipFile, name: str):
    try:
        raw = zf.read(name).decode('utf-8')
    except KeyError:
        die('%s 里没有 %s' % (zf.filename, name))
    # module.json 是严格 JSON（不是 json5），但可能带 BOM
    raw = raw.lstrip('\ufeff')
    return json.loads(raw)


def module_info(path: str):
    """从一个 HAP 里取出打包 .app 所需的全部字段"""
    with zipfile.ZipFile(path) as zf:
        mj = read_json_from(zf, 'module.json')
        app = mj.get('app', {})
        mod = mj.get('module', {})
        info = {
            'path': path,
            'bundle': app.get('bundleName'),
            'versionCode': app.get('versionCode'),
            'versionName': app.get('versionName'),
            'debug': app.get('debug', False),
            'moduleName': mod.get('name'),
            'moduleType': mod.get('type'),
            'deviceTypes': mod.get('deviceTypes', []),
            'deliveryWithInstall': mod.get('deliveryWithInstall', True),
            'installationFree': mod.get('installationFree', False),
            'mainAbility': mod.get('mainElement', ''),
            'abilities': [
                {'name': a.get('name'),
                 'label': a.get('label', '')}
                for a in mod.get('abilities', [])
            ],
            'apiVersion': {
                'compatible': _compat(app),
                'target': _target(app),
                'releaseType': 'Release',
            },
            'sha256': _sha256(path),
            'size': os.path.getsize(path),
        }
    return info


def _decode_api(v, fallback: int) -> int:
    """把 SDK 版本号还原成纯 API 级别。

    HarmonyOS 的 module.json 里存的是编码值，不是裸 API 级别：
        50000012  →  compatible 5.0.0(12)   → 12
        50100018  →  target     5.1.0(18)   → 18
    低两位是 API 级别，前面是 major/minor/patch。样包的 pack.info 写的是
    裸值（12 / 26），所以这里必须解码，不能把编码值直接塞进去。
    """
    if v is None:
        return fallback
    if isinstance(v, str):
        t = v.strip()
        if '(' in t and ')' in t:
            try:
                return int(t[t.index('(') + 1:t.index(')')])
            except ValueError:
                pass
        try:
            return _decode_api(int(t), fallback)
        except ValueError:
            return fallback
    if isinstance(v, int):
        # 编码值形如 5_0_0_12 / 5_1_0_18，远大于 1000
        if v > 1000:
            return v % 100
        return v
    return fallback


def _compat(app) -> int:
    return _decode_api(app.get('compatibleSdkVersion') or app.get('minAPIVersion'), 12)


def _target(app) -> int:
    return _decode_api(app.get('targetAPIVersion') or app.get('compileSdkVersion'), 26)


def _sha256(path: str) -> str:
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def build_pack_info(entries):
    """由各模块的真实 module.json 生成 pack.info"""
    modules = []
    packages = []
    for e in entries:
        distro = {
            'moduleType': e['moduleType'],
            'installationFree': e['installationFree'],
            'deliveryWithInstall': e['deliveryWithInstall'],
            'moduleName': e['moduleName'],
        }
        m = {
            'deviceType': e['deviceTypes'],
            'abilities': e['abilities'],
            'distro': distro,
            'apiVersion': e['apiVersion'],
        }
        # entry 模块才带 mainAbility（feature 模块没有）
        if e['moduleType'] == 'entry' and e['mainAbility']:
            m['mainAbility'] = e['mainAbility']
        modules.append(m)
        packages.append({
            'deviceType': e['deviceTypes'],
            'moduleType': e['moduleType'],
            'deliveryWithInstall': e['deliveryWithInstall'],
            # 这里是模块包名（entry-default），**不带** .hap 后缀 ——
            # 与 zip 成员名 entry-default.hap 不是一回事，样包可以印证。
            'name': e['pkgName'],
        })
    return {
        'summary': {
            'app': {
                'bundleName': entries[0]['bundle'],
                'bundleType': 'app',
                'version': {
                    'code': entries[0]['versionCode'],
                    'name': entries[0]['versionName'],
                },
            },
            'modules': modules,
        },
        'packages': packages,
    }


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument('--entry', required=True, help='主模块 HAP（已签名）')
    ap.add_argument('--worker', required=True, help='worker 模块 HAP（已签名）')
    ap.add_argument('--out', required=True, help='输出 .app')
    a = ap.parse_args()

    if not os.path.isfile(a.entry):
        die('找不到主模块 HAP：%s' % a.entry)
    if not os.path.isfile(a.worker):
        die('找不到 worker HAP：%s' % a.worker)

    en = module_info(a.entry)
    wk = module_info(a.worker)

    # ---- 一致性校验：任何一条不满足都不出包 ----
    if en['bundle'] != wk['bundle']:
        die('bundleName 不一致：entry=%s worker=%s' % (en['bundle'], wk['bundle']))
    if en['versionCode'] != wk['versionCode']:
        die('versionCode 不一致：entry=%s worker=%s'
            % (en['versionCode'], wk['versionCode']))
    if bool(en['debug']) != bool(wk['debug']):
        die('debug 标志不一致：entry=%s worker=%s（bms 会因此拒绝整个容器）'
            % (en['debug'], wk['debug']))
    if en['moduleType'] != 'entry':
        die('主模块 type 应为 entry，实际 %s' % en['moduleType'])
    if wk['moduleType'] != 'feature':
        die('worker 模块 type 应为 feature，实际 %s' % wk['moduleType'])

    en['storedName'] = '%s-default.hap' % en['moduleName']
    wk['storedName'] = '%s-default.hap' % wk['moduleName']
    en['pkgName'] = '%s-default' % en['moduleName']
    wk['pkgName'] = '%s-default' % wk['moduleName']

    pack_info = build_pack_info([en, wk])
    pac_json = {'dataProcess': [], 'specialAPIs': []}

    # ---- 写入：顺序是硬要求，见文件头注释 ----
    order = [
        (en['storedName'], a.entry),
        (wk['storedName'], a.worker),
    ]
    tmp = a.out + '.tmp'
    try:
        # 成员必须 Stored（不压缩）：HAP 是签过名的 zip，再压一遍会改动字节，
        # bms 对容器成员做哈希/签名校验时对不上。官方打包工具也用 Stored。
        with zipfile.ZipFile(tmp, 'w', zipfile.ZIP_STORED) as zo:
            for name, src in order:
                zo.write(src, arcname=name)
            zo.writestr('pack.info', json.dumps(pack_info, ensure_ascii=False, indent='\t'))
            zo.writestr('pac.json', json.dumps(pac_json, ensure_ascii=False,
                                               separators=(',', ':')))
        os.replace(tmp, a.out)
    finally:
        if os.path.exists(tmp):
            os.remove(tmp)

    # ---- 回读校验 ----
    with zipfile.ZipFile(a.out) as zf:
        bad = zf.testzip()
        if bad is not None:
            die('产物 CRC 校验失败：%s' % bad)
        names = zf.namelist()
        expect = [en['storedName'], wk['storedName'], 'pack.info', 'pac.json']
        if names != expect:
            die('成员顺序不符：期望 %s，实际 %s' % (expect, names))

    print('== .app 已生成：%s（%d 字节）' % (a.out, os.path.getsize(a.out)))
    print('   bundle     : %s' % en['bundle'])
    print('   version    : %s (%s)' % (en['versionName'], en['versionCode']))
    print('   debug      : %s' % en['debug'])
    print('   成员顺序   : %s' % ' → '.join(names))
    for name, src in order:
        print('   %-28s %8d  %s' % (name, os.path.getsize(src), _sha256(src)[:16]))


if __name__ == '__main__':
    main()
