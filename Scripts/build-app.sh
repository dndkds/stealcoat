#!/bin/zsh
set -euo pipefail
root="${0:A:h:h}"
cd "$root"
swift build -c release --disable-sandbox
bin="$(swift build -c release --disable-sandbox --show-bin-path)"
out="$root/Build"
mkdir -p "$out"
stage="$(mktemp -d "$out/.stage.XXXXXXXX")"
app="$stage/Stealcoat.app"
installed="$out/Stealcoat.app"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/VenturaIconStudio" "$app/Contents/MacOS/StealcoatApp"
cp "$bin/VenturaIconStudioCLI" "$app/Contents/Resources/stealcoat-cli"
cp "$bin/IconStudioShortcut" "$app/Contents/Resources/"
cp "$bin/StealcoatSnapshotHelper" "$app/Contents/Resources/"
iconset="$stage/AppIcon.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    sips -s format png -z "$size" "$size" "$root/Assets/AppIcon.png" \
        --out "$iconset/icon_${size}x${size}.png" >/dev/null
    double_size=$((size * 2))
    sips -s format png -z "$double_size" "$double_size" "$root/Assets/AppIcon.png" \
        --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns -o "$app/Contents/Resources/AppIcon.icns" "$iconset"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.stealcoat</string>
<key>CFBundleName</key><string>Stealcoat</string>
<key>CFBundleDisplayName</key><string>Stealcoat</string>
<key>CFBundleExecutable</key><string>StealcoatApp</string>
<key>CFBundleVersion</key><string>4</string>
<key>CFBundleShortVersionString</key><string>1.0.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon.icns</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app/Contents/MacOS/StealcoatApp"
codesign --force --sign - "$app/Contents/Resources/stealcoat-cli"
codesign --force --sign - "$app/Contents/Resources/IconStudioShortcut"
codesign --force --sign - "$app/Contents/Resources/StealcoatSnapshotHelper"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
if [[ -e "$installed" ]]; then
    mv "$installed" "$stage/previous.app"
fi
if ! mv "$app" "$installed"; then
    if [[ -d "$stage/previous.app" ]]; then
        mv "$stage/previous.app" "$installed"
    fi
    exit 1
fi
cp "$bin/VenturaIconStudioCLI" "$out/ventura-icon-studio"
chmod 755 "$out/ventura-icon-studio"
codesign --force --sign - "$out/ventura-icon-studio"
codesign --verify --strict "$out/ventura-icon-studio"
cp "$bin/VenturaIconStudioCLI" "$out/stealcoat"
chmod 755 "$out/stealcoat"
codesign --force --sign - "$out/stealcoat"
codesign --verify --strict "$out/stealcoat"
print -r -- "$installed"
