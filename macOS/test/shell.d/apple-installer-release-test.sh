#!/bin/bash
# The app release workflow and its scripts: what each trigger may do, the
# publishing refusals and the workflow's security invariants. A stub stands in
# for gh, so this runs on any host.

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"
source "$ROOT/Packaging/identity.conf"

release=$ROOT/Packaging/release
workflow=$ROOT/../.github/workflows/mac-app-release.yml
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

# ── plan: what each trigger may do ─────────────────────────────────────────
plan() {
  env -i PATH="$PATH" "$@" bash "$release/plan" 2>&1
}
expect_plan() {
  local description=$1 expected=$2 output
  shift 2
  output=$(plan "$@") || fail "$description" "$output"
  [[ $output == *"$expected"* ]] || fail "$description" "$output"
  pass "$description"
}
refuse_plan() {
  local description=$1 output
  shift
  if output=$(plan "$@"); then
    fail "$description" "$output"
  fi
  pass "$description"
}

expect_plan "a pushed v* tag is a Developer ID release of the tag's version" \
  $'dry_run=false\nsigning=developer-id\nversion=2.2.0\nbuild_number=' \
  EVENT=push REF=refs/tags/v2.2.0
planned_build=$(plan EVENT=push REF=refs/tags/v2.2.0 | sed -n 's/^build_number=//p')
# A lab Mac kept a developer helper of this build until 2.3.13's build 122 could
# not replace it: SMJobBless never replaces a helper with a lower build.
[[ $planned_build =~ ^[0-9]{10}$ ]] && ((10#$planned_build > 2610300205)) ||
  fail "a release build outranks earlier developer builds" "$planned_build"
pass "a release build outranks earlier developer builds"
expect_plan "a dispatch defaults to an ad hoc dry run" \
  $'dry_run=true\nsigning=ad-hoc\nversion=0.0.0-dry-run' \
  EVENT=workflow_dispatch REF=refs/heads/some-branch VERSION=0.0.0-dry-run
expect_plan "main may dry-run with the Developer ID (to test the secrets)" "signing=developer-id" \
  EVENT=workflow_dispatch REF=refs/heads/main DRY_RUN=true SIGNING=developer-id VERSION=2.2.0
expect_plan "a dispatch on a v* tag takes the tag's version" "version=2.3.0" \
  EVENT=workflow_dispatch REF=refs/tags/v2.3.0 DRY_RUN=false SIGNING=developer-id
refuse_plan "pull requests never run the release" EVENT=pull_request REF=refs/pull/1/merge
refuse_plan "pull_request_target never runs the release" EVENT=pull_request_target REF=refs/heads/main
refuse_plan "a push to a branch is not a release" EVENT=push REF=refs/heads/main
refuse_plan "a tag that is not v<version> is refused" EVENT=push REF=refs/tags/vnext
refuse_plan "a release version is plain X.Y.Z (the app compares only that)" EVENT=push REF=refs/tags/v2.2.0-preview.2
refuse_plan "only a v* tag publishes" \
  EVENT=workflow_dispatch REF=refs/heads/main DRY_RUN=false SIGNING=developer-id VERSION=2.2.0
refuse_plan "a release is never ad hoc" \
  EVENT=workflow_dispatch REF=refs/tags/v2.2.0 DRY_RUN=false SIGNING=ad-hoc
refuse_plan "the Developer ID signs only main and v* tags" \
  EVENT=workflow_dispatch REF=refs/heads/feature DRY_RUN=true SIGNING=developer-id VERSION=2.2.0
refuse_plan "a tag dispatch cannot override the tag's version" \
  EVENT=workflow_dispatch REF=refs/tags/v2.2.0 VERSION=9.9.9

stubs=$test_tmp/stubs
mkdir -p "$stubs"

# ── publish-app: draft only, never latest, never replace, built commit ────
dmg_dir=$test_tmp/out
mkdir -p "$dmg_dir"
dmg=$dmg_dir/$INSTALLER_FILE_STEM-2.2.0.dmg
printf 'dmg bytes' >"$dmg"
(cd "$dmg_dir" && shasum -a 256 "${dmg##*/}" >"${dmg##*/}.sha256")
# A stateful stand-in for gh: GH_SERVER holds the draft's assets, GH_STATE is
# missing, draft or published, GH_TAGGED is the commit the tag names.
cat >"$stubs/gh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$GH_LOG"
case "$1 $2" in
  "api repos/"*) echo "$GH_TAGGED" ;;
  "release view")
    if [[ $* == *isDraft* ]]; then
      [[ $GH_STATE == missing ]] && { echo "release not found" >&2; exit 1; }
      [[ $GH_STATE == published ]] && echo false || echo true
    else
      ls "$GH_SERVER"
    fi
    ;;
  "release create")
    args=("$@")
    for (( i = 0; i < ${#args[@]}; i++ )); do
      if [[ ${args[i]} == --notes && -n ${GH_NOTES_OUT:-} ]]; then
        printf '%s' "${args[i + 1]}" >"$GH_NOTES_OUT"
      fi
    done
    ;;
  "release upload")
    shift 5
    for file in "$@"; do
      if [[ -n ${GH_CORRUPT:-} ]]; then printf 'corrupt' >"$GH_SERVER/${file##*/}"; else cp "$file" "$GH_SERVER/"; fi
    done
    ;;
  "release download")
    args=("$@")
    dir=${args[${#args[@]} - 1]}
    mkdir -p "$dir"
    for (( i = 0; i < ${#args[@]}; i++ )); do
      if [[ ${args[i]} == -p ]]; then cp "$GH_SERVER/${args[i + 1]}" "$dir/"; fi
    done
    ;;
esac
exit 0
STUB
chmod +x "$stubs/gh"
server=$test_tmp/server
publish() {
  GH_LOG=$test_tmp/gh.log GH_SERVER=$server GH_TAGGED=built GITHUB_REPOSITORY=owner/repo RELEASE_COMMIT=built \
    PATH="$stubs:$PATH" "$@" bash "$release/publish-app" --target github-release --version 2.2.0 "$dmg" "$dmg.sha256" 2>&1
}
fresh() {
  rm -rf "$server"
  mkdir -p "$server"
  : >"$test_tmp/gh.log"
}

fresh
output=$(publish env GH_STATE=missing) || fail "publish-app creates a draft for a new version" "$output"
create=$(grep '^release create' "$test_tmp/gh.log")
for flag in "release create v2.2.0" --verify-tag --draft --prerelease --latest=false; do
  [[ " $create " == *" $flag "* ]] || fail "the release is a draft prerelease on the existing tag, never latest" "$create"
done
cmp -s "$dmg" "$server/${dmg##*/}" && cmp -s "$dmg.sha256" "$server/${dmg##*/}.sha256" ||
  fail "publish-app uploads the dmg and its sha256"
grep -q '^release download v2.2.0' "$test_tmp/gh.log" || fail "publish-app downloads its files back"
pass "publish-app creates a draft prerelease, never latest, and checks what it uploaded"

fresh
printf '# Release Notes\r\n\r\n## 2.2.0 — Test Release\r\n\r\n- First change (#101).\r\n\r\n```markdown\r\n## Not a section break\r\n```\r\n\r\n- Second change (#102).\r\n\r\n```inline-span```\r\n\r\n##\t2.1.0\r\n\r\n- Older release note.\r\n' >"$test_tmp/CHANGELOG.md"
output=$(publish env GH_STATE=missing GH_TAGGED=abcdef1234567890 RELEASE_COMMIT=abcdef1234567890 \
  OMARCHY_CHANGELOG_FILE="$test_tmp/CHANGELOG.md" GH_NOTES_OUT="$test_tmp/notes.txt") ||
  fail "publish-app uses matching CHANGELOG.md section" "$output"
notes_body=$(cat "$test_tmp/notes.txt")
[[ $notes_body == *"Notarized installer app 2.2.0 from main abcdef1."* \
  && $notes_body == *"- First change (#101)."* \
  && $notes_body == *"## Not a section break"* \
  && $notes_body == *"- Second change (#102)."* \
  && $notes_body != *"Older release note"* \
  && $notes_body != *$'\r'* ]] ||
  fail "publish-app extracts only the matching CHANGELOG.md section across CRLF, fences, and tab headings" "$notes_body"
pass "publish-app populates draft release notes from CHANGELOG.md (CRLF, code fences, tab headings)"

fresh
printf '# Release Notes\n\n## 2.1.0\n\n- Older release note.\n' >"$test_tmp/CHANGELOG-other.md"
output=$(publish env GH_STATE=missing OMARCHY_CHANGELOG_FILE="$test_tmp/CHANGELOG-other.md" \
  GH_NOTES_OUT="$test_tmp/notes-unmatched.txt") ||
  fail "publish-app falls back when CHANGELOG.md lacks the version" "$output"
[[ $(cat "$test_tmp/notes-unmatched.txt") == "Draft: notarized installer app 2.2.0."* ]] ||
  fail "publish-app uses fallback draft notes when no section matches" "$(cat "$test_tmp/notes-unmatched.txt")"
fresh
output=$(publish env GH_STATE=missing OMARCHY_CHANGELOG_FILE="$test_tmp/no-such-changelog.md" \
  GH_NOTES_OUT="$test_tmp/notes-missing.txt") ||
  fail "publish-app falls back when CHANGELOG.md is absent" "$output"
[[ $(cat "$test_tmp/notes-missing.txt") == "Draft: notarized installer app 2.2.0."* ]] ||
  fail "publish-app uses fallback draft notes when file is absent" "$(cat "$test_tmp/notes-missing.txt")"
pass "publish-app falls back cleanly when CHANGELOG.md is missing or lacks the version"

fresh
output=$(publish env GH_STATE=missing GH_TAGGED=other) && fail "publish-app refuses a tag that moved" "$output"
[[ $output == *"not the built commit"* ]] || fail "publish-app refuses a tag that moved" "$output"
pass "publish-app publishes only the commit the workflow built"

fresh
output=$(publish env GH_STATE=published) && fail "publish-app refuses a published release" "$output"
[[ $output == *"already published"* ]] || fail "publish-app refuses a published release" "$output"
fresh
printf 'other dmg' >"$server/${dmg##*/}"
output=$(publish env GH_STATE=draft) && fail "publish-app refuses to replace a file" "$output"
[[ $output == *"never replaced"* && $(cat "$server/${dmg##*/}") == "other dmg" ]] ||
  fail "publish-app refuses to replace a file" "$output"
pass "publish-app never changes a published release or replaces a file"

fresh
cp "$dmg" "$server/"
output=$(publish env GH_STATE=draft) || fail "publish-app finishes an interrupted upload" "$output"
grep -q "^release upload v2.2.0 -R owner/repo $dmg.sha256$" "$test_tmp/gh.log" ||
  fail "publish-app uploads only the missing file" "$(cat "$test_tmp/gh.log")"
pass "publish-app finishes an interrupted upload, keeping the identical file"

fresh
output=$(publish env GH_STATE=missing GH_CORRUPT=1) && fail "publish-app notices a corrupted upload" "$output"
[[ $output == *"differs from what was uploaded"* ]] || fail "publish-app notices a corrupted upload" "$output"
pass "publish-app downloads each file back and refuses one that changed"

printf 'other bytes' >"$dmg"
fresh
output=$(publish env GH_STATE=missing) && fail "publish-app refuses a dmg its sha256 does not match" "$output"
pass "publish-app refuses a dmg that does not match its sha256"

# ── the workflow's security invariants ─────────────────────────────────────
triggers=$(awk '/^on:/{on=1; next} on && /^[^ ]/{exit} on && /^  [a-z_]+:/{sub(/:.*/, ""); print $1}' "$workflow")
[[ $triggers == $'push\nworkflow_dispatch' ]] || fail "the workflow runs only for pushes (v* tags) and dispatches" "$triggers"
push=$(awk '/^  push:/{p=1; next} p && /^  [a-z_]+:/{exit} p && !/^ *#/' "$workflow")
[[ $push == "    tags: ['v*']" ]] || fail "pushes run only for v* tags" "$push"
pass "pull requests cannot trigger the release workflow"

# Each job's lines, keyed by job id.
job_of() {
  awk -v job="$1" '/^jobs:/{in_jobs=1; next} in_jobs && /^  [a-z][a-z0-9-]*:$/{current=$1; sub(/:$/, "", current)} in_jobs && current == job' "$workflow"
}
jobs=$(awk '/^jobs:/{in_jobs=1; next} in_jobs && /^  [a-z][a-z0-9-]*:$/{sub(/:$/, "", $1); print $1}' "$workflow")
[[ $jobs == $'plan\nbuild-ad-hoc\nsign\npublish' ]] || fail "the workflow has the expected jobs" "$jobs"
for job in $jobs; do
  body=$(job_of "$job")
  if [[ $job == sign ]]; then
    grep -q '^    environment: macos-release$' <<<"$body" || fail "the sign job runs in the macos-release environment"
  else
    ! grep -q 'secrets\.' <<<"$body" || fail "only the sign job reads secrets ($job does)"
    ! grep -q 'environment:' <<<"$body" || fail "only the sign job uses an environment ($job does)"
  fi
done
grep -q '^permissions: {}$' "$workflow" || fail "the workflow grants no permissions by default"
! job_of sign | grep -Eq '(^|[^a-z])(brew|npm|npx|pip3?|gem|cargo|curl|wget) ' ||
  fail "the sign job installs nothing"
[[ -z $(job_of sign | grep 'uses: ' | grep -Ev 'actions/(checkout|download-artifact|upload-artifact)@') ]] ||
  fail "the sign job uses only GitHub's checkout and artifact actions"
pass "only the sign job reads secrets, in macos-release, and it installs nothing"

[[ $(job_of sign | grep -B3 'name: signed-dmg' | head -1) == "      - if: needs.plan.outputs.dry-run == 'false'" ]] ||
  fail "a notarized dmg leaves the sign job only for a release"
publish_if=$(job_of publish | grep '^    if: ')
for condition in "needs.plan.outputs.dry-run == 'false'" "needs.plan.outputs.signing == 'developer-id'" \
  "startsWith(github.ref, 'refs/tags/v')"; do
  [[ $publish_if == *"$condition"* ]] || fail "publish runs only for a Developer ID release of a v* tag" "$publish_if"
done
job_of publish | grep -q 'RELEASE_COMMIT: ${{ github.sha }}' || fail "publish names the commit it built"
job_of plan | grep -q 'git merge-base --is-ancestor "$GITHUB_SHA" origin/main' || fail "a release must be a commit on main"
pass "a notarized dmg is kept and published only for a release of a commit on main"

while IFS= read -r line; do
  [[ $line =~ uses:\ [a-z0-9-]+/[a-z0-9-]+@[0-9a-f]{40}\ \#\ v[0-9] ]] || fail "every action is pinned to a commit" "$line"
done < <(grep 'uses: ' "$workflow")
pass "every action in the workflow is pinned to a commit"
