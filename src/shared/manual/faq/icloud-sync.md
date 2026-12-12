# iCloud 同步 / iCloud sync
keywords: iCloud, iCloud 同步, iCloud Sync, 同步, sync, 多设备, 多端, 跨设备, 另一台设备, iPad, Mac, 不同步, 同步慢, 同步不过来, 限流, throttled, Throttled, 强制同步, Force iCloud Sync, 强制 iCloud 同步, 设备列表, Other Devices, iOS 16, iOS 17, 不支持, 两台设备同时聊, 冲突, shared 不同步, 单文件 1MB, Max Per-File Size, API key 同步, 钥匙串, iCloud Keychain, 迁移历史, Migrate History to iCloud, 安卓同步
kind: faq
platform: ios,macos
source: src/ios/Views/Settings/SettingsSheet.swift, src/ios/Views/Sync/CloudSyncSettingsV2View.swift, src/ios/Views/Sync/SyncMigrationDetailView.swift, src/ios/Agent/Sync/V2/UploadPolicy.swift, src/ios/Agent/Sync/V2/SyncedTypes.swift, src/ios/Agent/Sync/V2/ICloudSharedZoneTransport.swift, src/ios/Agent/Sync/V2/SyncCore.swift, src/ios/Agent/Sync/V2/SyncV2Bootstrap.swift, src/ios/Agent/Sync/V2/ForceSyncHelper.swift, src/ios/Views/Providers/ProviderInstancesView.swift, src/ios/Providers/ProviderConfigStore.swift, src/macos/Settings/SettingsPage.swift, src/macos/docs/SANDBOX_AUDIT.md
see_also: faq/backup-restore.md, concepts/directories.md, errors/backup-errors.md

iCloud Sync keeps chats and configuration in step between the user's own Apple devices signed in to the same iCloud account. It runs over the user's private CloudKit database; there is no Minis server. It is not a backup (deletions sync too) — use faq/backup-restore.md for a copy.

## Where and requirements
- Settings → Storage → **iCloud Sync** (iCloud 同步) → "Enable iCloud Sync". "Toggle takes effect on next app launch." — restart Minis after switching it.
- **Needs iOS 17 or later.** The sync engine (CloudKit CKSyncEngine) is iOS 17+, and on iOS 16 the iCloud Sync entry is not shown at all. On iOS 16 move data with Backup & Restore.
- Every device must turn it on. "Other Devices" lists devices on the same iCloud account with sync enabled and when each last pushed; "No other devices found yet." means none has pushed yet.
- Android and Windows have no iCloud sync; between platforms use Backup & Restore.

## What syncs
Per device, under "Upload (This Device)", each category can be switched off (it stops new uploads from this device only):
- **Chat Sessions** (聊天会话): chats, messages, compaction markers, chat folders.
- **Session Files** (会话文件): files in each chat's folder, up to **Max Per-File Size** (256 KB, 1, 4, 16, 64 MB; **default 1 MB**). Bigger files stay on the device that has them.
- **Skills**, **Providers** (providers, models, model groups, thinking rules, sub-agent roster), **Environments** (环境变量), **Memory Files** (GLOBAL.md, daily notes).
- SOUL.md and the MCP server list also sync; they have no switch of their own.
- **API keys** and other secrets are not in these records: they sync through **iCloud Keychain** (the user's iCloud Keychain must be on). The native Mac app is a separate app and does not receive iPhone/iPad keys this way: enter them on the Mac or bring them with a backup.

Not synced: `/var/minis/shared` (concepts/directories.md), mounted folders, the Linux system (apk/pip installs), app settings, logs.
- "Local chats and files created before this build are not pushed to iCloud automatically": Settings → iCloud Sync → Status → "Migrate History to iCloud" backfills them, once per device.

## Why it is slow
- Every message is its own iCloud record, so a long chat is hundreds of records, and iCloud limits how many requests an app may make. When iCloud says "retry later", Minis waits as long as iCloud asks.
- Minis also paces itself: uploads go fastest while the iCloud Sync screen is open, about 3× slower in the foreground elsewhere, 4× slower in the background, and half again on cellular. Besides iCloud's own change notices, each device re-checks for changes every 2 minutes while sync runs.
- Settings → iCloud Sync → **Status** shows Engine ("Running", or "Throttled · 30s" in orange while iCloud is limiting), "Pending push" (waiting to upload), "Last send", "Last fetch".
- One device got chats but no providers or skills: wait, or tap **Force iCloud Sync** (强制 iCloud 同步) in the menu of the Providers, Model Groups, Skills, Memory or Soul screen, or on a chat's menu (sidebar long-press or the chat's top bar). It re-uploads that data and re-reads it from iCloud.
- Still stuck: check that both devices appear under "Other Devices", then send the developer the app logs (Settings → Logs).

## Same chat on two devices
Do not keep talking in the same chat on two devices at the same time. Each device numbers the messages it adds; two devices adding turns to one chat in parallel give messages whose order clashes, so the merged chat can show turns mixed or out of order. Finish on one device, let it sync, then continue on the other. To move a chat on purpose, Hand Off it.

## 常见问法
- iCloud 同步怎么开 / how do I turn on iCloud sync
- Mac 开了 iCloud 同步，iPhone 上看不到 / sync from Mac does not reach iPhone
- 另一台设备只同步了聊天记录，服务商和技能没过去
- iCloud 同步很慢 / sync is slow
- iOS 16 能用 iCloud 同步吗 / is iCloud sync available on iOS 16
- 两台设备能同时聊同一个会话吗
- shared 目录会同步吗 / does shared sync
- API key 会同步到 Mac 吗 / do API keys sync to the Mac
- 安卓和 iPhone 能同步吗 / sync between Android and iPhone
- 卸载重装后数据还在吗
