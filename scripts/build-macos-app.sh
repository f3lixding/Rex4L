#!/bin/sh
set -eu

if [ "$(uname -s)" != Darwin ]; then
    echo 'This script must be run on macOS.' >&2
    exit 1
fi

if ! xcrun --sdk macosx --show-sdk-path >/dev/null 2>&1; then
    echo 'The macOS SDK is required. Run xcode-select --install, then rerun this script.' >&2
    exit 1
fi

brew_install() {
    if ! command -v brew >/dev/null 2>&1; then
        for bin in /opt/homebrew/bin /usr/local/bin; do
            if [ -x "$bin/brew" ]; then
                export PATH="$PATH:$bin"
                break
            fi
        done
    fi
    if ! command -v brew >/dev/null 2>&1; then
        printf 'Missing %s. Install Homebrew from https://brew.sh, then rerun this script.\n' "$1" >&2
        exit 1
    fi
    brew install "$1"
}

require_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        brew_install "$2"
    fi
    if ! command -v "$1" >/dev/null 2>&1; then
        printf '%s is not on PATH after installing %s. Check your Homebrew shell setup.\n' "$1" "$2" >&2
        exit 1
    fi
}

require_package() {
    if ! pkg-config --exists "$1"; then
        brew_install "$2"
    fi
    if ! pkg-config --print-errors --exists "$1"; then
        printf 'pkg-config cannot find %s after installing %s. Check your pkg-config search path.\n' "$1" "$2" >&2
        exit 1
    fi
}

require_command zig zig
require_command pkg-config pkgconf
require_package gtk4 gtk4
require_package lua lua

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
