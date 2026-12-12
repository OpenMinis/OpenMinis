# 文件删除保护与回收站 / file deletion protection and the Trash
keywords: 文件删除保护, 删除确认, 删除弹窗, 回收站, 文件回收站, 受保护的文件夹, 误删, 恢复文件, rm 被拒绝, Operation not permitted, EPERM, delete confirmation, delete guard, FileGuard, protected folders, File Deletion Protection, File Trash, Trash, trash, rm, rm -rf, rmdir, mv 覆盖, rename over, truncate, 截断, 覆写, overwrite, DELETION REFUSED BY THE USER, MOVED TO THE TRASH, 跨卷, U 盘, 网络共享, external volume, files.protect, files.trash
kind: concept
platform: android
source: src/android/app/src/main/java/com/openminis/app/fileguard/FileGuardRules.kt, src/android/app/src/main/java/com/openminis/app/fileguard/FileGuardCenter.kt, src/android/app/src/main/java/com/openminis/app/fileguard/FileGuardWiring.kt, src/android/app/src/main/java/com/openminis/app/fileguard/TrashStore.kt, src/android/app/src/main/java/com/openminis/app/fileguard/TrashRuntime.kt, src/android/app/src/main/java/com/openminis/app/ui/fileguard/FileGuardPromptHost.kt, deps/proot/src/extension/delete_guard/delete_guard.c
see_also: cli/trash.md, concepts/directories.md, concepts/mounts.md

Two layers, each with its own switch; neither moves the other:
1. **Delete confirmation** (删除确认, Settings → Storage → Delete Protection): before a shell command deletes or replaces a file in a protected folder, Minis asks the user on screen.
2. **Trash** (文件回收站, Settings → Storage → Trash, off by default): a deletion the user allowed is kept instead of deleted, and can be put back (`trash restore`, cli/trash.md). The Trash does not replace the question: with it on, the user is still asked.

## Which folders ask / 哪些目录受保护
| folder | default | switch |
|---|---|---|
| /var/minis/shared | on | `files.protect.shared` |
| /var/minis/memory (memory, daily logs, SOUL.md) | on | `files.protect.memory` |
| /var/minis/skills | on | `files.protect.skills` |
| /var/minis/mcp-servers | on | `files.protect.mcpServers` |
| /var/minis/workspace | **off** | `files.protect.workspace` |
| /var/minis/mounts/<name> (writable ones) | on | per folder, on its page in Mount External Folders: "ask before deleting or replacing" |

Why workspace is off: builds, package managers and git delete there all the time (build caches, temp files, `git gc`); a question for each would be answered without reading. The user can turn it on at any time; coding chats then ask more often. Everything else (/tmp, /root, attachments, offloads, browser, the rest of the Linux system) is never asked about. Changing a switch through `minis-config` needs the user's confirmation.

## What is caught / 真实保护能力
- The check sits in the sandbox itself (proot, which every shell process runs under), not in `rm`: `rm`, `/bin/busybox rm`, `rmdir`, `unlink`, `find -delete`, Python `os.remove` / `shutil.rmtree`, Node `fs.rm`, `git clean`, `git checkout` removing files, a script, a static binary, a sub-agent's shell - anything that deletes through the system. There is no flag, alias or environment variable that skips it.
- **Renaming over an existing file** (`mv a b` when `b` exists, an editor that saves by writing a new file and renaming it over the old one) counts as deleting `b`. Moving to a name that is free is not asked about.
- **One question per command**: `rm -rf dir` with 2,000 files asks once, and the answer covers the whole command.
- The dialog shows the folder, the file(s), and which chat asked. The user can: allow once · allow this folder for this chat (also covers its sub-agents; kept until that chat is deleted or Minis is restarted) · don't allow · **stop this command** (ends it at once, nothing deleted).
- No answer in 120 s → refused. The command being stopped or reaching its own time limit while the question is up → refused. If the app is in the background, a notification asks the user to come back; nothing is deleted meanwhile. Three refusals for the same folder from one chat within 5 minutes → further deletes there are refused without asking for a while.

## What a refusal looks like / 被拒绝时
The command gets `Operation not permitted`, the file is untouched, and the shell tool's result ends with a line that says why, e.g. `[minis] DELETION REFUSED BY THE USER. ... (/var/minis/shared: 3 items were kept, nothing was deleted)`. Other first words: `COMMAND STOPPED BY THE USER`, `DELETION CANCELLED: NO ANSWER FROM THE USER`, `DELETION NOT CONFIRMED BY THE USER`, `MOVE TO THE TRASH CANCELLED BY THE USER`. It is the user's decision, not a permission problem of the folder: do not retry, do not look for another way to remove the file (`chmod`, `sudo`, emptying it with `> file`, moving it away) - tell the user and ask.

