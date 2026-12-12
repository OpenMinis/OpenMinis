# 环境变量 / environment variables
keywords: 环境变量, env, envvars, environment variable, $$NAME, $NAME, $$ENV, 密钥, secret, API key, 隐私模式, Privacy Mode, 打码, masked, 禁用变量, disabled, create_key, PATH<!--@platform android-->, not found, 引号, quotes in PATH<!--@end--><!--@platform ios,macos-->, MINIS_SHORTCUT_OPT_, 快捷指令, Shortcuts, Save Environment Variable to Minis, JAVA_TOOL_OPTIONS<!--@end--><!--@platform ios,macos,android-->, ALL_PROXY<!--@end-->
kind: concept
platform: ios,macos,android,windows
source: src/ios/Shared/EnvVarStore.swift, src/ios/Shared/EnvVarRedactor.swift, src/ios/Shared/EnvVarPrivacyStore.swift, src/ios/Shared/Config/Collections/EnvVarsCollection.swift, src/ios/Shared/Config/Collections/ProvidersCollection.swift, src/ios/iSH/ISHShellExecutor.m, src/ios/Agent/Intents/SaveEnvVarIntent.swift, src/android/app/src/main/java/com/openminis/app/data/EnvVarRedactor.kt, src/android/app/src/main/java/com/openminis/app/config/collections/ProvidersCollection.kt, src/android/app/src/main/java/com/openminis/app/sandbox/PRootKernel.kt, src/windows/crates/minis-agent/src/chat/tools.rs, src/windows/crates/minis-agent/src/offload/config_host/collections.rs, src/windows/crates/minis-shell/src/ish/process.rs
see_also: config/providers.md, deeplinks/writing-rules.md

User variables live in Settings → Environment Variables (`minis://settings/environments`)<!--@platform ios,macos-->, values in the Keychain (synced by iCloud)<!--@end-->.

## `$NAME` vs `$$NAME`
- `$NAME`: shell. Enabled variables are exported to every shell command (read per command: a change applies to the next command). Name rule `^[A-Za-z][A-Za-z0-9_]*$`. Test with `[ -n "$NAME" ]`, use as `curl -H "Authorization: Bearer $API_KEY"`; never echo the value.
<!--@platform ios,macos,windows-->
- `$$NAME`: resolved by the app when minis-config writes a secret field — `providers` apiKey<!--@platform ios,macos-->, `network.tailscale.authKey`, `proxies.<id>.password`<!--@end-->. The whole value must be `$$NAME`. Missing or empty → the write fails: `Environment variable "NAME" is not set — create it in Settings → Environment Variables first`.
<!--@end-->
<!--@platform android-->
- `$$NAME`: resolved by the app when minis-config writes a secret field — `providers` apiKey, `network.tailscale.authKey`, `proxies.<id>.password`. The whole value must be `$$NAME`. Missing → the write fails: `<field> references env var $$NAME, but no such env var exists. Create it first via [Set NAME](minis://settings/environments?create_key=NAME)`.
<!--@end-->
- MCP server URL / headers / env: expanded inside the shell by minis-mcp-cli; `$VAR`, `${VAR}`, `$$VAR` all work and a missing variable silently becomes "".

## Disabled variables (enabled=false)
- Not exported to the shell; value and note are kept; still masked by Privacy Mode.
<!--@platform ios,macos,windows-->
- A `$$NAME` reference resolves to "" and the write succeeds with this warning: `$$NAME refers to a disabled environment variable, so it resolved to an empty value. Enable it in Settings → Environment Variables and set this again to use it.`
<!--@end-->
<!--@platform android-->
- A `$$NAME` reference resolves to "" and the write succeeds with a warning that the variable is disabled and resolved to an empty string, with a link to Environment Variables.
<!--@end-->

