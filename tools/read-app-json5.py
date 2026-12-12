#!/usr/bin/env python3
"""宽松读取 json5 的 app 字段（工程里的 build-profile 有尾逗号与注释）"""
import json
import re
import sys


def load_json5(path: str):
    raw = open(path, encoding='utf-8').read()
    raw = re.sub(r'//[^\n]*', '', raw)
    raw = re.sub(r'/\*.*?\*/', '', raw, flags=re.S)
    raw = re.sub(r',(\s*[}\]])', r'\1', raw)
    return json.loads(raw)


if __name__ == '__main__':
    path, field = sys.argv[1], sys.argv[2]
    d = load_json5(path)
    print(d['app'][field])
