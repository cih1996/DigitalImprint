#!/usr/bin/env python3
"""把 docs/题库-v0.md 的表格转成手机应用用的 app/assets/questions.json。改了题库文档后在项目根目录执行一次。"""
import json, re

qs = []
for line in open('docs/题库-v0.md', encoding='utf-8'):
    c = [x.strip() for x in line.split('|')]
    if len(c) < 5 or not re.fullmatch(r'[A-Z]\d\d', c[1]):
        continue
    kinds = c[2].split()
    qs.append({'id': c[1], 'dimension': c[1][0], 'kind': kinds[0], 'voice': '声' in kinds, 'text': c[3]})
json.dump(qs, open('app/assets/questions.json', 'w', encoding='utf-8'), ensure_ascii=False, indent=0)
print(f'{len(qs)} 题')
