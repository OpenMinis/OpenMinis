#!/usr/bin/env python3
"""Validate an Android `values-<loc>/strings.xml` against the English base.

Android localisation fails in ways that are invisible in review and only show
up as a crash, a blank label, or a silently-English screen on a user's device.
This checks the ones that actually bite:

  1. coverage      - every base key present; no key that is not in the base
                     (a stray key is dead weight, a missing one silently
                     renders English)
  2. format specs  - %1$s / %d preserved in COUNT and in the exact set. A
                     dropped or renumbered specifier is
                     IllegalFormatException at runtime, i.e. a crash.
  3. plurals       - the quantity branches CLDR requires for this language,
                     no more and no fewer. A missing branch throws at runtime
                     when that count occurs; a surplus one is a dead string
                     the resolver never selects, which reads as translated but
                     ships as a lie.
  4. escaping      - a bare apostrophe is an aapt2 error that fails the WHOLE
                     file (this has broken the build before); &amp;/&lt;/&gt;
                     must survive; a literal newline must stay `\\n`.
  5. diacritics    - per-language wrong-character check (e.g. Croatian must not
                     use Serbian/Polish look-alikes)
  6. untranslated  - value byte-identical to English. Legitimate for product
                     names and symbols, so it REPORTS rather than fails.

Every `values/strings*.xml` is checked, not just strings.xml: features ship
their strings in satellite files (strings_usage.xml, strings_retry_badge.xml,
...), and each needs a same-named file in `values-<loc>/`. A missing file is a
FAIL - every key in it renders English - and is listed by name. A file in
`values-<loc>/` with no base counterpart is reported as an extra file.

A key defined in more than one file is not an error (Android merges resources
by name), so a key the translator put in another file of the same locale
still counts as covered.

Usage: scripts/check_android_locale.py <locale-dir-suffix>      # e.g. hr
Env:   MINIS_ANDROID_RES  res/ root to check (default: the app's res/)
Exit:  0 PASS, 1 FAIL, 2 usage error
"""
import glob
import os
import re
import sys

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
RES = os.environ.get("MINIS_ANDROID_RES") or os.path.join(ROOT, "src/android/app/src/main/res")

# Positional (%1$s) and plain (%d) Java format specifiers.
SPEC = re.compile(r"%(?:\d+\$)?[-+#0 ]*[\d.]*[sdfx]")

# CLDR cardinal categories that Android/ICU can actually select, per language.
# Getting this wrong in EITHER direction is a bug, so the check is exact-set,
# not "at least".
#   hr (Croatian): one/few/other. It has NO `many` — unlike pl/ru. Counts that
#     Polish routes to `many` (5..9, 11..14) fall to `other` in Croatian, so
#     `other` must carry the genitive plural, never a fallback guess.
#   pl (Polish):   one/few/many/other.
#   ro (Romanian): one/few/other.
REQUIRED = {
    "hr": {"one", "few", "other"},
    "sr": {"one", "few", "other"},
    "bs": {"one", "few", "other"},
    "pl": {"one", "few", "many", "other"},
    "ru": {"one", "few", "many", "other"},
    "ro": {"one", "few", "other"},
    "tr": {"one", "other"},
    "th": {"other"},
    "vi": {"other"},
    "it": {"one", "many", "other"},
    "nl": {"one", "other"},
    "hu": {"one", "other"},
    "cs": {"one", "few", "many", "other"},
    "fa": {"one", "other"},
    # Arabic: all six CLDR categories. zero = 0, one = 1, two = 2,
    # few = 3..10, many = 11..99, other = 100+ (by n % 100) and decimals.
    "ar": {"zero", "one", "two", "few", "many", "other"},
    # Uyghur: one/other; a noun after a numeral stays singular.
    "ug": {"one", "other"},
}

