# MinisApp shell configuration
# Loaded by /etc/profile via the profile.d mechanism (login shells only).

# Prompt parity with iOS — `root@minis:/var/minis#`. iOS bakes the
# literal "minis" into PS1 (deps/prepare_alpine_rootfs.sh) rather than
# relying on \h, so the prompt is stable regardless of what /etc/hostname
# happens to contain. We do the same on Android so a fresh install
# matches without needing a rootfs rebuild.
export PS1='\u@minis:\w\$ '

# Enable ash command history with arrow keys
export HISTFILE="$HOME/.ash_history"
export HISTSIZE=1000

# Point ENV to .ashrc so interactive ash picks up line-editing config
export ENV="$HOME/.ashrc"

# Default pager — less is standard on Alpine; keep explicit for scripts
# that probe $PAGER.
export PAGER=less

# URL interception: $BROWSER is also seeded directly into every process
# envp via PRootKernel.customEnvironment so non-login shells (which never
# source profile.d) still see it. The xdg-open / sensible-browser /
# www-browser / x-www-browser / gnome-open / kde-open wrappers live as
# real files in default_mount/usr/local/bin/ and are overlaid on every
# boot.
export BROWSER=/usr/local/bin/minis-open

# PRoot's link2symlink extension creates .l2s.* sentinel files alongside
# every hardlinked file. uv's default `hardlink` mode tries to re-link these
# sentinels when populating site-packages, which PRoot rejects with EPERM.
# Force uv to symlink package files instead — the sentinels are then never
# touched as link sources. Reported as openminis/openminis#7.
export UV_LINK_MODE=symlink

# openminis/openminis#375: same failure family as UV_LINK_MODE above, via Git.
# `git gc` / `repack` / `clone --local` create objects with link(), which
# link2symlink turns into .l2s.* sentinels written INTO .git/objects/pack/.
# openminis/openminis#409: this used to run
# `git config --system core.createObject copy`, but `copy` is not a valid
# value (only `link` and `rename` are), so every git command died with
# "invalid mode for object creation". Git is now told
# core.createObject=rename through GIT_CONFIG_COUNT / GIT_CONFIG_KEY_0 /
# GIT_CONFIG_VALUE_0, injected by PRootKernel into every shell (login or
# not), and RootfsManager removes the invalid line from /etc/gitconfig at boot.

# [DOC-261106-05] A profile script that writes `export PATH=\"$X/bin:$PATH\"`
# (escaped quotes) puts literal quote characters into PATH: the first and last
# entries become `"/usr/lib/...` and `/bin"`, so /bin stops resolving and
# ls / cat / sh are "not found". A quote is never part of a real directory
# here, so drop them. profile.d runs in name order; minis.sh comes after
# scripts such as android-sdk.sh that users add.
# Pure shell, no external command: the broken PATH may not find one.
case "$PATH" in
    *\"*|*\'*)
        _minis_p=$PATH
        _minis_o=
        while [ -n "$_minis_p" ]; do
            _minis_c=${_minis_p%"${_minis_p#?}"}
            _minis_p=${_minis_p#?}
            case "$_minis_c" in
                \"|\') ;;
                *) _minis_o=$_minis_o$_minis_c ;;
            esac
        done
        PATH=$_minis_o
        export PATH
        unset _minis_p _minis_o _minis_c
        ;;
esac
