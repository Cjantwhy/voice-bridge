#!/usr/bin/env bash
set -euo pipefail

INSTALL_PATH="/Library/Audio/Plug-Ins/HAL/VoiceBridgeDriver.driver"

if [[ -d "${INSTALL_PATH}" ]]; then
  echo "Removing ${INSTALL_PATH} (requires administrator privileges)..."
  sudo rm -rf "${INSTALL_PATH}"
  sudo killall -9 coreaudiod || true
  echo "✅ VoiceBridgeDriver removed."
else
  echo "VoiceBridgeDriver is not installed at ${INSTALL_PATH}."
fi
