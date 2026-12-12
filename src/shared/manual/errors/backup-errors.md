# 备份、恢复与同步报错 / backup, restore and sync errors
keywords: 备份失败, 恢复失败, 备份报错, 恢复报错, backup failed, restore failed, Incorrect passphrase, 密码错误, 密码短语错误, Integrity check failed, 完整性, Not enough free space, 空间不足, Please update the app, 版本太旧, Not a ZIP archive, truncated, 损坏, 上传失败, Upload verification failed, rclone, WebDAV 报错, already in progress, size limit, weren't in the backup, iCloud 同步失败, Throttled, Last attempt failed, Migration, 迁移暂停
kind: error
platform: ios,macos
source: src/ios/Agent/Backup/BackupImporter.swift, src/ios/Agent/Backup/BackupCrypto.swift, src/ios/Agent/Backup/BackupFormat.swift, src/ios/Agent/Backup/BackupPackageReader.swift, src/ios/Agent/Backup/BackupZipExtractor.swift, src/ios/Agent/Backup/BackupZipWriter.swift, src/ios/Agent/Backup/BackupActivityLock.swift, src/ios/Agent/Backup/BackupDelivery.swift, src/ios/Agent/Backup/BackupDestinations.swift, src/ios/Agent/Backup/Remote/RcloneRemoteStore.swift, src/ios/Agent/Backup/Remote/RcloneBridge.swift, src/ios/Agent/Backup/Remote/RcloneChunkedUpload.swift, src/ios/Views/Settings/BackupRestoreView.swift, src/ios/Views/Settings/BackupSettingsView.swift, src/ios/Views/Sync/SyncMigrationDetailView.swift
see_also: faq/backup-restore.md, faq/icloud-sync.md

Verbatim (`<x>` = filled in). Shown in Settings → Backup & Restore or Settings → iCloud Sync → Status.

## Opening / restoring a package
| message | meaning / fix |
|---|---|
| `Incorrect passphrase.` | Wrong passphrase for an encrypted backup. A lost passphrase cannot be recovered. |
| `This backup is encrypted. Enter its passphrase to restore.` | Type the passphrase, then Start Restore. |
| `This backup was written in format <f>; this app supports <s>. Please update the app.` | Made by a newer Minis: update the app on this device. |
| `This backup uses an unsupported key-derivation algorithm (<alg>). Please update the app.` / `This backup uses an unsupported encryption scheme (<s>). Please update the app.` | Same: update the app. |
| `Integrity check failed for <n> file(s): <paths>` | The file was damaged or cut short in transfer (common with an incomplete download / upload). Copy it again from the destination. |
| `Package is truncated` / `Archive is truncated` / `Not a ZIP archive` / `Not a ZIP archive (no end-of-central-directory record)` | Incomplete or not a backup file. Re-download; check the file size matches the original. |
| `Package has no manifest.json` / `Cannot read backup package: <reason>` / `Cannot read backup package: manifest.json is not valid: <reason>` | Not a Minis backup, or damaged. |
| `Cannot read backup package: This package contains encrypted content but its manifest declares none — it may have been modified.` | The package was altered; use another copy. |
| `Encrypted content is damaged or was tampered with: <path>` / `The backup's manifest failed authentication — it may have been modified.` | Damaged or altered encrypted package; use another copy. |
| `Not enough free space: needs ~<n>MB, <m>MB available` | Free storage (needs about 1.2× the package's content), or restore fewer categories. |
| `Refusing unsafe entry path: <path>` | The package holds a path outside its folder; it is refused. |
| `Couldn't read that file: <reason>` | The picked file could not be opened (e.g. still downloading from iCloud Drive). |
| `A backup is already in progress. Wait for it to finish and try again.` / `A restore is already in progress. Wait for it to finish and try again.` | Only one run at a time. |

## Restore report lines (warnings, the restore itself worked)
- `<category>: <n> file(s) weren't in the backup (size limit)` — excluded by Max Per-File Size when the backup was made.
- `<category>: <n> file(s) weren't in the backup (not downloaded from iCloud on the source device)` — the file was only in iCloud on the old device.
- `<category>: <n> file(s) were listed in the backup but missing from it` — that backup is incomplete for those files.
- `<category>: <n> file(s) weren't restored (unsafe path: <why>)`.
- `The provider settings in this backup could not be read, so no providers were restored.` — send the logs to the developer.
- `This backup was created without API keys, so restored providers have no credentials — enter each API key or sign in again before use.`

## Making a backup / destinations
| message | meaning / fix |
|---|---|
| `Add a storage destination to continue.` | Add a server or folder under Backup Destinations. |
| `Set a passphrase to encrypt this backup.` / `Passphrases don't match.` | Encryption is on: fill both fields alike, or turn encryption off. |
| `Backup staging failed: <m>` / `Backup write failed: <m>` / `Backup archive failed: <e>` / `Couldn't create the package at <p>` / `Compression failed while writing the package` | Usually no free space; free some and run again (the run resumes). |
| `Backup cancelled` / `Stopped — the next backup picks up from here.` | Stopped by the user; Start Backup resumes. |
| `“<name>” isn't writable right now. It may need to be reconnected in the Files app.` / `This folder isn't available right now.` | Folder destination offline or access lost: open it once in the Files app, or pick it again. |
| `Copy verification failed: the folder has <n> bytes but the backup is <m> bytes.` | Copy to the folder was incomplete; the local copy is kept. Retry. |
| `Upload verification failed: the server has <n> bytes but the backup is <m> bytes.` | Server upload incomplete (quota, size limit, network). Check free space on the server. |
| `Couldn't read the backup file.` / `Upload cancelled.` | Upload could not start / was stopped. |
| `rclone RPC failed (status <n>)` or the server's own message | Server login, address or path wrong, or the server is unreachable; check the destination's details. |
| `A destination named “<n>” already exists.` / `Choose a name using letters, numbers, - or _.` | Pick another destination name. |

## iCloud Sync (Status page)
- `Throttled · <n>s` / `Throttled · <n>m` — iCloud asked Minis to wait; nothing to fix, it continues by itself.
- `Last attempt failed` + the error text — history migration failed; retry later, send logs if it repeats.
- `iCloud could not count the conversations already uploaded, so the old iCloud data was not deleted. Retrying will not help until this error is fixed.`
- `Paused — no progress for 30 minutes. Minis continues automatically when you come back to the app.`
- `Paused — iCloud is temporarily unavailable, so Minis could not confirm your conversations were uploaded. The old iCloud data is kept. Minis tries again when you come back to the app.`

## 常见问法
- 恢复备份提示密码错误 / restore says Incorrect passphrase
- 恢复提示 Integrity check failed
- 恢复提示要更新 App / restore says Please update the app
- 备份上传到 WebDAV 失败 / upload verification failed
- 恢复后提示有文件不在备份里
- iCloud 同步显示 Throttled
