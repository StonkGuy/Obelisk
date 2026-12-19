#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOST_PKG="$PROJECT_ROOT/obelisk-host"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/obelisk-host-test.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
MIN_MACOS="26.4"

echo "==> 1. Strict C11 header syntax check"
/usr/bin/clang -x c -std=c11 -fsyntax-only -Wall -Wextra -Werror \
    "$HOST_PKG/Sources/CObeliskHost/include/ObeliskHost.h"

echo "==> 2. Compiling & running ObjC/Metal test suite (arm64, ARC, -Werror)"
OBJC_BIN="$TMP_ROOT/obelisk_host_objc_tests"
/usr/bin/clang -arch arm64 -isysroot "$SDK_PATH" "-mmacosx-version-min=$MIN_MACOS" \
    -fobjc-arc -O2 -Wall -Wextra -Werror \
    -I"$HOST_PKG/Sources/CObeliskHost/include" \
    "$HOST_PKG/Sources/CObeliskHost/ObeliskHostCore.m" \
    "$HOST_PKG/Sources/CObeliskHost/ObeliskScreenCache.m" \
    "$HOST_PKG/Sources/CObeliskHost/ObeliskAudioQueues.m" \
    "$HOST_PKG/Tests/ObeliskHostObjCTests/test_obelisk_host.m" \
    -framework Metal -framework MetalFX -framework QuartzCore \
    -framework AppKit -framework IOSurface -framework CoreGraphics \
    -framework CoreAudio -framework Foundation \
    -o "$OBJC_BIN"
"$OBJC_BIN"

echo "==> 3. Compiling & running Swift 6 strict self-test via swiftc"
OBJ_DIR="$TMP_ROOT/objs"
mkdir -p "$OBJ_DIR"
for src in ObeliskHostCore.m ObeliskScreenCache.m ObeliskAudioQueues.m; do
    /usr/bin/clang -c -arch arm64 -isysroot "$SDK_PATH" "-mmacosx-version-min=$MIN_MACOS" \
        -fobjc-arc -O2 -Wall -Wextra -Werror \
        -I"$HOST_PKG/Sources/CObeliskHost/include" \
        "$HOST_PKG/Sources/CObeliskHost/$src" \
        -o "$OBJ_DIR/${src%.m}.o"
done

SWIFT_MOD_DIR="$TMP_ROOT/swiftmod"
mkdir -p "$SWIFT_MOD_DIR"
/usr/bin/swiftc -target "arm64-apple-macos$MIN_MACOS" -swift-version 6 -strict-concurrency=complete \
    -parse-as-library -emit-module -emit-object -O \
    -module-name ObeliskHost \
    -I"$HOST_PKG/Sources/CObeliskHost/include" \
    "$HOST_PKG/Sources/ObeliskHost/ObeliskHost.swift" \
    -emit-module-path "$SWIFT_MOD_DIR/ObeliskHost.swiftmodule" \
    -o "$OBJ_DIR/ObeliskHost.o"

SWIFT_BIN="$TMP_ROOT/ObeliskHostSelfTest"
/usr/bin/swiftc -target "arm64-apple-macos$MIN_MACOS" -swift-version 6 -strict-concurrency=complete -O \
    -I"$HOST_PKG/Sources/CObeliskHost/include" \
    -I"$SWIFT_MOD_DIR" \
    "$HOST_PKG/Tests/ObeliskHostSelfTest/main.swift" \
    "$OBJ_DIR/ObeliskHost.o" \
    "$OBJ_DIR/ObeliskHostCore.o" \
    "$OBJ_DIR/ObeliskScreenCache.o" \
    "$OBJ_DIR/ObeliskAudioQueues.o" \
    -framework Metal -framework MetalFX -framework QuartzCore \
    -framework AppKit -framework IOSurface -framework CoreGraphics \
    -framework CoreAudio -framework Foundation \
    -o "$SWIFT_BIN"
"$SWIFT_BIN"

echo "==> 4. Building & running SwiftPM package (-j 4)"
/usr/bin/swift run --package-path "$HOST_PKG" --scratch-path "$TMP_ROOT/spm" -j 4 ObeliskHostSelfTest

