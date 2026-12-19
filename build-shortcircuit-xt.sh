#!/usr/bin/env bash
#
# Build Shortcircuit XT as LV2 for the Raspberry Pi devices. Build only - nothing is
# copied to a device here; deploy-shortcircuit-xt.sh does that.
#
# The LV2 is built from source as part of the Shortcircuit XT build
# (-DSCXT_BUILD_LV2=ON): Shortcircuit's own plugin code is compiled into scxt_lv2.so,
# like upstream builds its VST3. There is no .clap in the bundle and no CLAP is loaded
# at runtime.
#
# Usage:
#   ./build-shortcircuit-xt.sh               update submodules and build for the Pi 5
#   ./build-shortcircuit-xt.sh --pi4         build for the Pi 4 (cortex-a72) - the PiPedal
#   ./build-shortcircuit-xt.sh --pi5 --pi4   build both in one run
#   ./build-shortcircuit-xt.sh -?            this help
#
# Options:
#   --pi5             build for the Pi 5 (cortex-a76): pi-Stomp, Zynthian, dev Pi. The default.
#   --pi4             build for the Pi 4 (cortex-a72): the PiPedal. Not built unless asked for.
#   --generic         build untuned aarch64 code that runs on any 64-bit Pi
#   --deps            apt-get install the build dependencies
#   --no-deps         don't (the default; kept for symmetry with the old script)
#   --clean           remove this tuning's build folder first
#   --no-submodules   skip git submodule update
#   --with-clap       also build the plain CLAP next to the bundle
#   --deb             also make a .deb package in dist/
#   --deb-only        only make the .deb from an existing build, no compiling
#   --verbose         show all compiler output instead of the progress line
#   -?, -h, --help    this help
#
# Environment:
#   JOBS=4            parallel compile jobs (default: all cores)
#   SWAP_GB=6         size of the temporary swap file (default 6, 0 = none)
#   MAX_PARAMS=16     macro knobs as LV2 control ports (16 = part 1, 256 = all 16 parts)
#   DEB_LV2_DIR=DIR   LV2 folder the .deb installs into (default /usr/lib/lv2)
#
# Build and bundle folders, one per tuning, so the two never overwrite each other:
#   Pi 5      ignore/build-pi-a76      dist-linux-aarch64-a76/ShortcircuitXT.lv2
#   Pi 4      ignore/build-pi-a72      dist-linux-aarch64-a72/ShortcircuitXT.lv2
#   generic   ignore/build-pi-generic  dist-linux-aarch64-generic/ShortcircuitXT.lv2
#
# A temporary swap file is created for the build and removed again when the script
# ends (also on error or Ctrl+C). Needs sudo.

set -euo pipefail

cd "$(dirname "$(readlink -f "$0")")"
ROOT="$PWD"

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

DO_DEPS=0
DO_CLEAN=0
DO_SUBMODULES=1
WITH_CLAP=0
DO_DEB=0
DEB_ONLY=0
TUNINGS=()
JOBS="${JOBS:-$(nproc)}"
SWAP_GB="${SWAP_GB:-6}"
MAX_PARAMS="${MAX_PARAMS:-16}"
DEB_LV2_DIR="${DEB_LV2_DIR:-/usr/lib/lv2}"
BUNDLE_NAME="ShortcircuitXT.lv2"
SWAPFILE="/var/tmp/scxt_build.swap"
BUILD_LOG=""

while [ $# -gt 0 ]; do
    case "$1" in
        --pi5)           TUNINGS+=(a76) ;;
        --pi4)           TUNINGS+=(a72) ;;
        --generic)       TUNINGS+=(generic) ;;
        --deps)          DO_DEPS=1 ;;
        --no-deps)       DO_DEPS=0 ;;
        --clean)         DO_CLEAN=1 ;;
        --no-submodules) DO_SUBMODULES=0 ;;
        --with-clap)     WITH_CLAP=1 ;;
        --deb)           DO_DEB=1 ;;
        --deb-only)      DO_DEB=1; DEB_ONLY=1 ;;
        --verbose)       VERBOSE=1 ;;
        '-?'|-h|--help)  usage; exit 0 ;;
        *) echo "Unknown option: $1 (see -?)" >&2; exit 1 ;;
    esac
    shift
done

