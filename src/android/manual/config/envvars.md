# 环境变量 / environment variables
keywords: 环境变量, env, envvars, environment variable, $$NAME, $NAME, $$ENV, 密钥, secret, API key, 隐私模式, Privacy Mode, 打码, masked, 禁用变量, disabled, create_key, PATH, not found, 引号, quotes in PATH, ALL_PROXY
kind: concept
platform: android
source: src/android/app/src/main/java/com/openminis/app/data/EnvVarRedactor.kt, src/android/app/src/main/java/com/openminis/app/config/collections/ProvidersCollection.kt, src/android/app/src/main/java/com/openminis/app/sandbox/PRootKernel.kt
see_also: config/providers.md, deeplinks/writing-rules.md

User variables live in Settings → Environment Variables (`minis://settings/environments`).

## `$NAME` vs `$$NAME`
- `$NAME`: shell. Enabled variables are exported to every shell command (read per command: a change applies to the next command). Name rule `^[A-Za-z][A-Za-z0-9_]*$`. Test with `[ -n "$NAME" ]`, use as `curl -H "Authorization: Bearer $API_KEY"`; never echo the value.
- `$$NAME`: resolved by the app when minis-config writes a secret field — `providers` apiKey, `network.tailscale.authKey`, `proxies.<id>.password`. The whole value must be `$$NAME`. Missing → the write fails: `<field> references env var $$NAME, but no such env var exists. Create it first via [Set NAME](minis://settings/environments?create_key=NAME)`.
- MCP server URL / headers / env: expanded inside the shell by minis-mcp-cli; `$VAR`, `${VAR}`, `$$VAR` all work and a missing variable silently becomes "".

## Disabled variables (enabled=false)
- Not exported to the shell; value and note are kept; still masked by Privacy Mode.
- A `$$NAME` reference resolves to "" and the write succeeds with a warning that the variable is disabled and resolved to an empty string, with a link to Environment Variables.

## Privacy Mode (隐私模式, default ON)
- Only shell_execute output sent to the model is rewritten: any variable value found (5+ chars) is masked; under 8 chars all `*`, otherwise the first 2 and last 2 characters stay. The user still sees the raw output; the shell still has the real value.
- minis-config `envvars.privacyMode` (sensitive). Turn it off only if the user asks.

## minis-config
- `get envvars` lists keys with note / createdAt / enabled — never values. `envvars.<KEY>.note` (rw), `.enabled` (rw, confirmed), `.value` (no read, no write). `add` is refused; `remove` deletes the value too.
- Create a variable: give the user a link — the user types the value: `[Set API_KEY](minis://settings/environments?create_key=API_KEY&create_value=&create_note=Used%20by%20XYZ)` (only create_key is required; an existing key opens its editor).

## Set by the app in every shell
TERM=dumb (agent shell; the terminal uses xterm-256color), HOME=/root, PATH (… :/opt/bin), BROWSER=/usr/local/bin/minis-open, NO_COLOR=1, PYTHONDONTWRITEBYTECODE=1; the terminal also sets LANG=C.UTF-8 and TZ. With a non-direct shell route: ALL_PROXY / HTTP(S)_PROXY / NO_PROXY (config/network-tailscale.md).
- `ls: not found` / `sh: not found` while `echo $PATH` shows `"` or `'`: a script under /etc/profile.d wrote `export PATH=\"…\"` (escaped quotes). /etc/profile.d/minis.sh removes quote characters from PATH, and a `*PATH` variable from Settings loses one pair of wrapping quotes; fix the script to `export PATH="$X/bin:$PATH"` and open a new shell.

## 常见问法
- API key 怎么给 Minis 又不泄露 / give Minis an API key safely
- 为什么输出里的 key 被打码了 / why is my key masked in output
- 环境变量改了没生效 / env var change has no effect
- ls / sh 找不到，PATH 里有引号 / ls or sh not found, quotes in PATH
