# 本平台能力 / what this platform has
keywords: 平台, platform, 能力, capabilities, 这台设备, this device, 不可用, not available, 哪些功能, 支持吗, Android, PRoot, Shizuku
kind: concept
platform: android
source: src/android/app/src/main/java/com/openminis/app/MinisApp.kt, src/android/app/src/main/java/com/openminis/app/sandbox/RootfsManager.kt
see_also: cli/_map.md, faq/ish-limits.md

| | this device (Android) |
|---|---|
| Linux shell | PRoot, Alpine (faq/ish-limits.md) |
| system commands | `android-*`: calendar, contacts, photos, notifications, accessibility (android-a11y-cli), Shizuku (android-shizuku-cli), ... (cli/_map.md) |
| Minis commands | `minis-*` (cli/_map.md); minis-debug only in dev builds |
| ffmpeg | not bundled |
| network | Tailscale, routing, proxies, shell DNS (config/network-tailscale.md) |
| deep links | deeplinks/routes.md |
| launcher shortcuts | new chat, voice chat, camera chat (`minis://action/...`) |

- A command that is not in cli/_map.md does not exist here (`command not found`).
- Anything not in this table: run `<cmd> --help` / `minis-config topic-help <topic>` on the device.

## 常见问法
- 这台设备能用哪些命令 / which commands work on this device
- 这里支持 Tailscale 吗 / is Tailscale supported here
- 某个功能在这里能用吗 / does this feature work here