# No tuning asked for means the Pi 5 one. The Pi 4 build is never implied: it is only
# for the PiPedal, and building both by default would double every build.
[ ${#TUNINGS[@]} -gt 0 ] || TUNINGS=(a76)

[ "${DEB_LV2_DIR#/}" != "$DEB_LV2_DIR" ] || { echo "DEB_LV2_DIR must be an absolute path" >&2; exit 1; }

log() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

cpu_of()      { case "$1" in a76) echo cortex-a76 ;; a72) echo cortex-a72 ;; *) echo "" ;; esac; }
builddir_of() { echo "$ROOT/ignore/build-pi-$1"; }
dist_of()     { echo "$ROOT/dist-linux-aarch64-$1"; }
device_of()   { case "$1" in a76) echo "pi-Stomp, Zynthian, dev Pi" ;; a72) echo "PiPedal" ;; *) echo "any 64-bit Pi" ;; esac; }

fmt_time() {
    local sec=$1
    if [ "$sec" -lt 60 ]; then printf '%ds' "$sec"
    elif [ "$sec" -lt 3600 ]; then printf '%dm' $((sec / 60))
    else printf '%dh%02dm' $((sec / 3600)) $(((sec % 3600) / 60)); fi
}

# Run a ninja build showing one progress line (percentage, steps, time left) instead of
# all compiler output; the full output goes to $BUILD_LOG. --verbose shows it all.
progress_filter() {
    local line ndone total pct eta first_done=-1 t_first=0 t0=$SECONDS
    local re='^\[([0-9]+)/([0-9]+)\] '
    while IFS= read -r line; do
        [[ $line =~ $re ]] || continue
        ndone=${BASH_REMATCH[1]}; total=${BASH_REMATCH[2]}
        [ "$total" -gt 0 ] || continue
        if [ "$first_done" -lt 0 ]; then first_done=$ndone; t_first=$SECONDS; fi
        pct=$((ndone * 100 / total))
        eta="estimating..."
        if [ $((ndone - first_done)) -ge 5 ] && [ $SECONDS -gt "$t_first" ]; then
            eta="about $(fmt_time $(((total - ndone) * (SECONDS - t_first) / (ndone - first_done)))) left"
        fi
        printf '\r\033[K  Compiling: %3d%%  (%d/%d)  %s, running %s' \
            "$pct" "$ndone" "$total" "$eta" "$(fmt_time $((SECONDS - t0)))"
    done
    printf '\n'
}
build_with_progress() {
    mkdir -p "$(dirname "$BUILD_LOG")"
    if [ "${VERBOSE:-0}" = "1" ]; then
        "$@" 2>&1 | tee "$BUILD_LOG"
        return "${PIPESTATUS[0]}"
    fi
    local start=$SECONDS status
    set +e
    NINJA_STATUS="[%f/%t] " "$@" 2>&1 | tee "$BUILD_LOG" | progress_filter
    status=${PIPESTATUS[0]}
    set -e
    if [ "$status" != "0" ]; then
        echo "Build failed - last lines of $BUILD_LOG:" >&2
        grep -E "error|Error|FAILED" "$BUILD_LOG" | head -20 >&2 || true
        echo "..." >&2
        tail -n 30 "$BUILD_LOG" >&2
        return "$status"
    fi
    printf '\033[1A\r\033[K  Compiling: 100%%  done\n'
    echo "  Done in $(fmt_time $((SECONDS - start))) (full output: $BUILD_LOG)"
}

cleanup_swap() {
    if [ -f "$SWAPFILE" ]; then
        log "Removing temporary swap file"
        sudo swapoff "$SWAPFILE" 2>/dev/null || true
        sudo rm -f "$SWAPFILE"
    fi
}
add_swap() {
    trap cleanup_swap EXIT
    if ! grep -qx "$SWAPFILE" < <(swapon --show=NAME --noheadings); then
        log "Adding temporary ${SWAP_GB} GB swap file at $SWAPFILE"
        sudo fallocate -l "${SWAP_GB}G" "$SWAPFILE"
        sudo chmod 600 "$SWAPFILE"
        sudo mkswap "$SWAPFILE" >/dev/null
        sudo swapon "$SWAPFILE"
    fi
}

