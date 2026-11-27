#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="ClipV"
BUNDLE_ID="com.cm.clipv"
BUILD_DIR="${ROOT_DIR}/build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

MODE="release"
if [[ "${1:-}" == "--dev" ]]; then
    MODE="debug"
    shift
fi

echo "==> [1/4] 编译 ${MODE} 二进制..."
cd "${ROOT_DIR}"
swift build -c "${MODE}"
BIN_PATH="$(swift build -c "${MODE}" --show-bin-path)/${APP_NAME}"

echo "==> [2/4] 组装 ${APP_NAME}.app 应用包..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"
cp "${ROOT_DIR}/Info.plist" "${CONTENTS_DIR}/Info.plist"
printf "APPL????" > "${CONTENTS_DIR}/PkgInfo"

echo "==> [3/4] 生成高清应用图标 AppIcon.icns..."
ICONSET_DIR="${BUILD_DIR}/AppIcon.iconset"
rm -rf "${ICONSET_DIR}"
swift "${ROOT_DIR}/scripts/generate-icon.swift" "${ICONSET_DIR}"
iconutil -c icns "${ICONSET_DIR}" -o "${RESOURCES_DIR}/AppIcon.icns"
rm -rf "${ICONSET_DIR}"

echo "==> [4/4] 执行本地代码签名 (绑定 ${BUNDLE_ID})..."
codesign --force --deep --sign - --identifier "${BUNDLE_ID}" "${APP_BUNDLE}"

echo ""
echo "✅ 构建完成: ${APP_BUNDLE}"

if [[ "${1:-}" == "--install" ]]; then
    TARGET_APP="/Applications/${APP_NAME}.app"
    echo "==> 安装到 ${TARGET_APP}..."
    pkill -x "${APP_NAME}" 2>/dev/null || true
    rm -rf "${TARGET_APP}"
    cp -R "${APP_BUNDLE}" "${TARGET_APP}"
    # Ad-hoc 签名每次重编后二进制 CDHash 会变化，重置旧 TCC 记录避免系统设置出现「开关显示开启但实际失效」的假状态
    tccutil reset Accessibility "${BUNDLE_ID}" 2>/dev/null || true
    echo "✅ 已安装至 ${TARGET_APP}"
fi
