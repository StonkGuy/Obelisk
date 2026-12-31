#!/bin/bash
# Runs a Windows game through Voile's Linux engine (voile-lkd): voile-wine built for x86-64 Linux, which
# fexdarwin-run executes in native macOS processes. Starts the window server, Neptune's render server and the input
# service, then the game, and ends them when the game ends or this script is stopped. Every guest process follows
# this script (FEXDARWIN_SUPERVISOR_PID) and ends within half a second once it is gone.
#
# Usage: launch.sh RUNTIME HOME INSTALL CWD [OPTION]... -- EXECUTABLE [ARGUMENT]...
#   RUNTIME     the Linux engine runtime (engine/, graphics/, wine/, root/)
#   HOME        the guest's /home/user; the prefix is its prefix folder
#   INSTALL     the game's installation, seen as /opt/game
#   CWD         the guest working directory
#   EXECUTABLE  the guest path of the Windows program, which Wine starts with its arguments
# Options:
#   --graphics dxmt|d3dmetal  what renders the game's Direct3D (default dxmt)
#   --render-percent N        the share of the screen's pixels per axis that the game sees (default 100, all of them;
#                             wsd keeps it from 1 to 100): macOS scales the picture up to the screen
#   --metalfx-spatial on|off  whether wsd upscales lowered frames with MetalFX Spatial (default off)
#   --metalfx-framegen on|off whether wsd inserts interpolated frames with MetalFX Frame Generation (default off)
#   --metalfx-output-cap S    optional MetalFX output scale cap (or OBELISK_METALFX_OUTPUT_SCALE)
#   --headless on|off         whether wsd runs without creating a visible macOS window (default off, VR only)
#   --game-mode on|off        whether macOS turns Game Mode on while the game is full screen (default on)
#   --frame-rate N            the most frames a second wsd shows the game, the screen's refresh rate over a whole
#                             number of refreshes (default: every frame)
#   --max-drawables N         maximum CAMetalLayer drawable queue depth for wsd (e.g. 2 for low-latency)
#   --low-latency on|off      enables wsd low-latency mode
#   --metal-hud off|on|log    whether wsd enables Metal's Performance HUD (default off; also OBELISK_METAL_HUD=1 or
#                             OBELISK_METAL_HUD_LOG=1 for explicit opt-in)
#   --dxmt-msaa-discard on|off
#                             whether dxmt-native skips storing resolved MSAA buffers back to RAM
#   --quiet-logging on|off    suppress routine periodic frame/telemetry log writes while keeping errors
#   --x87-reduced-precision on|off
#                             run FEX x87 floating-point in hardware FP64 for 32-bit games (default off)
#   --program NAME            the file name of the game's program, for DXMT's per-game options
#   --bind GUEST=HOST[:ro]    a folder the guest also sees, at GUEST, whose parent exists in the root
#   --env NAME=VALUE          a variable of the guest
#   --pass NAME               this script's variable NAME, when set, as a variable of the guest
# OBELISK_APP_NAME names the game in the menu bar, the Dock and Cmd-Tab.
set -u
# The Steam host's discovery adapter is for macOS games; no process here needs it. On a Mac with SIP off, dyld also
# inserts it into the system tools this script runs (mkdir, tr, tail), which are arm64e and abort without that slice.
unset DYLD_INSERT_LIBRARIES
runtime=$1 home=$2 install=$3 cwd=$4
shift 4
graphics=dxmt wine_dir= render_percent= metalfx_spatial=off metalfx_framegen=off metalfx_output_cap=${OBELISK_METALFX_OUTPUT_SCALE:-} voice_processing=off headless=off game_mode=on frame_rate= max_drawables= low_latency=off metal_hud= program= dxmt_config=${DXMT_CONFIG:-} dxmt_msaa_discard= quiet_logging=off x87_reduced_precision=off wsd_immediate_present=${WSD_IMMEDIATE_PRESENT:-} binds= guest_env=()
case $(printf '%s' "${DXMT_MSAA_DISCARD_AFTER_RESOLVE:-}" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -d '[:space:]') in
1|on|true) dxmt_msaa_discard=1 ;;
0|off|false) dxmt_msaa_discard=0 ;;
esac
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    [ $# -ge 2 ] || exit 2
    case $1 in
    --graphics) graphics=$2 ;;
    --wine) wine_dir=$2 ;;
    --render-percent) render_percent=$2 ;;
    --metalfx-spatial) metalfx_spatial=$2 ;;
    --metalfx-framegen) metalfx_framegen=$2 ;;
    --metalfx-output-cap) metalfx_output_cap=$2 ;;
    --voice-processing) voice_processing=$2 ;;
    --headless) headless=$2 ;;
    --game-mode) game_mode=$2 ;;
    --frame-rate) frame_rate=$2 ;;
    --max-drawables)
        [[ $2 =~ ^[0-9]+$ ]] && [ "$2" -ge 1 ] || exit 2
        max_drawables=$2
        ;;
    --low-latency) low_latency=$2 ;;
    --metal-hud)
        case $2 in
        on|off|log) metal_hud=$2 ;;
        *) exit 2 ;;
        esac
        ;;
    --dxmt-msaa-discard)
        case $2 in
        on) dxmt_msaa_discard=1 ;;
        off) dxmt_msaa_discard=0 ;;
        *) exit 2 ;;
        esac
        ;;
    --quiet-logging)
        case $2 in
        on|off) quiet_logging=$2 ;;
        *) exit 2 ;;
        esac
        ;;
    --x87-reduced-precision)
        case $2 in
        on|off) x87_reduced_precision=$2 ;;
        *) exit 2 ;;
        esac
        ;;
    --program) program=$2 ;;
    --bind) binds="$binds;$2" ;;
    --env)
        case $2 in
        DXMT_CONFIG=*) dxmt_config=${2#DXMT_CONFIG=} ;;
        DXMT_MSAA_DISCARD_AFTER_RESOLVE=*)
            case $(printf '%s' "${2#DXMT_MSAA_DISCARD_AFTER_RESOLVE=}" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -d '[:space:]') in
            1|on|true) dxmt_msaa_discard=1 ;;
            0|off|false) dxmt_msaa_discard=0 ;;
            esac
            ;;
        WSD_IMMEDIATE_PRESENT=*) wsd_immediate_present=${2#WSD_IMMEDIATE_PRESENT=} ;;
        esac
        guest_env+=(--env "$2")
        ;;
    --pass)
        [[ $2 =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || exit 2
        [ -n "${!2+set}" ] && guest_env+=(--env "$2=${!2}")
        ;;
    *) exit 2 ;;
    esac
    shift 2
done
shift

# Disable Metal's Performance HUD by default so libMTLHud does not add an extra
# synchronous Metal command buffer per frame inside wsd; only re-enable it for
# wsd itself when explicitly opted in via --metal-hud or OBELISK_METAL_HUD*.
if [ -z "$metal_hud" ]; then
    hud_opt=$(printf '%s' "${OBELISK_METAL_HUD:-}" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -d '[:space:]')
    hud_log_opt=$(printf '%s' "${OBELISK_METAL_HUD_LOG:-}" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -d '[:space:]')
    case $hud_opt in
    1|true|on) metal_hud=on ;;
    *)
        case $hud_log_opt in
        1|true|on) metal_hud=log ;;
        esac
        ;;
    esac