if command -v cmake >/dev/null 2>&1; then
    echo "==> 5. Building & running CMake + CTest (-j 4)"
    cmake -S "$HOST_PKG" -B "$TMP_ROOT/cmake" -DCMAKE_OSX_ARCHITECTURES=arm64
    cmake --build "$TMP_ROOT/cmake" -j 4
    ctest --test-dir "$TMP_ROOT/cmake" --output-on-failure
else
    echo "==> 5. Skipped CMake (cmake not on PATH)"
fi

echo "==> 6. Verifying launch.sh HUD isolation & frame-rate forwarding"
LAUNCH_SH="$PROJECT_ROOT/crates/game-runtime/src/wine/linux_engine/launch.sh"
/bin/bash -n "$LAUNCH_SH"
MOCK_RT="$TMP_ROOT/runtime"
mkdir -p "$MOCK_RT/engine" "$MOCK_RT/graphics/bin" "$MOCK_RT/graphics/libexec" \
    "$MOCK_RT/wine" "$MOCK_RT/root" "$TMP_ROOT/home" "$TMP_ROOT/install"
cat <<'SH' > "$MOCK_RT/engine/wsd"
#!/bin/sh
printf '%s:%s\n' "${MTL_HUD_ENABLED-unset}" "${MTL_HUD_OPACITY-unset}" > "$OBELISK_TEST_ROOT/wsd-hud.txt"
printf '%s:%s\n' "${WSD_HEADLESS-unset}" "${WSD_MAX_DRAWABLES-unset}" > "$OBELISK_TEST_ROOT/wsd-env.txt"
printf '%s\n' "${WSD_IMMEDIATE_PRESENT-unset}" > "$OBELISK_TEST_ROOT/wsd-immediate.txt"
printf '%s\n' "$@" > "$OBELISK_TEST_ROOT/wsd-args.txt"
exec /usr/bin/nc -lU "$2/wsd.sock"
SH
cat <<'SH' > "$MOCK_RT/graphics/bin/virgl_test_server"
#!/bin/sh
printf '%s:%s\n' "${MTL_HUD_ENABLED-unset}" "${MTL_HUD_OPACITY-unset}" > "$OBELISK_TEST_ROOT/vtest-hud.txt"
printf '%s:%s\n' "${NPT_TRUSTED_GUEST_ZEROCOPY-unset}" "${DXMT_SHADER_CACHE_PATH-unset}" > "$OBELISK_TEST_ROOT/vtest-env.txt"
printf '%s\n' "${DXMT_MSAA_DISCARD_AFTER_RESOLVE-unset}" > "$OBELISK_TEST_ROOT/vtest-msaa.txt"
exec /usr/bin/nc -lU "$4"
SH
printf '#!/bin/sh\nexit 0\n' > "$MOCK_RT/graphics/libexec/virgl_render_server"
printf '#!/bin/sh\nexit 0\n' > "$MOCK_RT/engine/fexdarwin-run"
chmod +x "$MOCK_RT/engine/wsd" "$MOCK_RT/graphics/bin/virgl_test_server" \
    "$MOCK_RT/graphics/libexec/virgl_render_server" "$MOCK_RT/engine/fexdarwin-run"

env -i PATH=/usr/bin:/bin TMPDIR="$TMP_ROOT" OBELISK_TEST_ROOT="$TMP_ROOT" MTL_HUD_ENABLED=1 \
    /bin/bash "$LAUNCH_SH" "$MOCK_RT" "$TMP_ROOT/home" "$TMP_ROOT/install" /opt/game \
    --frame-rate 60 -- /opt/game/Game.exe
[ "$(cat "$TMP_ROOT/wsd-hud.txt")" = "unset:unset" ]
[ "$(cat "$TMP_ROOT/vtest-hud.txt")" = "unset:unset" ]
grep -qx -- "--frame-rate" "$TMP_ROOT/wsd-args.txt"
grep -qx -- "60" "$TMP_ROOT/wsd-args.txt"

