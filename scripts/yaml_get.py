#!/usr/bin/env python3
import sys, re

if len(sys.argv) != 3:
    print("Usage: yaml_get.py <file> <key>", file=sys.stderr)
    sys.exit(1)

file, key = sys.argv[1], sys.argv[2]
with open(file) as f:
    for line in f:
        m = re.match(rf'^{re.escape(key)}:\s*(.+)', line)
        if m:
            print(m.group(1).strip())
            sys.exit(0)
