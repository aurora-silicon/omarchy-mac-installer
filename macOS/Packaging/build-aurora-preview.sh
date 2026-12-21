#!/bin/bash
# Builds an ad-hoc signed preview app that starts in the simulation.
# AURORA_FLAVOUR=omarchy (default) or aurora picks the front end;
# AURORA_PLAYGROUND=1 builds the release configuration with the simulation
# compiled in (see docs/making-a-flavour.md). Both are read by Package.swift.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
output="${1:-$root/build-aurora-preview}"
flavour="${AURORA_FLAVOUR:-omarchy}"
configuration=debug
[[ "${AURORA_PLAYGROUND:-}" != "1" ]] || configuration=release
case "$flavour" in
  aurora)
    name="Aurora Installer"
    bundle_id=org.aurorasilicon.installer.preview
    executable=AuroraInstallerPreview
    icon="$root/Packaging/AuroraInstaller.icns"
    ;;
  omarchy)
    name="Omarchy Installer"
    bundle_id=org.omarchy.installer.preview
    executable=OmarchyMacInstallerPreview
    icon="$root/Resources/Flavours/Omarchy/OmarchyInstaller.icns"
    ;;
  *)
    echo "Unknown AURORA_FLAVOUR: $flavour (aurora or omarchy)" >&2
    exit 1
    ;;
esac
[[ -f $icon ]] || { echo "Missing app icon: $icon" >&2; exit 1; }
export AURORA_FLAVOUR="$flavour"
if [[ -n ${XCODEBUILDMCP:-} ]]; then
  "$XCODEBUILDMCP" swift-package build --package-path "$root" --configuration "$configuration"
else
  xcrun swift build --package-path "$root" --configuration "$configuration"
fi
binary="$(cd "$root" && xcrun swift build --configuration "$configuration" --show-bin-path)/AuroraAppleInstallerApp"
app="$output/$name.app"
[[ ! -e $app ]] || { echo "Output already exists: $app" >&2; exit 1; }
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/$executable"
cp "$root/Resources/"*.png "$app/Contents/Resources/"
cp -R "$root/Resources/BrandSources" "$app/Contents/Resources/BrandSources"
cp -R "$root/Resources/DistributionLogos" "$app/Contents/Resources/DistributionLogos"
if [[ -d "$root/Resources/OmarchyI18n" ]]; then
  cp -R "$root/Resources/OmarchyI18n" "$app/Contents/Resources/OmarchyI18n"
fi
if [[ "$flavour" == "omarchy" && -d "$root/Resources/Flavours/Omarchy" ]]; then
  mkdir -p "$app/Contents/Resources/Flavours"
  cp -R "$root/Resources/Flavours/Omarchy" "$app/Contents/Resources/Flavours/Omarchy"
  for asset in "$root/Resources/Flavours/Omarchy/"*.png; do
    if [[ -e $asset ]]; then cp "$asset" "$app/Contents/Resources/"; fi
  done
fi
cp "$root/Design/Assets/MacBookPowerButton.png" "$root/Design/Assets/MacDesktopPowerButton.png" \
  "$app/Contents/Resources/"
icon_name="$(basename "$icon" .icns)"
cp "$icon" "$app/Contents/Resources/$icon_name.icns"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle_id</string>
<key>CFBundleExecutable</key><string>$executable</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundleDisplayName</key><string>$name</string>
<key>CFBundleIconFile</key><string>$icon_name</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>AuroraPreviewOnly</key><true/>
</dict></plist>
PLIST
codesign --force --sign - --timestamp=none "$app"
codesign --verify --deep --strict "$app"
printf '%s\n' "$app"
