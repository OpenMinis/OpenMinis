# Environment variable import / export — shared format spec (v1)

Status: contract for **iOS/macOS (Swift)**, **Android (Kotlin)** and **Windows (Rust)**.
Every platform implements its own ~150-line parser against this file and runs
`dotenv-cases.json` against it. Do not fork the rules per platform; if a rule is
wrong, change this file first.

Issue: OpenMinis/OpenMinis#548.

## 1. File formats

- `.env` / plain text — one `KEY=VALUE` per line (§3).
- JSON — top-level object, string values (§4).

## 2. Value encoding: base64 prefix

**Every value written by Minis is base64-encoded and prefixed with `base64:`.**

```
OPENAI_API_KEY=base64:c2stYWJjZGVmZ2hpamtsbW5vcA==
```

Rationale: stored values may contain newlines (PEM), non-ASCII, control bytes or
leading/trailing spaces. A plain `KEY=VALUE` line cannot carry those losslessly,
and the store's sanitizer would silently damage them on re-import. Base64 keeps
export lossless and unambiguous.

Rules:
- Marker is the literal prefix `base64:` (ASCII, case-sensitive), followed by
  standard RFC 4648 base64 (alphabet `A–Z a–z 0–9 + /`, `=` padding optional).
- The importer decodes a value **iff** it starts with `base64:`. A decode failure
  is an `invalid_value` row, never a silent fallback to plain text.
- Hand-written plain values (no prefix) are accepted as-is — the prefix is
  optional on import, mandatory on export.
- JSON values use the same convention (`{"K": "base64:..."}`).
- Export writes a header comment `# minis-env-export v1 values=base64`; the
  importer ignores unknown comments.

## 3. `.env` grammar

| rule | behaviour |
|---|---|
| blank line | skip |
| first non-space char `#` | comment, skip |
| optional `export ` prefix | accepted and stripped |
| split | at the **first** `=` only; no `=` on the line → `invalid_key` row |
| key | trim; must match `^[A-Za-z][A-Za-z0-9_]*$`; **uppercased** before use; preview shows the uppercased key |
| value, `base64:` prefix | decode per §2 |
| value, `"…"` | escapes `\n \r \t \" \\`; may span lines; other `\x` kept literally |
| value, `'…'` | literal, no escapes, single line |
| value, unquoted | strip trailing ` #comment` (space then `#`), then trim |
| `${VAR}` | **not expanded**; kept literally and flagged `no_expansion` (warning only) |
| line endings | CRLF and CR normalised to LF before parsing |

## 4. JSON

- Top level must be an object; anything else is a hard error for the whole file.
- String values: accepted (with the `base64:` rule).
- number / bool: converted to string, row flagged `coerced` (warning, checked by default).
- `null` / object / array: `invalid_value` row.
- Keys follow the same key rules as §3.

## 5. Limits

- file ≤ 1 MiB, entries ≤ 500, key ≤ 255 chars.
- Over-limit files are rejected before parsing; the preview shows the reason.

## 6. Per-entry result

Every parsed entry gets exactly one status:

| status | meaning | default checked |
|---|---|---|
| `new` | key not present in the store | yes |
| `conflict` | key exists, value differs | per conflict policy (default **no**) |
| `identical` | key exists, same value | no |
| `invalid_key` | key fails the regex / too long / no `=` | no (cannot be checked) |
| `invalid_value` | base64 decode failed, or JSON type unusable | no |
| `sanitized` | decoded value contains characters the store strips (newline, non-ASCII, control) | **no**, badge "Minis 不支持多行值" |
| `empty` | value is empty after parsing | no |
| `duplicate_in_file` | key repeated in the same file; the **last** occurrence wins, earlier ones carry this status | no |

Warnings (`no_expansion`, `coerced`) do not block import.

## 7. Conflict policy

- Global segmented control: **Skip (default)** / **Overwrite**; each row can be
  flipped individually.
- Overwrite **must reuse the existing entry id** (`update(id:)` /
  `EnvVarRepository.update` / `ConfigStore` upsert by id) so that:
  enabled state (the state book is keyed by id), sync identity and the existing
  note all survive. Deleting and re-creating loses all three.
- Overwriting a **disabled** variable must not re-enable it.
- A note in the file overrides the stored note; no note in the file keeps it.

## 8. Export

Three modes, picked in the export sheet. **`base64` is the default.**

| mode | values | what it is for |
|---|---|---|
| `template` | no values at all, only `KEY=` and the note | moving the *list* between devices without moving secrets |
| `base64` (default) | every value `base64:`-prefixed | a Minis-to-Minis round trip that survives newlines, non-ASCII and edge whitespace |
| `plain` (opt-in) | bare `KEY=value` when the value is **bare-safe**, otherwise still `base64:`-prefixed | a file that `docker compose --env-file`, `dotenv` libraries and `source .env` can actually consume |

**Bare-safe** (only these may be written bare in `plain` mode): non-empty, single line,
no leading or trailing whitespace, characters limited to `A–Z a–z 0–9 _ . / : @ + = , -`,
and does not start with `base64:`. Everything else keeps the prefix, so a `plain` file
is a *mixed* file — still lossless and still importable, because §2 decides per value.

Two rules that are easy to get wrong, and that all three implementations must share:

- **Empty value** is always written bare (`KEY=`), in every mode. Do not emit `KEY=base64:`.
- **Disabled variables are exported like any other.** Enabled/disabled is a per-device
  preference, not part of the file; an import creates them enabled (or keeps the state of
  an existing id it overwrites, per §7).

Header line: `# minis-env-export v1 values=base64` or `values=plain` or `values=none`
(template). Importers ignore it.

**Base64 is encoding, not protection.** Anyone can decode it in one command, so it is
*not* a lower-risk choice than `plain`. Both contain usable secrets; both therefore
require an explicit confirmation that names the entry count before writing a file.
Template mode is the only mode that carries no secrets and needs no confirmation.

Destination: the system share / save panel, or the clipboard with local-only + expiry.
**Never** write the export into the app container — the agent's shell can read it there.
**No CLI export, ever**: `minis-config` stdout goes into the model context, so any command
that can emit a value is a hole in `EnvVarsCollection`'s HiddenField design.

## 9. Batch write API

One call per import, per platform:

- iOS/macOS: `EnvVarStore.importBatch(_ entries:) -> [ImportResult]`
- Android: `EnvVarRepository.importBatch(...)`
- Windows: `ConfigStore` batch upsert, one commit

Requirements: one manifest write, one sync dirty-mark pass, one redactor-cache
invalidation; return a per-entry result so the UI can report failures; reject
while `waitingForProtectedData` is true (iOS/macOS) with the same gate as the
existing "+" button.

## 10. Conformance

`dotenv-cases.json` in this directory is the shared vector file. Each platform's
unit tests load it and assert the parsed result. A platform may add platform-only
cases in its own test file, but must not edit the shared vectors without changing
this spec.
