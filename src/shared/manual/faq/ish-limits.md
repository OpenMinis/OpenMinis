# Shell 环境限制 / shell environment limits
keywords: <!--@platform ios,macos,windows-->iSH, <!--@end--><!--@platform android-->PRoot, <!--@end-->Alpine, shell, BusyBox, ash, bash, bashism, apk, pip, 编译失败, musl, wheel, numpy, matplotlib, Agg, Java, JDK, rg, ripgrep, grep 慢, 后台服务, background server, 1000 字符, globstar, 沙箱, rootfs, 重置 rootfs, 存储占用<!--@platform ios,macos-->, JAVA_TOOL_OPTIONS, SIGPIPE, UDP, ping, 并发, concurrency, 并行, 同时运行, 上限, 排队, 子代理, ssh, tmux, screen, 远程服务器, VPS, 重活, esbuild, wrangler, workerd, glibc, ENOENT, No such file or directory, ip addr, ifconfig, ip route, 卡住, hang, 代理, 系统代理, ALL_PROXY, TUN, Fake-IP<!--@end--><!--@platform windows-->, SIGPIPE, WSL<!--@end-->
kind: faq
platform: ios,macos,android,windows
source: src/ios/Agent/Chat/AIChatViewModel+SystemPrompt.swift, src/ios/Agent/Chat/ChatLifecycleSupport.swift, deps/ish/fs/netlink.c, src/ios/iSH/ISHShellExecutor.m, src/ios/iSH/RootfsManager.swift, src/shared/network/README.md, src/android/app/src/main/java/com/openminis/app/sandbox/RootfsManager.kt, src/android/app/src/main/java/com/openminis/app/sandbox/PersistentShell.kt, src/windows/crates/minis-shell/src/ish, src/windows/crates/minis-shell/src/shell/on_demand_bash.rs
see_also: platforms.md, concepts/directories.md<!--@platform ios,macos-->, config/network-tailscale.md<!--@end-->

<!--@platform ios,macos-->
The shell is iSH: emulated Linux, Alpine aarch64.
- Default shell is BusyBox ash. Bash syntax (arrays, [[ ]], (( )), {1..9}, process substitution) is detected and run under bash automatically; only globstar (`**`) has no fallback — use rg.
<!--@end-->
<!--@platform windows-->
The shell is iSH: emulated Linux, Alpine. For native Linux tools the user's own WSL distro is reachable through windows-wsl (cli/windows-wsl.md).
- Default shell is BusyBox ash. Bash syntax is detected and run under bash on demand; globstar (`**`) has no fallback — use rg.
<!--@end-->
<!--@platform android-->
The shell is PRoot: Alpine Linux, `/bin/sh` is BusyBox.
- Bash syntax (arrays, [[ ]], (( )), {1..9}) may fail in sh: `apk add bash` once, then `bash -c '...'` or a script with `#!/bin/bash`.
<!--@end-->
- One shell_execute command ≤ 1000 characters; write longer scripts with file_write and run the file.
- Write file contents with file_write / file_edit, not echo / heredoc (heredocs do work).
- Python: many PyPI packages have no musl wheel and fail to build. `apk search py3-<name>`, then `apk add py3-numpy py3-pandas py3-matplotlib py3-pillow py3-scipy py3-requests`. pip only for pure-Python packages. matplotlib: `matplotlib.use('Agg')` (no display).
- Java: `apk add openjdk21-jdk` (17 / 11 / 8 too).<!--@platform ios,macos--> Every JVM prints `Picked up JAVA_TOOL_OPTIONS: -XX:TieredStopAtLevel=1` on stderr — expected.<!--@end-->
<!--@platform ios,macos,windows-->
- Background servers: each shell_execute is its own process; redirect output or the server dies with SIGPIPE: `python3 -m http.server 8765 > /dev/null 2>&1 &`.
<!--@end-->
- Search: `rg` (install once: `apk add ripgrep`); it is much faster than busybox `grep -r`<!--@platform ios,macos--> (85-174 s vs 1.5-2.9 s on one iPhone 11 test)<!--@end-->.
- Search user files under /var/minis first, not the whole filesystem.
<!--@platform ios,macos-->
- Network: inbound connections and ping are not supported (config/network-tailscale.md).
<!--@end-->
- Reset Rootfs (Settings → `minis://settings/rootfs`): reinstalls Alpine — apk/pip installs and files outside /var/minis are gone; /var/minis data stays.
<!--@platform ios,macos-->
- crontab / at / nohup loops stop when the app is suspended; use minis-scheduled (runs while the app runs) instead.
<!--@end-->
<!--@platform android,windows-->
- For work at a later time use minis-scheduled (cli/minis-scheduled.md), not crontab / at.
<!--@end-->
<!--@platform ios,macos-->

## 并发、重活、网络命令 / concurrency, heavy jobs, network commands
- Concurrency caps are fixed in the app, with no setting: 6 chats running their agent loop at once (more wait in a queue, oldest first; sub agents do not count), 3 sub agents at once per chat (10 more may queue), 10 tool calls in parallel per turn. There is no separate cap on shell commands.
- Heavy or long jobs (big builds, servers, anything for hours, large models): advice - run them on a remote machine over `ssh` (in the shell) inside `tmux` there, one pane per job, and read the pane output to check status. Processes in this shell stop when the app is suspended (see crontab above).
- glibc-only binaries do not run: the shell is musl (`ldd --version` → `musl libc (aarch64)`). A glibc binary fails with "No such file or directory" although the file exists (its loader `/lib/ld-linux-aarch64.so.1` is missing).
  - esbuild works (CLI, JS API, `--serve`; tested 0.24.0). `esbuild --serve` started in the background exits with "stopped automatically because stdin was closed": keep stdin open, e.g. `sleep 3600 | esbuild ... --serve=... &`.
  - wrangler: `wrangler deploy` (bundling, `--dry-run`) works; `wrangler dev` fails with `spawn .../workerd ENOENT` - workerd is a glibc binary. Use `wrangler deploy`, or run `wrangler dev` on another machine / CI.
  - Python packages with native code: same cause - prefer `apk add py3-<name>` (pip line above).
- Network commands: `ip addr` / `ip link` / `ifconfig` list the phone's interfaces; `ip route` answers at once with "RTNETLINK answers: Not supported" (the shell has no routing table). Older Minis builds could hang on `ip addr` for minutes - update Minis.
- Proxies: the shell gets proxy settings only from the app's network route. With a non-direct shell route the app sets `ALL_PROXY` / `HTTP(S)_PROXY` and forwards TCP for programs that ignore them; a direct shell gets none. UDP, inbound connections and ping are not routed. Proxy apps in Fake-IP / TUN mode: keep `network.dnsMode` auto (config/network-tailscale.md).
<!--@end-->

## 常见问法
- pip 装不上 / pip install fails
- shell 容器占用太大 / shell container is too big
- 后台启动的服务停了 / my background server died
- 能用 bash 吗 / can I use bash
<!--@platform ios,macos-->
- 全局最大任务数能调吗 / 能不能多开几个任务一起跑
- 用 screen 挂后台跑服务
- ish 里 esbuild 服务模式挂死、wrangler 打包失败
- ip addr / ifconfig 卡几分钟
- shell 里的命令不走代理 / 要梯子怎么办
<!--@end-->
