# 备份与恢复 / backup and restore
keywords: 备份, 恢复, 还原, 迁移, 换机, 新手机, 导出, 导入, backup, restore, migrate, export, import, .minisbak, minisbak, 备份与恢复, Backup & Restore, 备份目的地, Backup Destinations, WebDAV, SMB, SFTP, S3, R2, FTP, NAS, 坚果云, 网盘, 单文件大小, Max Per-File Size, 每个文件大小上限, 文件太大, 加密, 密码短语, passphrase, Encrypt Backup, API key, 密钥, 恢复后模型为空, 分组丢失, 分组, model groups, 合并, merge, 覆盖, 跨平台, iOS 到安卓, Android, Windows, Mac, 重新授权, 挂载掉了, 备份记录, Backup History, 删除备份, 停止备份<!--@platform ios,macos-->, iCloud Drive, AirDrop, 隔空投送, 文件 App, Files, Finder<!--@end-->
kind: faq
platform: ios,macos,android
source: src/ios/Views/Settings/SettingsSheet.swift, src/ios/Views/Settings/BackupAndRestoreView.swift, src/ios/Views/Settings/BackupSettingsView.swift, src/ios/Views/Settings/BackupRestoreView.swift, src/ios/Views/Settings/BackupDestinationPicker.swift, src/ios/Views/Settings/BackupHistoryDetailView.swift, src/ios/Agent/Backup/BackupFormat.swift, src/ios/Agent/Backup/BackupExporter.swift, src/ios/Agent/Backup/BackupImporter.swift, src/ios/Agent/Backup/BackupImporter+Categories.swift, src/ios/Agent/Backup/BackupSecretsImporter.swift, src/ios/Agent/Backup/BackupOpenRouter.swift, src/ios/Agent/Backup/Remote/RcloneBackendCatalog.swift, src/ios/Agent/Chat/ChatStore+BackupRestore.swift, src/ios/MinisApp.swift, src/macos/Backup/MacBackup.swift, src/macos/Backup/MacBackupPage.swift, src/android/app/src/main/java/com/openminis/app/ui/settings/backup/BackupViewModel.kt, src/android/app/src/main/java/com/openminis/app/backup/BackupFormat.kt, src/android/app/src/main/java/com/openminis/app/backup/BackupProviderMerge.kt, src/android/app/src/main/java/com/openminis/app/backup/remote/RcloneBackendCatalog.kt, src/android/app/src/main/res/values/strings.xml
see_also: concepts/directories.md, concepts/mounts.md, config/network-tailscale.md<!--@platform ios,macos-->, errors/backup-errors.md, faq/icloud-sync.md<!--@end-->

A backup is one `.minisbak` file (a ZIP package). The same format is read by Minis on iPhone/iPad, Mac, Android and Windows. It is a manual snapshot, not live sync. There is no `minis://` route to this screen and no shell command for it: the user does it in Settings.

<!--@platform ios-->
## Where
Settings → Storage → **Backup & Restore** (备份与恢复). Two tabs: **Backup** / **Restore**. A new install's empty screen also offers "Have a backup? Restore from it" (已有备份？从备份恢复), which opens the Restore tab.

## Making a backup (Backup tab)
1. **Include** (包含内容): Chats, Shared Files, Skills, Memory & Soul, Providers, MCP Servers, Environment Variables — all on by default.
2. **Max Per-File Size** (每个文件大小上限), shown when Chats / Shared Files / Skills is on: Don't back up files, 1, 2, 5, 10, 50, 100, 500 MB, Unlimited. **Default 100 MB.** It filters single files (chat attachments, offloads, workspace, shared, skill files), it does not split the package. A file over the limit is listed in the backup but its content is not included; the result shows "Excluded (too large)" and a restore reports "file(s) weren't in the backup (size limit)".
3. **Encrypt Backup** (加密备份), off by default. With it on, a **Passphrase** encrypts the whole package; a forgotten passphrase cannot be recovered.
4. **Backup Destinations** (存储目的地) — required: "Start Backup" stays disabled with "Add a storage destination to continue." until one exists. "Add Backup Destination…" offers:
   - **Add Server…**: SMB / Windows Share, WebDAV, SFTP, S3-Compatible Storage (MinIO, Cloudflare R2, …), FTP.
   - **Add Folder…**: a folder on this iPhone, in iCloud Drive, or a server connected in the Files app.
5. **Start Backup** / **Stop Backup**. A stopped or interrupted run resumes on the next backup ("Stopped — the next backup picks up from here."). The package is first written to Minis ▸ Backups (visible in the Files app), then copied to every enabled destination; when all copies are verified the local copy is deleted, otherwise it is kept.
- Device Name: used in the backup file name.
- **Backup History** (备份记录): runs of the past month. "Delete Record Only" or "Delete Record and Files" (also deletes the package on the destinations). A package can also be deleted while browsing a destination on the Restore tab ("Delete this backup file?").
- A file too big for a cloud drive's upload limit: back up to a local folder or another server, then move the file by hand.
- Server destinations use the network route "Backup" (config/network-tailscale.md); SMB always connects directly.