drop_stale_cache() {
    # CMake records the source and binary paths in CMakeCache.txt. Moving the checkout
    # (as ~/git -> ~/git/maarthome did) makes every later configure fail until it is gone.
    local build_dir="$1" cached
    [ -f "$build_dir/CMakeCache.txt" ] || return 0
    cached="$(sed -n 's/^CMAKE_HOME_DIRECTORY:INTERNAL=//p' "$build_dir/CMakeCache.txt" | head -1)"
    if [ -n "$cached" ] && [ "$cached" != "$ROOT" ]; then
        log "Build folder was configured for $cached, now $ROOT - removing it"
        rm -rf "$build_dir"
    fi
}

build_one() {
    local tuning="$1"
    local build_dir dist bundle cpu cpu_flags="" so ttlgen
    build_dir="$(builddir_of "$tuning")"
    dist="$(dist_of "$tuning")"
    bundle="$dist/$BUNDLE_NAME"
    cpu="$(cpu_of "$tuning")"
    BUILD_LOG="$ROOT/ignore/build-pi-$tuning.log"

    echo
    echo "############ $tuning build  ($(device_of "$tuning")) ############"

    [ "$DO_CLEAN" = "0" ] || { log "Removing $build_dir"; rm -rf "$build_dir"; }
    drop_stale_cache "$build_dir"

    if [ -n "$cpu" ] && [ "$(uname -m)" = "aarch64" ]; then
        if echo 'int main(){}' | "${CXX:-c++}" "-mcpu=$cpu" -x c++ -c - -o /dev/null 2>/dev/null; then
            cpu_flags="-mcpu=$cpu"
            log "Tuning for -mcpu=$cpu (needs that core or newer to run)"
        else
            log "The compiler does not accept -mcpu=$cpu, building generic"
        fi
    else
        log "Untuned build, runs on any 64-bit Pi"
    fi

    log "Configuring Shortcircuit XT with LV2"
    cmake -S "$ROOT" -B "$build_dir" -G Ninja -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_C_FLAGS="$cpu_flags" -DCMAKE_CXX_FLAGS="$cpu_flags" \
        -DSCXT_BUILD_LV2=ON -DSCXT_BUILD_VST3=OFF

    local targets=(scxt_lv2 scxt-lv2-ttl)
    [ "$WITH_CLAP" = "1" ] && targets+=(scxt_clapfirst_clap)
    log "Building ${targets[*]} with $JOBS jobs - the first build takes a long time on a Pi"
    build_with_progress cmake --build "$build_dir" --target "${targets[@]}" -j "$JOBS"

    so="$(find "$build_dir" -name scxt_lv2.so -type f | head -n1)"
    ttlgen="$(find "$build_dir" -name scxt-lv2-ttl -type f -perm -u+x | head -n1)"
    [ -n "$so" ] || die "scxt_lv2.so not found in $build_dir"
    [ -n "$ttlgen" ] || die "scxt-lv2-ttl not found in $build_dir"

    log "Assembling $bundle"
    rm -rf "$bundle"
    mkdir -p "$bundle"
    cp "$so" "$bundle/scxt_lv2.so"
    # tools to rename the knobs later, also on the Zynthian (see generate_ttl.sh)
    cp "$ttlgen" "$ROOT/generate_ttl.sh" "$bundle/"
    strip --strip-unneeded "$bundle/scxt_lv2.so" "$bundle/scxt-lv2-ttl" || true
    "$bundle/scxt-lv2-ttl" "$bundle/scxt_lv2.so" "$bundle" scxt_lv2.so "$MAX_PARAMS"

    # the MOD panel (pi-Stomp); other hosts ignore it
    cp -R "$ROOT/mod/modgui" "$bundle/"
    cp "$ROOT/mod/modgui.ttl" "$bundle/"
    printf '\n<https://github.com/maarthome/shortcircuit-xt#lv2> rdfs:seeAlso <modgui.ttl> .\n' >> "$bundle/manifest.ttl"
    # the panel's file browser asks the plugin for folder listings, so no list is made here
    rm -f "$bundle/instruments.txt"

    # the plain CLAP is only kept with --with-clap (an old copy confuses lv2ls)
    rm -f "$dist/Shortcircuit XT.clap"
    if [ "$WITH_CLAP" = "1" ]; then
        local clap
        clap="$(find "$build_dir" -name 'Shortcircuit XT.clap' -type f | head -n1)"
        [ -n "$clap" ] && cp "$clap" "$dist/Shortcircuit XT.clap"
    fi

    log "Checking the bundle with lv2ls"
    if command -v lv2ls >/dev/null; then
        # look at the new bundle only
        local check
        check="$(mktemp -d)"
        ln -s "$bundle" "$check/$BUNDLE_NAME"
        if grep -q 'maarthome/shortcircuit-xt' < <(LV2_PATH="$check" lv2ls); then
            echo "lv2ls finds: $(LV2_PATH="$check" lv2ls | grep 'maarthome/shortcircuit-xt')"
        else
            echo "WARNING: lv2ls does not list the plugin - check the .ttl files in $bundle" >&2
        fi
        rm -rf "$check"
    fi
    echo "Control ports: $(grep -c 'lv2:ControlPort' "$bundle/shortcircuit_xt.ttl")"
    du -sh "$bundle"
}

