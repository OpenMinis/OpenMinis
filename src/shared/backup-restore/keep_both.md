# Restore "keep both" and session lineage (FIX-261105-10, INV-261105-03 F2)

Shared contract for iOS / Mac, Android and Windows. The test vectors are
`keep_both_vectors.json` next to this file; every platform's tests read it.

Owner decisions (2026-11-05):
- importer API only, no restore-screen UI yet (P0 handoff calls it);
- `lineage` is stored on all three platforms now;
- the kept copy's title gets a new localized suffix, "(from backup)".

## 1. Import options

Every field is optional; an importer given none behaves exactly as before
(merge everything).

| Field | Type | Meaning |
|---|---|---|
| `perItem` | map session id -> mode | Mode for one chat in the package. A chat not listed is merged, as today. |
| `overwrite` | set of credential keys | [FIX-261105-11] Credentials whose existing local value the package's value replaces (section 5). Empty = today's rule: an existing value is never replaced. |

Modes, wire spelling in parentheses:

| Mode | Behaviour |
|---|---|
| merge (`merge`) | Today's rule: newer `updatedAt` wins for the session row, messages by FIX-261105-08 / platform rule. |
| keep both (`keep_both`) | See section 2. |
| skip (`skip`) | The chat, its messages, markers and files are not touched. Counted as skipped. |

`replace` is reserved for P0 and is not accepted yet: an unknown mode string
reads as `merge` (tolerant reader), never as an error.

Platform names: iOS `BackupImporter.Options.perItem: [String: ItemMode]`;
Android `BackupImporter.Options.perItem: Map<String, ItemMode>`; Windows
`ImportOptions.per_item: BTreeMap<String, ItemMode>` (serde `perItem`,
values `merge` / `keep_both` / `skip`).

## 2. keep_both

Applies to a package session `S` **that already exists on this device**. If
`S` is not on the device, keep_both is the same as merge (plain insert,
outcome `inserted`, no suffix, no lineage).

For an existing `S`:

1. **New ids.** The copy gets a fresh session id `N` (the platform's normal
   new-session id format). Every message of `S` in the package gets a fresh
   message id; every compact marker a fresh id.
2. **Session row.** The package's row for `S`, with:
   - `id = N`;
   - `title = (title ?? <platform untitled title>) + " " + <suffix>`, suffix
     localized: en `(from backup)`, zh-Hans `（来自备份）`, zh-Hant
     `（來自備份）`. Windows core has no localization: the caller passes the
     suffix in options (`keep_both_title_suffix`, default `(from backup)`).
     No space before a full-width suffix;
   - `updatedAt`, `createdAt`, folder, pin, model, binding, memory flag,
     category, thinking override kept from the package (preserveUpdatedAt);
   - `lineage = {"kind":"keep_both","sourceSessionId":"S"}` (section 3);
   - `parentSessionId`: if the parent is also kept both in this run, its new
     id; otherwise unchanged.
3. **Messages.** All of `S`'s package messages, in package `sortOrder`, with
   new ids, same role / parts / times / sortOrder / reasoning / attribution /
   sentTime. Token usage is kept but marked `copied: true`, as Duplicate does,
   so the Usage page does not count the same tokens twice. Inside parts, any `mediaRef.relativePath` (also a
   tool result's `mediaRef` and its snapshot's `mediaRef`) that starts with
   `S/` is rewritten to start with `N/`. Other paths stay (Android's
   `yyyy/MM/dd/<sid>/` media layout, other sessions, global buckets). Text and
   tool-use input are not rewritten. toolUseIds are unchanged (they are only
   unique within a session).
4. **Compact markers.** New ids, `sessionId = N`, every message-id field
   (`firstKeptMessageId`, `lastCompactedMessageId`, `boundaryMessageId`)
   mapped through the old->new message id map; a marker whose non-null id
   field does not resolve is dropped (same rule as Duplicate).
5. **Files.** The package's `chats/S/...` tree is restored under `N`'s
   session directory. The local `S` directory is not touched.
6. **The local `S`** (row, messages, markers, files) is not touched at all.
7. **Report.** The chats category reports the copy as `imported` (one session
   + its messages + markers, like an insert) and lists it in
   `keptBoth: [{"id": "S", "newId": "N"}]`.
8. A session that is running locally is skipped whatever its mode (today's
   rule), and is not listed in `keptBoth`.

## 3. Lineage

Optional JSON object on a session, stored as its JSON text (unknown keys kept
verbatim):

```json
{"kind": "keep_both", "sourceSessionId": "S"}
```

| Key | Type | |
|---|---|---|
| `kind` | string | `keep_both` now; `duplicate`, `fork`, `handoff` are reserved for F3 / P0. Readers keep unknown kinds. |
| `sourceSessionId` | string | The session this one was copied from. |

Storage (new, nullable, no default; absent = no lineage):
- Android: `sessions.lineage TEXT` (Room migration 16 -> 17 plus no-op
  17 -> 16; `CODE_DB_VERSION = 17`; schema JSON exported).
- iOS / Mac: `sessions.lineage TEXT` (ChatStore schema migration),
  `ChatSession.lineage: String?` (JSON text).
- Windows: `sessions.lineage TEXT` (chat_store migration), `SessionRow.lineage`.

Wire:
- **Backup** session record: key `lineage`, a JSON **object** (not a string)
  inside the session record, optional. iOS: inside `session` (ChatSession);
  Android / Windows: the same place their session record keeps
  `parentSessionId`. A reader that cannot parse it drops it.
- **Sync** `SessionV2` (iOS, Windows): field `lineage`, the JSON text as a
  string. Inbound merges use `COALESCE(incoming, local)`: an older device that
  does not send the field must not erase it (the schema rules).
- Restore of a session record: `lineage` from the package when present,
  otherwise the local value is kept (COALESCE), same as sync.

## 4. Compatibility

- Older builds ignore `lineage` in backups and sync (unknown keys).
- Packages written before this change have no `lineage`; they restore as
  before.
- Options default to merge, so every existing caller is unchanged.

## 5. Credential overwrite (FIX-261105-11, INV-261105-03 F4)

A restore never replaces an environment variable value that already exists
on the device. That stays the default: it is deliberate (a live credential is
not swapped for an older copy), and existing tests lock it in. Handoff needs a
way to say "this one, replace it", so the options gain `overwrite`.

Credential keys, one namespace for every platform:

| Key | Credential |
|---|---|
| `env:<NAME>` | The value of environment variable `<NAME>`. Matched case-insensitively, like the env var store. |

`mcp:<serverId>` and `provider:<instanceId>` are reserved for P0; an unknown
or reserved key is ignored.

For an `env:` key in `overwrite`, when the package carries a non-empty value
and the device already has the variable:
- the device's value is replaced by the package's;
- the entry's note and enabled flag stay as they are (the value is the
  credential; the rest is the user's setup on this device);
- it counts as `updated` in the environment variables category.

A package without a value for that variable changes nothing (an empty value
never overwrites), and neither does one equal to the device's value (counted
skipped, not updated). A variable not on the device is added, as today.
