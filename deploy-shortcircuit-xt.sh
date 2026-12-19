#!/usr/bin/env bash
#
# Install the built Shortcircuit XT LV2 bundle on the devices. Deploy only - nothing is
# compiled here; build-shortcircuit-xt.sh does that.
#
# Usage:
#   ./deploy-shortcircuit-xt.sh              deploy to every device below
#   ./deploy-shortcircuit-xt.sh --pistomp    one device only (flags can be combined)
#   ./deploy-shortcircuit-xt.sh --dry-run    show what would be copied where, change nothing
#   ./deploy-shortcircuit-xt.sh -?           this help
#
# Devices (no flag = all of them):
#   --pistomp     pi-Stomp          pistomp@pistomp.local   needs the Pi 5 build
#   --zynthian    Zynthian          root@zynthian.local     needs the Pi 5 build
#   --pipedal     PiPedal           pipedal@pipedal.local   needs the Pi 4 build
#   --local       this dev Pi 5     no ssh                  needs the Pi 5 build
#
# Where things go:
#   pi-Stomp      plugin        ~/.lv2/ShortcircuitXT.lv2              (PISTOMP_LV2_DIR)
#                 instruments   ~/.local/share/ShortCircuit-XT          with --instruments
#                 GUI helper    ~/.local/share/shortcircuit-xt-x11      with --x11
#   Zynthian      plugin        /usr/local/lib/lv2/ShortcircuitXT.lv2  (ZYN_LV2_DIR)
#                 widget        /usr/local/lib/lv2/ShortcircuitXT-zyngui.lv2
#                 instruments   /usr/local/share/ShortCircuit-XT        with --instruments
#                 not /usr/lib/lv2: a bundle there shows up twice and Zynthian warns
#   PiPedal       plugin        /usr/lib/lv2/ShortcircuitXT.lv2        (PIPEDAL_LV2_DIR, sudo)
#                 instruments   /usr/share/ShortCircuit-XT              with --instruments, sudo
#   dev Pi 5      plugin        ~/.lv2/ShortcircuitXT.lv2              (LOCAL_LV2_DIR)
#                 instruments   ~/.local/share/ShortCircuit-XT          with --instruments
#
# The panel's file browser can also open any other folder (USB stick and so on) and
# remembers it, so --instruments is only for the copy that travels with the plugin.
#
# Options:
#   --instruments DIR  also copy the instruments (sfz, samples, subfolders) in DIR
#   --x11              with the pi-Stomp: also (re)install the helper behind the panel's
#                      "GUI" button (editor window as a web page over VNC)
#   --no-restart       don't restart the host's services after copying
#   --dry-run          list what would happen, copy nothing
#   -?, -h, --help     this help
#
# Environment:
#   PISTOMP=pistomp@pistomp.local    ssh target, this is the default
#   ZYNTHIAN=root@zynthian.local     ssh target, this is the default
#   PIPEDAL=pipedal@pipedal.local    ssh target, this is the default
#   SSH_TIMEOUT=8                    seconds to wait for a device before skipping it
#
# A device that cannot be reached, or has no build for its CPU, is skipped; the others
# still get their copy. What was skipped is listed at the end and the exit code is 1.

set -euo pipefail

cd "$(dirname "$(readlink -f "$0")")"
ROOT="$PWD"

PISTOMP="${PISTOMP:-pistomp@pistomp.local}"
ZYNTHIAN="${ZYNTHIAN:-root@zynthian.local}"
PIPEDAL="${PIPEDAL:-pipedal@pipedal.local}"
SSH_TIMEOUT="${SSH_TIMEOUT:-8}"

BUNDLE_NAME="ShortcircuitXT.lv2"
WIDGET="$ROOT/zynthian/ShortcircuitXT-zyngui.lv2"

PISTOMP_LV2_DIR="${PISTOMP_LV2_DIR:-.lv2}"          # relative = the ssh user's home
PISTOMP_DATA_DIR="${PISTOMP_DATA_DIR:-.local/share/ShortCircuit-XT}"
# Not /usr/lib/lv2: a bundle there shows up twice in Zynthian and it warns about duplicates
ZYN_LV2_DIR="${ZYN_LV2_DIR:-/usr/local/lib/lv2}"
ZYN_DATA_DIR="${ZYN_DATA_DIR:-/usr/local/share/ShortCircuit-XT}"
PIPEDAL_LV2_DIR="${PIPEDAL_LV2_DIR:-/usr/lib/lv2}"
PIPEDAL_DATA_DIR="${PIPEDAL_DATA_DIR:-/usr/share/ShortCircuit-XT}"
LOCAL_LV2_DIR="${LOCAL_LV2_DIR:-$HOME/.lv2}"
LOCAL_DATA_DIR="${LOCAL_DATA_DIR:-$HOME/.local/share/ShortCircuit-XT}"

