#!/usr/bin/env python3
"""Fails if a SwiftUI container has more than 10 direct children.

Swift before 5.9 (Xcode 14 and the macOS 12 command-line tools) builds at
most 10 views per block. Newer compilers accept more, so CI alone would not
catch it.
"""
import re
import sys

CONTAINER = re.compile(r'\b(VStack|HStack|ZStack|Group|LazyVStack|GroupBox|ScrollView|GeometryReader)\b[^{]*\{\s*(\w+ in)?\s*$'
                       r'|var body: some View \{$|@ViewBuilder.*\{$')
problems = 0
for path in sys.argv[1:]:
    stack, depth, prev = [], 0, ''
    for n, line in enumerate(open(path, encoding='utf-8').read().split('\n'), 1):
        t = line.strip()
        new = t and not t.startswith(('.', '}', ')', '//', ']')) \
            and not prev.rstrip().endswith((',', '(', '[', '?', ':', '+', '&&', '||', '='))
        if stack and depth == stack[-1][2] + 1 and new and not t.startswith(('case ', 'default:', 'else', 'let ', 'var ')):
            stack[-1][1] += 1
        before = depth
        depth += line.count('{') - line.count('}')
        while stack and depth <= stack[-1][2]:
            start, count, _ = stack.pop()
            if count > 10:
                print(f'{path}:{start}: {count} views in one block; group them so older Swift compilers can build it')
                problems += 1
        if CONTAINER.search(line) and line.count('{') > line.count('}'):
            stack.append([n, 0, before])
        if t:
            prev = t
# Swift 5.8 renamed the pointer methods; the older compilers only know the old names.
NEWER_API = re.compile(r'\.update\(repeating:|\.update\(from:|\.initialize\(fromContentsOf:|\.moveUpdate\(')
for path in sys.argv[1:]:
    for n, line in enumerate(open(path, encoding='utf-8').read().split('\n'), 1):
        if NEWER_API.search(line):
            print(f'{path}:{n}: Swift 5.8-only pointer API; use assign(repeating:count:) / assign(from:count:) / initialize(from:count:)')
            problems += 1
sys.exit(1 if problems else 0)
