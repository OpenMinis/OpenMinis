# minis-config 报错与退出码 / minis-config errors and exit codes
keywords: minis-config, 报错, exit code, 退出码, 124, 125, 126, permission_denied, feature_unavailable, 确认超时, confirmation timed out, user rejected, user_message, Change cancelled, unknown option, Unknown modality, Unknown image endpoint mode, not set, disabled environment variable
kind: error
platform: ios,macos,android,windows
source: src/ios/NativeOffloads/ConfigOffload.m, src/ios/NativeOffloads/ConfigOffloadBridge.swift, src/ios/Shared/Config/Confirm/ConfigConfirmationGate.swift, src/android/app/src/main/java/com/openminis/app/config/ConfigBridge.kt, src/windows/crates/minis-agent/src/offload/config_host.rs, src/ios/Shared/Config/Collections/ProvidersCollection.swift, src/ios/Shared/Config/Collections/ModelsCollection.swift
see_also: cli/minis-config.md, config/envvars.md

## Exit codes
| code | meaning | do |
|---|---|---|
| 0 | success | relay `user_message` to the user |
| 1 | invalid args / validation failed | fix the call; read the error |
| 124 | confirmation timed out (120 s) | tell the user; retry only if they want |
| 125 | user rejected | do not retry |
| 126 | permission denied (master switch off, or hidden field) | do not retry; point to Settings |

## Errors and messages (verbatim)
| text | meaning |
|---|---|
| `"error": "permission_denied"` + `I tried to change a setting but minis-config is currently disabled. You can enable it at [Settings → Permissions](minis://settings/permissions), then ask me again. Or change the setting yourself directly through the relevant Settings screen.` | minis-config switched off by the user. |
| `"error": "feature_unavailable"` + `The setting '<path>' isn't available on this device: <reason>` | Field not on this device / OS. Not fixable by retrying. |
| `I waited but you didn't confirm the change. Tap me again if you want me to retry.` | exit 124 |
| `Change cancelled.` | exit 125 |
<!--@platform ios,macos,windows-->
| `That change isn't allowed: <reason>. No settings were updated.` | every item refused |
| `I confirmed the change, but applying it failed. No settings were updated.` | apply error |
| `Some settings were updated, but at least one confirmed change failed to apply.` | partial |
<!--@end-->
| `Settings updated. Review or revert at [Logs → Config Changes](minis://settings/logs?tab=config-audit).` | success |
<!--@platform ios,macos,windows-->
| `Settings updated, with a warning: <warnings> Review or revert at [Logs → Config Changes](minis://settings/logs?tab=config-audit).` | success with warning (e.g. disabled env var) |
| `Environment variable "<NAME>" is not set — create it in Settings → Environment Variables first` | `$$NAME` missing or empty |
| `$$<NAME> refers to a disabled environment variable, so it resolved to an empty value. Enable it in Settings → Environment Variables and set this again to use it.` | warning, value became "" |
<!--@end-->
| `Unknown modality '<n>'. Allowed: ...` | bad modalitiesOverride entry |
<!--@platform ios,macos,windows-->
| `Unknown image endpoint mode` | imageEndpointMode not auto / images_generations / chat_completions |
<!--@end-->
<!--@platform ios,macos,android-->
| `unknown option: <opt>` … | see cli/_gotchas.md |
<!--@end-->

Hints: values with quotes / `$` / newlines → `set <path> --file /tmp/v.json`. Several writes → `set-batch` (one confirmation). Undo → `audit-list`, `audit-revert <id>`. Entry ids with `.` or `/` need no escaping.

## 常见问法
- minis-config 返回 126 / minis-config exit 126
- 改设置一直超时 / setting change times out
- permission_denied 怎么办
