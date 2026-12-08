#!/bin/bash
#
# 08_install_gamepad_fix.sh - Build and install the GCController gamepad bridge
#
# Fixes scrambled Xbox/modern controller inputs in Worms W.M.D by interposing
# IOHIDManager/IOHIDDevice calls and bridging Apple's GameController framework.
#

set -euo pipefail

SCRIPT_PATH="${BASH_SOURCE[0]}"
while [[ -L "$SCRIPT_PATH" ]]; do
    SCRIPT_DIR="$(cd -P "$(dirname "$SCRIPT_PATH")" && pwd)"
    SCRIPT_PATH="$(readlink "$SCRIPT_PATH")"
    [[ "$SCRIPT_PATH" != /* ]] && SCRIPT_PATH="$SCRIPT_DIR/$SCRIPT_PATH"
done
SCRIPT_DIR="$(cd -P "$(dirname "$SCRIPT_PATH")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
SRC_DIR="$ROOT_DIR/src"
TOOLS_DIR="$ROOT_DIR/tools"

MODE="install"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --build-only)
            MODE="build-only"
            shift
            ;;
        --install)
            MODE="install"
            shift
            ;;
        --help|-h)
            echo "Usage: $0 [--build-only|--install]"
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

if [[ -z "${BUILD_DIR:-}" ]]; then
    BUILD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/worms_gamepad_build.XXXXXX")
fi
export BUILD_DIR

# shellcheck disable=SC1091
source "$SCRIPT_DIR/logging.sh"
worms_log_init "08_install_gamepad_fix"
worms_debug_init

DYLIB_NAME="libworms_gamepad.dylib"
BUILT_DYLIB="$BUILD_DIR/$DYLIB_NAME"
INSTALL_ID="@executable_path/../Frameworks/$DYLIB_NAME"

build_gamepad_dylib() {
    local compiler sdk_path candidate built=false compiler_output=""
    local sdk_candidates=()

    mkdir -p "$BUILD_DIR"
    compiler=$(xcrun --toolchain default --sdk macosx --find clang++)
    sdk_path=$(xcrun --toolchain default --sdk macosx --show-sdk-path)

    sdk_candidates+=("$sdk_path")
    for candidate in "$(dirname "$sdk_path")"/MacOSX*.sdk; do
        [[ -d "$candidate" ]] || continue
        [[ "$(cd "$candidate" && pwd -P)" != "$(cd "$sdk_path" && pwd -P)" ]] || continue
        sdk_candidates+=("$candidate")
    done

    for sdk_path in "${sdk_candidates[@]}"; do
        echo "Gamepad build: SDK: $sdk_path"
        if compiler_output=$("$compiler" \
            -arch x86_64 \
            -isysroot "$sdk_path" \
            -mmacosx-version-min=10.13 \
            -std=c++11 \
            -fobjc-arc \
            -Wall -Wextra -Werror -O2 \
            -dynamiclib \
            -install_name "$INSTALL_ID" \
            -framework Cocoa \
            -framework CoreFoundation \
            -framework GameController \
            -framework IOKit \
            -o "$BUILT_DYLIB" \
            "$SRC_DIR/worms_gamepad.mm" 2>&1); then
            built=true
            break
        fi
        echo "Gamepad build: Trying another installed macOS SDK if available."
    done

    if ! "$built"; then
        echo "ERROR: Failed to compile $DYLIB_NAME" >&2
        if [[ -n "$compiler_output" ]]; then
            printf '%s\n' "$compiler_output" | sed 's/^/Gamepad build: /' >&2
        fi
        return 1
    fi
}

if [[ ! -f "$BUILT_DYLIB" ]]; then
    echo "=== Building Gamepad Compatibility Bridge (x86_64) ==="
    build_gamepad_dylib
fi

if [[ "$MODE" == "build-only" ]]; then
    echo "Gamepad bridge built at: $BUILT_DYLIB"
    exit 0
fi

# shellcheck disable=SC1091
source "$SCRIPT_DIR/common.sh"

GAME_APP="${GAME_APP:-$(worms_default_game_app)}"
worms_validate_game_app_for_mutation "$GAME_APP"

GAME_EXEC="$GAME_APP/Contents/MacOS/Worms W.M.D"
DEST_DYLIB="$GAME_APP/Contents/Frameworks/$DYLIB_NAME"

if [[ ! -f "$GAME_EXEC" ]]; then
    echo "ERROR: Main executable not found at: $GAME_EXEC" >&2
    exit 1
fi

echo "Installing $DYLIB_NAME into $GAME_APP/Contents/Frameworks/..."
cp -f "$BUILT_DYLIB" "$DEST_DYLIB"
chmod 755 "$DEST_DYLIB"

python3 "$TOOLS_DIR/inject_dylib.py" "$GAME_EXEC" "$INSTALL_ID"
echo "Gamepad compatibility bridge installed and linked."
