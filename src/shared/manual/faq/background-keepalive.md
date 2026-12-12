# 后台保活、灵动岛与定位图标 / background keep-alive, Live Activity and the location arrow
keywords: 后台, 保活, 后台运行, 增强后台运行, Enhanced Background Execution, 后台被杀, 切后台, 锁屏, 30 秒, 挂起, suspend, 后台朗读, Background Speak, 静音音频, 位置追踪, Location Tracking, 定位, 定位图标, 定位箭头, 小箭头, location arrow, 定位权限, 麦克风图标, 录音图标, 橙色点, microphone indicator, 灵动岛, 实时活动, Live Activity, Dynamic Island, 两个灵动岛, 后台持续任务, continued processing, iOS 26, 任务通知, Task Notifications, 任务状态隐私模式, Task Status Privacy, 后台任务被中断, Background Task Interrupted, 已中断, Resume, 定时任务, keep alive
kind: faq
platform: ios,macos
source: src/ios/Agent/Background/BackgroundKeepAliveManager.swift, src/ios/Agent/Background/AgentLiveActivityManager.swift, src/ios/Views/Settings/EnhancedBackgroundSettingsView.swift, src/ios/Views/Settings/OffloadPermissionSettingsView.swift, src/ios/Agent/Chat/AIChatViewModel+BackgroundTask.swift, src/ios/Providers/Voice/AudioSessionCoordinator.swift, src/ios/Shared/Config/ConfigRegistry+Builtins.swift, src/macos/docs/PLATFORM_DIFFS.md
see_also: config/topics/background.md, recipes/shortcuts.md, cli/minis-scheduled.md, errors/app-errors.md

<!--@platform macos-->
On the Mac there is no keep-alive: macOS does not suspend Minis, so the Background page, Live Activity and the location keep-alive do not exist there. Scheduled tasks and sub agents run while the app is running.
<!--@end-->
<!--@platform ios-->
Settings → Permissions → Background (设置 → 权限 → 后台), deep link `minis://settings/background`. Field reference: config/topics/background.md.

## 怎么保活 / how it works
- Without keep-alive iOS gives about 30 s after Minis leaves the screen; the Status row then says Short-Lived (~30s) (短暂存活).
- Enhanced Background Execution (增强后台运行, off by default) is the master switch. Keep-alive runs only while a chat is busy (including a chat waiting on its own scheduled follow-up or on sub agents), and stops when the last task ends (the audio after a 60 s grace).
- The main mechanism is audio: a silent track plays in the background, mixed with other audio. It needs Background Speak (后台朗读); turning Enhanced Background on turns Background Speak on too. Enhanced on + Background Speak off = not effective, tasks still get interrupted.
- Location is the second leg: with location permission, 15 s after Minis goes to the background while a task runs, Minis starts a coarse background-location session. Its job is to keep the Live Activity refreshing (without it the Live Activity stops updating ~30 s after leaving the app). It is stopped as soon as no task runs or Minis returns to the foreground.
- Status row Keep-Alive (保活状态): Extended (Location + Audio) / Extended (Location) / Extended (Audio) / Short-Lived (~30s).
- Prefer Continued Background Processing (iOS 26+) (优先使用后台持续任务处理特性, off by default): for runs started in the foreground, iOS 26's continued-processing task keeps the Live Activity refreshing instead of location. iOS shows its own Minis task status on screen ("<name> is Processing…" / "1 session running, please don't stop"), so you may see it next to the Minis Live Activity. That task gets much less CPU than the audio keep-alive (about a fifth, per the code comments).

## 定位箭头 / why the location arrow appears
- It is the background-location session above: Enhanced Background on + location permission + a task running in the background.
- To avoid it: turn on Prefer Continued Background Processing (iOS 26+), or set iPhone Settings → Minis → Location to Never (the Live Activity then freezes in the background; audio keep-alive still works), or turn off Enhanced Background Execution. The Location Tracking (位置追踪) switch alone does not stop that session.
- An arrow left after Minis was killed: open Minis once. At launch and on every return to the foreground Minis ends any location session a previous run left behind. If the arrow stays after that, it is iOS state Minis cannot reach (not verified further).
- The keep-alive audio is playback only and never records. An orange microphone dot means voice input or a voice chat is recording.

## 灵动岛 / Live Activity
- Live Activity (实时活动, on by default) shows task progress on the Lock Screen and in the Dynamic Island. It does not keep Minis alive; it only shows status. Turning it off also removes the one on screen.
- It starts when a chat becomes busy with Enhanced Background on. Needs iOS 16.2+ (iPad: iPadOS 17+) and Live Activities allowed for Minis in iPhone Settings; the switch is hidden where unsupported.
- A card not updated for 2 minutes is marked stale by iOS. Stale cards from a killed run are ended at the next launch.
- Task Status Privacy (任务状态隐私模式): only task count and elapsed time, no titles or reply text. Shortcuts runs: recipes/shortcuts.md (Live Activity section).

## iOS 挂起时 / when iOS suspends Minis
- When the background time ends without keep-alive, Minis stops the running shell command, marks that tool as interrupted and pauses the agent loop. Coming back to Minis continues it. The banner "Background Task Interrupted / Enable enhanced background to keep tasks running" offers Enable.
- If iOS kills the app, the chat shows "Interrupted — tap Resume to continue" with a Resume (继续) button.
- Task Notifications (任务通知, on by default) post "✅ Task completed", "⏸ Task paused" or "❌ Task failed".
- Scheduled tasks (`minis-scheduled`) run only while Minis is running; a missed run runs once at the next launch (cli/minis-scheduled.md). For an exact time with Minis closed use a Shortcuts automation (recipes/shortcuts.md).
<!--@end-->

## 常见问法
- ios 后台是真感觉活不住 / 后台有时杀有时不杀
- 定位小箭头一直在 / 灵动岛一直有定位图标怎么关
- 开启后出现两个灵动岛是 bug 吗
- 灵动岛能不能关 / 实时活动保活吗
- 为什么有麦克风/录音图标
- 切后台任务就停了 / 锁屏后任务中断
- 后台被杀了定时任务还会跑吗
