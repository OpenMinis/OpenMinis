# App 提示与状态文案 / app banners and status messages
keywords: 提示, 横幅, banner, 报错, 后台任务被中断, Background Task Interrupted, 后台任务运行较慢, Background Task Ran Slowly, 启用增强后台以保持任务运行, 已中断, Interrupted — tap Resume to continue, 继续, Resume, 任务已暂停, Task paused, 任务失败, Task failed, 任务已完成, Task completed, 请勿关闭, please don't stop, is Processing, 导出失败, Export Failed, 短暂存活, Short-Lived
kind: error
platform: ios,macos
source: src/ios/Agent/Background/BackgroundKeepAliveManager.swift, src/ios/Views/Chat/ChatMessageViews.swift, src/ios/Agent/Chat/AIChatViewModel+BackgroundTask.swift, src/ios/Views/Settings/CrashDiagnosticsView.swift, src/ios/Views/Settings/EnhancedBackgroundSettingsView.swift
see_also: faq/background-keepalive.md, faq/crash-logs-bug-report.md

Verbatim (English / 简体中文; `<x>` = filled in). Search with `rg -F '<part>' /var/minis/docs/errors`.

| message | where | meaning / what to do |
|---|---|---|
<!--@platform ios-->
| `Background Task Interrupted` + `Enable enhanced background to keep tasks running` / 后台任务被中断 + 启用增强后台以保持任务运行 | orange banner, buttons Enable (启用) / Remind me later (稍后提醒) | iOS ended Minis' background time with no working keep-alive (shown after repeated interruptions, not every time); the run is paused and continues in the foreground. Enable opens the Background page with Enhanced Background Execution, Background Speak and Location Tracking highlighted (faq/background-keepalive.md). |
| `Background Task Ran Slowly` + `Turn on Enhanced Background for better background performance` / 后台任务运行较慢 + 开启增强后台，提升后台运行性能 | orange banner | The run stayed alive only on iOS 26's continued-processing task, which gets far less CPU than the audio keep-alive. Same fix. |
| `Short-Lived (~30s)` / 短暂存活（约 30 秒） | Settings → Permissions → Background → Status | No keep-alive leg is on: iOS suspends Minis about 30 s after it leaves the screen. |
| `%@ is Processing…`, `1 session running, please don't stop` / 正在处理中…, 当前共 1 个会话，请勿关闭 | iOS 26 system task status | A run is holding iOS 26's continued-processing task (Prefer Continued Background Processing is on). Normal; it ends with the run. |
<!--@end-->
| `Interrupted — tap Resume to continue` / 已中断 - 点击「继续」以恢复 | under the last reply | The run stopped before finishing (app killed or suspended). Tap Resume (继续). |
<!--@platform ios-->
| `✅ Task completed` / `⏸ Task paused` / `❌ Task failed` (✅ 任务已完成 / ⏸ 任务已暂停 / ❌ 任务失败) | notification (Task Notifications) | Paused = suspended in the background, open Minis to continue. Failed = open the chat for the error. |
<!--@end-->
| `Export Failed` / 导出失败 + system error text | Settings → Logs → Crash Diagnostics → Export Diagnostics | The zip could not be built; the system error says why. Retry, or open single entries and share their text. |

## 常见问法
- 弹出后台任务被中断是什么意思
- 提示已中断,点击继续以恢复
- 通知说任务已暂停
- 导出诊断失败
