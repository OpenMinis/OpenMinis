# CLI 通用规则与坑 / CLI rules and gotchas
keywords: CLI, 命令, command, Minis CLI commands, unknown option, 未知参数, --help, -h, --compact, -q, quiet, JSON 输出, exit code, 退出码, stderr, minis-open, 权限, permission, not_available, 1000 字符, display, 虚拟屏, virtual display, 副屏, second display, --display, ui displays, display list, DISPLAY_NOT_FOUND, error.reason, PERMISSION_DENIED, exec quoting, gesture drag, 长按拖动, long press drag, --hold-ms, 拖拽, drag and drop
kind: cli
platform: android
source: src/android/app/src/main/java/com/openminis/app/sandbox/offload/OffloadKnownOptions.kt
see_also: cli/_map.md, errors/config-errors.md, platforms.md

- `--help` / `-h` is the source of truth for options. Help is printed to stdout.
- Unknown options are rejected, not ignored. Text: `unknown option: <opt>. <cmd> accepts <list>` (or `<cmd> takes no options`). Fix the call from the list; do not retry the same option.
- Output is JSON. `--compact` minifies, `-q` / `--quiet` prints data only.
- `minis-open` has no --help: `minis-open --help` prints `minis-open: not a URL or chat resource, ignoring: --help` and exits 0. Without arguments it prints usage and exits 1.
- `minis-mcp-cli --help` prints to stdout.
- Prefixes: `android-*` system features, `minis-*` Minis itself (cli/_map.md). A command not listed there does not exist here (`command not found`).
- shell_execute commands must stay under 1000 characters: write a script with file_write, then run it.
- Long commands like image generation can take minutes: give shell_execute a large timeout (e.g. 600).
- If a command is refused for permission, the user controls it in Settings → Permissions (`minis://settings/permissions`).
- `android-a11y-cli` / `android-shizuku-cli` PERMISSION_DENIED replies carry `error.reason`: `level_not_allowed` (Settings has the tool at Not Allowed), `denied_by_session_cache` (the user chose "Deny in this session"; do not retry in this chat), `dialog_denied`, `timeout` (the prompt was not answered), `no_turn` (another prompt held the screen), `shizuku_not_authorized` (Shizuku itself has not authorized Minis). Dismissing the prompt (tap outside / Back) denies only that one call; the next call asks again.
- `android-a11y-cli gesture`: `--duration` is spread over the path's length (constant speed), not over its points. Repeated points get no time, so a swipe or plain path cannot stay still and then move, and any movement cancels a long press. To long-press and then drag (an icon out of a launcher folder, a list row, a slider handle) use `gesture drag <x1> <y1> <x2> <y2> [--hold-ms 1500] [--duration 600] [--end-hold-ms 0]`, or a timed path `gesture path "x,y:x,y@1500:x2,y2@600"` (`@ms` = time to reach that point; a repeated point is a hold). Both keep one finger down from start to end.
- Two `android-a11y-cli` commands are two touches: `tap --long` followed by a swipe lifts in between and drops what the long press picked up. There is no `--continue`; put the hold and the move in one `gesture drag` / timed path. If the target needs a longer press, raise `--hold-ms`; if the drop is not taken, add `--end-hold-ms 300`.
- Dragging a launcher icon: once the drag starts the launcher may shrink the page, so the drop point is where the cell is drawn THEN, not where it was. A drop outside the shrunken page is refused and the icon goes back; a path that comes near the left or right edge turns the page; a drop on another icon makes a folder. Take a screenshot before every drag (the previous gesture may have turned the page) and after it.
- `android-shizuku-cli exec`: its own options (`--timeout-ms N`, `--compact`, `-q`) go before the command, and `--` ends them. Everything after the first command word belongs to the command. One argument runs verbatim. With several arguments, one containing spaces or quotes stays one word (`exec sh -c "a | b"`), and the rest are joined as-is.

## 虚拟屏实操要点 / Virtual display practice notes

`--display` is not verified on virtual displays inside Minis yet.

Minis facts:
- `--display` takes the LOGICAL display id: `displayId` from `android-a11y-cli ui displays` or `android-shizuku-cli display list`. It is not the `uniqueId` (`local:…`, `virtual:…`) and not a physical id.
- API levels: `android-a11y-cli --display` and `ui displays` need Android 11 (API 30). `android-shizuku-cli input --display` needs Android 10 (API 29). `activity start --display` works on every supported version. Below these the reply is NOT_SUPPORTED; it never silently falls back to display 0.
- Private or untrusted virtual displays may be invisible to accessibility: `ui displays` shows them with `windowCount` 0, and `--display` answers DISPLAY_NOT_FOUND. Gestures sent there may be cancelled (GESTURE_FAILED).
- Coordinates are in that display's own pixels, not the main screen's.
- BACK / HOME / RECENTS / NOTIFICATIONS (`android-a11y-cli input key`) work on the default display only. With `--display` the reply is NOT_SUPPORTED. On another display, use `android-shizuku-cli input key --display <id> KEYCODE_BACK`.
- A display can disappear between listing and acting. Then DISPLAY_NOT_FOUND names the ids that do exist: list again, don't retry the same id.

社区经验，未在 Minis 内验证 / community experience, not verified inside Minis (from the author of issue #515):
- `createVirtualDisplay` needs a Context made with `createPackageContextAsUser("com.android.shell", …)`.
- A second or virtual display must be powered on with `DisplayManagerGlobal.requestDisplayPower(displayId, STATE_ON)`. Otherwise its state stays OFF and the picture is black.
- `screencap -d` takes SurfaceFlinger's PhysicalDisplayId, not DisplayManager's logical displayId.
- The soft keyboard opens on the main display by default; `setDisplayImePolicy` may not help.
- The same app cannot be open on two displays at once.

## 常见问法
- 命令报 unknown option 怎么办 / command says unknown option
- 怎么看命令的参数 / how do I see a command's options
- minis-open --help 没反应 / minis-open --help prints nothing useful
- 怎么在虚拟屏/副屏上点按 / how do I tap on a virtual or second display
- PERMISSION_DENIED 的 reason 是什么意思 / what does error.reason mean on PERMISSION_DENIED
- 怎么长按再拖动 / 文件夹里的图标拖不出来 / how do I long-press and then drag
