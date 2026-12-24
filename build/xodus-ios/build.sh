#!/bin/bash
# Build libmadeira_xodus.a (Xbox / Xodus auth, library, and MSIXVC downloader,
# app/Madeira/XboxLibrary.swift) for iOS arm64 and copy it to app/Madeira/,
# where the app target links it. The C interface is app/Madeira/MadeiraXodus.h.
set -euo pipefail

BUILD_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$BUILD_DIR/../.." && pwd)"
TARGET=aarch64-apple-ios
export IPHONEOS_DEPLOYMENT_TARGET=17.0

if [[ "${GITHUB_ACTIONS:-}" == true && -s "$REPO_ROOT/app/Madeira/libmadeira_xodus.a" ]]; then
    echo "Using the input-matched xodus iOS cache"
    exit 0
fi

cd "$BUILD_DIR"
if ! command -v protoc >/dev/null 2>&1; then
    brew install protobuf
fi
rustup target add "$TARGET"
cargo build --release --target "$TARGET"
cp "target/$TARGET/release/libmadeira_xodus.a" "$REPO_ROOT/app/Madeira/libmadeira_xodus.a"
echo "-> app/Madeira/libmadeira_xodus.a"
bash "$BUILD_DIR/dedupe-std.sh"
