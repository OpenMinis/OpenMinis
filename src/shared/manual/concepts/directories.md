# /var/minis 目录地图 / directory map
keywords: /var/minis, 目录, directory, workspace, shared, attachments, offloads, browser, memory, skills, mcp-servers, mounts, docs, 会话删除, 备份, <!--@platform ios,macos-->iCloud 同步, <!--@end-->重置 rootfs, reset rootfs, 持久化
kind: concept
platform: ios,macos,android,windows
source: src/ios/Agent/Chat/AIChatViewModel+Misc.swift, src/android/app/src/main/java/com/openminis/app/sandbox/PRootKernel.kt, src/windows/crates/minis-core/src/paths.rs, src/ios/Agent/ISH/MinisFsRouter.swift, src/ios/Agent/ISH/ISHExecutionCoordinator.swift, src/ios/Agent/Chat/ChatStore+SessionDeletion.swift, src/ios/Agent/Backup/BackupExporter.swift, src/ios/Agent/Sync/V2/SessionFileChangeTracker.swift
see_also: faq/shared-vs-workspace.md, concepts/mounts.md, concepts/minis-url-scheme.md

`/var/minis` is the bridge between the shell and the app: the same files are seen by shell commands, file tools and the app UI.

## Per chat (每个会话一份)
Each chat sees its own copy; another chat cannot see it. Deleted together with the chat (incl. its sub-agent chats).
| dir | what |
|---|---|
| workspace/ | the chat's working files |
| attachments/ | media the user sent (uploads in attachments/uploads/) and media to show inline |
| offloads/ | full tool outputs that were too long for the chat (see concepts/minis-url-scheme.md) |
| browser/ | browser screenshots and extracts |

## Global (所有会话共享)
| dir | what |
|---|---|
| shared/ | cross-chat documents and artifacts |
| memory/ | GLOBAL.md, daily logs YYYY-MM-DD.md, SOUL.md |
| skills/ | installed skills (SKILL.md + files) |
| mcp-servers/ | MCP server list used by minis-mcp-cli (servers.json holds credentials) |
| mounts/<name>/ | folders the user mounted (concepts/mounts.md) |
| docs/ | this manual, read-only, replaced on app update |

<!--@platform ios,macos-->
## Lifecycle (from source)
| dir | deleted with chat | in-app backup | iCloud sync | survives reset rootfs |
|---|---|---|---|---|
| workspace, attachments, offloads, browser | yes | yes (category Chats) | yes (per file, default cap 1 MB) | yes |
| shared | no | yes (Shared Files) | no (no sync record type for it) | yes |
| memory | no | yes (.md and SOUL icon) | yes | yes |
| skills | no | yes | yes | yes |
| mcp-servers | no | yes (servers.json) | yes | yes |
| mounts | no | no | no | yes (the folders are the user's own) |
| docs | no | no | no | yes (re-copied from the app) |

<!--@end-->
- Reset rootfs deletes only the Alpine system (`apk`/`pip` installs, files outside /var/minis). Everything above lives outside the rootfs.
<!--@platform ios,macos-->
- Offloads are not pruned by age or size (no expiry code found).
- Before the device is first unlocked after a reboot, mounts read as empty.
<!--@end-->
<!--@platform android,windows-->
- Backup and sync of these folders: not verified on this platform; ask the user or check Settings.
<!--@end-->

## 常见问法
- shared 和 workspace 有什么区别 / difference between shared and workspace
- 删了会话文件还在吗 / are files kept after deleting a chat
- 重置 rootfs 会丢什么 / what does reset rootfs delete
<!--@platform ios,macos-->
- shared 会同步到其他设备吗 / does /var/minis/shared sync via iCloud — 不会 (no)
<!--@end-->
- 会话文件夹的模板在哪 / where is the per-chat folder
