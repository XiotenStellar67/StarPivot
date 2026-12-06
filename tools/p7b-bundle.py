#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Print bundle-name / type / validity of a HarmonyOS .p7b profile.

Usage: python p7b-bundle.py <profile.p7b>
Output (one line): <bundle-name>|<type>|<not-after-epoch>
"""
import re
import sys

path = sys.argv[1]
txt = open(path, 'rb').read().decode('utf-8', 'ignore')
bn = re.search(r'"bundle-name":"([^"]*)"', txt)
ty = re.search(r'"type":"([^"]*)"', txt)
na = re.search(r'"not-after":(\d+)', txt)
print('%s|%s|%s' % (bn.group(1) if bn else 'NONE',
                    ty.group(1) if ty else 'NONE',
                    na.group(1) if na else '0'))
