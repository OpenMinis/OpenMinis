# 本平台能力 / what this platform has
keywords: 平台, platform, 能力, capabilities, 这台设备, this device, 不可用, not available, 哪些功能, 支持吗, <!--@platform ios-->iOS, iPadOS, iPhone, iPad, iSH<!--@end--><!--@platform macos-->macOS, Mac, iSH<!--@end--><!--@platform android-->Android, PRoot, Shizuku<!--@end--><!--@platform windows-->Windows, PC, iSH, WSL, PowerShell<!--@end-->
kind: concept
platform: ios,macos,android,windows
source: src/ios/Shared/Platform/PlatformCapabilities.swift, src/ios/iSH/ISHKernel.m, src/android/app/src/main/java/com/openminis/app/MinisApp.kt, src/android/app/src/main/java/com/openminis/app/sandbox/RootfsManager.kt, src/windows/crates/minis-shell/src/ish, src/windows/crates/minis-platform-win/src
see_also: cli/_map.md, faq/ish-limits.md

<!--@platform ios-->
| | this device (iOS / iPadOS) |
|---|---|
| Linux shell | iSH (emulated Linux), Alpine aarch64 (faq/ish-limits.md) |
| system commands | `apple-*`: calendar, reminders, photos, health, home, NFC, location, ... (cli/_map.md) |
| Minis commands | `minis-*` (cli/_map.md) |
| ffmpeg | yes |
| network | Tailscale, routing, proxies, shell DNS (config/network-tailscale.md) |
| deep links | deeplinks/routes.md |
| Shortcuts | "Save Environment Variable to Minis" action (config/envvars.md) |

- apple-alarm needs iOS 26 (AlarmKit). The iPad app running on a Mac ("Designed for iPad") counts as iOS.
<!--@end-->
<!--@platform macos-->
| | this device (native macOS app) |
|---|---|
| Linux shell | iSH (emulated Linux), Alpine aarch64 (faq/ish-limits.md) |
| system commands | the `apple-*` commands in cli/_map.md; an `apple-*` command with no page here answers every call (incl. --help) with a `not_available` JSON |
| Minis commands | `minis-*` (cli/_map.md) |
| ffmpeg | yes |
| network | Tailscale, routing, proxies, shell DNS: the iOS code; not verified on the Mac (config/network-tailscale.md) |
| deep links | deeplinks/routes.md |
| window | closing the window (⌘W) keeps Minis running - chats, scheduled tasks and backups carry on; reopen it from the Dock or the menu bar icon. ⌘Q quits (it asks first while a task runs) |
| Return key | Return sends, Shift-Return adds a line; with Settings › Appearance › Return Key set to new line, Return adds a line and ⌘Return sends |
| floating windows | `minis-open --float` and "Floating Window" in a link or image right-click menu open a floating panel (web page or image) that belongs to the chat: hidden while another chat is in front, closed with the chat, at most 3 per chat. No video / audio and no picture-in-picture |
<!--@end-->
<!--@platform android-->
| | this device (Android) |
|---|---|
| Linux shell | PRoot, Alpine (faq/ish-limits.md) |
| system commands | `android-*`: calendar, contacts, photos, notifications, accessibility (android-a11y-cli), Shizuku (android-shizuku-cli), ... (cli/_map.md) |
| Minis commands | `minis-*` (cli/_map.md); minis-debug only in dev builds |
| ffmpeg | not bundled |
| network | Tailscale, routing, proxies, shell DNS (config/network-tailscale.md) |
| deep links | deeplinks/routes.md |
| launcher shortcuts | new chat, voice chat, camera chat (`minis://action/...`) |
<!--@end-->
<!--@platform windows-->
| | this device (Windows) |
|---|---|
| Linux shell | iSH (emulated Linux), Alpine; plus the user's own WSL distro through windows-wsl (faq/ish-limits.md) |
| system commands | `windows-*` (cli/_map.md), and `windows-powershell` (a custom command the user can switch off) |
| Minis commands | `minis-*` (cli/_map.md); minis-debug: `logs` only |
| ffmpeg | yes, with ffprobe |
| network | shell DNS only (`network.dnsMode`); no Tailscale, routing or proxies (config/network-tailscale.md) |
| deep links | deeplinks/routes.md |
| other entry points | `minis.exe --send`, taskbar jump-list tasks |
<!--@end-->

- A command that is not in cli/_map.md does not exist here (`command not found`).
- Anything not in this table: run `<cmd> --help` / `minis-config topic-help <topic>` on the device.

## 常见问法
- 这台设备能用哪些命令 / which commands work on this device
- 这里支持 Tailscale 吗 / is Tailscale supported here
- 某个功能在这里能用吗 / does this feature work here
