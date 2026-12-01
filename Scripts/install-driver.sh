#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILT_DRIVER="${ROOT_DIR}/build/VoiceBridgeDriver.driver"
INSTALL_PATH="/Library/Audio/Plug-Ins/HAL/VoiceBridgeDriver.driver"

if [[ ! -d "${BUILT_DRIVER}" ]]; then
  "${ROOT_DIR}/Scripts/build-driver.sh"
fi

echo "Installing VoiceBridgeDriver.driver to ${INSTALL_PATH} (requires administrator privileges)..."
sudo rm -rf "${INSTALL_PATH}"
sudo cp -R "${BUILT_DRIVER}" "${INSTALL_PATH}"
sudo chown -R root:wheel "${INSTALL_PATH}"

echo "Restarting coreaudiod..."
sudo killall -9 coreaudiod || true
sleep 2

if system_profiler SPAudioDataType | grep -q "VoiceBridge Mic"; then
  echo "✅ VoiceBridge Mic is active! You can now select it in System Settings and Voxt."
else
  echo "⚠️ Driver installed, waiting for CoreAudio refresh. Check System Settings -> Sound -> Input."
fi
