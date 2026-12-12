# 闪退、日志与报 bug / crashes, logs and bug reports
keywords: 闪退, 崩溃, crash, 卡死, 被杀, 内存, jetsam, ips, 崩溃日志, 崩溃报告, Crash Reports, 崩溃诊断, Crash Diagnostics, Export Diagnostics, 导出诊断, MetricKit, 分析数据, Analytics Data, 日志, logs, 启用日志, Enable Logging, 详细, Verbose, 导出日志, 分享日志, 报 bug, 反馈, Feedback, 报告问题, Report a Bug, GitHub issue, Telegram, 邮件, 版本号, version, build, 构建于, TestFlight, App Store, 回退版本, 旧版本, downgrade, minis-debug logs
kind: faq
platform: ios,macos
source: src/ios/Views/Settings/LogManagementView.swift, src/ios/Views/Settings/CrashDiagnosticsView.swift, src/ios/Diagnostics/CrashDiagnostics.swift, src/ios/Diagnostics/CrashReporter.swift, src/ios/Shared/LoggingManager.swift, src/ios/Views/Settings/AboutView.swift, src/ios/Views/Settings/SettingsSheet.swift, src/macos/Settings/Pages/MacFeedbackPage.swift, src/macos/System/SystemRules.swift
see_also: config/topics/logs.md, cli/minis-debug.md, cli/minis-sessions-cli.md, errors/app-errors.md

## App 内日志 / in-app logs
- Settings → Logs → Logs (设置 → 日志 → 日志), deep link `minis://settings/logs`. Tabs: Logs / Config Changes (设置更改, `?tab=config-audit`).
- Enable Logging (启用日志) is OFF by default. While off, no daily log file is written, so turn it on and reproduce the problem before sharing. Config path: `logs.enabled`.
- Detail Level (日志详细程度): Info (default) or Verbose (详细). Verbose adds high-frequency traces and grows very fast; switch back to Info afterwards.
- Files: `minis-YYYY-MM-DD.log` (one per day, capped at 500 MB, then the older half is dropped). Files older than 15 days are deleted at launch.
- Crash Reports (崩溃报告): `crash-*.log` files written by Minis itself even when logging is off (newest 20 kept). The section appears only when there are some.
- Share: the share button at the top right shares all log files, as redacted copies made the same way as Export Diagnostics: API keys (sk-…), Bearer tokens, Authorization values, URL query parameters and e-mail addresses are replaced, and request bodies are cut to their size. Chat text, file paths and tool output are still in them. A single file opened from its own page is shared the same way.
- The model can read the log itself: `minis-debug logs --minutes 10 --grep <word>` (works in Release builds; cli/minis-debug.md).

## 崩溃诊断 / Crash Diagnostics
- Settings → Logs → Crash Diagnostics (崩溃诊断). Lists Earlier Runs (之前的运行, breadcrumbs), Crash Contexts (崩溃上下文), MetricKit Reports, This Run (本次运行).
- Export Diagnostics (导出诊断) makes one zip: breadcrumbs, crash contexts, MetricKit reports and the last 2 MB of the newest log. Keys, tokens, URL parameters, e-mail addresses and request bodies are removed first. This is the safest thing to send after a crash.
- MetricKit reports are delivered by iOS, often only on a later launch (Apple behaviour, not verified in Minis code).

<!--@platform ios-->
## iOS 系统崩溃报告 / iOS system crash reports (.ips)
This is an iOS location, not part of Minis: iPhone Settings → Privacy & Security → Analytics & Improvements → Analytics Data (设置 → 隐私与安全性 → 分析与改进 → 分析数据), search "Minis", open the newest entry, share it. Memory kills are listed as `JetsamEvent-…` and do not carry the Minis name. Requires "Share iPhone Analytics" to be on (Apple behaviour, not verified in Minis code).
<!--@end-->
<!--@platform macos-->
## macOS 系统崩溃报告 / macOS crash reports
Apple's Console app → Crash Reports, or `~/Library/Logs/DiagnosticReports/` (Apple behaviour, not verified in Minis code).
<!--@end-->

## 版本号 / which build is running
Settings → About Minis (关于 Minis, in the About section) shows `Version <x> (<build>)`, `Built <date>` (selectable), `Channel: …` (渠道: TestFlight / App Store / Direct install for Xcode, ad-hoc or Developer ID installs / Debug build) and an environment line (e.g. `device · phone · OS 26.1 · built:ios`). Copy all of them.

## 怎么报 bug / how to report
- Settings → Feedback (反馈问题; on iOS in the About section, on macOS its own page). Choices: Report a Bug (GitHub) opens a new issue at github.com/OpenMinis/OpenMinis with version, OS and device pre-filled; Feedback (Telegram) opens a Telegram invite link; Feedback (Email) writes to dev@openminis.app with version, OS and device pre-filled. About Minis also links Report an Issue (报告问题, the GitHub issue list).
- Include: version + build + Built date, the Channel line from About, iOS version and device, provider type and model, exact steps, the exact error text, a screenshot, the Crash Diagnostics zip (after a crash) and the log (redact it first).
- A chat with its tool calls can be exported by the model: `minis-sessions-cli messages --id <session_id> --tools --full` (cli/minis-sessions-cli.md).
- Do not post logs in a public group or issue: even the shared copies still contain chat text and paths.

<!--@platform ios-->
## 回退旧版本 / going back to an older build
Not a Minis feature. TestFlight users: open the TestFlight app → Minis → Previous Builds, install an older build (Apple behaviour, not verified in Minis code; older builds expire). The App Store cannot install an older version. Back up first (Settings → Backup & Restore): an older build may not read data written by a newer one.
<!--@end-->

## 常见问法
- 一直闪退,跑一半就开始闪退,重进后点继续又闪退
- 闪退了该给开发者提供什么 / 日志怎么发给开发者
- 你开了日志吗,发给我 / 日志在哪里打开
- 崩溃日志在哪看 / 怎么找 ips
- App Store 版还是 TestFlight 版 / 怎么看版本号
- 更新后一直报错,怎么回退上一个 TestFlight 版本
- 后台被杀 / 内存被杀怎么排查
