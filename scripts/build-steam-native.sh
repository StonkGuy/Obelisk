#!/bin/bash
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
if [[ "$(uname -m)" != arm64 ]]; then
    echo "The native Steam engine integration currently requires Apple silicon." >&2
    exit 1
fi
case "${CONFIGURATION:-Debug}" in
    Debug) PROFILE_NAME=dev; PROFILE_DIRECTORY=debug ;;
    Release) PROFILE_NAME=release; PROFILE_DIRECTORY=release ;;
    *) exit 1 ;;
esac
# Obelisk ships no Valve binary: a Steam game's download, or a launch that
# misses them, gets the pinned packages from Valve's CDN. Remove the payload earlier builds bundled.
rm -rf "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/SteamRuntime"
export CARGO_TARGET_DIR="$PROJECT_ROOT/build/steam-native-target"
cargo build --locked --manifest-path "$PROJECT_ROOT/crates/steam-native/Cargo.toml" \
    --workspace --bin obelisk-steam-host --lib --profile "$PROFILE_NAME" --target aarch64-apple-darwin
cargo build --locked --manifest-path "$PROJECT_ROOT/crates/steam-native/Cargo.toml" \
    -p obelisk-steam-native --bin obelisk-steam-sdk --profile "$PROFILE_NAME" --target x86_64-apple-darwin
cargo build --locked --manifest-path "$PROJECT_ROOT/crates/steam-native/Cargo.toml" \
    -p obelisk-steam-discovery-adapter --lib --profile "$PROFILE_NAME" --target x86_64-apple-darwin
ARM_BUILD="$CARGO_TARGET_DIR/aarch64-apple-darwin/$PROFILE_DIRECTORY"
INTEL_BUILD="$CARGO_TARGET_DIR/x86_64-apple-darwin/$PROFILE_DIRECTORY"
DESTINATION="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/SteamNative"
mkdir -p "$DESTINATION"
cp "$ARM_BUILD/obelisk-steam-host" "$DESTINATION/obelisk-steam-host"
# Remove the former diagnostic helper from incremental app builds.
rm -f "$DESTINATION/obelisk-steam-sdk-arm64"
cp "$INTEL_BUILD/obelisk-steam-sdk" "$DESTINATION/obelisk-steam-sdk-x86_64"
ADAPTER="$DESTINATION/libobelisk_steam_discovery_adapter.dylib"
/usr/bin/lipo -create "$ARM_BUILD/libobelisk_steam_discovery_adapter.dylib" \
    "$INTEL_BUILD/libobelisk_steam_discovery_adapter.dylib" -output "$ADAPTER"
IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:?A stable Apple signing identity is required}"
if [[ "$IDENTITY" == "-" ]]; then
    TIMESTAMP=--timestamp=none
    RUNTIME_FLAGS=()
else
    # Notarization needs a secure timestamp; Debug skips the round trip to Apple.
    if [[ "${CONFIGURATION:-Debug}" == Release ]]; then TIMESTAMP=--timestamp; else TIMESTAMP=--timestamp=none; fi
    RUNTIME_FLAGS=(--options runtime)
fi
/usr/bin/codesign --force --sign "$IDENTITY" "$TIMESTAMP" "${RUNTIME_FLAGS[@]}" \
    --identifier com.zagrios.obelisk.steam-host \
    --entitlements "$PROJECT_ROOT/packaging/steam-host.entitlements" "$DESTINATION/obelisk-steam-host"
/usr/bin/codesign --force --sign "$IDENTITY" "$TIMESTAMP" \
    --identifier com.zagrios.obelisk.steam-discovery "$ADAPTER"
/usr/bin/codesign --force --sign "$IDENTITY" "$TIMESTAMP" "${RUNTIME_FLAGS[@]}" \
    --identifier com.zagrios.obelisk.steam-sdk-x86_64 \
    --entitlements "$PROJECT_ROOT/packaging/steam-host.entitlements" \
    "$DESTINATION/obelisk-steam-sdk-x86_64"

