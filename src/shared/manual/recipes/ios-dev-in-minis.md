# 在 Minis 里编译、签名、安装 iOS App / build, sign and install iOS apps in Minis
keywords: ios-dev, iOS 开发, 编译 iOS, 打包 IPA, IPA, 签名, 自签, 重签, re-sign, sign, 证书, certificate, p12, 描述文件, provisioning profile, 免费 Apple ID, free Apple ID, 付费开发者, paid account, 7 天, 7-day, 续签, 安装到手机, install IPA, sideload, 侧载, clang, ObjC, Swift, SDK, iOS 27, Surge, LocalDevVPN, loopback, 回环, 配对文件, pairing file, RemotePairing, pair_host, minis-bonjour, -80045, -21669, -22421, 409, 风控, 3 个 App, ish-pkgs, apk 源, apk repository, ipatool, App Store 下载, 下载 IPA, idevice-tools
kind: recipe
platform: ios,macos
source: src/ios/Agent/Session/SkillStore.swift, src/ios/Views/Skills/SkillsManagementView.swift, deps/ish/asbestos/guest-arm64/gen.c
see_also: concepts/skills.md, recipes/ictrl-phone-control.md, cli/minis-bonjour.md, faq/ish-limits.md

Building, signing and installing iOS apps from Minis is done with the official skill `ios-dev` (github.com/OpenMinis/MinisSkills, folder `ios-dev`; import it in Settings → Skills (`minis://settings/skills`) → "+" → "Minis Skills / Minis 技能", see concepts/skills.md). Once installed, read `/var/minis/skills/ios-dev/SKILL.md` and follow it; it ships `scripts/doctor.py` as the first self-check. Points from that SKILL.md the user usually asks about:

## ios-dev 能做什么 / scope (from the skill)
- On the phone, no Mac or Xcode: compile ObjC / C with clang + lld from a `project.yaml`, package an IPA, get a development certificate + profile, sign, install onto the user's own iPhone, read the app list back.
- Languages: ObjC and C only. No Swift, no Storyboard / Asset Catalog compiler.
- Target: iOS 17+ (RemotePairing); tested on iOS 27.0.1 / 27.1, below iOS 18 untested. Building for iOS 27 needs the 27.x SDK steps in the skill's `references/sdk27.md`.
- Account: a free Apple ID can get a certificate through the skill (profiles last 7 days, then re-sign). A paid account must not log in through the skill: bring your own p12 + profile.
- Needs: phone on Wi-Fi, one loopback VPN (Surge ≥ 5.23.0 or LocalDevVPN; only Surge verified by the skill), Developer Mode, and a RemotePairing file (legacy lockdown records do not work). The skill says the most reliable way to get the pairing file is idevice's `pair_host` on a borrowed Mac.
- Risk (skill's own warning): it uses Apple's private endpoints, which may break at any time; repeated or failed logins trigger throttling (`-22421`, `-80045`). Use an account the user does not mind being throttled, one run at a time. It creates certificates / App IDs / profiles / device records on the account; installing overwrites an app with the same Bundle ID.
- The 3-sideloaded-app limit of a free account is counted per device (a second Apple ID does not raise it), per the iCTRL README (recipes/ictrl-phone-control.md).
- Error codes such as 409, `-21669`, `-80045`: see the skill's Key facts and `references/account.md`; run `python3 scripts/doctor.py` first.

## ish-pkgs 源与 ipatool / the ish-pkgs apk repository
OpenMinis publishes prebuilt aarch64 packages for the Minis shell at github.com/OpenMinis/ish-pkgs (signed apk repository). Add it once:
```sh
wget -O /etc/apk/keys/ish-pkgs.rsa.pub https://raw.githubusercontent.com/OpenMinis/ish-pkgs/main/ish-pkgs.rsa.pub
echo "https://raw.githubusercontent.com/OpenMinis/ish-pkgs/main" >> /etc/apk/repositories
apk update && apk add ipatool
```
- Key fingerprint: sha256 `2db5bb598e9b98596be896a43117d4614e8c07f243ba476eeee9d89679022fdd`.
- Packages: `ipatool` (search, purchase and download App Store IPAs, upstream majd/ipatool, patched), `pair-host`, `idevice-tools`.
- ipatool in Minis: the repo says its App Store handshake needs a Minis build with the iSH ADR/ADRP fix (late October 2026) - on an older build, update Minis first. Non-interactive login uses a file keyring, passphrase from `IPATOOL_KEYCHAIN_PASSPHRASE` (default `minis`); `IPATOOL_MAC_ADDRESS` overrides the MAC (iOS hides the real one).
- `idevice_id` / `iproxy` need usbmuxd, which the Minis shell does not have: they abort at start. `pair_host`'s own mDNS announcement does not leave the phone; the ios-dev skill publishes it with `minis-bonjour`.

## 常见问法
- 能不能完全在 Minis 里编译签名装一个 iOS App
- ios-dev 技能在哪 / 怎么装
- 3 个自签 App 限制是跟设备走的吗
- 本地编译成功但登录老有问题
- 免费账号证书 7 天过期怎么办
- 能写 Swift 吗
- 怎么添加 apk 源 ish-pkgs / 怎么装 ipatool
- 用 ipatool 下载 App
