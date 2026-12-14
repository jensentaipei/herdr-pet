#!/bin/sh
# Build HerdrPet.app and HerdrPet.dmg into ./dist
#   ./package.sh [version]
set -e
cd "$(dirname "$0")"

APP_NAME="HerdrPet"
BUNDLE_ID="local.herdr-pet"
VERSION="${1:-0.1.0}"
MIN_MACOS="13.0"

DIST="dist"
BUILD="$DIST/build"
APP="$DIST/$APP_NAME.app"
DMG="$DIST/$APP_NAME-$VERSION.dmg"

rm -rf "$DIST"
mkdir -p "$BUILD"

echo "==> Compiling (arm64 + x86_64)"
swiftc -O -target "arm64-apple-macos$MIN_MACOS"  Sources/main.swift -o "$BUILD/herdr-pet-arm64"
swiftc -O -target "x86_64-apple-macos$MIN_MACOS" Sources/main.swift -o "$BUILD/herdr-pet-x86_64"
lipo -create "$BUILD/herdr-pet-arm64" "$BUILD/herdr-pet-x86_64" -output "$BUILD/herdr-pet"

echo "==> App icon"
ICONSET="$BUILD/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  "$BUILD/herdr-pet" render-icon "$ICONSET/icon_${size}x${size}.png" "$size"
  "$BUILD/herdr-pet" render-icon "$ICONSET/icon_${size}x${size}@2x.png" "$((size * 2))"
done
iconutil -c icns "$ICONSET" -o "$BUILD/AppIcon.icns"

echo "==> $APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/herdr-pet" "$APP/Contents/MacOS/herdr-pet"
cp "$BUILD/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp Resources/Herdr.icns "$APP/Contents/Resources/Herdr.icns"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>                 <string>$APP_NAME</string>
  <key>CFBundleDisplayName</key>          <string>$APP_NAME</string>
  <key>CFBundleIdentifier</key>           <string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key>           <string>herdr-pet</string>
  <key>CFBundleIconFile</key>             <string>AppIcon</string>
  <key>CFBundlePackageType</key>          <string>APPL</string>
  <key>CFBundleShortVersionString</key>   <string>$VERSION</string>
  <key>CFBundleVersion</key>              <string>$VERSION</string>
  <key>LSMinimumSystemVersion</key>       <string>$MIN_MACOS</string>
  <key>LSUIElement</key>                  <true/>
  <key>NSHighResolutionCapable</key>      <true/>
</dict>
</plist>
EOF
plutil -lint "$APP/Contents/Info.plist" >/dev/null

echo "==> Signing (ad-hoc)"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

echo "==> $DMG"
STAGE="$BUILD/dmg"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/安裝說明.txt" <<'EOF'
HerdrPet 安裝說明

1. 把 HerdrPet 拖到 Applications 資料夾。
2. 第一次打開：macOS 會說「無法驗證開發者」。
   到「系統設定 → 隱私權與安全性」，往下捲，按「強制打開」。
   （或在終端機執行：xattr -dr com.apple.quarantine /Applications/HerdrPet.app）
3. 打開後桌面會出現寵物（不會出現在 Dock）。
   它會問要不要幫 Claude Code / Codex 安裝 hooks，按「安裝」。
   已開著的 Claude / Codex session 要重開才會生效；Codex 還要在 Codex 裡核准新的 hooks。
4. 右鍵點寵物：切換 session、設定（寵物、大小）、Hooks、結束。

搭配 Herdr 使用時，點泡泡可以直接跳到對應的 session。
本工具非 Herdr 官方產品。
EOF
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

rm -rf "$BUILD"
echo "==> Done"
ls -lh "$DMG"
du -sh "$APP"
