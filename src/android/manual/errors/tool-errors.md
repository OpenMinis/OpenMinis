# 文件工具报错 / file tool errors
keywords: file_write, file_edit, file_read, 报错, error, Error:, offload placeholder, CONTEXT OFFLOADED, File does not exist, old_string must not be empty, Cannot resolve path, File not found, 写入失败
kind: error
platform: android
source: src/android/app/src/main/java/com/openminis/app/tools/FileWriteTool.kt, src/android/app/src/main/java/com/openminis/app/tools/FileEditTool.kt, src/android/app/src/main/java/com/openminis/app/tools/FileReadTool.kt
see_also: errors/mounts.md, concepts/minis-url-scheme.md

Texts below are verbatim (`<x>` = filled in). Search with `rg -F '<part of the message>' /var/minis/docs/errors`.

| message | meaning / what to do |
|---|---|
| `Error: '<field>' is an offload placeholder, not real content — the original text was moved out of context to free tokens and only this reference remains in the conversation. Nothing was written to <path>; the file is unchanged. Use file_read on the path named inside the placeholder to recover the real content, then re-issue this write with it.` | You tried to write an offload stub. file_read the path in it, then write the real text. |
| `Error: File not found: <path>` | file_read / file_edit target missing; file_edit only edits existing files (file_write creates them). Check with `ls`. |
| `Error: 'old_string' is required and cannot be empty` | file_edit needs text to replace. |
| `Error: Cannot resolve path: <path>` | Path could not be resolved; use an absolute guest path (/var/minis/...). A `minis://` URL is not accepted here: `minis://<dir>/<f>` → `/var/minis/<dir>/<f>`. |
| `Error: Path is a directory: <path>` | file_read reads files; list a directory with `ls`. |
| `Error: old_string not found in <path>` / `Error: old_string found <n> times in <path>. Use replace_all=true ...` | Re-read the file and copy the exact text, or set replace_all. |
| `Error: <path> is inside a read-only mounted folder and cannot be modified. ...` | see errors/mounts.md |
| `Error reading file: …` / `Error writing file: …` / `Error editing file: …` | Underlying I/O error, text follows. |
| `Error: <path> is inside the read-only Minis manual (/var/minis/docs) and cannot be modified. Write your own files to /var/minis/workspace/ or /var/minis/shared/ instead.` | This manual is read-only. |

## 常见问法
- file_write 报 offload placeholder / file_write says offload placeholder
- file_edit 报文件不存在 / file_edit says file does not exist
