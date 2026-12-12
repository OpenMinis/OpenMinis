#!/usr/bin/env python3
"""Static guard: the iOS app must not switch iSH's AF_NETLINK stub off, nor
its route answer to "empty", unless the owner asked for it.

The stub (deps/ish fs/sock.c, fs/netlink.c) is on by default and the app sets
ISH_NETLINK_STUB=1 at kernel start (src/ios/iSH/ISHKernel.m). With it off,
tailscale / tsnet and every Go program that lists interfaces fail at start
with "netlinkrib: address family not supported by protocol"; `ip route`
relies on ISH_NETLINK_ROUTE keeping its default ("error") to fail at once
instead of printing an empty table that reads as "no routes".

Scans Objective-C, C and Swift sources under src/ios for a setenv/putenv of
either variable to the forbidden value. Comment lines are skipped. To change
the default on purpose, change this guard in the same commit and say why.
Exit 1 lists every hit as path:line.
"""
import os, re, sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..'))
SRC = os.path.join(ROOT, 'src', 'ios')
EXTS = ('.m', '.mm', '.c', '.h', '.swift')

FORBIDDEN = [
    ('ISH_NETLINK_STUB switched off',
     re.compile(r'(setenv|putenv)\s*\(\s*@?"ISH_NETLINK_STUB(=0|"\s*,\s*@?"0)')),
    ('ISH_NETLINK_ROUTE set to empty',
     re.compile(r'(setenv|putenv)\s*\(\s*@?"ISH_NETLINK_ROUTE(=empty|"\s*,\s*@?"empty)')),
]
REQUIRED = re.compile(r'setenv\s*\(\s*"ISH_NETLINK_STUB"\s*,\s*"1"')


def main():
    hits, enabled = [], False
    for d, dirs, files in os.walk(SRC):
        dirs[:] = [x for x in dirs if x not in ('build', 'DerivedData', 'Pods')]
        for f in sorted(files):
            if not f.endswith(EXTS):
                continue
            path = os.path.join(d, f)
            rel = os.path.relpath(path, ROOT)
            for n, line in enumerate(open(path, encoding='utf-8', errors='replace'), 1):
                t = line.strip()
                if t.startswith('//') or t.startswith('*') or t.startswith('/*'):
                    continue
                if REQUIRED.search(line):
                    enabled = True
                for name, rx in FORBIDDEN:
                    if rx.search(line):
                        hits.append(f'{rel}:{n}: {name}')
    if not enabled:
        hits.append('src/ios: no setenv("ISH_NETLINK_STUB", "1", ...) found - the app no longer enables the stub')
    if hits:
        print('netlink stub guard: FAILED')
        for h in hits:
            print('  ' + h)
        return 1
    print('netlink stub guard: ok (stub enabled at kernel start, never switched off)')
    return 0


if __name__ == '__main__':
    sys.exit(main())
