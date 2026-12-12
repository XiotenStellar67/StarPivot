#!/usr/bin/env python3
"""剥离工作模块 HAP 里的调试产物。

背景：worker 安装走 hdc shell 逐片 base64 传输，体积直接等于安装耗时。
`ets/sourceMaps.map` 是 ArkTS 的源码映射，只用于调试时定位编译产物，
运行期不需要，但在 release 构建里仍被打进包 —— 实测占整个 worker 的 57%。

HAP 就是 zip，这里按条目重写、保留其它条目的压缩方式与时间戳，
跳过 sourceMaps.map。删完必须由调用方校验（本脚本在退出前自己验一次）。
"""
import zipfile, os, sys

def fix_pack_info(raw, module_name):
    """把 pack.info 收敛成只描述本模块。

    hvigor 构建 ohosTest 模块时，pack.info 的 summary.modules 会同时写上
    主模块 entry 和测试模块 entry_test（因为 ohosTest 依赖 main），
    packages 却只列 entry-ohosTest。整包安装时这份 pack.info 是对的，
    但要**单独安装这一个 feature HAP** 时，bms 会拿它跟包内实际内容核对 ——
    声明两个模块却只给一个，就会判包不完整。
    """
    import json
    d = json.loads(raw.decode('utf-8'))
    mods = d.get('summary', {}).get('modules', [])
    keep = [m for m in mods if m.get('distro', {}).get('moduleName') == module_name]
    if not keep:
        return raw, 0
    dropped = len(mods) - len(keep)
    d['summary']['modules'] = keep
    # packages 只保留 feature 类型的那条
    pkgs = d.get('packages', [])
    keep_pkgs = [x for x in pkgs if x.get('moduleType') == 'feature']
    if keep_pkgs:
        d['packages'] = keep_pkgs
    return json.dumps(d, ensure_ascii=False).encode('utf-8'), dropped


def strip(src, dst, drop=('ets/sourceMaps.map',), keep_build_mode=False):
    with zipfile.ZipFile(src) as zin:
        names = set(zin.namelist())
        missing = [d for d in drop if d not in names]
        if missing:
            print(f"  跳过：{', '.join(missing)} 不在包内（已无此文件）")
            drop = tuple(d for d in drop if d in names)
        mod_name = None
        try:
            import json as _j
            mod_name = _j.loads(zin.read('module.json').decode('utf-8'))['module']['name']
        except Exception:
            pass
        with zipfile.ZipFile(dst, 'w', zipfile.ZIP_DEFLATED) as zout:
            for it in zin.infolist():
                if it.filename in drop:
                    print(f"  删除 {it.filename}（-{it.file_size:,} B）")
                    continue
                data = zin.read(it.filename)
                if it.filename == 'module.json' and not keep_build_mode:
                    # worker 必须按 release 语义签：bms 对应用内 uid 2000 的安装请求
                    # 只走 release 校验路径。debug=true 的 app 字段会与 release
                    # profile 冲突（报 9568257），所以这里跟主包对齐成 release。
                    import json as _jm
                    d = _jm.loads(data.decode('utf-8'))
                    before = (d['app'].get('debug'), d['app'].get('buildMode'))
                    d['app']['debug'] = False
                    d['app']['buildMode'] = 'release'
                    data = _jm.dumps(d, ensure_ascii=False, indent=2).encode('utf-8')
                    print(f"  module.json 改 release：debug/buildMode {before} → (False, release)")
                if it.filename == 'pack.info' and mod_name:
                    data, dropped = fix_pack_info(data, mod_name)
                    if dropped:
                        print(f"  pack.info 收敛为只描述 {mod_name}（去掉 {dropped} 个其它模块）")
                zi = zipfile.ZipInfo(it.filename, date_time=it.date_time)
                zi.compress_type = it.compress_type
                zi.external_attr = it.external_attr
                zi.internal_attr = it.internal_attr
                zi.create_system = it.create_system
                zout.writestr(zi, data)
    # 自校验：包结构完整 + module.json 可解析
    with zipfile.ZipFile(dst) as z:
        bad = z.testzip()
        if bad:
            raise SystemExit(f"校验失败：zip 损坏于 {bad}")
        mj = z.read('module.json').decode('utf-8')
        assert '"module"' in mj and '"name"' in mj, 'module.json 结构异常'
        assert 'sourceMaps' not in z.namelist(), 'sourceMaps 未删净'
    b0, b1 = os.path.getsize(src), os.path.getsize(dst)
    print(f"  {b0:,} → {b1:,} B（-{100*(b0-b1)/b0:.1f}%）")
    return b1

if __name__ == '__main__':
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    flags = {a for a in sys.argv[1:] if a.startswith('--')}
    src = args[0]
    dst = args[1] if len(args) > 1 else src
    # --keep-build-mode：用外部调试签名（DevEco 自动签名）构建时，worker 必须
    # 保持 ohosTest 默认的 debug/buildMode=debug，才能与用户的 debug profile 匹配。
    # 默认（社区链 + release profile）才把 worker 改成 release。
    strip(src, dst, keep_build_mode='--keep-build-mode' in flags)
