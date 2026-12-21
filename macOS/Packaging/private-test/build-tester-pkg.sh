#!/bin/bash
# Build the explicitly opted-in private ad-hoc package; never install it.
set -euo pipefail
(( $# == 2 )) || { echo 'usage: build-tester-pkg.sh EXACT_PRIVATE_APP NEW_OUTPUT.pkg' >&2; exit 64; }
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
source "$root/Packaging/identity.conf"
source "$root/Packaging/private-test/code-identity.sh"
app=$(cd "$1" && pwd -P)
output=$2
[[ $output == /* && ! -e $output && ! -L $output ]] || exit 64
profile=$(private_bundle_profile "$app")
package_identifier=$INSTALLER_APP_IDENTIFIER.private-m3-test.pkg
if [[ $profile == "limine" ]]; then
  package_identifier=$INSTALLER_APP_IDENTIFIER.private-limine-test.pkg
fi
[[ $(/usr/bin/plutil -extract AuroraPrivateExactBuild raw -o - "$app/Contents/Info.plist") == "true" ]] || exit 1
/usr/bin/codesign --verify --deep --strict "$app"
app_requirement=$(private_code_requirement "$app" "$INSTALLER_APP_IDENTIFIER")
helper="$app/Contents/Library/LaunchServices/$INSTALLER_HELPER_IDENTIFIER"
[[ $(/usr/bin/lipo -archs "$helper") == "arm64" ]] || exit 1
[[ $(/usr/bin/lipo -archs "$app/Contents/MacOS/AuroraInstaller") == "arm64" ]] || exit 1
helper_requirement=$(private_code_requirement "$helper" "$INSTALLER_HELPER_IDENTIFIER")
release_dir="$app/Contents/Resources/Release"
[[ -f "$release_dir/release.json" ]] || {
  echo "Missing root release descriptor: $release_dir/release.json" >&2
  exit 1
}
for descriptor in "$release_dir/release.json" "$release_dir/Profiles/"*/release.json; do
  [[ -f $descriptor ]] || continue
  [[ $(/usr/bin/plutil -extract helper_code_signing_requirement raw -o - "$descriptor") == "$helper_requirement" ]] || exit 1
done
[[ $(/usr/bin/plutil -extract EnvironmentVariables.OMARCHY_CLIENT_CODE_SIGNING_REQUIREMENT raw -o - "$app/Contents/Library/LaunchDaemons/$INSTALLER_HELPER_IDENTIFIER.plist") == "never" ]] || exit 1
/usr/bin/codesign --verify --strict -R="$app_requirement" "$app"
/usr/bin/codesign --verify --strict -R="$helper_requirement" "$helper"
version=$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")
build=$(/usr/bin/plutil -extract CFBundleVersion raw -o - "$app/Contents/Info.plist")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/root/Applications" "$work/root/Library/LaunchDaemons" "$work/root/Library/PrivilegedHelperTools" "$work/scripts"
/usr/bin/ditto "$app" "$work/root/Applications/$INSTALLER_APP_NAME.app"
staged_app="$work/root/Applications/$INSTALLER_APP_NAME.app"
plist="$work/root/Library/LaunchDaemons/$INSTALLER_HELPER_IDENTIFIER.plist"
/bin/bash "$root/Packaging/pkg/derive-daemon-plist" "$staged_app" "$plist" \
  "$work/root/Library/PrivilegedHelperTools/$INSTALLER_HELPER_IDENTIFIER" >/dev/null
/usr/bin/plutil -replace EnvironmentVariables.OMARCHY_CLIENT_CODE_SIGNING_REQUIREMENT \
  -string "$app_requirement" "$plist"
/bin/bash "$root/Packaging/private-test/render-identity.sh" "$root/Packaging/private-test/scripts/preinstall" "$work/scripts/preinstall"
/bin/bash "$root/Packaging/private-test/render-identity.sh" "$root/Packaging/private-test/scripts/postinstall" "$work/postinstall.template"
plist_digest=$(/usr/bin/shasum -a 256 "$plist")
plist_digest=${plist_digest%% *}
/usr/bin/sed \
  -e "s/@APP_HASH@/$(private_code_hash "$app")/g" \
  -e "s/@HELPER_HASH@/$(private_code_hash "$helper")/g" \
  -e "s/@PLIST_SHA256@/$plist_digest/g" \
  "$work/postinstall.template" > "$work/scripts/postinstall"
chmod 755 "$work/scripts/"*
chmod 755 "$work/root/Library/PrivilegedHelperTools"
chmod 644 "$plist"
/usr/bin/pkgbuild --analyze --root "$work/root" "$work/components.plist"
/usr/bin/plutil -replace 0.BundleIsRelocatable -bool false "$work/components.plist"
/usr/bin/pkgbuild --root "$work/root" --component-plist "$work/components.plist" \
  --scripts "$work/scripts" --identifier "$package_identifier" \
  --version "$version.$build" --install-location / --ownership recommended "$output"
echo "Private unsigned package: $output"
