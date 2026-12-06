#!/usr/bin/env bash
# 编译 VoiceBridgeiOS 并用 ldid 伪签名，通过 USB 安装到已越狱、装有 AppSync 的 iPhone。
# 适用于新版 Xcode 已无法直接部署的旧系统设备（如 iOS 16 的 iPhone 8 / 8 Plus / X）。
#
# 用法：
#   ./Scripts/install-ios-jailbroken.sh [--udid <UDID>] [--no-launch] [--ipa-only]
#
# 依赖：Xcode、ldid（brew install ldid）、pymobiledevice3（pipx install pymobiledevice3）
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${ROOT_DIR}/build/ios-jailbroken"
DERIVED_DIR="${OUT_DIR}/DerivedData"
PKG_DIR="${OUT_DIR}/pkg"
IPA_PATH="${OUT_DIR}/VoiceBridgeiOS.ipa"
ENTS_PATH="${OUT_DIR}/entitlements.plist"

UDID="${UDID:-}"
LAUNCH=1
INSTALL=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --udid) UDID="${2:?--udid 需要参数}"; shift 2 ;;
    --no-launch) LAUNCH=0; shift ;;
    --ipa-only) INSTALL=0; LAUNCH=0; shift ;;
    -h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 1 ;;
  esac
done

die() { echo "错误：$*" >&2; exit 1; }

command -v xcodebuild >/dev/null || die "未找到 xcodebuild，请安装 Xcode"
command -v ldid >/dev/null || die "未找到 ldid，请运行：brew install ldid"
if [[ ${INSTALL} -eq 1 ]]; then
  command -v pymobiledevice3 >/dev/null || die "未找到 pymobiledevice3，请运行：pipx install pymobiledevice3"
fi

# 读取 Local.xcconfig 中的 Team ID（仅用于写入伪签名的 entitlements，可为空）
TEAM_ID=""
if [[ -f "${ROOT_DIR}/Config/Local.xcconfig" ]]; then
  TEAM_ID="$(sed -n 's/^[[:space:]]*VOICEBRIDGE_TEAM_ID[[:space:]]*=[[:space:]]*\([A-Za-z0-9]*\).*/\1/p' "${ROOT_DIR}/Config/Local.xcconfig" | head -1)"
fi
TEAM_ID="${TEAM_ID:-0000000000}"

# 1. 选择设备
if [[ ${INSTALL} -eq 1 && -z "${UDID}" ]]; then
  UDIDS="$(pymobiledevice3 usbmux list --usb 2>/dev/null \
    | python3 -I -c 'import json,sys; [print(d["Identifier"], d.get("ProductType",""), d.get("ProductVersion",""), d.get("DeviceName","")) for d in json.load(sys.stdin)]')"
  COUNT="$(printf '%s' "${UDIDS}" | grep -c . || true)"
  [[ "${COUNT}" -eq 0 ]] && die "没有检测到通过 USB 连接的 iPhone（请确认已插线并点击“信任此电脑”）"
  if [[ "${COUNT}" -gt 1 ]]; then
    echo "${UDIDS}" >&2
    die "检测到多台设备，请用 --udid 指定"
  fi
  UDID="${UDIDS%% *}"
  echo "==> 目标设备：${UDIDS}"
fi

# 2. 编译不签名的 Release 版本
echo "==> 编译 VoiceBridgeiOS (Release, 不签名)…"
xcodebuild \
  -project "${ROOT_DIR}/VoiceBridge.xcodeproj" \
  -scheme VoiceBridgeiOS \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "${DERIVED_DIR}" \
  CODE_SIGNING_ALLOWED=NO \
  build -quiet

APP_SRC="${DERIVED_DIR}/Build/Products/Release-iphoneos/VoiceBridgeiOS.app"
[[ -d "${APP_SRC}" ]] || die "编译产物不存在：${APP_SRC}"

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "${APP_SRC}/Info.plist")"
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print MinimumOSVersion' "${APP_SRC}/Info.plist")"
echo "==> Bundle ID：${BUNDLE_ID}，最低系统：iOS ${MIN_OS}"

# 3. 伪签名并打包
cat > "${ENTS_PATH}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>application-identifier</key><string>${TEAM_ID}.${BUNDLE_ID}</string>
  <key>com.apple.developer.team-identifier</key><string>${TEAM_ID}</string>
  <key>get-task-allow</key><true/>
</dict>
</plist>
EOF

rm -rf "${PKG_DIR}" "${IPA_PATH}"
mkdir -p "${PKG_DIR}/Payload"
cp -R "${APP_SRC}" "${PKG_DIR}/Payload/"
APP_PKG="${PKG_DIR}/Payload/VoiceBridgeiOS.app"

# 先签内嵌的 framework / dylib，再签主程序
while IFS= read -r -d '' bin; do
  ldid -S "${bin}"
done < <(find "${APP_PKG}" -mindepth 1 \( -name '*.dylib' -o -path '*/Frameworks/*.framework' \) -print0)
ldid -S"${ENTS_PATH}" "${APP_PKG}/VoiceBridgeiOS"

(cd "${PKG_DIR}" && zip -qr "${IPA_PATH}" Payload)
echo "==> 已生成：${IPA_PATH}"

[[ ${INSTALL} -eq 1 ]] || exit 0

# 4. 安装（需要设备上装有 AppSync Unified）
# 挂载开发者磁盘镜像，以便结束旧进程和自动启动；失败不影响安装
pymobiledevice3 mounter auto-mount --udid "${UDID}" >/dev/null 2>&1 || true
# 旧版本仍在运行时覆盖安装会卡在上传之后，先结束它
pymobiledevice3 developer dvt pkill --udid "${UDID}" VoiceBridgeiOS >/dev/null 2>&1 || true

echo "==> 安装到 ${UDID}…"
if ! pymobiledevice3 apps install --udid "${UDID}" "${IPA_PATH}"; then
  die "安装失败。请确认手机已越狱并在 Sileo 中安装 AppSync Unified；或把 ${IPA_PATH} 用 TrollStore 安装"
fi

# 5. 启动（需要已挂载开发者磁盘镜像；失败不影响安装结果）
if [[ ${LAUNCH} -eq 1 ]]; then
  echo "==> 启动 App…"
  if ! pymobiledevice3 developer dvt launch --udid "${UDID}" "${BUNDLE_ID}"; then
    echo "提示：自动启动失败，请在手机上手动打开 VoiceBridge。" >&2
  fi
fi

echo "==> 完成"
