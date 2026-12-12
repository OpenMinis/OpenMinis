#!/usr/bin/env python3
"""
Add missing locales to entries that already exist in src/ios/Localizable.xcstrings.

add_localization.py only creates NEW keys (an existing key is skipped). This is
its companion for filling in translations of keys that are already there:

    scripts/fill_localization_locales.py fills.json --dry-run
    scripts/fill_localization_locales.py fills.json

Input is the same shape, {key: {locale: translation}}. For each key only the
locales the entry does NOT have yet are added; a locale that is already there
is left exactly as it is (reported, never overwritten). Keys missing from the
catalog are reported and skipped - add them with add_localization.py first.

Like add_localization.py it never re-serialises the catalog: each new locale
block is rendered in Xcode's byte format and spliced into the entry's
"localizations" object before the first existing locale that sorts after it,
so existing blocks keep their bytes and order. After writing, the file is
re-parsed and compared with a snapshot; it is restored unless every entry is
unchanged apart from the requested additions.
"""
import argparse
import importlib.util
import json
import pathlib
import re
import sys

HERE = pathlib.Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("add_localization", HERE / "add_localization.py")
_al = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_al)
esc, ENTRY_RE, CATALOG = _al.esc, _al.ENTRY_RE, _al.CATALOG

LOCALE_RE = re.compile(r'^        ("(?:[^"\\]|\\.)*") : \{$')


def render_locale(loc: str, value: str, last: bool) -> list:
    return [
        f'        {esc(loc)} : {{',
        '          "stringUnit" : {',
        '            "state" : "translated",',
        f'            "value" : {esc(value)}',
        '          }',
        '        }' + ("" if last else ","),
    ]


def fill_entry(lines: list, start: int, end: int, adds: dict) -> list:
    """Return the entry's lines [start, end) with `adds` spliced in."""
    entry = lines[start:end]
    try:
        loc_open = entry.index('      "localizations" : {')
    except ValueError:
        return None
    # Existing locale blocks: (name, first line index, last line index) in the entry.
    blocks, i = [], loc_open + 1
    while i < len(entry) and LOCALE_RE.match(entry[i]):
        name = json.loads(LOCALE_RE.match(entry[i]).group(1))
        j = i
        while entry[j] not in ('        }', '        },'):
            j += 1
        blocks.append((name, i, j))
        i = j + 1
    if not blocks:
        return None
    out = entry[:loc_open + 1]
    pending = sorted(adds.items())
    for bi, (name, a, b) in enumerate(blocks):
        while pending and pending[0][0] < name:
            loc, value = pending.pop(0)
            out += render_locale(loc, value, last=False)
        block = entry[a:b + 1]
        is_last = bi == len(blocks) - 1 and not pending
        block[-1] = '        }' + ("" if is_last else ",")
        out += block
    for k, (loc, value) in enumerate(pending):
        out += render_locale(loc, value, last=k == len(pending) - 1)
    out += entry[blocks[-1][2] + 1:]
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description="Add missing locales to existing Localizable.xcstrings entries")
    ap.add_argument("input", help="JSON file of {key: {locale: value}}, or - for stdin")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--catalog", default=str(CATALOG))
    args = ap.parse_args()

    raw_in = sys.stdin.read() if args.input == "-" else pathlib.Path(args.input).read_text()
    wanted = json.loads(raw_in)
    path = pathlib.Path(args.catalog)
    original = path.read_text()
    before = json.loads(original)["strings"]

    lines = original.split("\n")
    starts = [original[:m.start()].count("\n") for m in ENTRY_RE.finditer(original)]
    index = {}
    for n, s in enumerate(starts):
        key = json.loads(ENTRY_RE.match(lines[s]).group(1))
        end = starts[n + 1] if n + 1 < len(starts) else None
        index[key] = (s, end)

    plan, added = {}, 0
    for key, locs in wanted.items():
        if key not in before:
            print(f"  ! not in catalog (use add_localization.py): {key[:70]}")
            continue
        have = before[key].get("localizations", {})
        new = {l: v for l, v in locs.items() if l not in have and v}
        kept = [l for l in locs if l in have]
        if kept:
            print(f"  = kept existing {kept} for {key[:50]}")
        if new:
            plan[key] = new
            added += len(new)
    print(f"{len(plan)} entr(y/ies), {added} locale(s) to add")
    if args.dry_run or not plan:
        return 0

    # Splice from the bottom up so earlier line numbers stay valid.
    for key in sorted(plan, key=lambda k: index[k][0], reverse=True):
        s, e = index[key]
        if e is None:
            e = next(i for i in range(len(lines) - 1, s, -1) if lines[i] == '    }')  # last entry
            e += 1
        new_entry = fill_entry(lines, s, e, plan[key])
        if new_entry is None:
            print(f"  ! no localizations object, skipped: {key[:70]}")
            plan.pop(key)
            continue
        lines[s:e] = new_entry
    path.write_text("\n".join(lines))

    problems = []
    try:
        after = json.loads(path.read_text())["strings"]
    except ValueError as err:
        problems.append(f"catalog no longer parses: {err}")
        after = {}
    if not problems:
        if set(after) != set(before):
            problems.append("key set changed")
        for key, entry in before.items():
            expect = json.loads(json.dumps(entry))
            for loc, value in plan.get(key, {}).items():
                expect.setdefault("localizations", {})[loc] = {"stringUnit": {"state": "translated", "value": value}}
            if after.get(key) != expect:
                problems.append(f"entry differs from the plan: {key[:60]}")
                break
    if problems:
        path.write_text(original)
        print("❌ restored the original catalog:", "; ".join(problems))
        return 1
    print(f"✅ added {sum(len(v) for v in plan.values())} locale(s) to {len(plan)} entr(y/ies); nothing else changed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