env -i PATH=/usr/bin:/bin TMPDIR="$TMP_ROOT" OBELISK_TEST_ROOT="$TMP_ROOT" OBELISK_METAL_HUD=1 \
    /bin/bash "$LAUNCH_SH" "$MOCK_RT" "$TMP_ROOT/home" "$TMP_ROOT/install" /opt/game \
    -- /opt/game/Game.exe
[ "$(cat "$TMP_ROOT/wsd-hud.txt")" = "1:1" ]
[ "$(cat "$TMP_ROOT/vtest-hud.txt")" = "unset:unset" ]

env -i PATH=/usr/bin:/bin TMPDIR="$TMP_ROOT" OBELISK_TEST_ROOT="$TMP_ROOT" \
    /bin/bash "$LAUNCH_SH" "$MOCK_RT" "$TMP_ROOT/home" "$TMP_ROOT/install" /opt/game \
    --metal-hud log -- /opt/game/Game.exe
[ "$(cat "$TMP_ROOT/wsd-hud.txt")" = "1:0" ]
[ "$(cat "$TMP_ROOT/vtest-hud.txt")" = "unset:unset" ]

# M6: explicit --metal-hud off overrides inherited OBELISK_METAL_HUD*=1
env -i PATH=/usr/bin:/bin TMPDIR="$TMP_ROOT" OBELISK_TEST_ROOT="$TMP_ROOT" \
    OBELISK_METAL_HUD=1 OBELISK_METAL_HUD_LOG=1 \
    /bin/bash "$LAUNCH_SH" "$MOCK_RT" "$TMP_ROOT/home" "$TMP_ROOT/install" /opt/game \
    --metal-hud off -- /opt/game/Game.exe
[ "$(cat "$TMP_ROOT/wsd-hud.txt")" = "unset:unset" ]

# M6: mixed-case / whitespace OBELISK_METAL_HUD & H7: '=' in OBELISK_APP_NAME
env -i PATH=/usr/bin:/bin TMPDIR="$TMP_ROOT" OBELISK_TEST_ROOT="$TMP_ROOT" \
    OBELISK_METAL_HUD=" True " OBELISK_APP_NAME="Game=Test" \
    /bin/bash "$LAUNCH_SH" "$MOCK_RT" "$TMP_ROOT/home" "$TMP_ROOT/install" /opt/game \
    -- /opt/game/Game.exe
[ "$(cat "$TMP_ROOT/wsd-hud.txt")" = "1:1" ]
[ "$(cat "$TMP_ROOT/vtest-hud.txt")" = "unset:unset" ]

# Verify zero-copy, persistent DXMT shader cache, low-latency drawables, and VR headless
env -i PATH=/usr/bin:/bin HOME="$TMP_ROOT/userhome" TMPDIR="$TMP_ROOT" OBELISK_TEST_ROOT="$TMP_ROOT" \
    OBELISK_APP_NAME="VRChat" \
    /bin/bash "$LAUNCH_SH" "$MOCK_RT" "$TMP_ROOT/home" "$TMP_ROOT/install" /opt/game \
    --max-drawables 2 --headless on -- /opt/game/VRChat.exe
[ "$(cat "$TMP_ROOT/wsd-env.txt")" = "1:2" ]
grep -qx -- "--headless" "$TMP_ROOT/wsd-args.txt"
[ "$(cat "$TMP_ROOT/vtest-env.txt")" = "1:$TMP_ROOT/userhome/Library/Caches/com.zagrios.obelisk/dxmt-cache/VRChat" ]

# Verify WSD_HEADLESS=1 sets LSUIElement in Info.plist as well as --headless
env -i PATH=/usr/bin:/bin HOME="$TMP_ROOT/userhome" TMPDIR="$TMP_ROOT" OBELISK_TEST_ROOT="$TMP_ROOT" \
    OBELISK_APP_NAME="VRChatEnv" WSD_HEADLESS=1 \
    /bin/bash "$LAUNCH_SH" "$MOCK_RT" "$TMP_ROOT/home" "$TMP_ROOT/install" /opt/game \
    -- /opt/game/VRChat.exe
