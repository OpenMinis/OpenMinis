# 备份与恢复 / backup and restore
keywords: 备份, 恢复, 还原, 迁移, 换机, 新手机, 导出, 导入, backup, restore, migrate, export, import, .minisbak, minisbak, 备份与恢复, Backup & Restore, 备份目的地, Backup Destinations, WebDAV, SMB, SFTP, S3, R2, FTP, NAS, 坚果云, 网盘, 单文件大小, Max Per-File Size, 每个文件大小上限, 文件太大, 加密, 密码短语, passphrase, Encrypt Backup, API key, 密钥, 恢复后模型为空, 分组丢失, 分组, model groups, 合并, merge, 覆盖, 跨平台, iOS 到安卓, Android, Windows, Mac, 重新授权, 挂载掉了, 备份记录, Backup History, 删除备份, 停止备份
kind: faq
platform: android
source: src/macos/Backup/MacBackup.swift, src/macos/Backup/MacBackupPage.swift, src/android/app/src/main/java/com/openminis/app/ui/settings/backup/BackupViewModel.kt, src/android/app/src/main/java/com/openminis/app/backup/BackupFormat.kt, src/android/app/src/main/java/com/openminis/app/backup/BackupProviderMerge.kt, src/android/app/src/main/java/com/openminis/app/backup/remote/RcloneBackendCatalog.kt, src/android/app/src/main/res/values/strings.xml
see_also: concepts/directories.md, concepts/mounts.md, config/network-tailscale.md

A backup is one `.minisbak` file (a ZIP package). The same format is read by Minis on iPhone/iPad, Mac, Android and Windows. It is a manual snapshot, not live sync. There is no `minis://` route to this screen and no shell command for it: the user does it in Settings.

## Where (Android)
Settings → Storage → **Backup & Restore**, tabs **Backup** / **Restore**.
- Include: Chats, Shared Files, Skills, Memory & Soul, Providers, MCP Servers, Environment Variables.
- Max Per-File Size: same choices as iOS; **default Unlimited**.
- Destinations (required): "Add Server…" (SMB / Windows Share, WebDAV, SFTP, S3-Compatible Storage, FTP) or "Add Local Folder…". Server passwords are kept on this device only, never in the backup file.
- Encrypt Backup is optional; API keys are included either way (below).
- Backup History: "Delete Record Only" / "Delete Record and Files".

## What is in a backup
- **Chats**: messages, compaction markers, chat folders, and every file in each chat's folder (attachments, offloads, workspace, browser screenshots), subject to the size limit.
- **Shared Files**: `/var/minis/shared`. **Skills**: skills and their files. **Memory & Soul**: GLOBAL.md, daily notes, SOUL.md (and its icon).
- **Providers**: providers, model entries with their parameters, model groups, thinking rules, the sub-agent roster, and **credentials** (API keys, OAuth tokens).
- **MCP Servers**: the server list. **Environment Variables**: names, notes, on/off, and values.
- **API keys are included even when the backup is not encrypted** (stored as base64, which is not protection). The screen warns: "This backup contains your API keys, OAuth tokens and environment variable values, and it is NOT encrypted — anyone with the file can read them." Advise encryption before sharing or uploading the file.

## What is NOT in a backup
- Mounted external folders (`/var/minis/mounts`) and their access grants, and backup destinations / server logins.
- The Linux system (rootfs: `apk`/`pip` installs, files outside /var/minis) and this manual (`/var/minis/docs`).
- App settings (appearance, toggles and other preferences), device identity, logs and caches.
- Voice Corrections are no longer written into new backups (old packages that have them still restore).

## How a restore merges
Restoring adds to the data already on the device; it never wipes the device first.
- **Providers, models, model groups**: matched by id, and the **backup wins**: same-id items take the backup's settings, every model entry comes back with its parameters, and a backup group with the same **name** as a local group merges into the local one (backup's content, local id). Local-only items stay. So restoring an older backup can overwrite newer settings here. (Older builds restored providers with empty model lists and empty or renamed groups; current builds do not.)
- Restoring a backup from another device creates its providers next to the ones already set up here (they have different ids), so the same vendor can appear twice: delete the extra one.

## After restoring
- **Mounted folders**: re-select each folder in Settings → Mount External Folders ("Needs re-authorization" → "Re-select Folder"); until then shell commands report the mount as missing (concepts/mounts.md).
- Re-install Linux packages (`apk add …`) the work needs.
- Check providers once (a duplicate vendor, an expired OAuth login) and model groups.

## Cross-platform (iPhone ↔ Android / Windows / Mac)
- The package format is shared, so an iOS backup restores on Android and the other way round.
- A provider type the other app does not support comes back as an unusable "unsupported" provider.
- Mounts, settings and Linux packages never move (above); re-create them on the new device.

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
