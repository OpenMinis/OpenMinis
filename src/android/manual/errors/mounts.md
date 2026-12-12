# 挂载与只读报错 / mount and read-only errors
keywords: 只读, read-only, EROFS, Read-only file system, read-only mounted folder, Mount External Folders, Allow writes, re-select folder
kind: error
platform: android
source: src/android/app/src/main/java/com/openminis/app/tools/FileWriteTool.kt
see_also: concepts/mounts.md, errors/tool-errors.md

Verbatim (`<x>` = filled in):

| message | from | meaning / fix |
|---|---|---|
| `Error: <path> is inside a read-only mounted folder and cannot be modified. Toggle writability in Settings → Mount External Folders if this is a mistake.` | file_write, file_edit | Mount is Locked or Read-only. Ask the user to turn on "Allow writes" (`minis://settings/mount-external`) or write a copy to /var/minis/workspace/. |
| "Needs re-authorization", "A folder needs to be selected again" | Settings UI | Access does not carry over to a new device or restored backup: Re-select Folder. |

## 常见问法
- 写挂载文件夹报只读 / writing to a mount says read-only