fi
: "${metal_hud:=off}"
hud_env=()
case $metal_hud in
on)
    hud_env=(MTL_HUD_ENABLED=1 MTL_HUD_LOG_ENABLED=1 MTL_HUD_OPACITY=1 MTL_HUD_DISABLE_MENU_BAR=1)
    ;;
log)
    hud_env=(MTL_HUD_ENABLED=1 MTL_HUD_LOG_ENABLED=1 MTL_HUD_OPACITY=0 MTL_HUD_DISABLE_MENU_BAR=1)
    ;;
esac
unset MTL_HUD_ENABLED MTL_HUD_LOG_ENABLED MTL_HUD_OPACITY MTL_HUD_DISABLE_MENU_BAR

# The guest root has no time zone file: every program ran in UTC, and glibc looked for /etc/localtime again at each
# localtime() (about 80 times a second in ELDEN RING, 1.9 us each instead of 0.04). The rule that ends the Mac's zone
# file gives the guest the Mac's zone, unless the caller passed one.
case " ${guest_env[*]-} " in
*" TZ="*) ;;
*)
    tz=$(tail -n 1 /etc/localtime 2>/dev/null | LC_ALL=C tr -cd '[:print:]')
    [ -n "$tz" ] && guest_env+=(--env "TZ=$tz")
    ;;
esac

# Wine, the render server and D3DMetal keep a file open for each mapped resource. An app the Finder starts gets 256,
# which Wine outgrows: take up to 65536, as far as the hard limit and macOS allow. macOS refuses more than
# kern.maxfilesperproc, which is below 65536 on Macs with less memory.
files=$(ulimit -H -n)
{ [ "$files" = unlimited ] || [ "$files" -gt 65536 ]; } && files=65536
most=$(sysctl -n kern.maxfilesperproc 2>/dev/null)
[[ $most =~ ^[0-9]+$ ]] && [ "$most" -lt "$files" ] && files=$most
ulimit -S -n "$files" 2>/dev/null || ulimit -S -n 10240 2>/dev/null

