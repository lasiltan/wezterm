#!/usr/bin/env bash
# Builds ios/build/WeztermCore.xcframework (device + simulator static libs).
set -euo pipefail
export PATH="$HOME/.cargo/bin:$PATH"
# Without it, C deps (OpenSSL, zstd) build for the SDK version and fail on older iOS.
export IPHONEOS_DEPLOYMENT_TARGET=18.0

IOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$IOS_DIR")"
HEADERS="$IOS_DIR/core/include"
OUT="$IOS_DIR/build/WeztermCore.xcframework"
LIB=libwezterm_ios_core.a

cd "$ROOT"
for t in aarch64-apple-ios aarch64-apple-ios-sim; do
  cargo build --release --target "$t" -p wezterm-ios-core
done

rm -rf "$OUT"
mkdir -p "$IOS_DIR/build"
xcodebuild -create-xcframework \
  -library "$ROOT/target/aarch64-apple-ios/release/$LIB" -headers "$HEADERS" \
  -library "$ROOT/target/aarch64-apple-ios-sim/release/$LIB" -headers "$HEADERS" \
  -output "$OUT"
