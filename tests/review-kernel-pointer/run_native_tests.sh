#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
mkdir -p "$ROOT/.tmp"
BUILD_DIR=$(mktemp -d "$ROOT/.tmp/kernel-pointer-tests.XXXXXX")
trap 'rm -rf "$BUILD_DIR"' EXIT INT TERM

xcrun --sdk macosx clang -x objective-c -std=c11 -Wall -Wextra -Werror \
  "$ROOT/tests/review-kernel-pointer/KernelPointerTests.c" \
  -o "$BUILD_DIR/kernel-pointer-tests"

"$BUILD_DIR/kernel-pointer-tests"