# wsd and the render server bind UNIX sockets in a private folder; a relative path keeps them inside sun_path.
sockets_root=${TMPDIR:-/tmp}
sockets=obelisk-engine-$$
cd "$sockets_root" || exit 1
mkdir -m 700 "$sockets" || exit 1

helpers=()
game=
filter_pid=
err_fd=2
finish() {
    # Ending already: wsd stopped with a window still open asks the launcher to end the game, which must not run
    # this again or turn a game's own exit status into 143.
    trap '' TERM INT HUP
    [ -n "$game" ] && kill -TERM "$game" 2>/dev/null
    for helper in ${helpers[@]+"${helpers[@]}"}; do kill -TERM "$helper" 2>/dev/null; done
    # They end within a few milliseconds of SIGTERM; a helper still there after a second is killed.
    for _ in $(seq 1 20); do
        alive=
        for helper in ${helpers[@]+"${helpers[@]}"}; do kill -0 "$helper" 2>/dev/null && alive=1; done
        [ -z "$alive" ] && break
        sleep 0.05
    done
    for helper in ${helpers[@]+"${helpers[@]}"}; do kill -KILL "$helper" 2>/dev/null; done
    if [ "$err_fd" = 3 ]; then
        exec 3>&-
        err_fd=2
    fi
    if [ -n "$filter_pid" ]; then
        for _ in $(seq 1 10); do
            kill -0 "$filter_pid" 2>/dev/null || break
            sleep 0.05
        done
        kill -TERM "$filter_pid" 2>/dev/null || true
    fi
    rm -rf "${sockets_root:?}/$sockets"
}
trap 'finish; trap - EXIT; exit 143' TERM INT HUP
trap finish EXIT