[ "$(cat "$TMP_ROOT/wsd-env.txt")" = "1:unset" ]
grep -qx -- "--headless" "$TMP_ROOT/wsd-args.txt"
grep -q "<key>LSUIElement</key><true/>" "$TMP_ROOT/obelisk-apps/VRChatEnv/VRChatEnv.app/Contents/Info.plist"

# Verify --dxmt-msaa-discard and --env DXMT_MSAA_DISCARD_AFTER_RESOLVE / WSD_IMMEDIATE_PRESENT forwarding
[ "$(cat "$TMP_ROOT/vtest-msaa.txt")" = "unset" ]
[ "$(cat "$TMP_ROOT/wsd-immediate.txt")" = "unset" ]

env -i PATH=/usr/bin:/bin HOME="$TMP_ROOT/userhome" TMPDIR="$TMP_ROOT" OBELISK_TEST_ROOT="$TMP_ROOT" \
    /bin/bash "$LAUNCH_SH" "$MOCK_RT" "$TMP_ROOT/home" "$TMP_ROOT/install" /opt/game \
    --dxmt-msaa-discard on --env WSD_IMMEDIATE_PRESENT=1 -- /opt/game/Game.exe
[ "$(cat "$TMP_ROOT/vtest-msaa.txt")" = "1" ]
[ "$(cat "$TMP_ROOT/wsd-immediate.txt")" = "1" ]

env -i PATH=/usr/bin:/bin HOME="$TMP_ROOT/userhome" TMPDIR="$TMP_ROOT" OBELISK_TEST_ROOT="$TMP_ROOT" \
    DXMT_MSAA_DISCARD_AFTER_RESOLVE=1 \
    /bin/bash "$LAUNCH_SH" "$MOCK_RT" "$TMP_ROOT/home" "$TMP_ROOT/install" /opt/game \
    --dxmt-msaa-discard off -- /opt/game/Game.exe
[ "$(cat "$TMP_ROOT/vtest-msaa.txt")" = "0" ]

env -i PATH=/usr/bin:/bin HOME="$TMP_ROOT/userhome" TMPDIR="$TMP_ROOT" OBELISK_TEST_ROOT="$TMP_ROOT" \
    /bin/bash "$LAUNCH_SH" "$MOCK_RT" "$TMP_ROOT/home" "$TMP_ROOT/install" /opt/game \
    --env DXMT_MSAA_DISCARD_AFTER_RESOLVE=1 -- /opt/game/Game.exe
[ "$(cat "$TMP_ROOT/vtest-msaa.txt")" = "1" ]

env -i PATH=/usr/bin:/bin HOME="$TMP_ROOT/userhome" TMPDIR="$TMP_ROOT" OBELISK_TEST_ROOT="$TMP_ROOT" \
    /bin/bash "$LAUNCH_SH" "$MOCK_RT" "$TMP_ROOT/home" "$TMP_ROOT/install" /opt/game \
    --dxmt-msaa-discard on --env DXMT_MSAA_DISCARD_AFTER_RESOLVE=true -- /opt/game/Game.exe
[ "$(cat "$TMP_ROOT/vtest-msaa.txt")" = "1" ]

env -i PATH=/usr/bin:/bin HOME="$TMP_ROOT/userhome" TMPDIR="$TMP_ROOT" OBELISK_TEST_ROOT="$TMP_ROOT" \
    /bin/bash "$LAUNCH_SH" "$MOCK_RT" "$TMP_ROOT/home" "$TMP_ROOT/install" /opt/game \
    --dxmt-msaa-discard on --env DXMT_MSAA_DISCARD_AFTER_RESOLVE=false -- /opt/game/Game.exe
[ "$(cat "$TMP_ROOT/vtest-msaa.txt")" = "0" ]

echo "[PASS] launch.sh HUD isolation & frame-rate forwarding"

if command -v cargo >/dev/null 2>&1 && cargo --version >/dev/null 2>&1; then
    echo "==> 7. Running cargo test -p game-runtime (-j 4)"
    cargo test --locked --manifest-path "$PROJECT_ROOT/Cargo.toml" -p game-runtime -j 4
else
    echo "==> 7. Skipped cargo test (cargo/rustup toolchain not available on this host)"
fi

echo "ALL OBELISK HOST VERIFICATIONS PASSED"
