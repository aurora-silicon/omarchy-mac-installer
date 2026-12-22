#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

config=$ROOT/Packaging/identity.conf
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

# The Swift generator parses this file while the shell sources it, so only
# lines whose meaning is identical in both are allowed.
# Names map to Swift properties by lower-camel-casing the words after
# INSTALLER_, so two names must never map to the same property.
entry_pattern='^(INSTALLER_[A-Z][A-Z0-9]*(_[A-Z0-9]+)*)="([^"\$`]+)"$'
declare -A seen=() properties=()
line_number=0
while IFS= read -r line || [[ -n $line ]]; do
  line_number=$((line_number + 1))
  [[ -z $line || $line == \#* ]] && continue
  [[ $line =~ $entry_pattern ]] ||
    fail "identity.conf line $line_number is NAME=\"value\" without quoting or expansion" "$line"
  name=${BASH_REMATCH[1]}
  IFS=_ read -r -a words <<<"${name#INSTALLER_}"
  property=${words[0],,}
  for word in "${words[@]:1}"; do
    word=${word,,}
    property+=${word^}
  done
  [[ $property != entries && -z ${properties[$property]:-} ]] ||
    fail "identity.conf line $line_number maps to a distinct Swift property" "$name"
  properties[$property]=1
  seen[$name]=1
done <"$config"
source "$config"
for name in INSTALLER_APP_NAME INSTALLER_LEGACY_APP_NAME INSTALLER_FILE_STEM INSTALLER_APP_IDENTIFIER \
  INSTALLER_HELPER_IDENTIFIER INSTALLER_PKG_IDENTIFIER INSTALLER_TEAM_ID \
  INSTALLER_APP_SIGNING_IDENTITY INSTALLER_PKG_SIGNING_IDENTITY INSTALLER_TRUST_ROOT_FINGERPRINT \
  INSTALLER_CATALOG_KEY_SERVICE INSTALLER_PUBLIC_BASE INSTALLER_STREAM_PATH INSTALLER_R2_BUCKET \
  INSTALLER_R2_ENDPOINT INSTALLER_GITHUB_RELEASE_REPO INSTALLER_GITHUB_RELEASE_LOGIN; do
  [[ -n ${seen[$name]:-} ]] || fail "identity.conf defines $name"
done
[[ $INSTALLER_LEGACY_APP_NAME != "$INSTALLER_APP_NAME" ]] ||
  fail "the legacy app name differs from the current one"
[[ $INSTALLER_TEAM_ID =~ ^[A-Z0-9]{10}$ ]] || fail "the team identifier has ten characters"
if [[ $INSTALLER_APP_SIGNING_IDENTITY == "-" ]]; then
  [[ $INSTALLER_APP_SIGNING_IDENTITY == "-" && $INSTALLER_PKG_SIGNING_IDENTITY == "-" ]] ||
    fail "the unconfigured developer identity uses explicit ad-hoc placeholders"
else
  [[ $INSTALLER_APP_SIGNING_IDENTITY == "Developer ID Application: "*" ($INSTALLER_TEAM_ID)" ]] ||
    fail "the app signing identity belongs to the configured team"
  [[ $INSTALLER_PKG_SIGNING_IDENTITY == "Developer ID Installer: "*" ($INSTALLER_TEAM_ID)" ]] ||
    fail "the package signing identity belongs to the configured team"
fi
[[ $INSTALLER_PUBLIC_BASE == https://?* && $INSTALLER_PUBLIC_BASE != */ ]] ||
  fail "the public base is https without a trailing slash"
# One path segment: the stream must never be the bucket root, where the MX Mac
# feeds live, nor reach into another stream.
[[ $INSTALLER_STREAM_PATH =~ ^[a-z0-9][a-z0-9-]*$ ]] ||
  fail "the stream path is one lowercase path segment"
trust_root=$ROOT/Release/trust-root.ed25519.pub
[[ -f $trust_root && ! -L $trust_root && $(wc -c <"$trust_root") -eq 32 ]] ||
  fail "the trust root is a 32-byte public key"
[[ $INSTALLER_TRUST_ROOT_FINGERPRINT == "sha256:$(sha256sum "$trust_root" | cut -d' ' -f1)" ]] ||
  fail "Release/trust-root.ed25519.pub is the configured trust root"
pass "identity.conf is well formed and internally consistent"

# Release inputs that embed identity or hosting must be derived from it.
descriptor=$ROOT/Release/release.json
default_channel=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["default_channel"])' "$descriptor")
descriptor_signing=()
[[ $INSTALLER_APP_SIGNING_IDENTITY != "-" ]] || descriptor_signing+=(--adhoc)
bash "$ROOT/scripts/make-release-descriptor" "${descriptor_signing[@]}" \
  --public-key "$trust_root" \
  --base-url "$INSTALLER_PUBLIC_BASE/$INSTALLER_STREAM_PATH" \
  --default-channel "$default_channel" \
  --output "$test_tmp/release.json" >/dev/null
cmp -s "$test_tmp/release.json" "$descriptor" ||
  fail "Release/release.json is what make-release-descriptor writes from identity.conf" \
    "$(diff "$test_tmp/release.json" "$descriptor" || true)"
for template in "$ROOT"/scripts/release-inputs*.template.json; do
  python3 - "$template" "$INSTALLER_PUBLIC_BASE/$INSTALLER_STREAM_PATH" "$INSTALLER_FILE_STEM" <<'PY' ||
import json, sys
template, base, stem = sys.argv[1:4]
installer = json.load(open(template))["installer"]
version = installer["latest_version"]
expected = f"{base}/installer/{version}/{stem}-{version}.zip"
if installer["download_url"] != expected:
    sys.exit(f"{template}: download_url {installer['download_url']} is not {expected}")
PY
    fail "release input templates point at the configured installer download"
done
pass "release inputs are derived from identity.conf"

# One command switches whose images the app installs, and refuses a source
# with no catalogs this app can read.
python3 "$ROOT/scripts/use-image-source" --check >"$test_tmp/source.log" 2>&1 ||
  fail "the release inputs match INSTALLER_IMAGE_SOURCE" "$(cat "$test_tmp/source.log")"
mkdir -p "$test_tmp/source/Packaging" "$test_tmp/source/scripts"
cp "$config" "$test_tmp/source/Packaging/"
cp -R "$ROOT/Release" "$test_tmp/source/Release"
cp "$ROOT/scripts/use-image-source" "$ROOT/scripts/make-release-descriptor" \
  "$ROOT"/scripts/release-inputs*.template.json "$test_tmp/source/scripts/"
use_source=$test_tmp/source/scripts/use-image-source
omacom=$test_tmp/source/Release/sources/omacom/source.conf
sed -i.bak 's/^INSTALLER_PROFILES_REVISION=.*/INSTALLER_PROFILES_REVISION=""/' "$omacom"
if python3 "$use_source" omacom >"$test_tmp/source.log" 2>&1; then
  fail "a source without published catalogs is refused"
fi
grep -Fq "no published schema 5 catalogs yet" "$test_tmp/source.log" ||
  fail "the refusal says what is missing" "$(cat "$test_tmp/source.log")"
cmp -s "$config" "$test_tmp/source/Packaging/identity.conf" || fail "a refused switch changes nothing"
revision=$(printf 'a%.0s' {1..40})
sed -i.bak "s/^INSTALLER_PROFILES_REVISION=.*/INSTALLER_PROFILES_REVISION=\"$revision\"/" "$omacom"
python3 "$use_source" omacom >/dev/null
python3 "$use_source" --check >/dev/null
(
  source "$test_tmp/source/Packaging/identity.conf"
  [[ $INSTALLER_IMAGE_SOURCE == omacom && $(<"$test_tmp/source/Release/profiles-revision") == "$revision" ]]
  cmp -s "$test_tmp/source/Release/trust-root.ed25519.pub" "$ROOT/Release/sources/omacom/trust-root.ed25519.pub"
  grep -Fq "$INSTALLER_PUBLIC_BASE/$INSTALLER_STREAM_PATH/channels/stable/" "$test_tmp/source/Release/release.json"
) || fail "switching the source moves the trust root, hosting and profile together"
python3 "$use_source" "$(source "$config" && echo "$INSTALLER_IMAGE_SOURCE")" >/dev/null
cmp -s "$config" "$test_tmp/source/Packaging/identity.conf" &&
  cmp -s "$ROOT/Release/release.json" "$test_tmp/source/Release/release.json" ||
  fail "switching back restores the release inputs"
pass "one command switches the image source"

# Values set here must not be repeated in code, scripts or tests. Docs,
# recorded evidence and the derived release inputs checked above may name them.
# Security identities must be exact quoted values: a distinct preview bundle
# identifier may share the app identifier's prefix. Recovery's independently
# packaged display name and pinned source repository owners are not app IDs.
patterns=()
for value in "$INSTALLER_APP_IDENTIFIER" "$INSTALLER_HELPER_IDENTIFIER" "$INSTALLER_PKG_IDENTIFIER"; do
  patterns+=(-e "\"$value\"" -e "'$value'")
done
for value in "$INSTALLER_TEAM_ID" "$INSTALLER_CATALOG_KEY_SERVICE" \
  "${INSTALLER_PUBLIC_BASE#https://}" "${INSTALLER_R2_ENDPOINT#https://}" \
  "${INSTALLER_TRUST_ROOT_FINGERPRINT#sha256:}"; do
  patterns+=(-e "$value")
done
git -C "$ROOT" ls-files -z --cached --others --exclude-standard >"$test_tmp/tracked" ||
  fail "git lists the source files"
mapfile -d '' -t tracked <"$test_tmp/tracked"
exempt='^(docs|evidence|Design)/|\.md$|^Packaging/identity\.conf$|^Release/release\.json$|^Release/sources/|^scripts/release-inputs.*\.template\.json$'
scanned=()
for file in "${tracked[@]}"; do
  # Scan the working tree, including new names and excluding deleted files.
  # A submodule gitlink is a directory, not a file to scan.
  [[ $file =~ $exempt || ! -f $ROOT/$file ]] && continue
  scanned+=("$file")
done
(( ${#scanned[@]} > 100 )) || fail "the repeated-value scan covers the repository" "${#scanned[@]} files"
status=0
hits=$(cd "$ROOT" && grep -n -I -F "${patterns[@]}" -- "${scanned[@]}") || status=$?
(( status == 1 )) || fail "identity and hosting values live only in Packaging/identity.conf" "$hits"
pass "no code, script or test repeats an identity or hosting value, the image producer included"

# A different configuration changes what the packaging scripts produce.
cat >"$test_tmp/identity.conf" <<'CONF'
INSTALLER_APP_NAME="Identity Probe Installer"
INSTALLER_HELPER_IDENTIFIER="invalid.aurora.identity-probe.helper"
CONF
cp "$ROOT/Packaging/pkg/scripts/postinstall" "$test_tmp/postinstall"
if bash "$test_tmp/postinstall" >"$test_tmp/postinstall.log" 2>&1; then
  fail "postinstall fails when the configured daemon plist is absent"
fi
grep -Fq "daemon plist is missing: /Library/LaunchDaemons/invalid.aurora.identity-probe.helper.plist" \
  "$test_tmp/postinstall.log" ||
  fail "postinstall takes the helper label from the identity shipped beside it" "$(cat "$test_tmp/postinstall.log")"
grep -Fq '"$directory/identity.conf" "$work/scripts/identity.conf"' "$ROOT/Packaging/build-developer-pkg.sh" ||
  fail "build-developer-pkg.sh ships identity.conf beside postinstall"

mkdir -p "$test_tmp/tree/Packaging" "$test_tmp/tree/scripts"
cp "$ROOT/scripts/make-release-descriptor" "$test_tmp/tree/scripts/"
sed -e 's/^INSTALLER_HELPER_IDENTIFIER=.*/INSTALLER_HELPER_IDENTIFIER="invalid.aurora.identity-probe.helper"/' \
  -e 's/^INSTALLER_TEAM_ID=.*/INSTALLER_TEAM_ID="PROBE12345"/' \
  "$config" >"$test_tmp/tree/Packaging/identity.conf"
bash "$test_tmp/tree/scripts/make-release-descriptor" \
  --public-key "$trust_root" --base-url https://probe.invalid \
  --output "$test_tmp/probe.json" >/dev/null
python3 - "$test_tmp/probe.json" <<'PY' || fail "make-release-descriptor takes the helper and team from identity.conf"
import json, sys
descriptor = json.load(open(sys.argv[1]))
assert descriptor["helper_mach_service_name"] == "invalid.aurora.identity-probe.helper"
assert descriptor["helper_code_signing_requirement"].endswith(
    'identifier "invalid.aurora.identity-probe.helper" and certificate leaf[subject.OU] = "PROBE12345"'
)
PY
pass "packaging scripts follow a changed identity.conf"