## Restoring (Restore tab)
Pick a package from a destination, "Choose from Files…", or "Browse Other Servers…". The screen shows the package (created, source device and app version, encrypted, excluded files), the categories to restore, the passphrase if encrypted, then **Start Restore**. Opening a `.minisbak` from Files, AirDrop or a share sheet opens this tab with the package loaded.
<!--@end-->
<!--@platform macos-->
## Where (Mac)
Settings → Storage → **Backup & Restore**: "Export Backup…" and "Restore from Backup…".
- Export asks "Include API keys and passwords" (on by default) and an optional passphrase (with one the file is encrypted), then where to save the file. Every category is included with no per-file size limit. There are no backup destinations or history on the Mac page.
- A `.minisbak` opened from Finder starts a restore.
<!--@end-->
<!--@platform android-->
## Where (Android)
Settings → Storage → **Backup & Restore**, tabs **Backup** / **Restore**.
- Include: Chats, Shared Files, Skills, Memory & Soul, Providers, MCP Servers, Environment Variables.
- Max Per-File Size: same choices as iOS; **default Unlimited**.
- Destinations (required): "Add Server…" (SMB / Windows Share, WebDAV, SFTP, S3-Compatible Storage, FTP) or "Add Local Folder…". Server passwords are kept on this device only, never in the backup file.
- Encrypt Backup is optional; API keys are included either way (below).
- Backup History: "Delete Record Only" / "Delete Record and Files".
<!--@end-->

## What is in a backup
- **Chats**: messages, compaction markers, chat folders, and every file in each chat's folder (attachments, offloads, workspace, browser screenshots), subject to the size limit.
- **Shared Files**: `/var/minis/shared`. **Skills**: skills and their files. **Memory & Soul**: GLOBAL.md, daily notes, SOUL.md (and its icon).
- **Providers**: providers, model entries with their parameters, model groups, thinking rules, the sub-agent roster, and **credentials** (API keys, OAuth tokens).
- **MCP Servers**: the server list. **Environment Variables**: names, notes, on/off, and values.
- **API keys are included even when the backup is not encrypted** (stored as base64, which is not protection). The screen warns: "This backup contains your API keys, OAuth tokens and environment variable values, and it is NOT encrypted — anyone with the file can read them." Advise encryption before sharing or uploading the file.

## What is NOT in a backup
- Mounted external folders (`/var/minis/mounts`) and their access grants, and backup destinations / server logins.
- The Linux system (rootfs: `apk`/`pip` installs, files outside /var/minis) and this manual (`/var/minis/docs`).
- App settings (appearance, toggles and other preferences), device identity<!--@platform ios,macos-->, iCloud sync state<!--@end-->, logs and caches.
- Voice Corrections are no longer written into new backups (old packages that have them still restore).

## How a restore merges
Restoring adds to the data already on the device; it never wipes the device first.
- **Providers, models, model groups**: matched by id, and the **backup wins**: same-id items take the backup's settings, every model entry comes back with its parameters, and a backup group with the same **name** as a local group merges into the local one (backup's content, local id). Local-only items stay. So restoring an older backup can overwrite newer settings here. (Older builds restored providers with empty model lists and empty or renamed groups; current builds do not.)
- Restoring a backup from another device creates its providers next to the ones already set up here (they have different ids), so the same vendor can appear twice: delete the extra one.
<!--@platform ios,macos-->
- **API keys**: take the backup's value. **OAuth logins**: replaced only when this device has none or its login needs renewing. Environment variable values and MCP OAuth already on the device are kept.
- **Chats**: per chat, the copy with the newer update time wins. A chat that is running (the agent is replying) is not touched; the result counts it as "Skipped, chat was running" (跳过：对话正在运行), not as up to date — stop it and restore again. Restoring the same package twice changes nothing.
- **Files** (chat files, shared, skill files) and **Memory & Soul** (GLOBAL.md, daily notes, SOUL.md): the backup's copy replaces a different local file only if the local file has not been changed since the backup was taken. A file edited here after that stays, and the result counts it as "Kept, newer on this device" (保留：本机较新). If the backup has no creation time, local files that differ are kept. Identical files count as up to date.
- **MCP Servers**: merged by server name: a server in the backup is added, or updated to the backup's definition when the same name exists here; servers that exist only on this device stay. **Environment Variables**: a variable that already exists here is left as it is; only new names are added.
- A package without credentials restores providers without keys ("This backup was created without API keys, …"): enter each key again.
<!--@end-->

## After restoring
- **Mounted folders**: re-select each folder in Settings → Mount External Folders ("Needs re-authorization" → "Re-select Folder"); until then shell commands report the mount as missing (concepts/mounts.md).
- Re-install Linux packages (`apk add …`) the work needs.
- Check providers once (a duplicate vendor, an expired OAuth login) and model groups.

## Cross-platform (iPhone ↔ Android / Windows / Mac)
- The package format is shared, so an iOS backup restores on Android and the other way round.
- A provider type the other app does not support comes back as an unusable "unsupported" provider.
- Mounts, settings and Linux packages never move (above); re-create them on the new device.
<!--@platform ios,macos-->
- The native Mac app does not receive iPhone API keys through iCloud; a backup with keys (or entering them again) is the way to move them.
<!--@end-->

## 常见问法
- Minis 怎么备份 / how do I back up Minis
- 备份在设置哪里 / where is backup in Settings
- 恢复到新手机会丢什么 / what is lost when restoring to a new phone
- 能备份到 WebDAV / 坚果云 / NAS / R2 吗
- max per-file size 是什么意思，是分片吗 / does Max Per-File Size split the backup
- 备份文件太大，网盘单文件 50MB 传不上去
- 不加密的备份里有 API key 吗 / does an unencrypted backup contain my keys
- 恢复后模型列表为空、分组没了 / models or groups missing after restore
- 恢复备份会不会覆盖本机的分组和思考设置
- 苹果版的备份能在安卓上还原吗 / can an iOS backup be restored on Android
- 恢复后 shell 说挂载掉了，对话文件看不到 / mounts missing after restore
- 删了 Minis 再装回来，对话和技能还在吗
- 怎么删除备份文件，删除备份记录会删文件吗