# Characters that mark a translation as having drifted into the wrong language
# or the wrong Unicode form. Croatian uses č ć đ š ž — and NOT the Serbian
# Cyrillic block, nor Polish ł/ą/ę/ń/ś/ź/ż, nor a decomposed d+stroke.
WRONG_DIACRITICS = {
    "hr": ("ą", "ę", "ł", "ń", "ś", "ź", "ż", "ů", "ě", "ř", "ţ", "ş"),
    "ro": ("ş", "ţ"),  # cedilla forms; Romanian needs comma-below U+0219/U+021B
    # Czech: no Slovak ä ĺ ľ ŕ ô, no Polish ł ą ę.
    "cs": ("ä", "ĺ", "ľ", "ŕ", "ô", "ł", "ą", "ę"),
    # Hungarian long double-acute ő ű, never the circumflex/tilde look-alikes.
    "hu": ("õ", "û", "ô"),
    # Persian: Farsi yeh/keheh (U+06CC/U+06A9), never the Arabic look-alikes
    # yeh/kaf (U+064A/U+0643) or teh marbuta, which break search and sorting.
    "fa": ("\u064a", "\u0643", "\u0629"),
    # Arabic: Arabic yeh/kaf (U+064A/U+0643), never the Farsi yeh/keheh or
    # heh with yeh above; Latin digits in text, never Eastern Arabic or
    # Persian digits (the UI keeps Latin numerals, as in English).
    "ar": ("\u06cc", "\u06a9", "\u06c0", *map(chr, range(0x0660, 0x066A)), *map(chr, range(0x06F0, 0x06FA))),
    # Uyghur (UEY): its own k/y are Arabic kaf/yeh U+0643/U+064A, so those are
    # fine; flag the Farsi yeh/keheh, teh marbuta, heh goal / Arabic heh (UEY
    # writes h as U+06BE and ae as U+06D5), the Arabic-only consonants modern
    # UEY does not use, and Eastern Arabic / Persian digits.
    "ug": ("\u06cc", "\u06a9", "\u0629", "\u06c1", "\u0647", "\u062b", "\u062d", "\u0630",
           "\u0635", "\u0636", "\u0637", "\u0638", "\u0639",
           *map(chr, range(0x0660, 0x066A)), *map(chr, range(0x06F0, 0x06FA))),
}


def parse(path):
    """(strings, plurals) as {name: value} / {name: {quantity: value}}."""
    text = open(path, encoding="utf-8").read()
    strings = {m.group(1): m.group(3)
               for m in re.finditer(r'<string name="([^"]+)"([^>]*)>(.*?)</string>', text, re.S)}
    plurals = {}
    for m in re.finditer(r'<plurals name="([^"]+)">(.*?)</plurals>', text, re.S):
        plurals[m.group(1)] = {
            q: v for q, v in re.findall(r'<item quantity="([^"]+)">(.*?)</item>', m.group(2), re.S)
        }
    return strings, plurals, text


def string_files(directory):
    """Basenames of every strings*.xml in a values directory, sorted."""
    return sorted(os.path.basename(p) for p in glob.glob(os.path.join(directory, "strings*.xml")))


