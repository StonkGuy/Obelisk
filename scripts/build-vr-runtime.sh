#!/bin/bash
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "$(uname -m)" != arm64 ]]; then
    echo "The VR renderer helper currently requires Apple silicon." >&2
    exit 1
fi

VR_SOURCE="$PROJECT_ROOT/vr-runtime"
VR_BUILD="$PROJECT_ROOT/build/vr-runtime"
RENDERER_SOURCE="$VR_SOURCE/renderer/main.swift"
RS_NEON_SOURCE="$VR_SOURCE/renderer/rs_gf256_neon.c"
RS_NEON_HEADER="$VR_SOURCE/renderer/rs_gf256_neon.h"
RS_NEON_OBJ="$VR_BUILD/rs_gf256_neon.o"
RENDERER_BIN="$VR_BUILD/ObeliskVRRenderer"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
MINIMUM_MACOS="${MACOSX_DEPLOYMENT_TARGET:-26.4}"
BUILD_SETTINGS="$SDK_PATH|$MINIMUM_MACOS|${CONFIGURATION:-Debug}"
PREVIOUS_SETTINGS="$(cat "$VR_BUILD/settings" 2>/dev/null || true)"

mkdir -p "$VR_BUILD"
if [[ ! -f "$RS_NEON_OBJ" \
    || "$RS_NEON_SOURCE" -nt "$RS_NEON_OBJ" \
    || "$RS_NEON_HEADER" -nt "$RS_NEON_OBJ" \
    || "$0" -nt "$RS_NEON_OBJ" \
    || "$BUILD_SETTINGS" != "$PREVIOUS_SETTINGS" ]]; then
    echo "Building rs_gf256_neon.o..."
    xcrun --sdk macosx clang -arch arm64 "-mmacosx-version-min=$MINIMUM_MACOS" -O3 -c \
        "$RS_NEON_SOURCE" -o "$RS_NEON_OBJ"
fi

if [[ ! -x "$RENDERER_BIN" \
    || "$RENDERER_SOURCE" -nt "$RENDERER_BIN" \
    || "$RS_NEON_OBJ" -nt "$RENDERER_BIN" \
    || "$0" -nt "$RENDERER_BIN" \
    || "$BUILD_SETTINGS" != "$PREVIOUS_SETTINGS" ]]; then
    echo "Building ObeliskVRRenderer..."
    xcrun --sdk macosx swiftc -target "arm64-apple-macos$MINIMUM_MACOS" -O \
        "$RENDERER_SOURCE" "$RS_NEON_OBJ" -o "$RENDERER_BIN"
    printf '%s\n' "$BUILD_SETTINGS" > "$VR_BUILD/settings"
fi

HELPERS_DEST="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/VR"
RESOURCES_DEST="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/VRRuntime"
mkdir -p "$HELPERS_DEST" "$RESOURCES_DEST/openxr" "$RESOURCES_DEST/opencomposite" "$RESOURCES_DEST/steamvr"

cp "$RENDERER_BIN" "$HELPERS_DEST/ObeliskVRRenderer"
chmod +x "$HELPERS_DEST/ObeliskVRRenderer"

# Build native ALVR v20.14.1 bridge helper (Apple Vision Pro & universal ALVR support)
ALVR_MANIFEST="$PROJECT_ROOT/crates/alvr-bridge/Cargo.toml"
ALVR_BIN="$PROJECT_ROOT/crates/alvr-bridge/target/release/obelisk-alvr-bridge"
if [[ -f "$ALVR_MANIFEST" ]]; then
    if [[ ! -x "$ALVR_BIN" \
        || "$PROJECT_ROOT/crates/alvr-bridge/src/main.rs" -nt "$ALVR_BIN" \
        || "$ALVR_MANIFEST" -nt "$ALVR_BIN" ]]; then
        echo "Building ObeliskALVRBridge..."
        PATH="/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:$PATH" cargo build --release --manifest-path "$ALVR_MANIFEST"
    fi
    cp "$ALVR_BIN" "$HELPERS_DEST/ObeliskALVRBridge"
    chmod +x "$HELPERS_DEST/ObeliskALVRBridge"
fi

