#!/bin/bash

set -euo pipefail

fail() {
  echo "build-app: $*" >&2
  exit 1
}

usage() {
  echo "usage: build-app.sh RELEASE_DIRECTORY OUTPUT_DIRECTORY" >&2
  exit 64
}

(( $# == 2 )) || usage

script_directory="$({ cd "$(dirname "$0")" && pwd -P; })"
package_directory="$({ cd "$script_directory/.." && pwd -P; })"
release_directory="$({ cd "$1" && pwd -P; })"
output_directory="$2"
# shellcheck source=identity.conf
source "$script_directory/identity.conf"

[[ -d $release_directory && ! -L $release_directory ]] \
  || fail "release directory must be a real directory"
[[ $output_directory == /* ]] \
  || output_directory="$package_directory/$output_directory"

build_jobs="${AURORA_BUILD_JOBS:-10}"
[[ $build_jobs =~ ^[1-9][0-9]*$ ]] \
  || fail "AURORA_BUILD_JOBS must be a positive integer"
export CARGO_BUILD_JOBS="$build_jobs"

# The front end (Package.swift reads the same variable): picks the app icon.
# Resources/Flavours/Omarchy/ (including THIRD_PARTY_NOTICES-Omarchy.txt) is
# bundled in both flavours because Aurora compiles the shared Omarchy views and
# bundles OmarchyI18n.
export AURORA_FLAVOUR="${AURORA_FLAVOUR:-omarchy}"
omarchy_flavour_resources="$package_directory/Resources/Flavours/Omarchy"
case $AURORA_FLAVOUR in
  aurora)
    app_icon="$script_directory/AuroraInstaller.icns"
    ;;
  omarchy)
    app_icon="$omarchy_flavour_resources/OmarchyInstaller.icns"
    ;;
  *)
    fail "AURORA_FLAVOUR must be aurora or omarchy"
    ;;
esac
[[ -d $omarchy_flavour_resources ]] \
  || fail "flavour resources are missing: $omarchy_flavour_resources"
[[ -f $app_icon ]] || fail "flavour icon is missing: $app_icon"
app_icon_name="$(basename "$app_icon" .icns)"

default_enable_omarchy=0
[[ $AURORA_FLAVOUR != "omarchy" ]] || default_enable_omarchy=1
export AURORA_ENABLE_OMARCHY="${AURORA_ENABLE_OMARCHY-$default_enable_omarchy}"
[[ $AURORA_ENABLE_OMARCHY == "0" || $AURORA_ENABLE_OMARCHY == "1" ]] \
  || fail "AURORA_ENABLE_OMARCHY must be 0 or 1"

# Local payload support is compiled only in an explicitly requested debug test
# build. Release configuration always compiles it out.
build_configuration=release
# Empty outside local payload test builds; /bin/bash 3.2 (macOS) treats an
# empty array as unbound under set -u, so it is expanded with ${a[@]+...}.
swift_test_arguments=()
if [[ ${AURORA_LOCAL_PAYLOAD_TEST_BUILD:-0} == "1" ]]; then
  [[ ${AURORA_DEVELOPER_BUILD:-0} == "1" ]] \
    || fail "local payload test builds require a sealed developer build"
  build_configuration=debug
  swift_test_arguments=(-Xswiftc -O -Xswiftc -gnone)
fi

marketing_version="${AURORA_APP_VERSION:-0.2.0}"
# The app replaces a helper that reports another build, so a developer build
# defaults to its UTC build minute (YYMMDDHHMM): each one replaces the helper
# an earlier one left, without anyone tracking numbers by hand.
if [[ ${AURORA_DEVELOPER_BUILD:-0} == "1" ]]; then
  build_number="${AURORA_APP_BUILD_NUMBER:-$(date -u +%y%m%d%H%M)}"
else
  build_number="${AURORA_APP_BUILD_NUMBER:-27}"
fi
signing_identity="${AURORA_APP_SIGNING_IDENTITY:--}"
team_identifier="${AURORA_TEAM_ID:-}"

[[ $marketing_version =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9]+)*$ ]] \
  || fail "AURORA_APP_VERSION has an invalid format"
[[ $build_number =~ ^[1-9][0-9]*$ ]] \
  || fail "AURORA_APP_BUILD_NUMBER must be a positive integer"

app_identifier="$INSTALLER_APP_IDENTIFIER"
helper_identifier="$INSTALLER_HELPER_IDENTIFIER"
restore_image_identifier="$INSTALLER_RESTORE_IMAGE_IDENTIFIER"
app_name="$INSTALLER_APP_NAME.app"
app_executable_name="AuroraAppleInstallerApp"
packaged_executable_name="AuroraInstaller"
daemon_plist_name="$helper_identifier.plist"

if [[ $signing_identity == "-" ]]; then
  # Ad-hoc apps cannot register their helper. The developer package pins the
  # final app cdhash in its external root-owned daemon plist instead.
  client_requirement="never"
  helper_requirement="identifier \"$helper_identifier\""
  timestamp_arguments=(--timestamp=none)
else
  [[ $team_identifier =~ ^[A-Z0-9]{10}$ ]] \
    || fail "AURORA_TEAM_ID is required for named signing identities"
  client_requirement="anchor apple generic and identifier \"$app_identifier\" and certificate leaf[subject.OU] = \"$team_identifier\""
  helper_requirement="anchor apple generic and identifier \"$helper_identifier\" and certificate leaf[subject.OU] = \"$team_identifier\""
  if [[ $signing_identity == "Developer ID Application:"* ]]; then
    timestamp_arguments=(--timestamp)
  elif [[ $signing_identity =~ ^[0-9A-Fa-f]{40}$ ]] \
    && security find-identity -p codesigning -v \
      | grep -i "$signing_identity" | grep -q "Developer ID Application"; then
    # Signing by SHA-1 fingerprint (duplicate same-name certificates make
    # names ambiguous): resolve the certificate kind from the keychain so
    # Developer ID builds keep the secure timestamp notarization requires.
    timestamp_arguments=(--timestamp)
  else
    timestamp_arguments=(--timestamp=none)
  fi
fi

release_descriptor="$release_directory/release.json"
trust_root="$release_directory/trust-root.ed25519.pub"
sealed_catalog="$release_directory/catalog.json"
sealed_catalog_signature="$release_directory/catalog.json.sig"
[[ -f $release_descriptor && ! -L $release_descriptor ]] \
  || fail "release.json is missing or unsafe"
[[ -f $trust_root && ! -L $trust_root ]] \
  || fail "trust-root.ed25519.pub is missing or unsafe"
# Keep structural test builds usable, but explain what opening the raw app
# cannot do. Scripts consuming the final app path depend on stdout staying clean.
if [[ ${AURORA_PRIVATE_PLAIN_TEST:-0} != "1" && ${AURORA_PRIVATE_LIMINE_TEST:-0} != "1" ]]; then
  has_profiles=false
  for descriptor in "$release_directory"/Profiles/*/release.json; do
    if [[ -f $descriptor ]]; then
      has_profiles=true
      break
    fi
  done
  if [[ $has_profiles == false ]]; then
    echo "build-app: No distribution profiles found. All release channels will be unavailable." >&2
    echo "Prepare the release directory with scripts/prepare-distribution-release.py (see Release/README.md)." >&2
  fi
  if [[ $signing_identity == "-" ]]; then
    echo "build-app: Opening this ad-hoc app alone cannot start the helper for installs or bootloader updates." >&2
    if [[ ${AURORA_DEVELOPER_BUILD:-0} != "1" ]]; then
      echo "For local installation, prepare profiles with --sealed and rebuild with AURORA_DEVELOPER_BUILD=1." >&2
    fi
    echo "Run Packaging/build-developer-pkg.sh and install the resulting package (see Packaging/README.md)." >&2
  fi
fi
(( $(stat -f %z "$release_descriptor") <= 65536 )) \
  || fail "release.json exceeds 65536 bytes"
(( $(stat -f %z "$trust_root") == 32 )) \
  || fail "trust-root.ed25519.pub must contain exactly 32 bytes"

[[ ${AURORA_PRIVATE_PLAIN_TEST:-0} != "1" || ${AURORA_PRIVATE_LIMINE_TEST:-0} != "1" ]] \
  || fail "private plain and Limine profiles are mutually exclusive"
[[ ${AURORA_DEVELOPER_BUILD:-0} != "1" \
  || ( ${AURORA_PRIVATE_PLAIN_TEST:-0} != "1" && ${AURORA_PRIVATE_LIMINE_TEST:-0} != "1" ) ]] \
  || fail "the developer build cannot also be a private profile"
sealed_catalog_available=false
if [[ -e $sealed_catalog || -L $sealed_catalog \
  || -e $sealed_catalog_signature || -L $sealed_catalog_signature ]]; then
  if [[ ! -f $sealed_catalog || -L $sealed_catalog ]]; then
    fail "catalog.json is missing or unsafe"
  fi
  if [[ ! -f $sealed_catalog_signature || -L $sealed_catalog_signature ]]; then
    fail "catalog.json.sig is missing or unsafe"
  fi
  catalog_size="$(stat -f %z "$sealed_catalog")"
  if (( catalog_size <= 0 || catalog_size > 1048576 )); then
    fail "catalog.json is empty or exceeds 1048576 bytes"
  fi
  if (( $(stat -f %z "$sealed_catalog_signature") != 64 )); then
    fail "catalog.json.sig must contain exactly 64 bytes"
  fi
  sealed_catalog_available=true
fi

if [[ ${AURORA_PRIVATE_LIMINE_TEST:-0} == "1" && $sealed_catalog_available != "true" ]]; then
  fail "private Limine builds require a sealed private catalog"
fi
# A developer catalog can admit Macs no public catalog does, so it must never
# reach a developer build over the network.
if [[ ${AURORA_DEVELOPER_BUILD:-0} == "1" && $sealed_catalog_available != "true" ]]; then
  fail "developer builds require a sealed developer catalog"
fi
if [[ ${AURORA_OFFLINE_BUILD:-0} == "1" && $sealed_catalog_available != "true" ]]; then
  fail "offline builds require a sealed catalog"
fi

# Catalogs are signed, so refuse mismatched staged resources before building.
# The app offers Omarchy exactly when it carries Omarchy's verified profile:
# the Omarchy flavour always enables it (Package.swift), and an enabled
# Omarchy without its profile could only fail at Install.
omarchy_profile="$release_directory/Profiles/omarchy-hyprland"
if [[ $AURORA_ENABLE_OMARCHY == "1" ]]; then
  [[ -d $omarchy_profile && ! -L $omarchy_profile && -f $omarchy_profile/release.json ]] \
    || fail "AURORA_ENABLE_OMARCHY=1 requires the omarchy-hyprland profile"
else
  [[ $AURORA_FLAVOUR != "omarchy" ]] \
    || fail "the Omarchy flavour requires AURORA_ENABLE_OMARCHY=1"
  python3 - "$release_directory" <<'PYPROFILES'
import json
from pathlib import Path
import sys

release = Path(sys.argv[1])
profiles = release / "Profiles"
if (profiles / "omarchy-hyprland").exists() or (profiles / "omarchy-hyprland").is_symlink():
    raise SystemExit("Omarchy profile requires AURORA_ENABLE_OMARCHY=1")
for catalog in (release / "catalog.json", *profiles.glob("*/catalog.json")):
    if catalog.is_file():
        if any(model.get("installationProfile") == "omarchy-hyprland"
               for model in json.loads(catalog.read_bytes())["models"]):
            raise SystemExit(f"Omarchy catalog requires AURORA_ENABLE_OMARCHY=1: {catalog}")
PYPROFILES
fi

descriptor_schema="$(plutil -extract schema_version raw -o - "$release_descriptor")"
descriptor_service="$(plutil -extract helper_mach_service_name raw -o - "$release_descriptor")"
descriptor_requirement="$(plutil -extract helper_code_signing_requirement raw -o - "$release_descriptor")"
descriptor_fingerprint="$(plutil -extract trust_root_fingerprint raw -o - "$release_descriptor")"
if [[ $descriptor_schema != "3" ]]; then
  fail "release.json schema_version must be 3"
fi
release_channels=(stable rc testing edge)
default_channels=(stable rc testing)
descriptor_default_channel="$(plutil -extract default_channel raw -o - "$release_descriptor")"
descriptor_channel_keys="$(plutil -extract channels raw -o - "$release_descriptor" | sort | tr '\n' ' ')"
# The runtime reads a three-channel descriptor as a legacy development feed.
if [[ $descriptor_channel_keys == "edge rc stable " ]]; then
  release_channels=(stable rc edge)
  default_channels=(stable rc edge)
fi
if [[ $descriptor_channel_keys != "$(printf '%s\n' "${release_channels[@]}" | sort | tr '\n' ' ')" ]]; then
  fail "release.json must name exactly the channels: ${release_channels[*]}"
fi
if [[ " ${default_channels[*]} " != *" $descriptor_default_channel "* ]]; then
  fail "release.json default_channel must be one of: ${default_channels[*]}"
fi
descriptor_urls=" "
for release_channel in "${release_channels[@]}"; do
  descriptor_url="$(plutil -extract "channels.$release_channel.catalog_url" raw -o - "$release_descriptor")"
  if [[ $descriptor_url != https://?*/?* ]]; then
    fail "release.json channel URLs must be https with a host and a path"
  fi
  # Two channels pointing at one object would silently erase the separation
  # between what testers see and what everyone else installs.
  if [[ $descriptor_urls == *" $descriptor_url "* ]]; then
    fail "release.json channels must not share a URL"
  fi
  descriptor_urls+="$descriptor_url "
done
if [[ $descriptor_service != "$helper_identifier" ]]; then
  fail "release.json helper service does not match the compiled product"
fi
if [[ $descriptor_requirement != "$helper_requirement" ]]; then
  fail "release.json helper signing requirement does not match this build"
fi
actual_fingerprint="sha256:$(/usr/bin/shasum -a 256 "$trust_root" | awk '{print $1}')"
if [[ $descriptor_fingerprint != "$actual_fingerprint" ]]; then
  fail "release.json trust root fingerprint does not match the public key"
fi

restore_image_source="$package_directory/RestoreImage/bin/omarchy-restore-image"
python3 "$package_directory/RestoreImage/verify-build.py" >/dev/null \
  || fail "the restore-image decoder differs from its recorded build"

mkdir -p "$output_directory"
final_app="$output_directory/$app_name"
[[ ! -e $final_app ]] \
  || fail "refusing to overwrite existing app: $final_app"

recovery_template="${AURORA_RECOVERY_TEMPLATE:-}"
if [[ -z $recovery_template ]]; then
  "$package_directory/Recovery/build-recovery.sh" "$output_directory/recovery-template"
  recovery_template="$output_directory/recovery-template/$INSTALLER_RECOVERY_APP_NAME.app"
fi
[[ -d $recovery_template && ! -L $recovery_template ]] || fail "native Recovery template is missing"
[[ $(/usr/bin/plutil -extract OmarchyRecoveryBuildMode raw -o - "$recovery_template/Contents/Info.plist") == recovery ]] \
  || fail "Recovery template is not a real Recovery build"
[[ ! -e "$recovery_template/Contents/Resources/install-config.json" \
  && ! -e "$recovery_template/Contents/Resources/AuraPayloads" ]] \
  || fail "Recovery template contains another installation's data"
codesign --verify --deep --strict "$recovery_template"

swift_tool="$(xcrun --find swift)"
(
  cd "$package_directory"
  "$swift_tool" build \
    --configuration "$build_configuration" \
    ${swift_test_arguments[@]+"${swift_test_arguments[@]}"} \
    --jobs "$build_jobs"
)
binary_directory="$({
  cd "$package_directory"
  "$swift_tool" build --configuration "$build_configuration" --show-bin-path
})"

assembly_root="$(mktemp -d "$output_directory/.aurora-app.XXXXXX")"
trap 'rm -rf "$assembly_root"' EXIT

# The helper carries its Info.plist and the launchd job the app submits for it
# in __TEXT sections, so it is linked again with them. Ad hoc builds get only
# the Info.plist: they cannot start their helper and rely on the package.
helper_plists="$assembly_root/helper-plists"
mkdir "$helper_plists"
if [[ $signing_identity == "-" ]]; then
  "$script_directory/helper-plists" "$helper_plists" "$build_number" "$marketing_version" >/dev/null
else
  "$script_directory/helper-plists" "$helper_plists" "$build_number" "$marketing_version" \
    "$client_requirement" >/dev/null
fi
helper_link_arguments=(
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist
  -Xlinker "$helper_plists/helper-info.plist"
)
if [[ -f $helper_plists/helper-launchd.plist ]]; then
  helper_link_arguments+=(
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __launchd_plist
    -Xlinker "$helper_plists/helper-launchd.plist"
  )
fi
(
  cd "$package_directory"
  "$swift_tool" build \
    --configuration "$build_configuration" \
    ${swift_test_arguments[@]+"${swift_test_arguments[@]}"} \
    --jobs "$build_jobs" \
    --product AuroraAppleInstallerHelper \
    "${helper_link_arguments[@]}"
)

app_binary="$binary_directory/$app_executable_name"
helper_binary="$binary_directory/AuroraAppleInstallerHelper"
[[ -x $app_binary ]] || fail "app executable was not built"
[[ -x $helper_binary ]] || fail "helper executable was not built"
assembled_app="$assembly_root/$app_name"
contents="$assembled_app/Contents"
resources="$contents/Resources"
# The app copies the helper from here, named by its label; the package's
# daemon plist points at the same binary.
helper_relative_path="Contents/Library/LaunchServices/$helper_identifier"
helper_path="$assembled_app/$helper_relative_path"

mkdir -p \
  "$contents/MacOS" \
  "$resources/Release" \
  "$contents/Library/LaunchServices"
if [[ $signing_identity == "-" ]]; then
  mkdir -p "$contents/Library/LaunchDaemons"
fi

mkdir -p "$contents/Helpers"
restore_image_path="$contents/Helpers/omarchy-restore-image"
install -m 0755 "$restore_image_source" "$restore_image_path"
python3 "$package_directory/RestoreImage/verify-build.py" "$restore_image_path" >/dev/null \
  || fail "the decoder copy differs from its recorded build"
install -m 0444 "$package_directory/RestoreImage/LICENSE" "$resources/omarchy-restore-image.LICENSE"
install -m 0755 "$app_binary" "$contents/MacOS/$packaged_executable_name"
install -m 0755 "$helper_binary" "$helper_path"
# Strip only installed Swift executables, before any final signature or cdhash.
# Keep globals and runtime sections; the original build outputs stay intact.
strip_installed_swift() {
  local path=$1 before after
  before=$(stat -f %z "$path")
  xcrun strip -S -x "$path"
  after=$(stat -f %z "$path")
  printf 'Packaged Swift executable: %s: %s -> %s bytes\n' "$path" "$before" "$after"
}
strip_installed_swift "$contents/MacOS/$packaged_executable_name"
strip_installed_swift "$helper_path"
install -m 0444 "$release_descriptor" "$resources/Release/release.json"
install -m 0444 "$trust_root" "$resources/Release/trust-root.ed25519.pub"
for asset in "$package_directory"/Resources/*.png; do
  install -m 0444 "$asset" "$resources/$(basename "$asset")"
done
/usr/bin/ditto "$package_directory/Resources/BrandSources" "$resources/BrandSources"
/usr/bin/ditto "$package_directory/Resources/DistributionLogos" "$resources/DistributionLogos"
if [[ -d "$package_directory/Resources/OmarchyI18n" ]]; then
  /usr/bin/ditto "$package_directory/Resources/OmarchyI18n" "$resources/OmarchyI18n"
fi
# OmarchyResources.subdirectory: Contents/Resources/Flavours/Omarchy/.
/usr/bin/ditto "$omarchy_flavour_resources" "$resources/Flavours/Omarchy"
install -m 0444 "$package_directory/Design/Assets/MacBookPowerButton.png" "$resources/MacBookPowerButton.png"
install -m 0444 "$package_directory/Design/Assets/MacDesktopPowerButton.png" "$resources/MacDesktopPowerButton.png"
mkdir -p "$resources/RecoveryTemplate"
/usr/bin/ditto "$recovery_template" "$resources/RecoveryTemplate/$INSTALLER_RECOVERY_APP_NAME.app"
strip_installed_swift "$resources/RecoveryTemplate/$INSTALLER_RECOVERY_APP_NAME.app/Contents/MacOS/OmarchyRecovery"
codesign --force --sign "$signing_identity" "${timestamp_arguments[@]}" \
  --options runtime "$resources/RecoveryTemplate/$INSTALLER_RECOVERY_APP_NAME.app"
[[ $("$resources/RecoveryTemplate/$INSTALLER_RECOVERY_APP_NAME.app/Contents/MacOS/OmarchyRecovery" --build-mode) == recovery ]] \
  || fail "stripped Recovery template no longer reports Recovery mode"
if [[ $sealed_catalog_available == "true" ]]; then
  install -m 0444 "$sealed_catalog" "$resources/Release/catalog.json"
  install -m 0444 \
    "$sealed_catalog_signature" \
    "$resources/Release/catalog.json.sig"
fi
install -m 0444 "$app_icon" "$resources/$app_icon_name.icns"
install -m 0444 "$script_directory/Info.plist" "$contents/Info.plist"
chmod 0644 "$contents/Info.plist"
if [[ $signing_identity == "-" ]]; then
  install -m 0444 \
    "$script_directory/helper-daemon.plist" \
    "$contents/Library/LaunchDaemons/$daemon_plist_name"
  chmod 0644 "$contents/Library/LaunchDaemons/$daemon_plist_name"
fi
plutil -replace CFBundleShortVersionString \
  -string "$marketing_version" "$contents/Info.plist"
plutil -replace CFBundleIconFile -string "$app_icon_name" "$contents/Info.plist"
if [[ ${AURORA_PRIVATE_PLAIN_TEST:-0} == "1" ]]; then
  plutil -insert AuroraPrivatePlainTest -bool true "$contents/Info.plist"
fi
if [[ ${AURORA_PRIVATE_LIMINE_TEST:-0} == "1" ]]; then
  plutil -insert AuroraPrivateLimineTest -bool true "$contents/Info.plist"
fi
if [[ ${AURORA_DEVELOPER_BUILD:-0} == "1" ]]; then
  plutil -insert AuroraDeveloperBuild -bool true "$contents/Info.plist"
fi
if [[ ${AURORA_OFFLINE_BUILD:-0} == "1" ]]; then
  python3 "$script_directory/bundle-offline-artifacts.py" \
    "$sealed_catalog" "$release_directory/offline-artifacts" "$resources/Artifacts"
  plutil -insert AuroraOfflineBundle -bool true "$contents/Info.plist"
fi
if [[ -d "$release_directory/Profiles" ]]; then
  /usr/bin/ditto "$release_directory/Profiles" "$resources/Release/Profiles"
fi
# Sealed inputs and checked-out resources may come from a private staging
# directory (for example under umask 077). The installed app runs as the
# desktop user, even when PackageKit makes the bundle root-owned.
chmod -R a+rX "$assembled_app"
/usr/bin/find "$resources/Release" -type d -exec chmod 0755 {} +
/usr/bin/find "$resources/Release" -type f -exec chmod 0444 {} +
# The app runs only its compiled native engine: no interpreter, script or
# engine archive may be bundled.
unexpected_engine=$(/usr/bin/find "$assembled_app" \( -name '*.py' -o -name '*.pyc' -o -name 'Python.framework' \
  -o -name 'python3*' -o -name 'installer-*.tar.gz' -o -path "$resources/Engine" \) -print -quit)
[[ -z $unexpected_engine ]] || fail "the app bundle contains Python or an engine archive: $unexpected_engine"
plutil -replace CFBundleVersion \
  -string "$build_number" "$contents/Info.plist"
plutil -replace CFBundleIdentifier \
  -string "$app_identifier" "$contents/Info.plist"
plutil -replace CFBundleName \
  -string "$INSTALLER_APP_NAME" "$contents/Info.plist"
plutil -replace CFBundleDisplayName \
  -string "$INSTALLER_APP_NAME" "$contents/Info.plist"
if [[ $signing_identity != "-" ]]; then
  plutil -replace SMPrivilegedExecutables \
    -json "{\"$helper_identifier\":$(printf '%s' "$helper_requirement" | python3 -c 'import json,sys;print(json.dumps(sys.stdin.read()))')}" \
    "$contents/Info.plist"
fi
codesign --force --sign "$signing_identity" "${timestamp_arguments[@]}" \
  --options runtime --identifier "$restore_image_identifier" "$restore_image_path"
source "$script_directory/code-identity.sh"
if [[ $signing_identity == "-" ]]; then
  restore_image_requirement=$(installer_code_requirement "$restore_image_path" "$restore_image_identifier")
else
  restore_image_requirement="anchor apple generic and identifier \"$restore_image_identifier\" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"$team_identifier\""
fi
codesign --verify --strict -R="$restore_image_requirement" "$restore_image_path"
recovery_hash=$(codesign --display --verbose=4 "$resources/RecoveryTemplate/$INSTALLER_RECOVERY_APP_NAME.app" 2>&1 | sed -n 's/^CDHash=//p')
[[ $recovery_hash =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || fail "cannot identify the signed Recovery template"
plutil -lint "$contents/Info.plist" >/dev/null
chmod 0644 "$contents/Info.plist"
if grep -q REPLACED_DURING_PACKAGING "$contents/Info.plist"; then
  fail "a packaging placeholder was left in Info.plist"
fi
if [[ $signing_identity == "-" ]]; then
  plutil -replace Label \
    -string "$helper_identifier" \
    "$contents/Library/LaunchDaemons/$daemon_plist_name"
  plutil -replace MachServices \
    -json "{\"$helper_identifier\":true}" \
    "$contents/Library/LaunchDaemons/$daemon_plist_name"
  plutil -replace BundleProgram \
    -string "$helper_relative_path" \
    "$contents/Library/LaunchDaemons/$daemon_plist_name"
  # Ad-hoc developer packages derive a system daemon plist from this copy;
  # signed builds start their helper in memory via SMJobSubmit and omit
  # Contents/Library/LaunchDaemons so macOS never shows a Background Items
  # notification.
  plutil -replace EnvironmentVariables.OMARCHY_RESTORE_IMAGE_REQUIREMENT \
    -string "$restore_image_requirement" "$contents/Library/LaunchDaemons/$daemon_plist_name"
  plutil -replace EnvironmentVariables.OMARCHY_RECOVERY_TEMPLATE_REQUIREMENT \
    -string "cdhash H\"$recovery_hash\"" "$contents/Library/LaunchDaemons/$daemon_plist_name"
  plutil -replace \
    EnvironmentVariables.OMARCHY_CLIENT_CODE_SIGNING_REQUIREMENT \
    -string "$client_requirement" \
    "$contents/Library/LaunchDaemons/$daemon_plist_name"
  plutil -lint "$contents/Library/LaunchDaemons/$daemon_plist_name" >/dev/null
  chmod 0644 "$contents/Library/LaunchDaemons/$daemon_plist_name"
  if grep -q REPLACED_DURING_PACKAGING \
    "$contents/Library/LaunchDaemons/$daemon_plist_name"; then
    fail "a packaging placeholder was left in the daemon plist"
  fi
else
  [[ ! -e "$contents/Library/LaunchDaemons" ]] \
    || fail "signed app must not contain Contents/Library/LaunchDaemons"
fi

codesign --force --sign "$signing_identity" \
  "${timestamp_arguments[@]}" \
  --options runtime \
  --identifier "$helper_identifier" \
  "$helper_path"
if [[ $signing_identity == "-" ]]; then
  source "$script_directory/code-identity.sh"
  helper_requirement=$(installer_code_requirement "$helper_path" "$helper_identifier") \
    || fail "cannot determine the exact signed helper identity"
  # The helper is final now. Pin both root and per-profile connections before
  # signing the enclosing app; never re-sign the nested helper afterwards.
  python3 - "$resources/Release" "$helper_identifier" "$helper_requirement" <<'PYCODE'
import json
from pathlib import Path
import sys

release = Path(sys.argv[1])
identifier, requirement = sys.argv[2:]
descriptors = [release / "release.json"]
profiles = release / "Profiles"
if profiles.exists() or profiles.is_symlink():
    if profiles.is_symlink() or not profiles.is_dir():
        raise SystemExit("unsafe helper profile directory")
    for directory in sorted(profiles.iterdir()):
        if directory.is_symlink() or not directory.is_dir():
            raise SystemExit("unsafe helper profile entry")
        descriptors.append(directory / "release.json")
for path in descriptors:
    if path.is_symlink() or path.parent.is_symlink() or not path.is_file():
        raise SystemExit("unsafe helper release descriptor")
    value = json.loads(path.read_text())
    if value["helper_mach_service_name"] != identifier:
        raise SystemExit("profile helper identity differs from this build")
    value["helper_code_signing_requirement"] = requirement
    path.chmod(0o644)
    path.write_text(json.dumps(value, indent=2) + "\n")
    path.chmod(0o444)
PYCODE
fi
codesign --force --sign "$signing_identity" \
  "${timestamp_arguments[@]}" \
  --options runtime \
  "$assembled_app"

python3 "$script_directory/check-local-payload-policy.py" \
  --expected "$([[ $build_configuration == debug ]] && echo enabled || echo disabled)" \
  "$assembled_app"

codesign --verify --deep --strict --verbose=2 "$assembled_app"
codesign --verify --strict \
  -R="$helper_requirement" \
  "$helper_path"
embedded_version="$(launchctl plist __TEXT,__info_plist "$helper_path" 2>/dev/null \
  | awk -F'"' '/"CFBundleVersion"/ {print $4}')"
[[ $embedded_version == "$build_number" ]] \
  || fail "the helper does not carry its build number (got '${embedded_version:-none}')"
if [[ $signing_identity == "-" ]]; then
  client_requirement=$(installer_code_requirement "$assembled_app" "$app_identifier") \
    || fail "cannot determine the exact signed app identity"
fi
codesign --verify --strict \
  -R="$client_requirement" \
  "$assembled_app"

mv "$assembled_app" "$final_app"
echo "$final_app"
