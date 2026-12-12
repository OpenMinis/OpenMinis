# iCTRL 手机控制 / iCTRL phone control
keywords: iCTRL, ictrl, ictrl-phone-control, 手机控制, 控制手机, 操作手机, phone control, 自动化, automation, XCUITest, xctest, 8200, 端口, port, 127.0.0.1:8200, /skill, /schema, /remote, 配对, pair, pairing, 允许, Allow, 通知, notification, 401, 签名, 自签, sign, SideStore, iLoader, LocalDevVPN, StikDebug, DDI, Developer Disk Image, 开发者磁盘映像, 挂载, mount, 重启, reboot, 开发者模式, Developer Mode, 7 天, 7-day, 证书过期, 三个 App, 3 apps, 闪退, crash on launch, 打不开, 没有界面, no UI, 远程访问, Remote Access, 局域网, LAN, 本地网络, Local Network, pairingFile.plist, RemotePairing, LiveContainer
kind: recipe
platform: ios,macos
source: src/ios/Debug/DebugJSONRPC.swift, src/shared/manual/concepts/skills.md
see_also: concepts/skills.md, cli/minis-bonjour.md, recipes/ios-dev-in-minis.md

iCTRL (github.com/OpenMinis/iCtrl, a separate OpenMinis project, not part of Minis) is an XCUITest runner on the iPhone that serves a JSON-RPC 2.0 API on port 8200: tap, type, swipe, read the view tree, screenshot, launch apps. Minis drives it from the shell. Facts below come from the iCTRL README and the `ictrl-phone-control` SKILL.md; for how to drive the phone, read the skill, not this page.

## 怎么用 / driving it (model)
- The full operating manual is served by the runner itself, no pairing: `curl -s http://127.0.0.1:8200/skill` (method list: `/schema`). If the skill is installed, it is `/var/minis/skills/ictrl-phone-control/SKILL.md` (`ls /var/minis/skills`). It is not in the MinisSkills repository.
- Inside Minis use the static CLI from the device: `wget -qO ictrl http://127.0.0.1:8200/skill/clients/cli; wget -qO ictrl.sh http://127.0.0.1:8200/skill/clients/cli.sh; sh ictrl.sh pair`, then `sh ictrl.sh call device_info`. Run it through `sh ictrl.sh` (files arrive without the exec bit).
- Pairing: the phone shows a pairing notification; the user long-presses it → ✅ Allow (phone unlocked). The key is cached and expires only after 30 days unused; pair again only when a call returns 401.
- Not reachable (`/schema` gives no answer): the runner is not running, or it stopped (see below). Every request is encrypted; there is no plain HTTP path.
<!--@platform macos-->
- On the Mac, 127.0.0.1 is the Mac: the phone needs 🌐 Enable Remote Access, then `--host <phone-ip>:8200` (or `ICTRL_HOST`), same Wi-Fi.
<!--@end-->

## 安装前提 / what the user needs (from the iCTRL README)
1. Developer Mode on: Settings → Privacy & Security → Developer Mode, then restart.
2. Sign and install `iCTRLUITests-Runner.ipa` (from the iCtrl GitHub releases). Free Apple ID: the latest SideStore (installed with iLoader from a computer, LocalDevVPN connected), My Apps → + → the runner IPA, then trust the certificate in Settings → General → VPN & Device Management. Paid account: the repo's `Scripts/sign-ipa.sh` on a Mac, or Xcode. The IPA contains a nested `.xctest` that most signers (and older SideStore builds using ldid) leave unsigned → it installs, then crashes at launch.
3. Mount the Developer Disk Image (DDI): XCUITest needs it, and a reboot unmounts it - remount after every restart. Options: Xcode on a Mac (connect once), StikDebug, or the iCTRL app (`iCTRL.ipa`: Settings → Runtime requirements → Mount without a Mac…). On-device mounting needs LocalDevVPN, Wi-Fi, internet on the first mount, and a RemotePairing file (StikDebug's `pairingFile.plist`, iLoader, or idevice_pair "Remote pairing"); a lockdown pairing file (SideStore's `ALTPairingFile.mobiledevicepairing`) is refused. If the file picker cannot reach the file, share the file to iCTRL from the app that has it.
4. First launch of the runner: answer the passcode prompt, allow Notifications (the runner has no screen; its notifications are its controls) and Local Network.
- Free account limits: certificates last 7 days (refresh in SideStore, or the runner stops launching); at most 3 sideloaded apps per device, SideStore counts as one, so beside the runner there is room for either the iCTRL app or StikDebug.

## 排障 / troubleshooting
- Runner opens and closes at once / 闪退: DDI not mounted (usually after a reboot), `.xctest` not signed (re-sign with latest SideStore / sign-ipa.sh / Xcode), or the free certificate expired (refresh in SideStore).
- Tapping the runner shows nothing: expected - it has no UI; look for the "🟢 iCTRL Server Ready" notification.
- Another device cannot connect: Remote Access is off by default (127.0.0.1 only); turn on 🌐 Enable Remote Access in the notification; check Local Network permission and that the phone is on Wi-Fi.
- LiveContainer and similar: the iCTRL docs describe no such route. The runner is an XCUITest runner, not an ordinary app; install it as in step 2.
- `GET /remote` is a browser control page served by the runner.
- Huge "System Data" after an older runner: old runners kept screen recordings; the repo's `Scripts/clean-xctest-attachments.sh` (USB, Mac) lists and deletes them.
- Risk: whoever holds a paired key controls the phone. Approve only pairing requests the user started; stop the server when done (notification → 🛑 Stop Server).

## 常见问法
- 用群文件里那个 iCTRL IPA 自签居然失败
- iCTRL 打开就闪退 / 闪退无反应
- iCTRL 隔几天打开闪退,是不是 7 天限制
- 重启手机后 iCTRL 用不了了
- 装了 iCTRL 之后怎么让 Minis 控制手机 / 端口是多少
- 配对文件选不中 / 导入不了
- xctest 没有界面
- 能不能放进 LiveContainer 里用