# Build native zero-OpenSSL Virtual Desktop LAN bridge helper
VD_DIR="$PROJECT_ROOT/vr-runtime/vd-bridge"
VD_BUILD_DIR="$PROJECT_ROOT/.build/vd-bridge"
VD_BIN="$VD_BUILD_DIR/ObeliskVDBridge"
if [[ -f "$VD_DIR/vd_bridge_main.cpp" ]]; then
    mkdir -p "$VD_BUILD_DIR"
    NEEDS_VD_BUILD=0
    if [[ ! -x "$VD_BIN" ]]; then
        NEEDS_VD_BUILD=1
    else
        for f in "$VD_DIR"/*.cpp "$VD_DIR"/*.h "$VD_DIR/third_party/lz4.c" "$VD_DIR/third_party/lz4.h" "$VD_DIR/third_party/xxhash.h"; do
            if [[ "$f" -nt "$VD_BIN" ]]; then
                NEEDS_VD_BUILD=1
                break
            fi
        done
    fi
    if [[ "$NEEDS_VD_BUILD" -eq 1 ]]; then
        echo "Building ObeliskVDBridge..."
        clang -O3 -arch arm64 -c "$VD_DIR/third_party/lz4.c" -o "$VD_BUILD_DIR/lz4.o"
        clang++ -std=c++20 -O3 -arch arm64 -I"$VD_DIR" \
            "$VD_DIR/vd_crypto_apple.cpp" \
            "$VD_DIR/vd_wire.cpp" \
            "$VD_DIR/vd_settings.cpp" \
            "$VD_DIR/vd_discovery.cpp" \
            "$VD_DIR/vd_accounts.cpp" \
            "$VD_DIR/vd_streamer_key.cpp" \
            "$VD_DIR/vd_channel.cpp" \
            "$VD_DIR/vd_bridge_main.cpp" \
            "$VD_BUILD_DIR/lz4.o" \
            -framework Security -framework CoreFoundation \
            -o "$VD_BIN"
    fi
    cp "$VD_BIN" "$HELPERS_DEST/ObeliskVDBridge"
    chmod +x "$HELPERS_DEST/ObeliskVDBridge"
fi

# Copy Windows VR runtime payloads (OpenXR, OpenComposite, SteamVR driver_vrmin)
cp "$VR_SOURCE/openxr/questvrbridge_openxr.dll" \
   "$VR_SOURCE/openxr/questvrbridge_openxr.json" \
   "$VR_SOURCE/openxr/questvrbridge_openxr32.dll" \
   "$VR_SOURCE/openxr/questvrbridge_openxr32.json" \
   "$RESOURCES_DEST/openxr/"
cp "$VR_SOURCE/opencomposite/vrclient_x64.dll" \
   "$VR_SOURCE/opencomposite/vrclient.dll" \
   "$VR_SOURCE/opencomposite/LICENSE-OpenComposite.txt" \
   "$RESOURCES_DEST/opencomposite/"
rm -rf "$RESOURCES_DEST/steamvr/driver_vrmin"
cp -R "$VR_SOURCE/steamvr/driver_vrmin" "$RESOURCES_DEST/steamvr/driver_vrmin"
cp "$VR_SOURCE/NOTICE.md" "$RESOURCES_DEST/NOTICE.md"

# Build virtual Quest headset microphone HAL plugin (VRminMic.driver, BlackHole 1-ch)
MIC_SOURCE="$VR_SOURCE/mic/BlackHole.c"
MIC_PLIST="$VR_SOURCE/mic/Info.plist"
MIC_STAGE="$VR_BUILD/VRminMic.driver"
MIC_BIN="$MIC_STAGE/Contents/MacOS/VRminMic"
if [[ -f "$MIC_SOURCE" && -f "$MIC_PLIST" ]]; then
    if [[ ! -x "$MIC_BIN" \
        || "$MIC_SOURCE" -nt "$MIC_BIN" \
        || "$MIC_PLIST" -nt "$MIC_BIN" \
        || "$0" -nt "$MIC_BIN" ]]; then
        echo "Building VRminMic.driver..."
        rm -rf "$MIC_STAGE"
        mkdir -p "$MIC_STAGE/Contents/MacOS" "$MIC_STAGE/Contents/Resources"
        xcrun --sdk macosx clang -bundle -arch arm64 -arch x86_64 -mmacosx-version-min=14.2 -O2 -w \
            -DkDriver_Name='"VRminMic"' \
            -DkPlugIn_BundleID='"com.thevermin.vrmin.mic"' \
            -DkPlugIn_Icon='"VRminMic.icns"' \
            -DkHas_Driver_Name_Format=0 \
            -DkDevice_Name='"VRmin Mic"' \
            -DkDevice2_Name='"VRmin Mic (Quest)"' \
            -DkManufacturer_Name='"VRmin"' \
            -DkDevice_HasInput=1 -DkDevice_HasOutput=0 \
            -DkDevice2_HasInput=0 -DkDevice2_HasOutput=1 -DkDevice2_IsHidden=1 \
            -DkNumber_Of_Channels=1 -DkCanBeDefaultSystemDevice=0 \
            "$MIC_SOURCE" -framework CoreAudio -framework CoreFoundation -framework Accelerate \
            -o "$MIC_BIN"
        cp "$MIC_PLIST" "$MIC_STAGE/Contents/Info.plist"
    fi
    rm -rf "$RESOURCES_DEST/VRminMic.driver"
    cp -R "$MIC_STAGE" "$RESOURCES_DEST/VRminMic.driver"
fi

IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:?A stable Apple signing identity is required}"
if [[ "$IDENTITY" == "-" ]]; then
    TIMESTAMP=--timestamp=none
    RUNTIME_FLAGS=()
else
    if [[ "${CONFIGURATION:-Debug}" == Release ]]; then TIMESTAMP=--timestamp; else TIMESTAMP=--timestamp=none; fi
    RUNTIME_FLAGS=(--options runtime)
fi
/usr/bin/codesign --force --sign "$IDENTITY" "$TIMESTAMP" "${RUNTIME_FLAGS[@]}" \
    --identifier com.zagrios.obelisk.vr-renderer \
    --entitlements "$PROJECT_ROOT/packaging/vr-renderer.entitlements" \
    "$HELPERS_DEST/ObeliskVRRenderer"
if [[ -x "$HELPERS_DEST/ObeliskALVRBridge" ]]; then
    /usr/bin/codesign --force --sign "$IDENTITY" "$TIMESTAMP" "${RUNTIME_FLAGS[@]}" \
        --identifier com.zagrios.obelisk.alvr-bridge \
        "$HELPERS_DEST/ObeliskALVRBridge"
fi
if [[ -x "$HELPERS_DEST/ObeliskVDBridge" ]]; then
    /usr/bin/codesign --force --sign "$IDENTITY" "$TIMESTAMP" "${RUNTIME_FLAGS[@]}" \
        --identifier com.zagrios.obelisk.vd-bridge \
        "$HELPERS_DEST/ObeliskVDBridge"
fi
if [[ -d "$RESOURCES_DEST/VRminMic.driver" ]]; then
    /usr/bin/codesign --force --sign "$IDENTITY" "$TIMESTAMP" "${RUNTIME_FLAGS[@]}" \
        --identifier com.thevermin.vrmin.mic \
        "$RESOURCES_DEST/VRminMic.driver"
fi
