# 外部挂载 / mounted external folders
keywords: 挂载, mount, mounts, 外部文件夹, external folder, Mount External Folders, 只读, read-only, Allow writes, Locked, <!--@platform ios,macos,android-->书签失效, re-select folder, 重新选择文件夹, <!--@end--><!--@platform ios,macos-->网络盘, network disk, rclone, WebDAV, SMB, SFTP, iCloud, 45s 超时, <!--@end-->Obsidian
kind: concept
platform: ios,macos,android,windows
source: src/ios/Views/Settings/MountedFoldersManager.swift, src/ios/Views/Settings/MountedFoldersSettingsView.swift, src/ios/Views/Settings/MountDetailView.swift, src/ios/Views/Settings/NetworkMountStore.swift, src/ios/Agent/Chat/FileToolIO.swift, deps/ish/fs/fake.c, src/android/app/src/main/java/com/openminis/app/sandbox/MountedFolderCoordinator.kt, src/android/app/src/main/java/com/openminis/app/sandbox/PRootKernel.kt, src/windows/crates/minis-ui/src/settings/mounts.rs, src/windows/crates/minis-shell/src/ish/resident.rs
see_also: errors/mounts.md, concepts/directories.md

Folders the user picked in Settings → Mount External Folders (`minis://settings/mount-external`) appear at `/var/minis/mounts/<name>/` in every chat. Up to 10 <!--@platform ios,macos-->local + 10 network <!--@end-->mounts.
<!--@platform android-->
The folder is picked with the system folder picker.
<!--@end-->

## Writable or read-only
- Toggle "Allow writes" per mount. Writable only if the toggle is on AND the system lets the app write there. Badges: "R/W", "Locked" (user turned writes off), "Read-only" (the system refuses writes).
- Read-only: file_write / file_edit refuse with a clear error (errors/mounts.md)<!--@platform ios,macos,windows-->; shell writes fail with EROFS ("Read-only file system")<!--@end--><!--@platform android-->; shell commands that write (cp, mv, rm, ...) are refused by the app's guards<!--@end-->. Reading always works.
<!--@platform ios,macos-->
- Network disks (rclone: webdav, smb, sftp, s3, ftp) are always read-only; programs cannot be run from them — copy to /var/minis/workspace/ first. Per shell command: at most 2000 requests or 60 s on a network disk.
<!--@end-->

<!--@platform ios,macos,android-->
## Not available / stale
- A mount whose access was lost (new device, restored backup, moved folder) is "Needs re-authorization": its `/var/minis/mounts/<name>` link disappears until the user taps "Re-select Folder" and picks the same folder (name and settings are kept).
<!--@end-->
<!--@platform ios,macos-->
- Other states: stale bookmark that could not be refreshed, permission denied, contents unavailable (a third-party file provider evicted them — open the folder once in the Files app).
- After a reboot, before the first unlock: no mounts at all.
- A write whose path no longer maps to an active mount is refused ("mount ... is not active").

## iCloud / file providers
File tools wait up to 45 s for iCloud or another file provider (download, coordination), then fail with "... did not finish within 45s." — retry, and re-read before rewriting.
<!--@end-->

## 常见问法
- 怎么挂载 Obsidian 文件夹 / how to mount my Obsidian vault
- 挂载后改不了文件 / can't edit files in a mount
- 挂载的文件夹不见了 / my mounted folder disappeared
<!--@platform ios,macos-->
- 网络盘能写吗 / can I write to a network disk — 不能 (no)
<!--@end-->
