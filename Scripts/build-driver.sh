#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${ROOT_DIR}/build"
BUNDLE_DIR="${OUT_DIR}/VoiceBridgeDriver.driver"
CONTENTS_DIR="${BUNDLE_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"

rm -rf "${BUNDLE_DIR}"
mkdir -p "${MACOS_DIR}"

clang \
  -arch arm64 \
  -mmacosx-version-min=14.0 \
  -bundle \
  -O2 \
  -Wall -Wextra -Werror \
  -fvisibility=hidden \
  -framework CoreFoundation \
  -framework CoreAudio \
  -o "${MACOS_DIR}/VoiceBridgeDriver" \
  "${ROOT_DIR}/Driver/VoiceBridgeDriver.c"

cp "${ROOT_DIR}/Driver/Info.plist" "${CONTENTS_DIR}/Info.plist"
codesign --force --sign - "${BUNDLE_DIR}"

echo "Built ${BUNDLE_DIR}"