INSTRUMENTS=""
DO_X11=0
DO_RESTART=1
DRY_RUN=0
TARGETS=()
SKIPPED=()
DONE=()

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --pistomp)       TARGETS+=(pistomp) ;;
        --zynthian)      TARGETS+=(zynthian) ;;
        --pipedal)       TARGETS+=(pipedal) ;;
        --local)         TARGETS+=(local) ;;
        --instruments)   shift; INSTRUMENTS="${1:?--instruments needs a folder}" ;;
        --instruments=*) INSTRUMENTS="${1#*=}" ;;
        --x11)           DO_X11=1 ;;
        --no-restart)    DO_RESTART=0 ;;
        --dry-run)       DRY_RUN=1 ;;
        '-?'|-h|--help)  usage; exit 0 ;;
        *) echo "Unknown option: $1 (see -?)" >&2; exit 1 ;;
    esac
    shift
done

[ ${#TARGETS[@]} -gt 0 ] || TARGETS=(pistomp zynthian pipedal local)
[ -z "$INSTRUMENTS" ] || [ -d "$INSTRUMENTS" ] || { echo "--instruments: folder $INSTRUMENTS not found" >&2; exit 1; }

log() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
run() { if [ "$DRY_RUN" = "1" ]; then echo "    would run: $*"; else "$@"; fi; }
skip() { SKIPPED+=("$1: $2"); echo "    SKIPPED - $2"; }

# Which build folder a device needs: the Pi 4 cannot run cortex-a76 code, and an untuned
# build runs anywhere, so it stands in for either.
bundle_for() {
    local target="$1" t
    local -a order
    case "$target" in
        pipedal) order=(a72 generic) ;;
        *)       order=(a76 generic) ;;
    esac
    for t in "${order[@]}"; do
        if [ -f "$ROOT/dist-linux-aarch64-$t/$BUNDLE_NAME/scxt_lv2.so" ]; then
            echo "$ROOT/dist-linux-aarch64-$t/$BUNDLE_NAME"
            return 0
        fi
    done
    return 1
}

missing_build_hint() {
    case "$1" in
        pipedal) echo "no Pi 4 build found - run ./build-shortcircuit-xt.sh --pi4" ;;
        *)       echo "no Pi 5 build found - run ./build-shortcircuit-xt.sh" ;;
    esac
}

reachable() {
    [ "$DRY_RUN" = "1" ] && return 0
    ssh -o BatchMode=yes -o ConnectTimeout="$SSH_TIMEOUT" -o StrictHostKeyChecking=accept-new \
        "$1" true 2>/dev/null
}

using_line() { echo "    using $(basename "$(dirname "$1")")"; }

deploy_pistomp() {
    local bundle="$1"
    log "pi-Stomp ($PISTOMP)"
    using_line "$bundle"
    if [ -n "$INSTRUMENTS" ]; then
        echo "    instruments -> ~/$PISTOMP_DATA_DIR"
        run ssh "$PISTOMP" "mkdir -p '$PISTOMP_DATA_DIR'"
        run rsync -a --protect-args "${INSTRUMENTS%/}/" "$PISTOMP:$PISTOMP_DATA_DIR/"
    fi
    echo "    plugin -> ~/$PISTOMP_LV2_DIR/$BUNDLE_NAME"
    run ssh "$PISTOMP" "mkdir -p '$PISTOMP_LV2_DIR' && rm -rf '$PISTOMP_LV2_DIR/$BUNDLE_NAME'"
    run rsync -a --protect-args "$bundle" "$PISTOMP:$PISTOMP_LV2_DIR/"
    if [ "$DO_X11" = "1" ]; then
        echo "    installing the GUI helper"
        run ssh "$PISTOMP" "mkdir -p .local/share/shortcircuit-xt-x11 .config/systemd/user"
        run rsync -a "$ROOT/mod/x11/scxt-x11-helper.py" "$ROOT/mod/x11/scxt-x11-gui" "$PISTOMP:.local/share/shortcircuit-xt-x11/"
        run rsync -a "$ROOT/mod/x11/scxt-x11-helper.service" "$PISTOMP:.config/systemd/user/"
        run ssh -t "$PISTOMP" "chmod +x .local/share/shortcircuit-xt-x11/*; \
            for c in Xvfb x11vnc websockify jalv; do command -v \$c >/dev/null || echo \"missing \$c: sudo apt install xvfb x11vnc novnc websockify jalv matchbox-window-manager\"; done; \
            sudo loginctl enable-linger \$USER; systemctl --user daemon-reload; \
            systemctl --user enable scxt-x11-helper; \
            systemctl --user restart scxt-x11-helper"
    fi
    if [ "$DO_RESTART" = "1" ]; then
        echo "    restarting mod-host and mod-ui (may ask for its sudo password)"
        run ssh -t "$PISTOMP" "sudo systemctl restart mod-host mod-ui"
    fi
}

