#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$SCRIPT_DIR/build"
MODULE_CACHE="${SWIFT_MODULE_CACHE:-${TMPDIR:-/tmp}/swift-module-cache}"
mkdir -p "$BUILD_DIR" "$MODULE_CACHE"

swiftc -O -target arm64-apple-macos13.0 -module-cache-path "$MODULE_CACHE" \
  -import-objc-header "$SCRIPT_DIR/Sources/BridgingHeader.h" \
  "$SCRIPT_DIR"/Sources/*.swift -o "$BUILD_DIR/kvm-display-switch"

echo "Built: $BUILD_DIR/kvm-display-switch"
