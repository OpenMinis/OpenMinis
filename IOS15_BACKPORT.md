# OpenMinis iOS 15 backport — audit (iPhone 13, iOS 15.1)

Upstream: OpenMinis/OpenMinis @ 91901db (v1.16 merge), audited 2026-12-30.
Target device: iPhone 13 (arm64), iOS 15.1. Deployment target chosen: 15.0.

## What is already done in this branch

- `IPHONEOS_DEPLOYMENT_TARGET` 16.0 / 16.2 -> 15.0 for the app and the
  embedded extensions (Share, FileProvider, AgentWidget). Test targets
  remain 26.2 and are not part of the IPA.
- `deps/build_rclone_ios.sh`: `-miphoneos-version-min` 16.0 -> 15.0.
  The other native deps already build at 14.0 (LAME, FFmpeg, iSH, AOT),
  so they are not blockers.
- `.github/workflows/build-ios15-ipa.yml`: manual macOS workflow that
  builds all native deps, archives unsigned, packages an IPA and prints
  `MinimumOSVersion` for the app and every embedded extension.
  This is the compile loop: there is no Xcode on the Linux machine where
  this audit was done, so compiler errors must be iterated from CI logs.

## Why it will not compile yet (measured, not guessed)

The codebase assumes iOS 16 as its floor, so iOS 16 APIs are used
unguarded. Newer APIs (17/18/26/27) are mostly already behind
`#available` checks (141x iOS 17, 49x iOS 26, 38x iOS 16.2, ...), which
helps. Unguarded iOS 16+ surface found by static scan (app sources,
tests excluded):

| API | Uses | Files | Backport approach |
| --- | ---: | ---: | --- |
| `NavigationStack` | 125 | 79 | Compatibility shim over `NavigationView`, incl. `path:` variant used in ContentView/Settings |
| `NavigationSplitView` (+visibility) | 5 | 2 | Shim: sidebar/detail via `NavigationView` double-column on iPad, stack on iPhone |
| `LabeledContent` | 87 | 18 | Shim view (HStack label/value) |
| `presentationDetents` | 34 | 23 | No-op modifier shim (sheet becomes full height on 15.1) |
| `presentationDragIndicator` | 13 | 11 | No-op modifier shim |
| `ShareLink` | 13 | 5 | Shim button presenting `UIActivityViewController` |
| `PhotosPicker` | 3 | 2 | Replace with `PHPickerViewController` wrapper (PhotosUI picker itself is iOS 14+, the SwiftUI view is 16+) |
| `scrollContentBackground` / `scrollDismissesKeyboard` | 4 / 2 | 4 / 2 | No-op / `UITableView.appearance` fallback |
| `ViewThatFits` | 6 | 5 | Shim: render first fitting candidate, else first |
| `TextField(axis:)` | 10 | 7 | Shim or conditional `TextEditor` |
| `Layout` protocol conformances | ~10 | 10 | Needs per-site review; no generic shim |
| `Duration` | 18 | 13 | Mostly `Task.sleep(for:)` style; replace with nanosecond sleeps or a small wrapper |
| AppIntents (`import AppIntents`, 15 files) | 40 | 21 | Framework does not exist on iOS 15: compile the whole Intents group out behind a backport flag; Shortcuts integration is lost |
| ActivityKit / Live Activities (4 files + widget) | 82 | 5 | Compile out; drop `AgentWidgetExtension` from the embedded plug-ins for this build |
| WeatherKit (1 file) | 1 | 1 | Compile out / return "unavailable on iOS 15" from the weather offload |
| Charts (1 file, UsageStatsView) | 1 | 1 | Replace chart with a list/bar view built from plain SwiftUI |
| AlarmKit | 1 | 1 | Already availability-gated for iOS 26; verify the gate compiles at a 15.0 floor |

Also to verify from the first CI log, in likely order:
SwiftUI modifiers added in 16.x that a name scan cannot prove
(`.fontDesign`, `.scrollIndicators`, `.toolbarBackground`, ...),
Foundation additions (`URL.path()`, `appending(path:)`,
`Locale.Language`, format styles), UIKit additions, and the Swift
packages (SwiftAnthropic, SwiftMath, RealTimeCutVADLibrary, swift-cmark)
— each package's own deployment target must allow iOS 15 or be pinned
to an older revision.

## Signing / entitlements (decides what still works on 15.1)

`Minis.entitlements` asks for HealthKit (+health-records), HomeKit,
iCloud/CloudKit, WeatherKit, NFC, App Groups, push and
extended-virtual-addressing. What survives depends on install method:

- TrollStore / jailbreak (possible on iOS 15.1): entitlements can be
  preserved, closest to the App Store build.
- AltStore / Sideloadly free signing: most restricted entitlements are
  stripped; Health/HomeKit/iCloud/Weather/NFC features will fail at
  runtime and App Groups sharing with extensions may break.
- Decision (2026-12-30): the target device installs via **TrollStore**.
  An unsigned archive embeds no entitlements and TrollStore cannot
  invent them, so the workflow ad-hoc signs inside-out — frameworks,
  then each extension with its own `.entitlements`, then the main app
  with `Minis.entitlements` — and verifies the embedded entitlements
  before packaging `Minis-iOS15-TrollStore.ipa`.

## Next steps

1. Fork the repo, push this branch, run the workflow once.
2. Fix compiler errors from `build-xcode.log` in batches: shim layer
   first (NavigationStack, LabeledContent, detents, ShareLink), then
   compile-out groups (AppIntents, ActivityKit, WeatherKit, Charts).
3. Re-run until archive succeeds; verify `MinimumOSVersion = 15.0`
   for app + extensions in the packaging step output.
4. Install on the iPhone 13 / 15.1 and smoke-test: launch, provider
   setup, chat, iSH shell start, share extension, file provider.

## CI log (2026-12-31)

- Runs #4/#5 got runners and failed in native deps: iSH vdso needs
  `lld` (`clang: error: invalid linker name in argument '-fuse-ld=lld'`).
  Workflow now installs `lld` and prints build log tails on failure.
- Run #6 queued 15 min and was cancelled without a runner (macOS arm64
  capacity). Push/schedule retries continue.

- Run #7 also queued 15 min, cancelled without a runner (2026-12-31).
- Runs #8/#9 also queued 15 min, cancelled without a runner (2026-12-31).