deploy_zynthian() {
    local bundle="$1"
    log "Zynthian ($ZYNTHIAN)"
    using_line "$bundle"
    if [ -n "$INSTRUMENTS" ]; then
        echo "    instruments -> $ZYN_DATA_DIR"
        run ssh "$ZYNTHIAN" "mkdir -p '$ZYN_DATA_DIR'"
        run rsync -a --protect-args "${INSTRUMENTS%/}/" "$ZYNTHIAN:$ZYN_DATA_DIR/"
    fi
    echo "    plugin + widget -> $ZYN_LV2_DIR"
    run ssh "$ZYNTHIAN" "mkdir -p '$ZYN_LV2_DIR' && rm -rf '$ZYN_LV2_DIR/$BUNDLE_NAME'"
    run scp -rq "$bundle" "$WIDGET" "$ZYNTHIAN:$ZYN_LV2_DIR/"
    if [ "$DO_RESTART" = "1" ]; then
        echo "    restarting Zynthian"
        run ssh "$ZYNTHIAN" "systemctl restart zynthian"
    fi
}

deploy_pipedal() {
    local bundle="$1"
    log "PiPedal ($PIPEDAL)"
    using_line "$bundle"
    # /usr/lib/lv2 is root-owned, so rsync runs sudo on the far side
    echo "    plugin -> $PIPEDAL_LV2_DIR/$BUNDLE_NAME (written as root)"
    run ssh "$PIPEDAL" "sudo mkdir -p '$PIPEDAL_LV2_DIR' && sudo rm -rf '$PIPEDAL_LV2_DIR/$BUNDLE_NAME'"
    run rsync -a --protect-args --rsync-path="sudo rsync" "$bundle" "$PIPEDAL:$PIPEDAL_LV2_DIR/"
    if [ -n "$INSTRUMENTS" ]; then
        echo "    instruments -> $PIPEDAL_DATA_DIR"
        run ssh "$PIPEDAL" "sudo mkdir -p '$PIPEDAL_DATA_DIR'"
        run rsync -a --protect-args --rsync-path="sudo rsync" "${INSTRUMENTS%/}/" "$PIPEDAL:$PIPEDAL_DATA_DIR/"
    fi
    if [ "$DO_RESTART" = "1" ]; then
        echo "    restarting pipedald so it rescans the plugins"
        run ssh -t "$PIPEDAL" "sudo systemctl restart pipedald"
    fi
}

deploy_local() {
    local bundle="$1" sudo_cmd=""
    log "this dev Pi 5 (no ssh)"
    using_line "$bundle"
    if [ -d "$LOCAL_LV2_DIR" ]; then
        [ -w "$LOCAL_LV2_DIR" ] || sudo_cmd="sudo"
    else
        [ -w "$(dirname "$LOCAL_LV2_DIR")" ] || sudo_cmd="sudo"
    fi
    [ -z "$sudo_cmd" ] || echo "    (needs sudo to write to $LOCAL_LV2_DIR)"
    echo "    plugin -> $LOCAL_LV2_DIR/$BUNDLE_NAME"
    # shellcheck disable=SC2086  # $sudo_cmd is empty or the single word "sudo", by design
    run $sudo_cmd mkdir -p "$LOCAL_LV2_DIR"
    # shellcheck disable=SC2086
    run $sudo_cmd rm -rf "$LOCAL_LV2_DIR/$BUNDLE_NAME"
    # shellcheck disable=SC2086
    run $sudo_cmd cp -R "$bundle" "$LOCAL_LV2_DIR/"
    if [ -n "$INSTRUMENTS" ]; then
        echo "    instruments -> $LOCAL_DATA_DIR"
        run mkdir -p "$LOCAL_DATA_DIR"
        run rsync -a --protect-args "${INSTRUMENTS%/}/" "$LOCAL_DATA_DIR/"
    fi
    echo "    note: a PiPedal or MOD host running here rescans only after its own restart"
}

for target in "${TARGETS[@]}"; do
    if ! bundle="$(bundle_for "$target")"; then
        log "$target"
        skip "$target" "$(missing_build_hint "$target")"
        continue
    fi
    case "$target" in
        pistomp)  ssh_target="$PISTOMP" ;;
        zynthian) ssh_target="$ZYNTHIAN" ;;
        pipedal)  ssh_target="$PIPEDAL" ;;
        local)    ssh_target="" ;;
    esac
    if [ -n "$ssh_target" ] && ! reachable "$ssh_target"; then
        log "$target ($ssh_target)"
        skip "$target" "cannot reach $ssh_target (powered off, or no ssh key?)"
        continue
    fi
    case "$target" in
        pistomp)  deploy_pistomp  "$bundle" ;;
        zynthian) deploy_zynthian "$bundle" ;;
        pipedal)  deploy_pipedal  "$bundle" ;;
        local)    deploy_local    "$bundle" ;;
    esac
    DONE+=("$target")
done

log "Summary"
[ ${#DONE[@]} -eq 0 ] || printf '    deployed: %s\n' "${DONE[*]}"
if [ ${#SKIPPED[@]} -gt 0 ]; then
    echo "    skipped:"
    printf '      %s\n' "${SKIPPED[@]}"
    exit 1
fi
echo "    nothing skipped"
