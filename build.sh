#!/bin/bash
# 编译并打包成 VideoWallpaper.app（与本脚本同目录）。
set -euo pipefail
cd "$(dirname "$0")"
APP=VideoWallpaper.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# 最低系统 macOS 14（NSView.displayLink 是 14 才有的）。不写 -target 的话，编出来的程序只能在本机这一版系统及以上运行。
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 main.swift -o "$APP/Contents/MacOS/VideoWallpaper"
cp luma60.mp4 "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.videowallpaper</string>
  <key>CFBundleName</key><string>VideoWallpaper</string>
  <key>CFBundleExecutable</key><string>VideoWallpaper</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force -s - "$APP"
echo "built $APP"
