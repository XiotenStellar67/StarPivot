#!/usr/bin/env python3
"""剥离工作模块 HAP 里的调试产物。

背景：worker 安装走 hdc shell 逐片 base64 传输，体积直接等于安装耗时。
`ets/sourceMaps.map` 是 ArkTS 的源码映射，只用于调试时定位编译产物，
运行期不需要，但在 release 构建里仍被打进包 —— 实测占整个 worker 的 57%。

HAP 就是 zip，这里按条目重写、保留其它条目的压缩方式与时间戳，
跳过 sourceMaps.map。删完必须由调用方校验（本脚本在退出前自己验一次）。
"""
import zipfile, os, sys

def strip(src, dst, drop=('ets/sourceMaps.map',)):
    with zipfile.ZipFile(src) as zin:
        names = set(zin.namelist())
        missing = [d for d in drop if d not in names]
        if missing:
            print(f"  跳过：{', '.join(missing)} 不在包内（已无此文件）")
            drop = tuple(d for d in drop if d in names)
        with zipfile.ZipFile(dst, 'w', zipfile.ZIP_DEFLATED) as zout:
            for it in zin.infolist():
                if it.filename in drop:
                    print(f"  删除 {it.filename}（-{it.file_size:,} B）")
                    continue
                zi = zipfile.ZipInfo(it.filename, date_time=it.date_time)
                zi.compress_type = it.compress_type
                zi.external_attr = it.external_attr
                zi.internal_attr = it.internal_attr
                zi.create_system = it.create_system
                zout.writestr(zi, zin.read(it.filename))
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
    src = sys.argv[1]
    dst = sys.argv[2] if len(sys.argv) > 2 else src
    strip(src, dst)
