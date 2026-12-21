#!/bin/bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
release="$work/release inputs"
mkdir -p "$release" "$work/bin"
cp "$ROOT/Release/release.json" "$release/"
# Use an invalid key to stop at the real size check before any build or signing.
printf short > "$release/trust-root.ed25519.pub"
cat > "$work/bin/stat" <<'STAT'
#!/bin/bash
[[ $1 == -f && $2 == %z ]] || exit 1
wc -c < "$3"
STAT
chmod +x "$work/bin/stat"

check_guidance() {
  if env -i PATH="$work/bin:$PATH" "$@" bash "$ROOT/Packaging/build-app.sh" \
    "$release" "$work/output" > "$work/out" 2> "$work/err"; then
    fail "an invalid trust root stopped the build"
  fi
  grep -Fq "must contain exactly 32 bytes" "$work/err" || fail "reached trust root check" "$(cat "$work/err")"
  [[ ! -s $work/out && ! -e $work/output ]] || fail "diagnostics stay on stderr and leave no app"
}

check_guidance
grep -Fq "release channels" "$work/err" || fail "bare release explains missing channels"
grep -Fq "prepare-distribution-release.py" "$work/err" || fail "bare release names the preparation tool"
grep -Fq "AURORA_DEVELOPER_BUILD=1" "$work/err" || fail "ad-hoc build explains the developer flag"
grep -Fq "build-developer-pkg.sh" "$work/err" || fail "ad-hoc build explains helper installation"

mkdir -p "$release/Profiles/fedora-gnome"
cp "$release/release.json" "$release/Profiles/fedora-gnome/"
check_guidance
! grep -Fq "release channels" "$work/err" || fail "profile supplied but warning shown"
grep -Fq "build-developer-pkg.sh" "$work/err" || fail "profiles alone cannot install the helper"

check_guidance AURORA_DEVELOPER_BUILD=1
! grep -Fq "AURORA_DEVELOPER_BUILD=1" "$work/err" || fail "developer build advised to rebuild"
grep -Fq "build-developer-pkg.sh" "$work/err" || fail "developer build still needs its package"

check_guidance AURORA_APP_SIGNING_IDENTITY=Local AURORA_TEAM_ID=ABCDEFGHIJ
! grep -Fq "build-developer-pkg.sh" "$work/err" || fail "named identity advised to install developer package"
pass "source builds explain missing profiles and ad-hoc helper requirements independently"