## With the Trash on / 开启回收站后
- An allowed delete is moved to the Trash; the command still sees a normal successful delete. The tool result adds `[minis] MOVED TO THE TRASH, NOT DELETED: N items ... (batch <id>). trash restore <id> puts them back.`
- A file replaced by `mv` is kept the same way: the old `b` goes to the Trash.
- The dialog's first button is then "Move to Trash". "Allow this folder for this chat" still stops the questions for that chat, and its later deletes there go to the Trash too.
- Kept for `files.trash.retentionDays` (default 7 days), then removed for good; when the Trash is over `files.trash.maxTotalMB` (default 2048) the oldest deletions go first.
- The Trash is on this device only: not in backups (the system's or Minis's own), not visible in the shell. Deleting a chat removes what was trashed from that chat's workspace; files trashed from shared or external folders stay.
- While the Trash is off, the delete dialog offers "Turn On Trash and Allow" (one tap: the Trash is on and this delete already goes there) until the user taps "Don't Suggest Trash Again".
- Trash off (the default): an allowed delete is a real delete and cannot be undone. The user turns it on in the dialog, in Settings → Storage → Trash, or with `minis-config files.trash.enabled` (confirmed by the user).

## The app's own storage vs an external folder / 应用存储与外部文件夹
- Folders in the app's own storage (shared, memory, skills, mcp-servers, workspace): the file is moved, at once, whatever its size. Moving is still slower than deleting: about 6 ms a file, so an `rm -rf` of 1,500 files takes several seconds, during which the command stands still.
- External folders (/var/minis/mounts/<name>: shared storage, an SD card): the file is **copied** into the Trash in the app's own storage, then removed from the source. This takes time and device space, and the command stands still meanwhile; after a moment a card at the top of the screen shows the progress, with Cancel. Cancel (or stopping the command) ends the copy: the half-made copy is removed, the file stays where it was, and after a Cancel the command's remaining deletes in that folder are refused with `[minis] MOVE TO THE TRASH CANCELLED BY THE USER`. Strict limits apply: one file larger than `files.trash.maxItemMB` (default 512) is not copied, the Trash's size limit holds (oldest deletions are pushed out first), and 1 GB of device space is kept free.
- A file that cannot be kept (too large, no room, the copy failed or stalled, or **a hard-linked file**) is not silently lost and not silently deleted: the user gets a second question, "Can't move to Trash - delete permanently?". Yes → real delete; no → refused, file untouched. When that is known before the first question, it is the only question.
- Hard links: a name made with `ln a b` (without `-s`) is kept by the sandbox in a form of its own, and neither name is ever moved to the Trash: deleting one goes straight to that second question.
- If a copy is cancelled or fails half-way through `rm -rf`, what was already copied is in the Trash (one batch, marked `incomplete`) and the rest is still in place.
- Restoring into an external folder copies the file back.
- A restored skill shows up in the skill list again at once; an open Files page lists a restored file without being reopened.

## Android specifics / Android 上的差异
- **While the user is asked, the whole command stands still** - not only the process that deletes, but everything that shell started (background jobs of the same command included). The waiting time counts against the command's own time limit.
- A file the command created itself since it started is its own to delete (no question) where the file system records creation times; where it does not, such a file is asked about like any other.
- When two shell commands of one chat run at the same time, their deletes are still asked about, but the dialog has no "stop this command" and the result carries no `[minis]` line (not the `MOVED TO THE TRASH` line either: `trash list` shows what was kept).
- Turning a folder's protection on or off reaches a shell that is already running within a few seconds.
- If the part of Minis that asks cannot be reached, a delete in a protected folder is **refused**, never let through, and the command's output says `[minis] DELETION BLOCKED: MINIS'S FILE PROTECTION DID NOT ANSWER`. That is not the user's refusal: tell the user file protection is not responding (restarting Minis brings it back) and do not look for another way to delete.
- The terminal is asked too; "allow" there holds for that folder until Minis is restarted. With the Trash on, what the terminal deletes goes there as well.
- `trash empty` and `trash purge` wait for the user's confirmation on screen; with Minis in the background nobody sees it, and after two minutes the answer is no.

## Not covered / 不保护的盲区
Be exact about this with the user; do not describe the protection as complete.
- **Changing a file in place is not asked about**: truncating (`> file`, `: > file`, `truncate`, opening with O_TRUNC), overwriting (`dd of=file`, `cp new existing`, `tee file`, `shred`), and what a database does inside its file (SQLite `DROP TABLE`, `DELETE`). Only removing a name (unlink, rmdir) and renaming over one are caught. So `cp new old` destroys `old`'s contents without a question, while `mv new old` asks. (Tools that save through a temporary file and a rename, like `sed -i`, are asked about for the same reason.)
- **The file tools are not behind the question**: what file_write / file_edit write (including overwriting an existing file) does not go through it.
- What the user does themselves in the app (the file browser, Settings → Storage, deleting a chat) is not asked about by this mechanism.
- Nothing outside the device's files: `git push --force`, deleting a remote branch, an API call that deletes data on a server.
- Read-only mounts need no question (nothing can be deleted there).
- The Trash keeps deleted files only. It is not a version history: an overwritten file's old contents are gone unless the overwrite was a rename.
- For anything in these gaps, take the care yourself: copy the file aside first, or ask the user.

## 常见问法
- rm 报 Operation not permitted / 删不掉文件 / why can't I delete this file
- 误删的文件能恢复吗 / can a deleted file be recovered — `trash list`, `trash restore <batch>` (only if the Trash was on)
- 怎么关掉删除确认 / how to turn the delete question off — the user, in Settings → Storage → Delete Protection
- 为什么 workspace 里删文件不问 / why is there no question in workspace
- 覆盖写文件会不会进回收站 / does overwriting a file go to the Trash — 不会 (no), only deletes and renames over a file
- 外部文件夹里删的文件去哪了 / where do files deleted in an external folder go — copied into the Trash on the device, see above
