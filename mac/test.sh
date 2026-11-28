#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$SCRIPT_DIR/build"
MODULE_CACHE="${SWIFT_MODULE_CACHE:-${TMPDIR:-/tmp}/swift-module-cache}"
mkdir -p "$BUILD_DIR" "$MODULE_CACHE"

swiftc -target arm64-apple-macos13.0 -module-cache-path "$MODULE_CACHE" \
  -import-objc-header "$SCRIPT_DIR/Sources/BridgingHeader.h" \
  "$SCRIPT_DIR"/Sources/{Config,StateMachine,Runtime,DDC}.swift \
  "$SCRIPT_DIR/Tests/main.swift" -o "$BUILD_DIR/kvm-display-switch-tests"

"$BUILD_DIR/kvm-display-switch-tests" "$SCRIPT_DIR/../tests/fixtures"
