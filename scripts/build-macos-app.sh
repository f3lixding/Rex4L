#!/bin/sh
set -eu

if [ "$(uname -s)" != Darwin ]; then
    echo 'This script must be run on macOS.' >&2
    exit 1
fi

cd "$(dirname "$0")/.."
zig build -Doptimize=ReleaseFast -Dmacos-renderer=metal

# Install in the user's Applications folder so Spotlight can discover it.
app="$HOME/Applications/Rex4L.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp zig-out/bin/Rex4L "$app/Contents/MacOS/Rex4L"
cp assets/macos/Rex4L.icns "$app/Contents/Resources/Rex4L.icns"
cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Rex4L</string>
    <key>CFBundleDisplayName</key><string>Rex4L</string>
    <key>CFBundleIdentifier</key><string>com.github.f3lixding.Rex4L</string>
    <key>CFBundleExecutable</key><string>Rex4L</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>Rex4L.icns</string>
    <key>CFBundleVersion</key><string>1</string>
</dict>
</plist>
EOF

plutil -lint "$app/Contents/Info.plist"
printf 'Installed %s\n' "$app"
