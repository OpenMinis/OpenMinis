# 挂载与只读报错 / mount and read-only errors
keywords: 只读, read-only, EROFS, Read-only file system, read-only mounted folder, Mount External Folders, Allow writes<!--@platform ios,macos,windows-->, mount not active<!--@end--><!--@platform ios,macos-->, network disk, 网络盘, 挂载未激活, not available until the device has been unlocked, Mount limit reached<!--@end--><!--@platform ios,macos,android-->, re-select folder<!--@end-->
kind: error
platform: ios,macos,android,windows
source: src/ios/Agent/Chat/AIChatViewModel+FileTools.swift, src/ios/Views/Settings/NetworkMountStore.swift, src/ios/Views/Settings/MountedFoldersManager.swift, deps/ish/fs/fake.c, src/android/app/src/main/java/com/openminis/app/tools/FileWriteTool.kt, src/windows/crates/minis-agent/src/chat/file_tools.rs
see_also: concepts/mounts.md, errors/tool-errors.md

Verbatim (`<x>` = filled in):

| message | from | meaning / fix |
|---|---|---|
| `Error: <path> is inside a read-only mounted folder and cannot be modified. Toggle writability in Settings → Mount External Folders if this is a mistake.` | file_write, file_edit | Mount is Locked or Read-only. Ask the user to turn on "Allow writes" (`minis://settings/mount-external`) or write a copy to /var/minis/workspace/. |
<!--@platform ios,macos-->
| `Error: <path> is on a network disk, which is read-only (EROFS).` + summary | file_write, file_edit | Network disks are read-only. Copy to /var/minis/workspace/ and edit the copy. |
| `<s> is read-only: files on it cannot be written, edited or deleted. Copy the file to /var/minis/workspace/ and change the copy.` | network disk summary | same |
| `… is not connected (its configuration could not be loaded). Ask the user to check it in Settings › Mounted Folders.` | network disk | Configuration broken; user checks the mount. |
<!--@end-->
<!--@platform ios,macos,windows-->
| `Error: mount for <path> is not active — the file would be written to an internal location invisible to both iSH and the real folder. Ensure the folder is mounted in Settings → Mount External Folders, then retry.` | file_write | Mount lost access (e.g. needs re-authorization). User: Re-select Folder. |
| `Read-only file system` (errno 30, EROFS) | shell (cp, mv, rm, >, …) | Same read-only rule in the shell. Also for /var/minis/docs. |
<!--@end-->
<!--@platform ios,macos-->
| `Mounted folders are not available until the device has been unlocked. Try again in a moment.` | adding a mount | Device not unlocked since reboot. |
| `Mount name is invalid.` / `A mount with this name already exists.` / `Could not access the selected folder.` / `Mount limit reached (10). Remove an existing mount before adding a new one.` | adding a mount | as written |
<!--@end-->
<!--@platform ios,macos,android-->
| "Needs re-authorization", "A folder needs to be selected again" | Settings UI | Access does not carry over to a new device or restored backup: Re-select Folder. |
<!--@end-->

## 常见问法
- 写挂载文件夹报只读 / writing to a mount says read-only
<!--@platform ios,macos-->
- mount is not active 怎么办
- 网络盘写入报 EROFS / network disk write fails with EROFS
<!--@end-->