if [ "$quiet_logging" = on ]; then
    export WSD_PERF_LOG=0
    export DXMT_LOG_LEVEL=err
    if mkfifo -m 600 "$sockets/stderr.fifo" 2>/dev/null; then
        LC_ALL=C awk '
            /^neptune unixlib wsi \(wsd\): [0-9]+ presents .*pacing timeouts 0, presents without fence 0, fence timeouts 0/ {
                split($0, a, " ")
                if ((a[5] + 0) > 3) next
            }
            /^neptune unixlib wsi \(wsd\): alive:/ { next }
            /\[libMTLHud\] Metric .* already exist/ { next }
            /virgl_render_server\[.*<Debug>: npt: shared: exported blob_id=/ { next }
            /^preloader: Warning: failed to reserve range / { next }
            /^warn:  (GetCurrentThread|SetThreadPriority) not implemented\.$/ { next }
            { print; fflush() }
        ' < "$sockets/stderr.fifo" >&2 &
        filter_pid=$!
        exec 3>"$sockets/stderr.fifo"
        err_fd=3
    fi
fi

# wsd runs from an application bundle named after the game: macOS takes the name in the menu bar, the Dock and
# Cmd-Tab from it (the game gives the icon). The bundle keeps one place per game, so Launch Services sees one app.
app_name=${OBELISK_APP_NAME:-Game}
app_name=${app_name//\//-}
app_id=$(printf '%s' "$app_name" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
app="$sockets_root/obelisk-apps/$app_id/$app_name.app"
mkdir -p "$app/Contents/MacOS" || exit 1
rm -f "$app/Contents/MacOS/wsd"
cp -c "$runtime/engine/wsd" "$app/Contents/MacOS/wsd" 2>/dev/null || cp "$runtime/engine/wsd" "$app/Contents/MacOS/wsd" || exit 1
xml_name=$(printf '%s' "$app_name" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')
# macOS turns Game Mode on for a full-screen app of the games category, unless the app says it does not support it.
game_mode_key=
[ "$game_mode" = off ] && game_mode_key=$'\n  <key>LSSupportsGameMode</key><false/>'
if [ "$headless" != on ] && [ "${WSD_HEADLESS:-}" = 1 ]; then
    headless=on
fi
headless_key=
[ "$headless" = on ] && headless_key=$'\n  <key>LSUIElement</key><true/>'
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>wsd</string>
  <key>CFBundleIdentifier</key><string>com.zagrios.obelisk.game.$app_id</string>
  <key>CFBundleName</key><string>$xml_name</string>
  <key>CFBundleDisplayName</key><string>$xml_name</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.games</string>$game_mode_key$headless_key
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
# macOS keeps what it read of a bundle at its first launch, and reads it again only once the bundle's folder has a
# newer date: with the Info.plist alone rewritten, a game kept the Game Mode of its first launch.
touch "$app"

# The render server runs from a helper bundle inside the game's, one per graphics backend: Metal keeps its compiled
# shaders per bundle identifier. Outside a bundle every render server shared one cache, and each start of DXMT's arm64
# server emptied what D3DMetal's Intel server had compiled there: ELDEN RING compiled its 7,500 Metal functions again,
# about 4 minutes, after every Rocket League start. The helper is in place before wsd starts: for a moment after an
# executable of the bundle starts, macOS refuses any new file in it (EPERM). Prints the path to run.
render_server() {
    local helper="$app/Contents/Helpers/$2.app"
    local server="$helper/Contents/MacOS/virgl_render_server"
    mkdir -p "$helper/Contents/MacOS" || return 1
    # A copy kept from one launch to the next keeps its Rosetta translation.
    if ! cmp -s "$1" "$server"; then
        rm -f "$server"
        cp -c "$1" "$server" 2>/dev/null || cp "$1" "$server" || return 1
    fi
    cat > "$helper/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>virgl_render_server</string>
  <key>CFBundleIdentifier</key><string>com.zagrios.obelisk.game.$app_id.$2</string>
  <key>CFBundleName</key><string>$xml_name</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSBackgroundOnly</key><true/>
</dict>
</plist>
PLIST
    # The Intel server starts at the game's first Direct3D call, inside Easy Anti-Cheat's window, and Rosetta
    # translates a new copy then: half a second. Have it translated now; it stops at the unknown option (9 ms once
    # translated).
    if [ "$2" = d3dmetal ]; then
        "$server" --obelisk-translate </dev/null >/dev/null 2>&1
    fi
    printf '%s\n' "$server"
}
if [ "$graphics" = d3dmetal ]; then
    render=$(render_server "$runtime/graphics/x86_64/libexec/virgl_render_server" d3dmetal) || exit 1
else
    render=$(render_server "$runtime/graphics/libexec/virgl_render_server" dxmt) || exit 1
fi

wsd_args=(--dir "$sockets")
[ -n "$render_percent" ] && wsd_args+=(--render-percent "$render_percent")
[ -n "$frame_rate" ] && wsd_args+=(--frame-rate "$frame_rate")
[ "$metalfx_spatial" = on ] && wsd_args+=(--metalfx-spatial)
[ "$metalfx_framegen" = on ] && wsd_args+=(--metalfx-framegen)
[ -n "$metalfx_output_cap" ] && wsd_args+=(--metalfx-output-cap "$metalfx_output_cap")
[ "$voice_processing" = on ] && wsd_args+=(--voice-processing)
[ "$low_latency" = on ] && wsd_args+=(--low-latency)
[ "$headless" = on ] && wsd_args+=(--headless)
(
    for kv in ${hud_env[@]+"${hud_env[@]}"}; do
        export "$kv"
    done
    [ "$headless" = on ] && export WSD_HEADLESS=1
    [ "$low_latency" = on ] && export WSD_LOW_LATENCY=1
    [ -n "$max_drawables" ] && export WSD_MAX_DRAWABLES="$max_drawables"
    [ -n "$wsd_immediate_present" ] && export WSD_IMMEDIATE_PRESENT="$wsd_immediate_present"
    exec "$app/Contents/MacOS/wsd" "${wsd_args[@]}" 2>&"$err_fd"
) &
helpers+=($!)
# A sign-in window or overlay can open its own Direct3D device while the game holds the first connection.
# Only processes of this launch share the render server and its private socket.
server_args=(--no-virgl --no-fork --multi-clients --socket-path "$sockets/vtest.sock")
if [ "$graphics" = d3dmetal ]; then
    # D3DMetal is an Intel library: the Intel render server runs it under Rosetta. d3dmetal-native loads the
    # runtime's D3DMetal, unmodified, from its absolute path. DMN_RESIDENCY_SET=0: the game's buffers are made
    # resident by each command buffer that uses them instead of being pinned for good in a residency set. ELDEN
    # RING's three 4 GiB upload buffers then no longer count as GPU memory (14.6 GB instead of 26.3 on average), the
    # pinned memory no longer peaks at 24 GB while it loads, and the frame rate and hitches stay the same.
    server="$runtime/graphics/x86_64"
    d3dmetal="$server/lib/libd3dmetal-native.dylib"
    RENDER_SERVER_EXEC_PATH="$render" NPT_BACKEND=d3dmetal DMN_RESIDENCY_SET=0 \
        NPT_TRUSTED_GUEST_ZEROCOPY="${NPT_TRUSTED_GUEST_ZEROCOPY:-1}" \
        NPT_D3D11_LIBRARY_PATH="$d3dmetal" NPT_DXGI_LIBRARY_PATH="$d3dmetal" NPT_D3D12_LIBRARY_PATH="$d3dmetal" \
        D3DMETAL_FRAMEWORK_PATH="$runtime/../lib/external/D3DMetal.framework" \
        "$server/bin/virgl_test_server" "${server_args[@]}" 2>&"$err_fd" &
else
    dxmt="$runtime/graphics/dxmt-native.framework/Versions/A/dxmt-native"
    if [ -n "${HOME:-}" ]; then
        dxmt_cache_dir="$HOME/Library/Caches/com.zagrios.obelisk/dxmt-cache/$app_id"
    else
        dxmt_cache_dir="$(getconf DARWIN_USER_CACHE_DIR)com.zagrios.obelisk/dxmt-cache/$app_id"
    fi
    mkdir -p "$dxmt_cache_dir" 2>/dev/null || true
    # DXMT runs outside the guest: it learns the game's program from here, and keeps its compiled shaders in a
    # persistent per-game cache rather than an ephemeral temp dir or a shared render-server cache.
    env ${program:+"DXMT_APP_NAME=$program"} \
        ${dxmt_config:+"DXMT_CONFIG=$dxmt_config"} \
        ${dxmt_msaa_discard:+"DXMT_MSAA_DISCARD_AFTER_RESOLVE=$dxmt_msaa_discard"} \
        DXMT_SHADER_CACHE_PATH="$dxmt_cache_dir" \
        NPT_TRUSTED_GUEST_ZEROCOPY="${NPT_TRUSTED_GUEST_ZEROCOPY:-1}" \
        RENDER_SERVER_EXEC_PATH="$render" NPT_BACKEND=dxmt \
        NPT_D3D11_LIBRARY_PATH="$dxmt" NPT_DXGI_LIBRARY_PATH="$dxmt" NPT_D3D12_LIBRARY_PATH="$dxmt" \
        "$runtime/graphics/bin/virgl_test_server" "${server_args[@]}" 2>&"$err_fd" &
fi
helpers+=($!)
# The input service gives the Mac's gamepads to Wine's Obelisk bus. A runtime without it starts the game without
# gamepads.
input=
if [ -x "$runtime/engine/obelisk-input" ]; then
    "$runtime/engine/obelisk-input" --dir "$sockets" 2>&"$err_fd" &
    helpers+=($!)
    input=1
fi
for _ in $(seq 1 100); do
    [ -S "$sockets/wsd.sock" ] && [ -S "$sockets/vtest.sock" ] && { [ -z "$input" ] || [ -S "$sockets/input.sock" ]; } &&
        break
    sleep 0.05
done

[ -n "$wine_dir" ] || wine_dir="$runtime/wine"
export FEXDARWIN_LKD=1 FEXDARWIN_ROOT="$runtime/root" FEXDARWIN_ROOT_RO=1 FEXDARWIN_SUPERVISOR_PID=$$
export FEXDARWIN_BIND="/opt/wine=$wine_dir:ro;/home/user=$home;/opt/game=$install;/run/obelisk=$sockets_root/$sockets$binds"
# wineserver writes the registry only when it exits: wait for it inside the guest before the game ends. Started
# with -p0, it stops Wine's own processes as soon as the game's last process ends, instead of 3 seconds later.
# For native Linux executables and scripts, make executable and execute directly under fexdarwin-run.
fex_args=(--cwd "$cwd")
[ "$x87_reduced_precision" = on ] && fex_args+=(--fex-config X87REDUCEDPRECISION=1)
"$runtime/engine/fexdarwin-run" "${fex_args[@]}" ${guest_env[@]+"${guest_env[@]}"} \
    /bin/sh -c '
        prog="$1"
        is_windows=0
        case "$prog" in
            *.exe|*.EXE|*.bat|*.BAT) is_windows=1 ;;
            *)
                if [ -f "$prog" ] && head -c 2 "$prog" 2>/dev/null | grep -q "^MZ"; then
                    is_windows=1
                fi
                ;;
        esac
        if [ "$is_windows" -eq 1 ]; then
            /opt/wine/bin/wineserver -p0
            /opt/wine/bin/wine "$@"
            status=$?
            /opt/wine/bin/wineserver -w
            exit $status
        else
            chmod +x "$prog" 2>/dev/null
            "$@"
            exit $?
        fi
    ' sh "$@" 2>&"$err_fd" &
game=$!
wait "$game"
status=$?
game=
exit "$status"
