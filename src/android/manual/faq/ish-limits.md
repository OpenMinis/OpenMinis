# Shell 环境限制 / shell environment limits
keywords: PRoot, Alpine, shell, BusyBox, ash, bash, bashism, apk, pip, 编译失败, musl, wheel, numpy, matplotlib, Agg, Java, JDK, rg, ripgrep, grep 慢, 后台服务, background server, 1000 字符, globstar, 沙箱, rootfs, 重置 rootfs, 存储占用
kind: faq
platform: android
source: src/shared/network/README.md, src/android/app/src/main/java/com/openminis/app/sandbox/RootfsManager.kt, src/android/app/src/main/java/com/openminis/app/sandbox/PersistentShell.kt
see_also: platforms.md, concepts/directories.md

The shell is PRoot: Alpine Linux, `/bin/sh` is BusyBox.
- Bash syntax (arrays, [[ ]], (( )), {1..9}) may fail in sh: `apk add bash` once, then `bash -c '...'` or a script with `#!/bin/bash`.
- One shell_execute command ≤ 1000 characters; write longer scripts with file_write and run the file.
- Write file contents with file_write / file_edit, not echo / heredoc (heredocs do work).
- Python: many PyPI packages have no musl wheel and fail to build. `apk search py3-<name>`, then `apk add py3-numpy py3-pandas py3-matplotlib py3-pillow py3-scipy py3-requests`. pip only for pure-Python packages. matplotlib: `matplotlib.use('Agg')` (no display).
- Java: `apk add openjdk21-jdk` (17 / 11 / 8 too).
- Search: `rg` (install once: `apk add ripgrep`); it is much faster than busybox `grep -r`.
- Search user files under /var/minis first, not the whole filesystem.
- Reset Rootfs (Settings → `minis://settings/rootfs`): reinstalls Alpine — apk/pip installs and files outside /var/minis are gone; /var/minis data stays.
- For work at a later time use minis-scheduled (cli/minis-scheduled.md), not crontab / at.

## 常见问法
- pip 装不上 / pip install fails
- shell 容器占用太大 / shell container is too big
- 后台启动的服务停了 / my background server died
- 能用 bash 吗 / can I use bash