## Privacy Mode (隐私模式, default ON)
<!--@platform ios,macos,windows-->
- Only shell_execute output sent to the model is rewritten: any variable value found (5+ chars) is masked (`sk-1********ajhks`; under 8 chars all `*`). The user still sees the raw output; the shell still has the real value.
<!--@end-->
<!--@platform ios,macos-->
- A `<system-reminder>Privacy mode is ON ...` note is appended when something was masked.
- `MINIS_SHORTCUT_OPT_*` values are not masked.
<!--@end-->
<!--@platform android-->
- Only shell_execute output sent to the model is rewritten: any variable value found (5+ chars) is masked; under 8 chars all `*`, otherwise the first 2 and last 2 characters stay. The user still sees the raw output; the shell still has the real value.
<!--@end-->
- minis-config `envvars.privacyMode` (sensitive). Turn it off only if the user asks.

## minis-config
- `get envvars` lists keys with note / createdAt / enabled — never values. `envvars.<KEY>.note` (rw), `.enabled` (rw, confirmed), `.value` (no read, no write). `add` is refused; `remove` deletes the value too.
- Create a variable: give the user a link — the user types the value: `[Set API_KEY](minis://settings/environments?create_key=API_KEY&create_value=&create_note=Used%20by%20XYZ)` (only create_key is required; an existing key opens its editor).

<!--@platform ios,macos-->
## Shortcuts: MINIS_SHORTCUT_OPT_*
The Shortcuts action "Save Environment Variable to Minis" (向 Minis 存入环境变量) stores text as `MINIS_SHORTCUT_OPT_<SUFFIX>` (suffix upper-cased; space - . become _; 1-64 of A-Z 0-9 _). Up to 32 KiB, Unicode kept, saving again replaces it.
Unverified: the shell environment block is 8192 bytes; a very large value may not reach the shell.

## Set by the app in every shell
TERM, HOME=/root, PATH (… :/usr/local/minis-custom/bin), LANG=C.UTF-8, BROWSER=/usr/local/bin/minis-open, JAVA_TOOL_OPTIONS=-XX:TieredStopAtLevel=1, TZ (device time zone), GODEBUG, NO_COLOR=1, PYTHONDONTWRITEBYTECODE=1. With a non-direct shell route: ALL_PROXY / HTTP(S)_PROXY / NO_PROXY (config/network-tailscale.md). User variables come last and win.
<!--@end-->
<!--@platform android-->
## Set by the app in every shell
TERM=dumb (agent shell; the terminal uses xterm-256color), HOME=/root, PATH (… :/opt/bin), BROWSER=/usr/local/bin/minis-open, NO_COLOR=1, PYTHONDONTWRITEBYTECODE=1; the terminal also sets LANG=C.UTF-8 and TZ. With a non-direct shell route: ALL_PROXY / HTTP(S)_PROXY / NO_PROXY (config/network-tailscale.md).
- `ls: not found` / `sh: not found` while `echo $PATH` shows `"` or `'`: a script under /etc/profile.d wrote `export PATH=\"…\"` (escaped quotes). /etc/profile.d/minis.sh removes quote characters from PATH, and a `*PATH` variable from Settings loses one pair of wrapping quotes; fix the script to `export PATH="$X/bin:$PATH"` and open a new shell.
<!--@end-->
<!--@platform windows-->
## Set by the app in every shell
TERM=xterm-256color, HOME=/root, PATH (… :/usr/local/minis-custom/bin), LANG=C.UTF-8, BROWSER=/usr/local/bin/minis-open, TZ (this PC's time zone), NO_COLOR=1, PYTHONDONTWRITEBYTECODE=1. No JAVA_TOOL_OPTIONS.
<!--@end-->

## 常见问法
- API key 怎么给 Minis 又不泄露 / give Minis an API key safely
- 为什么输出里的 key 被打码了 / why is my key masked in output
- 环境变量改了没生效 / env var change has no effect
<!--@platform android-->
- ls / sh 找不到，PATH 里有引号 / ls or sh not found, quotes in PATH
<!--@end-->
<!--@platform ios,macos-->
- 快捷指令怎么把内容传给 Minis / pass text from Shortcuts to Minis
<!--@end-->
