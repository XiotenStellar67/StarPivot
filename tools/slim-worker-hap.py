#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
【实验性 · 未接入构建链】
本脚本比 tools/strip-worker.py 更激进（额外删 media、把图标重编码成 256 色），
理论可以把 worker 压到 400 KB 量级，但**没有在真机上验证过 bm install 是否接受**
（resources.index 仍然索引着这些被删的 media，安装校验行为未知）。
构建链用的是保守版 strip-worker.py（只删 sourceMaps.map，715 KB，已实测可用）。
要用这一版请先在设备上跑通「安装工作模块」，确认无误后再改 scripts/build-all.sh。

slim-worker-hap —— 给 ohosTest 工作模块 HAP 瘦身（hdc base64 逐片传输，体积决定激活耗时）。

做的事：
  1. 删除 ets/sourceMaps.map（调试产物，运行时不需要；hvigor 无配置开关，只能打包后处理）；
  2. 删除 feature 模块用不到的 media（appicon_pivot / background / startIcon / foreground / layered_image）；
     保留 app_icon.png（module.json 的 app.icon / app.iconId 仍引用 $media:app_icon）；
  3. 对保留的 app_icon.png 做调色板重编码（512x512 RGBA → 256 色 PNG，视觉近似，索引与文件名不变）；
  4. 其余条目逐字节原样搬运（保持 STORED 压缩方式、时间戳、外部属性、条目顺序）。

用法：
  python3 tools/slim-worker-hap.py --in <baseline.hap> --out <slim.hap> [--keep-icon-original]
"""

import argparse
import io
import os
import sys
import zipfile

# 直接丢掉的条目（相对 HAP 根）
DROP = [
    'ets/sourceMaps.map',
    'resources/base/media/appicon_pivot.png',
    'resources/base/media/background.png',
    'resources/base/media/startIcon.png',
    'resources/base/media/foreground.png',
    'resources/base/media/layered_image.json',
]

# 保留但重编码的条目
RECODE = 'resources/base/media/app_icon.png'


def recode_png(data: bytes) -> bytes:
    """无损位深/调色板重编码：RGBA → 256 色 PNG。失败则原样返回。"""
    try:
        from PIL import Image
    except Exception:
        return data
    try:
        im = Image.open(io.BytesIO(data))
        if im.mode != 'RGBA':
            im = im.convert('RGBA')
        q = im.quantize(colors=256, method=Image.FASTOCTREE)
        buf = io.BytesIO()
        q.save(buf, 'PNG', optimize=True)
        out = buf.getvalue()
        # 只有当确实更小且仍是合法 PNG 时才采用
        return out if out[:8] == b'\x89PNG\r\n\x1a\n' and len(out) < len(data) else data
    except Exception:
        return data


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('--in', dest='src', required=True)
    ap.add_argument('--out', dest='dst', required=True)
    ap.add_argument('--keep-icon-original', action='store_true', help='不重编码 app_icon.png')
    args = ap.parse_args()

    if not os.path.isfile(args.src):
        print('[slim] 找不到输入 HAP: ' + args.src, file=sys.stderr)
        return 2

    before = os.path.getsize(args.src)
    saved = {}
    with zipfile.ZipFile(args.src, 'r') as zin:
        infos = zin.infolist()
        names = set(i.filename for i in infos)
        missing = [n for n in DROP if n not in names]
        if missing:
            print('[slim] 警告：输入里没有这些条目（可能已瘦过）：' + ', '.join(missing))

        tmp = args.dst + '.tmp'
        with zipfile.ZipFile(tmp, 'w') as zout:
            for info in infos:
                name = info.filename
                if name in DROP:
                    saved[name] = info.file_size
                    continue
                data = zin.read(name)
                if name == RECODE and not args.keep_icon_original:
                    new = recode_png(data)
                    if len(new) != len(data):
                        saved[name + ' (recode)'] = len(data) - len(new)
                        data = new
                # 保持原 ZipInfo（时间戳 / 外部属性 / 压缩方式）
                zi = zipfile.ZipInfo(filename=name, date_time=info.date_time)
                zi.compress_type = info.compress_type
                zi.external_attr = info.external_attr
                zi.create_system = info.create_system
                zi.internal_attr = info.internal_attr
                zout.writestr(zi, data)

        if os.path.exists(args.dst):
            os.remove(args.dst)
        os.replace(tmp, args.dst)

    after = os.path.getsize(args.dst)
    print('[slim] 瘦身前 %d 字节 (%.2f KiB)' % (before, before / 1024.0))
    print('[slim] 瘦身后 %d 字节 (%.2f KiB)' % (after, after / 1024.0))
    print('[slim] 共减少 %d 字节 (%.2f KiB, -%.1f%%)'
          % (before - after, (before - after) / 1024.0, (before - after) * 100.0 / before))
    for k, v in saved.items():
        print('[slim]   -%8d  %s' % (v, k))
    return 0


if __name__ == '__main__':
    sys.exit(main())
