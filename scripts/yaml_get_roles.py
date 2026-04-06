#!/usr/bin/env python3
import sys, re

if len(sys.argv) != 2:
    print("Usage: yaml_get_roles.py <file>", file=sys.stderr)
    sys.exit(1)

file = sys.argv[1]
in_roles = False
current_name = None
with open(file) as f:
    for line in f:
        line = line.rstrip()
        if re.match(r'^roles:', line):
            in_roles = True
            continue
        if in_roles:
            m_name = re.match(r'^\s+- name:\s*(.+)', line)
            m_grants = re.match(r'^\s+grants:\s*\[(.+)\]', line)
            if m_name:
                current_name = m_name.group(1).strip()
            elif m_grants and current_name:
                grants = m_grants.group(1).strip()
                print(f"{current_name}:{grants}")
                current_name = None
            elif re.match(r'^\S', line):
                in_roles = False
