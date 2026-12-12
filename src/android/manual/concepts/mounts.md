# 外部挂载 / mounted external folders
keywords: 挂载, mount, mounts, 外部文件夹, external folder, Mount External Folders, 只读, read-only, Allow writes, Locked, 书签失效, re-select folder, 重新选择文件夹, Obsidian
kind: concept
platform: android
source: src/android/app/src/main/java/com/openminis/app/sandbox/MountedFolderCoordinator.kt, src/android/app/src/main/java/com/openminis/app/sandbox/PRootKernel.kt
see_also: errors/mounts.md, concepts/directories.md

Folders the user picked in Settings → Mount External Folders (`minis://settings/mount-external`) appear at `/var/minis/mounts/<name>/` in every chat. Up to 10 mounts.
The folder is picked with the system folder picker.

## Writable or read-only
- Toggle "Allow writes" per mount. Writable only if the toggle is on AND the system lets the app write there. Badges: "R/W", "Locked" (user turned writes off), "Read-only" (the system refuses writes).
- Read-only: file_write / file_edit refuse with a clear error (errors/mounts.md); shell commands that write (cp, mv, rm, ...) are refused by the app's guards. Reading always works.

## Not available / stale
- A mount whose access was lost (new device, restored backup, moved folder) is "Needs re-authorization": its `/var/minis/mounts/<name>` link disappears until the user taps "Re-select Folder" and picks the same folder (name and settings are kept).

## 常见问法
- 怎么挂载 Obsidian 文件夹 / how to mount my Obsidian vault
- 挂载后改不了文件 / can't edit files in a mount
- 挂载的文件夹不见了 / my mounted folder disappeared
