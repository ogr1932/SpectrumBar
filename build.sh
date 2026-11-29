#!/bin/bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
APP_PATH=${1:-"$ROOT_DIR/build/SpectrumBar.app"}
if [[ "$APP_PATH" != /* ]]; then
  APP_PATH="$ROOT_DIR/$APP_PATH"
fi

if [[ -z "${DEVELOPER_DIR:-}" && -x /Library/Developer/CommandLineTools/usr/bin/swiftc ]]; then
  export DEVELOPER_DIR=/Library/Developer/CommandLineTools
fi

SWIFTC=$(xcrun --find swiftc)
SDK_PATH=$(xcrun --sdk macosx --show-sdk-path)
read -r -a ARCHES <<< "${ARCHS:-$(uname -m)}"
BUILD_DIR="$ROOT_DIR/build/objects"

mkdir -p "$BUILD_DIR" "$(dirname -- "$APP_PATH")"
for arch in "${ARCHES[@]}"; do
  case "$arch" in
    arm64|x86_64) ;;
    *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
  esac

  mkdir -p "$BUILD_DIR/$arch"
  "$SWIFTC" \
    -sdk "$SDK_PATH" \
    -target "$arch-apple-macosx14.2" \
    -module-cache-path "$BUILD_DIR/module-cache/$arch" \
    -O -j 1 -parse-as-library \
    "$ROOT_DIR/src/main.swift" \
    "$ROOT_DIR/src/ContentView.swift" \
    "$ROOT_DIR/src/SpectrumVisualization.swift" \
    "$ROOT_DIR/src/AudioCapture.swift" \
    "$ROOT_DIR/src/SpectrumProcessor.swift" \
    "$ROOT_DIR/src/SpectrumModel.swift" \
    -framework AppKit \
    -framework SwiftUI \
    -framework CoreAudio \
    -framework Accelerate \
    -framework AudioToolbox \
    -framework Combine \
    -o "$BUILD_DIR/$arch/SpectrumBar"
done

mkdir -p "$APP_PATH/Contents/MacOS"
if [[ "${#ARCHES[@]}" -eq 1 ]]; then
  cp "$BUILD_DIR/${ARCHES[0]}/SpectrumBar" "$APP_PATH/Contents/MacOS/SpectrumBar"
else
  binaries=()
  for arch in "${ARCHES[@]}"; do
    binaries+=("$BUILD_DIR/$arch/SpectrumBar")
  done
  lipo -create "${binaries[@]}" -output "$APP_PATH/Contents/MacOS/SpectrumBar"
fi

cp "$ROOT_DIR/src/Info.plist" "$APP_PATH/Contents/Info.plist"
printf 'APPL????' > "$APP_PATH/Contents/PkgInfo"
codesign --force --deep --sign - "$APP_PATH"
echo "Built $APP_PATH (${ARCHES[*]})"
