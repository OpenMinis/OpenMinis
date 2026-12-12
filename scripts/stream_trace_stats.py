#!/usr/bin/env python3
"""[FEAT-261031-01] Offline statistics for the app's stream traces.

Reads one or more Minis logs (minis-*.log, or the always-on diagnostic log)
and summarises the "[StreamTrace]" lines (one per LLM stream) and the
"[StreamTrace.wire]" lines (one per Anthropic request / late pool task end):

  - per provider / endpoint / phase at the end: count, end reasons, and the
    p50 / p90 / p99 / max of meta_to_content, created_to_first_output,
    silent_after_meta_max, each phase's byte_gap_max and event_gap_max (ms);
  - how many streams a "60 s / 90 s of silence in a content phase is dead"
    rule would have ended (would60 / would90);
  - every end=stall stream, with its phase and silences;
  - wire lines: stop_to_complete per kind (how long a cancelled request's
    task kept running).

Standard library only.

  scripts/stream_trace_stats.py minis-2026-10-31.log minis-2026-11-01.log
  scripts/stream_trace_stats.py --json logs/*.log      # machine-readable
"""
import argparse
import json
import math
import re
import sys
from collections import defaultdict

TRACE = "[StreamTrace] id="
WIRE = "[StreamTrace.wire] "
PHASES = ["pre-event", "meta-only", "thinking", "text", "tool"]
METRICS = ["meta_to_content", "created_to_first_output", "silent_after_meta_max", "event_gap_max",
           "ttfb", "first_event", "total"]
KV = re.compile(r"(\S+?)=(\S*)")


def parse_fields(text):
    return {k: v for k, v in KV.findall(text)}


def number(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def percentile(values, p):
    if not values:
        return None
    s = sorted(values)
    k = (len(s) - 1) * p
    lo, hi = math.floor(k), math.ceil(k)
    return s[lo] if lo == hi else s[lo] + (s[hi] - s[lo]) * (k - lo)


def stats(values):
    v = [x for x in values if x is not None]
    if not v:
        return None
    return {"n": len(v), "p50": percentile(v, .5), "p90": percentile(v, .9), "p99": percentile(v, .99), "max": max(v)}


def read_lines(paths):
    traces, wires = [], []
    for path in paths:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for raw in fh:
                at = raw[:200].split("]", 1)[0].lstrip("[") if raw.startswith("[") else ""
                i = raw.find(TRACE)
                if i >= 0:
                    f = parse_fields(raw[i + len("[StreamTrace] "):])
                    f["_at"], f["_file"] = at, path
                    traces.append(f)
                    continue
                j = raw.find(WIRE)
                if j >= 0:
                    f = parse_fields(raw[j + len(WIRE):])
                    f["_at"], f["_file"] = at, path
                    wires.append(f)
    return traces, wires


def summarise(traces, wires):
    groups = defaultdict(list)
    for t in traces:
        groups[(t.get("prov", "?"), t.get("ep", "?"), t.get("phase_end", "?"))].append(t)
    out = {"groups": [], "stalls": [], "wires": {}}
    for key in sorted(groups):
        rows = groups[key]
        g = {"prov": key[0], "ep": key[1], "phase_end": key[2], "n": len(rows),
             "ends": dict(sorted(defaultdict(int, {}).items())),
             "would60": sum(1 for r in rows if r.get("would60") == "1"),
             "would90": sum(1 for r in rows if r.get("would90") == "1"),
             "metrics": {}}
        ends = defaultdict(int)
        for r in rows:
            ends[r.get("end", "?")] += 1
        g["ends"] = dict(sorted(ends.items()))
        for m in METRICS:
            g["metrics"][m] = stats([number(r.get(m)) for r in rows])
        for idx, phase in enumerate(PHASES):
            vals = []
            for r in rows:
                parts = r.get("byte_gap_max", "").split(",")
                vals.append(number(parts[idx]) if len(parts) == len(PHASES) else None)
            g["metrics"]["byte_gap_max." + phase] = stats(vals)
        out["groups"].append(g)
    for t in traces:
        if t.get("end") == "stall":
            out["stalls"].append({k: t.get(k) for k in ["_at", "id", "prov", "ep", "tag", "host", "phase_end", "ttfb",
                                                       "meta", "meta_to_content", "silent_after_meta_max",
                                                       "byte_gap_max", "pings", "bytes", "reuse", "prev_end",
                                                       "stall_limit", "total"]})
    by_kind = defaultdict(list)
    for w in wires:
        by_kind[w.get("kind", "?")].append(number(w.get("stop_to_complete") or w.get("end_to_complete")))
    out["wires"] = {k: stats(v) for k, v in sorted(by_kind.items())}
    return out


def fmt(v):
    return "-" if v is None else str(int(round(v)))


def print_text(out):
    print("== Streams by provider / endpoint / phase at the end (ms)")
    for g in out["groups"]:
        print(f"\n{g['prov']} ep={g['ep']} phase_end={g['phase_end']}  n={g['n']}  ends={g['ends']}"
              f"  would60={g['would60']}  would90={g['would90']}")
        for m, s in g["metrics"].items():
            if s:
                print(f"  {m:32s} n={s['n']:4d} p50={fmt(s['p50']):>8s} p90={fmt(s['p90']):>8s}"
                      f" p99={fmt(s['p99']):>8s} max={fmt(s['max']):>8s}")
    print(f"\n== end=stall ({len(out['stalls'])})")
    for s in out["stalls"]:
        print("  " + " ".join(f"{k}={v}" for k, v in s.items() if v is not None))
    print("\n== Wire: stop_to_complete / end_to_complete (ms) by kind")
    for kind, s in out["wires"].items():
        if s:
            print(f"  {kind:8s} n={s['n']:4d} p50={fmt(s['p50'])} p90={fmt(s['p90'])} p99={fmt(s['p99'])} max={fmt(s['max'])}")
        else:
            print(f"  {kind:8s} (no cancelled requests)")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("logs", nargs="+", help="minis-*.log files")
    ap.add_argument("--json", action="store_true", help="print JSON instead of text")
    args = ap.parse_args(argv)
    traces, wires = read_lines(args.logs)
    out = summarise(traces, wires)
    if args.json:
        json.dump(out, sys.stdout, indent=1)
        print()
    else:
        print(f"{len(traces)} stream lines, {len(wires)} wire lines from {len(args.logs)} file(s)\n")
        print_text(out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
