#!/usr/bin/env bash
set -euo pipefail

# macOS 客户端独立版本号（与鸿蒙端版本号分开管理；GitHub Release 标签请使用 macos-v${APP_VERSION}）
APP_VERSION="${APP_VERSION:-1.0.4}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

MODE="${1:-all}"
APP_DIR="$SCRIPT_DIR/dist/LanArk.app"
DMG_PATH="$SCRIPT_DIR/dist/LanArk-macOS-${APP_VERSION}.dmg"

if [ "$MODE" != "--dmg-only" ]; then
    # 如果本机未手动指定 SDKROOT 且使用的是 CommandLineTools，优先选用 MacOSX26 SDK（避免高版本 beta SDK 缺少 SwiftUIMacros 插件）
    if [ -z "${SDKROOT:-}" ] && [ "$(xcode-select -p 2>/dev/null || true)" = "/Library/Developer/CommandLineTools" ]; then
        MACOS26_SDK="$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk 2>/dev/null | sort -V | tail -n 1 || true)"
        if [ -n "$MACOS26_SDK" ]; then
            export SDKROOT="$MACOS26_SDK"
            echo "Using SDKROOT: $SDKROOT"
        fi
    fi

    echo "Building LanArk for macOS v${APP_VERSION} (release)..."
    swift build -c release

    BIN_PATH="$(swift build -c release --show-bin-path)/LanArk"

    rm -rf "$APP_DIR"
    mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

    cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/LanArk"
    chmod +x "$APP_DIR/Contents/MacOS/LanArk"

    if [ -f "$SCRIPT_DIR/Resources/AppIcon.icns" ]; then
        cp "$SCRIPT_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
    fi

    if [ -d "$SCRIPT_DIR/Resources/MangaPanelRFDETR.mlpackage" ]; then
        cp -R "$SCRIPT_DIR/Resources/MangaPanelRFDETR.mlpackage" "$APP_DIR/Contents/Resources/MangaPanelRFDETR.mlpackage"
    fi
    if [ -f "$SCRIPT_DIR/Resources/MangaPanelRFDETR.NOTICE" ]; then
        cp "$SCRIPT_DIR/Resources/MangaPanelRFDETR.NOTICE" "$APP_DIR/Contents/Resources/MangaPanelRFDETR.NOTICE"
    fi

    cat > "$APP_DIR/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>LanArk</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.lanark.macos</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>LanArk</string>
    <key>CFBundleDisplayName</key>
    <string>LanArk</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

    echo "Signing LanArk.app (ad-hoc local signature)..."
    codesign --force --deep --sign - "$APP_DIR"
else
    if [ ! -d "$APP_DIR" ]; then
        echo "Error: $APP_DIR not found. Run ./build_app.sh first." >&2
        exit 1
    fi
fi

if [ "$MODE" != "--no-dmg" ]; then
    echo "Packaging $(basename "$DMG_PATH")..."
    DMG_STAGING="$(mktemp -d "${TMPDIR:-/tmp}/lanark-dmg.XXXXXX")"
    trap 'rm -rf "$DMG_STAGING"' EXIT
    cp -R "$APP_DIR" "$DMG_STAGING/LanArk.app"
    ln -s /Applications "$DMG_STAGING/Applications"
    rm -f "$DMG_PATH"
    MACOS_MAJOR="$(sw_vers -productVersion 2>/dev/null | cut -d. -f1 || echo 0)"
    if [ "${MACOS_MAJOR:-0}" -ge 26 ]; then
        diskutil image create from \
            --volumeName "LanArk" \
            --format UDZO \
            "$DMG_STAGING" \
            "$DMG_PATH"
    else
        hdiutil create \
            -volname "LanArk" \
            -srcfolder "$DMG_STAGING" \
            -ov \
            -format UDZO \
            "$DMG_PATH"
    fi
    echo "Done! App bundle: $APP_DIR"
    echo "Done! DMG installer: $DMG_PATH"
    echo "GitHub Release tag suggestion: macos-v${APP_VERSION}"
else
    echo "Done! App bundle created at: $APP_DIR"
fi
