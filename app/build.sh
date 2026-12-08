#!/bin/sh
# Builds Notch Pet.app beside this script. Needs Xcode or its command line tools.
set -e
cd "$(dirname "$0")"

APP="Notch Pet.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Notch Pet</string>
  <key>CFBundleDisplayName</key><string>Notch Pet</string>
  <key>CFBundleIdentifier</key><string>local.notch-pet</string>
  <key>CFBundleExecutable</key><string>NotchPet</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# The icon: the pet's own pixels, drawn once and kept beside this script.
if [ ! -f AppIcon.icns ]; then
  SET="AppIcon.iconset"
  rm -rf "$SET" && mkdir "$SET"
  swift make-icon.swift "$SET/icon_512x512@2x.png"
  for size in 16 32 128 256 512; do
    sips -z $size $size "$SET/icon_512x512@2x.png" --out "$SET/icon_${size}x${size}.png" >/dev/null
  done
  for size in 16 32 128 256; do
    double=$((size * 2))
    sips -z $double $double "$SET/icon_512x512@2x.png" --out "$SET/icon_${size}x${size}@2x.png" >/dev/null
  done
  iconutil -c icns "$SET" -o AppIcon.icns
  rm -rf "$SET"
fi
mkdir -p "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
  NotchPet.swift -o "$APP/Contents/MacOS/NotchPet"
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "Built $APP"