def check_pair(fname, loc, base_s, base_p, tgt_s, tgt_p, all_base_s, all_base_p, all_tgt_s, all_tgt_p):
    """Problems and notes for one base file / locale file pair."""
    problems, notes = [], []
    where = f"[{fname}] "

    # 1. coverage. A key the locale defines in another of its files is still
    # resolved at runtime, so only a key absent from the whole locale renders
    # English; a key the base defines in another file is not stray.
    missing = {k for k in set(base_s) - set(tgt_s) if k not in all_tgt_s}
    moved = sorted(set(base_s) - set(tgt_s) - missing)
    extra = {k for k in set(tgt_s) - set(base_s) if k not in all_base_s}
    if missing:
        problems.append(f"{where}{len(missing)} string(s) MISSING (render English): {sorted(missing)[:6]}")
    if extra:
        problems.append(f"{where}{len(extra)} string(s) NOT IN BASE: {sorted(extra)[:6]}")
    if moved:
        notes.append(f"{where}{len(moved)} string(s) defined in another {loc} file: {moved[:6]}")
    pmissing = {k for k in set(base_p) - set(tgt_p) if k not in all_tgt_p}
    pextra = {k for k in set(tgt_p) - set(base_p) if k not in all_base_p}
    if pmissing:
        problems.append(f"{where}plurals MISSING: {sorted(pmissing)}")
    if pextra:
        problems.append(f"{where}plurals NOT IN BASE: {sorted(pextra)}")

    # Compare against this file's base value first, else wherever the base has it.
    def base_string(k):
        return base_s.get(k, all_base_s.get(k))

    def base_plural(k):
        return base_p.get(k, all_base_p.get(k))

    # 2. format specifiers - count and multiset must match
    for k, v in tgt_s.items():
        b = base_string(k)
        if b is None:
            continue
        a, c = sorted(SPEC.findall(b)), sorted(SPEC.findall(v))
        if a != c:
            problems.append(f"{where}format spec mismatch in {k!r}: base {a} vs {loc} {c}")
    for k, qs in tgt_p.items():
        b = base_plural(k)
        if not b:
            continue
        # A base plural may leave the count out of its "one" branch ("A folder
        # needs ..." / "%1$d folders need ..."), so the first branch is not a
        # reference for the others. "other" must carry exactly base "other"'s
        # specs; any other branch may only use specs the base uses somewhere
        # (a language whose "one" also covers 21, 31 ... may need the count).
        known = {s for t in b.values() for s in SPEC.findall(t)}
        want_other = sorted(SPEC.findall(b.get("other", next(iter(b.values())))))
        for q, v in qs.items():
            got = sorted(SPEC.findall(v))
            if q == "other" and got != want_other:
                problems.append(f"{where}format spec mismatch in plural {k!r}[{q}]: {want_other} vs {got}")
            elif q != "other" and not set(got) <= known:
                problems.append(f"{where}format spec mismatch in plural {k!r}[{q}]: {sorted(known)} vs {got}")

    # 3. plurals quantity completeness (exact set)
    req = REQUIRED.get(loc)
    if req:
        for k, qs in tgt_p.items():
            have = set(qs)
            if have != req:
                problems.append(
                    f"{where}plural {k!r} has {sorted(have)}, CLDR {loc} requires exactly {sorted(req)}"
                )

    # 4. escaping
    for k, v in tgt_s.items():
        # An unescaped apostrophe is an aapt2 hard error for the whole file.
        for m in re.finditer(r"'", v):
            if m.start() == 0 or v[m.start() - 1] != "\\":
                problems.append(f"{where}unescaped apostrophe in {k!r}: {v[:60]!r}")
                break
        if "&" in v:
            for m in re.finditer(r"&(?!amp;|lt;|gt;|quot;|apos;|#\d+;)", v):
                problems.append(f"{where}bare & in {k!r}: {v[:60]!r}")
                break
        b = base_string(k)
        if "\n" in v and b is not None and "\n" not in b:
            problems.append(f"{where}literal newline introduced in {k!r} (base has none)")
        if b is not None:
            if b.count("\\n") != v.count("\\n"):
                problems.append(
                    f"{where}\\n count differs in {k!r}: base {b.count(chr(92)+'n')} vs {v.count(chr(92)+'n')}"
                )

    # 5. wrong diacritics
    bad = WRONG_DIACRITICS.get(loc)
    if bad:
        for k, v in tgt_s.items():
            hit = [c for c in bad if c in v.lower()]
            if hit:
                problems.append(f"{where}wrong diacritic(s) {hit} in {k!r}: {v[:60]!r}")

    return problems, notes


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    loc = sys.argv[1]

    base_dir = os.path.join(RES, "values")
    tgt_dir = os.path.join(RES, f"values-{loc}")
    base_files = string_files(base_dir)
    if not base_files:
        print(f"FAIL: no strings*.xml in {base_dir}")
        return 1
    if not os.path.isdir(tgt_dir):
        print(f"FAIL: {tgt_dir} does not exist")
        return 1
    tgt_files = string_files(tgt_dir)

    base = {f: parse(os.path.join(base_dir, f))[:2] for f in base_files}
    tgt = {f: parse(os.path.join(tgt_dir, f))[:2] for f in tgt_files}
    all_base_s, all_base_p, all_tgt_s, all_tgt_p = {}, {}, {}, {}
    for f in base_files:
        all_base_s.update(base[f][0])
        all_base_p.update(base[f][1])
    for f in tgt_files:
        all_tgt_s.update(tgt[f][0])
        all_tgt_p.update(tgt[f][1])

    missing_files = [f for f in base_files if f not in tgt]
    extra_files = [f for f in tgt_files if f not in base]

    problems, notes = [], []
    for f in missing_files:
        s, p = base[f]
        problems.append(f"FILE MISSING: values-{loc}/{f} ({len(s)} strings + {len(p)} plurals render English)")
    for f in base_files:
        if f not in tgt:
            continue
        pr, nt = check_pair(f, loc, *base[f], *tgt[f], all_base_s, all_base_p, all_tgt_s, all_tgt_p)
        problems += pr
        notes += nt
    for f in extra_files:
        # No base file of this name: only the keys the base has nowhere are stray.
        pr, nt = check_pair(f, loc, {}, {}, *tgt[f], all_base_s, all_base_p, all_tgt_s, all_tgt_p)
        problems += pr
        notes += nt

    # 6. untranslated (report only)
    same = [k for k, v in all_tgt_s.items() if k in all_base_s and v == all_base_s[k]]

    print(f"locale       : {loc}")
    print(f"files        : {len(base_files)} base, {len(tgt_files)} in values-{loc}")
    print(f"base keys    : {len(all_base_s)} strings + {len(all_base_p)} plurals")
    print(f"translated   : {len(all_tgt_s)} strings + {len(all_tgt_p)} plurals")
    print(f"identical    : {len(same)} (product names/symbols are legitimate)")
    if same[:15]:
        print(f"               e.g. {same[:15]}")
    print()
    print(f"missing files: {len(missing_files)}")
    for f in missing_files:
        s, p = base[f]
        print(f"  - {f} ({len(s)} strings + {len(p)} plurals)")
    print(f"extra files  : {len(extra_files)} (WARNING: no base file of that name)")
    for f in extra_files:
        print(f"  - {f}")
    if notes:
        print(f"notes        : {len(notes)}")
        for n in notes[:10]:
            print("  -", n)
    print()
    if problems:
        print(f"FAIL — {len(problems)} problem(s):")
        for p in problems[:40]:
            print("  -", p)
        if len(problems) > 40:
            print(f"  … and {len(problems) - 40} more")
        return 1
    print("PASS — files, coverage, format specs, plurals, escaping and diacritics all clean.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
