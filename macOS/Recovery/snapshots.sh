#!/bin/bash
# Renders every Recovery screen for both flavours and both appearances from
# the preview build (it never touches startup software). macOS only.
# Usage: ./snapshots.sh [app] [output dir]
set -euo pipefail
cd "$(dirname "$0")"
[[ $(uname -s) == Darwin ]] || { echo 'Recovery snapshots need macOS' >&2; exit 1; }
app="${1:-build/Aurora Installer.app}"
out="${2:-build/snapshots}"
binary="$app/Contents/MacOS/OmarchyRecovery"
[[ "$("$binary" --build-mode)" == "preview" ]] || { echo "$app is not a preview build" >&2; exit 1; }
mkdir -p "$out"
for flavour in aurora omarchy; do
  for appearance in dark light; do
    for stage in welcome installing account complete error; do
      for mode in setup repair; do
        args=(--preview "--preview-flavour=$flavour" "--preview-appearance=$appearance"
          "--preview-stage=$stage" "--preview-channel=nightly"
          "--preview-machine=MacBook Air|Apple M2"
          "--snapshot=$PWD/$out/$flavour-$appearance-$stage-$mode.png")
        if [[ $flavour == "aurora" ]]; then
          args+=(--preview-distro=fedora)
        fi
        if [[ $mode == "repair" ]]; then
          [[ $stage == "welcome" || $stage == "installing" ]] || continue
          args[0]=--recovery-preview
        fi
        "$binary" "${args[@]}"
      done
    done
  done
done
printf 'Wrote %s\n' "$out"
