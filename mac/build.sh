#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$SCRIPT_DIR/build"
mkdir -p "$BUILD_DIR"

swiftc -O \
  -import-objc-header "$SCRIPT_DIR/Sources/BridgingHeader.h" \
  -framework IOKit \
  -framework CoreFoundation \
  "$SCRIPT_DIR/Sources/DDC.swift" \
  "$SCRIPT_DIR/Sources/Config.swift" \
  "$SCRIPT_DIR/Sources/USBWatcher.swift" \
  "$SCRIPT_DIR/Sources/main.swift" \
  -o "$BUILD_DIR/kvm-display-switch"

echo "Built: $BUILD_DIR/kvm-display-switch"