make_deb() {
    local tuning="$1"
    local bundle version pkg
    bundle="$(dist_of "$tuning")/$BUNDLE_NAME"
    [ -f "$bundle/scxt_lv2.so" ] || die "no $tuning build in $bundle - build first (without --deb-only)"
    version="1.0+$(date +%Y%m%d).$(git rev-parse --short HEAD)"
    pkg="$ROOT/dist/deb-root"
    log "Making the $tuning .deb (installs into $DEB_LV2_DIR)"
    rm -rf "$pkg"
    mkdir -p "$pkg/DEBIAN" "$pkg$DEB_LV2_DIR"
    cp -R "$bundle" "$pkg$DEB_LV2_DIR/"
    cat > "$pkg/DEBIAN/control" <<EOF
Package: shortcircuit-xt-lv2
Version: $version
Architecture: arm64
Maintainer: maarthome
Section: sound
Priority: optional
Depends: libc6, libstdc++6, libx11-6, libfreetype6, libfontconfig1
Description: Shortcircuit XT sampler as LV2 plugin ($tuning build)
 Built from source (maarthome/shortcircuit-xt, My_Changes branch) for MOD /
 pi-Stomp, Zynthian and other LV2 hosts.
 Tuning: $tuning$([ -n "$(cpu_of "$tuning")" ] && echo " (-mcpu=$(cpu_of "$tuning"), needs that core or newer)")
EOF
    cat > "$pkg/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
if command -v systemctl >/dev/null 2>&1; then
    for s in mod-host mod-ui; do
        systemctl is-active --quiet "$s" 2>/dev/null && systemctl restart "$s" || true
    done
fi
exit 0
EOF
    chmod 755 "$pkg/DEBIAN/postinst"
    mkdir -p "$ROOT/dist"
    dpkg-deb --root-owner-group --build "$pkg" \
        "$ROOT/dist/shortcircuit-xt-lv2_${version}_arm64-${tuning}.deb"
    rm -rf "$pkg"
}

if [ "$DEB_ONLY" != "1" ]; then
    if [ "$DO_DEPS" = "1" ]; then
        log "Installing build dependencies"
        sudo apt-get update
        sudo apt-get install -y build-essential cmake ninja-build git pkg-config \
            lv2-dev lilv-utils \
            libx11-dev libxext-dev libxrandr-dev libxinerama-dev libxcursor-dev \
            libfreetype-dev libfontconfig1-dev libasound2-dev libjack-jackd2-dev
    fi
    [ "$DO_SUBMODULES" = "0" ] || { log "Updating submodules"; git submodule update --init --recursive; }
    [ "$SWAP_GB" = "0" ] || add_swap
    for tuning in "${TUNINGS[@]}"; do
        build_one "$tuning"
    done
    [ "$SWAP_GB" = "0" ] || cleanup_swap
fi

if [ "$DO_DEB" = "1" ]; then
    for tuning in "${TUNINGS[@]}"; do
        make_deb "$tuning"
    done
fi

log "Done"
for tuning in "${TUNINGS[@]}"; do
    echo "    $tuning -> $(dist_of "$tuning")/$BUNDLE_NAME   ($(device_of "$tuning"))"
done
echo "    Nothing was copied to a device. Run ./deploy-shortcircuit-xt.sh for that."