# Opening this Intel-only app through LaunchServices lets macOS present its
# Rosetta installer. A direct --probe invocation never starts the app run loop.
ROSETTA_SOURCE="$PROJECT_ROOT/packaging/rosetta"
ROSETTA_BUILD="$PROJECT_ROOT/build/rosetta"
ROSETTA_APP="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/Obelisk Rosetta.app"
mkdir -p "$ROSETTA_BUILD" "$ROSETTA_APP/Contents/MacOS"
ROSETTA_EXECUTABLE="$ROSETTA_BUILD/ObeliskRosetta"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
MINIMUM_MACOS="${MACOSX_DEPLOYMENT_TARGET:-26.4}"
BUILD_SETTINGS="$SDK_PATH|$MINIMUM_MACOS"
PREVIOUS_SETTINGS="$(cat "$ROSETTA_BUILD/settings" 2>/dev/null || true)"
if [[ ! -f "$ROSETTA_EXECUTABLE" \
    || "$ROSETTA_SOURCE/main.m" -nt "$ROSETTA_EXECUTABLE" \
    || "$0" -nt "$ROSETTA_EXECUTABLE" \
    || "$BUILD_SETTINGS" != "$PREVIOUS_SETTINGS" ]]; then
    xcrun --sdk macosx clang -arch x86_64 -isysroot "$SDK_PATH" \
        "-mmacosx-version-min=$MINIMUM_MACOS" -fobjc-arc -O2 -Wall -Wextra -Werror \
        -framework AppKit "$ROSETTA_SOURCE/main.m" -o "$ROSETTA_EXECUTABLE"
    printf '%s\n' "$BUILD_SETTINGS" > "$ROSETTA_BUILD/settings"
fi
cp "$ROSETTA_EXECUTABLE" "$ROSETTA_APP/Contents/MacOS/ObeliskRosetta"
if ! cmp -s "$ROSETTA_SOURCE/Info.plist" "$ROSETTA_APP/Contents/Info.plist"; then
    cp "$ROSETTA_SOURCE/Info.plist" "$ROSETTA_APP/Contents/Info.plist"
fi
/usr/bin/codesign --force --sign "$IDENTITY" "$TIMESTAMP" "${RUNTIME_FLAGS[@]}" "$ROSETTA_APP"

# Universal Metal nil-resource guard dylib injected on Rosetta D3DMetal + DXR
# launches to strip nil entries from sparse resource/heap arrays before AGXMetal.
METAL_GUARD_SOURCE="$PROJECT_ROOT/packaging/metal-guard/metal_guard.m"
METAL_GUARD_BUILD="$PROJECT_ROOT/build/metal-guard"
METAL_GUARD_DYLIB="$METAL_GUARD_BUILD/libobelisk_metal_guard.dylib"
METAL_GUARD_DEST="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/libobelisk_metal_guard.dylib"
mkdir -p "$METAL_GUARD_BUILD"
METAL_GUARD_PREVIOUS="$(cat "$METAL_GUARD_BUILD/settings" 2>/dev/null || true)"
if [[ ! -f "$METAL_GUARD_DYLIB" \
    || "$METAL_GUARD_SOURCE" -nt "$METAL_GUARD_DYLIB" \
    || "$0" -nt "$METAL_GUARD_DYLIB" \
    || "$BUILD_SETTINGS" != "$METAL_GUARD_PREVIOUS" ]]; then
    xcrun --sdk macosx clang -arch arm64 -arch x86_64 -dynamiclib \
        -isysroot "$SDK_PATH" "-mmacosx-version-min=$MINIMUM_MACOS" \
        -fno-objc-arc -O2 -Wall -Wextra -Werror \
        -install_name "@rpath/libobelisk_metal_guard.dylib" \
        "$METAL_GUARD_SOURCE" -o "$METAL_GUARD_DYLIB"
    printf '%s\n' "$BUILD_SETTINGS" > "$METAL_GUARD_BUILD/settings"
fi
cp "$METAL_GUARD_DYLIB" "$METAL_GUARD_DEST"
/usr/bin/codesign --force --sign "$IDENTITY" "$TIMESTAMP" \
    --identifier com.zagrios.obelisk.metal-guard "$METAL_GUARD_DEST"
