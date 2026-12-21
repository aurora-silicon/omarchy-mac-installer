#!/bin/sh
# SPDX-License-Identifier: MIT
# aurora-stage1-enrol.sh - Recovery (1TR) Stage 1 enrolment runner.
#
# Reads ONLY the verified owner username (never any password) from a staged
# username-only ESP job JSON (written by Linux `aurora_owner.py`) or `--owner`,
# cross-checks the target APFS volume group, and shows ONE plain no-echo prompt:
#
#     Password for <owner> to authorise the Aurora update:
#
# Feeds the password strictly in memory over an anonymous pipe (builtin printf
# -> aurora-auth-pty.sh --pass-fd 0) straight into Apple's bputil and kmutil,
# retries on wrong password, and aborts cleanly without writing the password
# to any file, log, environment variable, command-line argument, or NVRAM.
#
# Lab auto-fill (user:1111) is disabled by default and enabled ONLY behind the
# explicit `--lab-autofill` CLI flag (paired with a root mode-600 `--cred` file).

set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PTY_HELPER="${AURORA_PTY_HELPER:-$SCRIPT_DIR/aurora-auth-pty.sh}"
DISKUTIL_BIN="${DISKUTIL_BIN:-diskutil}"
BPUTIL_BIN="${BPUTIL_BIN:-bputil}"
KMUTIL_BIN="${KMUTIL_BIN:-kmutil}"
BLESS_BIN="${BLESS_BIN:-bless}"

ESP_JOB=""
OWNER=""
TARGET_VOL=""
EXPECTED_GROUP=""
STAGE1_OBJ=""
STAGE1_SHA256=""
BPUTIL_FLAGS=""
COMPRESS=0
RAW_MODE=0
RESTORE_BOOT=""
DRY_RUN=0
LAB_AUTOFILL=0
CRED_FILE=""
MAX_ATTEMPTS=3
TIMEOUT=300
TTY_DEV="/dev/tty"
LOG_FILE=""

PASS=""
TTY_ECHO_DISABLED=0

restore_tty() {
  if [ "$TTY_ECHO_DISABLED" -eq 1 ]; then
    stty echo < "$TTY_DEV" 2>/dev/null || true
    TTY_ECHO_DISABLED=0
  fi
}

cleanup() {
  PASS=""
  unset PASS
  restore_tty
  [ -n "${WORK_DIR:-}" ] && [ -d "${WORK_DIR:-}" ] && rm -rf "$WORK_DIR" 2>/dev/null || true
}
trap cleanup EXIT INT TERM HUP

say() {
  printf '%s\n' "$*"
  if [ -n "$LOG_FILE" ]; then
    printf '%s\n' "$*" >> "$LOG_FILE"
  fi
}

die() {
  say "aurora-stage1-enrol: $*" >&2
  exit 1
}

validate_username() {
  u="$1"
  case "$u" in
    ""|root|daemon|nobody|-*|.*|_*) return 1 ;;
  esac
  if [ "${#u}" -gt 64 ]; then
    return 1
  fi
  case "$u" in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

validate_uuid() {
  up=$(printf '%s' "$1" | tr 'a-f' 'A-F')
  case "$up" in
    00000000-0000-0000-0000-000000000000) return 1 ;;
    [0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F]-[0-9A-F][0-9A-F][0-9A-F][0-9A-F]-[0-9A-F][0-9A-F][0-9A-F][0-9A-F]-[0-9A-F][0-9A-F][0-9A-F][0-9A-F]-[0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F])
      return 0 ;;
    *) return 1 ;;
  esac
}

validate_bputil_flags() {
  f="$1"
  case "$f" in
    "") return 0 ;;
    -[A-Za-z]*)
      rest=${f#-}
      [ "${#rest}" -le 8 ] || return 1
      case "$rest" in
        *[!A-Za-z]*) return 1 ;;
      esac
      return 0 ;;
    *) return 1 ;;
  esac
}

# Parse a simple flat JSON string field from a validated stage1-job.json without python/jq
# (recoveryOS-safe POSIX sh + BSD/GNU `sed -E`). Refuses files containing any secret/password field.
json_str_field() {
  file="$1"
  key="$2"
  sed -E -n "s/^[[:space:]]*\"${key}\"[[:space:]]*:[[:space:]]*\"([^\"]*)\"[[:space:]]*,?[[:space:]]*$/\1/p" "$file" | sed -n '1p'
}

json_bool_field() {
  file="$1"
  key="$2"
  sed -E -n "s/^[[:space:]]*\"${key}\"[[:space:]]*:[[:space:]]*(true|false)[[:space:]]*,?[[:space:]]*$/\1/p" "$file" | sed -n '1p'
}

check_job_has_no_secrets() {
  file="$1"
  # Refuse any key whose name suggests a password, credential, secret, token, or auth blob,
  # whether pretty-printed or single-line JSON (portable across BSD sed and GNU sed).
  compact=$(tr 'A-Z' 'a-z' < "$file" 2>/dev/null | tr -d ' \t\r\n')
  case "$compact" in
    *\"*pass*\":*|*\"*secret*\":*|*\"*cred*\":*|*\"*token*\":*|*\"*shadow*\":*|*\"*kerberos*\":*|*\"*keybag*\":*|*\"*auth*\":*)
      die "refusing ESP job $file: disallowed secret/credential key present"
      ;;
  esac
  if [ -n "$(printf '%s\n' "$compact" | sed -E -n '/"[^"]*(pass|secret|cred|token|shadow|kerberos|keybag|auth)[^"]*":/p' | sed -n '1p')" ]; then
    die "refusing ESP job $file: disallowed secret/credential key present"
  fi
}

is_auth_failure_output() {
  ts="$1"
  [ -f "$ts" ] || return 1
  low=$(tr 'A-Z' 'a-z' < "$ts" 2>/dev/null)
  case "$low" in
    *"unknown user"*|*"not an authorized"*|*"no authorized owner"*)
      # Non-retryable owner mismatch, not a typo'd password.
      return 1
      ;;
    *"incorrect password"*|*"invalid password"*|*"wrong password"*|*"authentication failed"*|*"failed to authenticate"*|*"unable to authenticate"*|*"password is incorrect"*)
      return 0
      ;;
  esac
  return 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --esp-job|--owner|--volume|--group|--object|--sha256|--bputil|--restore-boot|--cred|--max-attempts|--timeout|--tty|--log|--pty-helper)
      [ $# -ge 2 ] || die "$1 requires an argument"
      case "$1" in
        --esp-job) ESP_JOB="$2" ;;
        --owner) OWNER="$2" ;;
        --volume) TARGET_VOL="$2" ;;
        --group) EXPECTED_GROUP="$2" ;;
        --object) STAGE1_OBJ="$2" ;;
        --sha256) STAGE1_SHA256="$2" ;;
        --bputil) BPUTIL_FLAGS="$2" ;;
        --restore-boot) RESTORE_BOOT="$2" ;;
        --cred) CRED_FILE="$2" ;;
        --max-attempts) MAX_ATTEMPTS="$2" ;;
        --timeout) TIMEOUT="$2" ;;
        --tty) TTY_DEV="$2" ;;
        --log) LOG_FILE="$2" ;;
        --pty-helper) PTY_HELPER="$2" ;;
      esac
      shift 2 ;;
    --compress) COMPRESS=1; shift ;;
    --raw) RAW_MODE=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --lab-autofill) LAB_AUTOFILL=1; shift ;;
    -h|--help)
      echo "usage: aurora-stage1-enrol.sh --volume VOL --object OBJ [--esp-job FILE | --owner USER] [--group VGID] [--bputil -nc] [--raw] [--compress] [--restore-boot VOL] [--dry-run] [--lab-autofill --cred FILE]"
      echo "  --object expects a Mach-O file by default. Pass --raw for a raw Stage 1 image."
      echo "  --compress applies only to Mach-O objects. Use --dry-run to check the planned arguments."
      exit 0 ;;
    *)
      die "unknown argument: $1" ;;
  esac
done

case "$MAX_ATTEMPTS" in
  ""|*[!0-9]*|0) die "invalid --max-attempts: $MAX_ATTEMPTS" ;;
esac

# Enforce Requirement (3): lab auto-fill is NEVER allowed without explicit --lab-autofill.
if [ -n "$CRED_FILE" ] && [ "$LAB_AUTOFILL" -ne 1 ]; then
  die "--cred is refused unless --lab-autofill is explicitly passed"
fi
if [ "$LAB_AUTOFILL" -eq 1 ] && [ -z "$CRED_FILE" ]; then
  die "--lab-autofill requires --cred <mode-600-file>"
fi
# Ignore any legacy ambient credential env vars unless --lab-autofill was passed.
if [ "$LAB_AUTOFILL" -ne 1 ]; then
  unset ENROL_CRED ENROL_CRED_LAB ENROL_CRED_PATH
fi

# Load username-only ESP job if supplied.
if [ -n "$ESP_JOB" ]; then
  [ -f "$ESP_JOB" ] || die "ESP job file not found: $ESP_JOB"
  check_job_has_no_secrets "$ESP_JOB"
  job_owner=$(json_str_field "$ESP_JOB" "owner_username")
  job_group=$(json_str_field "$ESP_JOB" "volume_group_uuid")
  job_vol=$(json_str_field "$ESP_JOB" "volume_name")
  job_sha=$(json_str_field "$ESP_JOB" "stage1_sha256")
  job_bp=$(json_str_field "$ESP_JOB" "bputil_flags")
  job_comp=$(json_bool_field "$ESP_JOB" "compress")

  [ -n "$job_owner" ] || die "ESP job $ESP_JOB is missing owner_username"
  [ -n "$job_group" ] || die "ESP job $ESP_JOB is missing volume_group_uuid"

  if [ -n "$OWNER" ] && [ "$OWNER" != "$job_owner" ]; then
    die "--owner ($OWNER) does not match ESP job owner_username ($job_owner)"
  fi
  OWNER="$job_owner"

  if [ -n "$EXPECTED_GROUP" ] && [ "$(printf '%s' "$EXPECTED_GROUP" | tr 'a-f' 'A-F')" != "$(printf '%s' "$job_group" | tr 'a-f' 'A-F')" ]; then
    die "--group ($EXPECTED_GROUP) does not match ESP job volume_group_uuid ($job_group)"
  fi
  EXPECTED_GROUP="$job_group"

  if [ -z "$TARGET_VOL" ] && [ -n "$job_vol" ]; then
    TARGET_VOL="$job_vol"
  fi
  if [ -z "$STAGE1_SHA256" ] && [ -n "$job_sha" ]; then
    STAGE1_SHA256="$job_sha"
  fi
  if [ -z "$BPUTIL_FLAGS" ] && [ -n "$job_bp" ]; then
    BPUTIL_FLAGS="$job_bp"
  fi
  if [ "$COMPRESS" -eq 0 ] && [ "$job_comp" = "true" ]; then
    COMPRESS=1
  fi
  # A job that asks for compression names a Mach-O object. --raw would enroll
  # it with raw entry arguments and drop the compression, so refuse the mix.
  if [ "$RAW_MODE" -eq 1 ] && [ "$job_comp" = "true" ]; then
    die "ESP job $ESP_JOB enrolls a compressed Mach-O object; --raw conflicts with it"
  fi
fi

validate_username "$OWNER" || die "missing or invalid owner username (provide --esp-job or --owner)"
validate_bputil_flags "$BPUTIL_FLAGS" || die "invalid --bputil flags: $BPUTIL_FLAGS"
[ -n "$TARGET_VOL" ] || die "missing --volume"
[ -n "$STAGE1_OBJ" ] || die "missing --object"
[ -f "$STAGE1_OBJ" ] || die "Stage 1 object not found: $STAGE1_OBJ"
[ -f "$PTY_HELPER" ] || die "PTY helper not found: $PTY_HELPER"

VOL="$TARGET_VOL"
case "$VOL" in
  /*) ;;
  *) VOL="/Volumes/$VOL" ;;
esac
[ -d "$VOL" ] || die "target volume $VOL is not mounted"

# Verify live APFS volume group matches expected volume group when given.
LIVE_GROUP=$("$DISKUTIL_BIN" info "$VOL" 2>/dev/null | sed -n 's/^ *APFS Volume Group: *//p' | sed -n '1p' | tr 'a-f' 'A-F')
[ -n "$LIVE_GROUP" ] || die "could not determine APFS Volume Group for $VOL"
if [ -n "$EXPECTED_GROUP" ]; then
  EXP_UP=$(printf '%s' "$EXPECTED_GROUP" | tr 'a-f' 'A-F')
  validate_uuid "$EXP_UP" || die "invalid volume group UUID: $EXPECTED_GROUP"
  if [ "$LIVE_GROUP" != "$EXP_UP" ]; then
    die "$VOL APFS Volume Group ($LIVE_GROUP) does not match expected group ($EXP_UP)"
  fi
fi

# Verify Stage 1 SHA-256 if provided.
if [ -n "$STAGE1_SHA256" ]; then
  if command -v shasum >/dev/null 2>&1; then
    ACTUAL_SHA=$(shasum -a 256 "$STAGE1_OBJ" | awk '{print $1}')
  elif command -v sha256sum >/dev/null 2>&1; then
    ACTUAL_SHA=$(sha256sum "$STAGE1_OBJ" | awk '{print $1}')
  else
    die "neither shasum nor sha256sum available to verify Stage 1 object"
  fi
  if [ "$(printf '%s' "$ACTUAL_SHA" | tr 'A-F' 'a-f')" != "$(printf '%s' "$STAGE1_SHA256" | tr 'A-F' 'a-f')" ]; then
    die "Stage 1 SHA-256 mismatch (got $ACTUAL_SHA, expected $STAGE1_SHA256)"
  fi
fi

# Build kmutil configure-boot arguments.
set -- -c "$STAGE1_OBJ"
if [ "$RAW_MODE" -eq 1 ]; then
  set -- "$@" --raw --entry-point 2048 --lowest-virtual-address 0
fi
set -- "$@" -v "$VOL"
if [ "$COMPRESS" -eq 1 ] && [ "$RAW_MODE" -ne 1 ]; then
  set -- "$@" --compress
fi

if [ "$DRY_RUN" -eq 1 ]; then
  say "DRY-RUN: volume=$VOL group=$LIVE_GROUP owner=$OWNER lab_autofill=$LAB_AUTOFILL"
  [ -n "$BPUTIL_FLAGS" ] && say "DRY-RUN: would run $BPUTIL_BIN $BPUTIL_FLAGS -v $LIVE_GROUP -u $OWNER"
  say "DRY-RUN: would run $KMUTIL_BIN configure-boot $*"
  exit 0
fi

# Decide before any owner prompt. Only Apple's Startup Disk owns the
# authorization UI in an unpaired Recovery session. Opening the application
# cannot prove selection, pairing or enrollment.
check_recovery_pairing() {
  validate_uuid "$LIVE_GROUP" || die "cannot verify the live volume group"
  policy=$(LC_ALL=C "$BPUTIL_BIN" -d -v "$LIVE_GROUP" </dev/null) ||
    die "could not read the selected volume group's Recovery policy"
  # Match EnrollmentGate.swift. A current environment overrides the older
  # OS Type field. Never infer pairing from a substring such as Not Paired.
  state=$(printf '%s\n' "$policy" | awk -F: '
    NF == 2 {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", $1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
      if ($1 == "Current OS environment") { current++; env = tolower($2) }
      if ($1 == "OS Type") { legacy++; kind = tolower($2) }
      if ($1 == "OS Pairing Status") { count++; pairing = $2 }
    }
    END {
      if (current == 0 && legacy == 1) env = kind
      if (current > 1 || count != 1) exit 1
      if (env != "one true recoveryos" && env != "ordinary recoveryos" && env != "recoveryos") exit 1
      if (pairing == "Unpaired" || pairing == "Not Paired") print "startup-disk"
      else if (pairing == "Paired" && env == "one true recoveryos") print "paired"
      else exit 1
    }
  ') || die "cannot verify paired power-button Recovery for $VOL"
  unset policy
  case "$state" in
    paired) return 0 ;;
    startup-disk)
      [ -n "$EXPECTED_GROUP" ] || die "Startup Disk requires a verified target group"
      say "In Apple's Startup Disk, select the volume named ${VOL##*/} and authorize it there."
      say "If it is missing or requires reinstallation, stop and leave Recovery open."
      say "Enrollment is pending. Verify the selected disk and pairing before continuing."
      # Recovery carries the app itself even when /usr/bin/open is absent.
      app="/System/Applications/Utilities/Startup Disk.app/Contents/MacOS/Startup Disk"
      [ -x "$app" ] && "$app" </dev/null >/dev/null 2>&1 ||
        die "could not open Startup Disk. Choose Apple menu > Startup Disk."
      exit 75 ;;
    *) die "unknown Recovery pairing status" ;;
  esac
}

check_recovery_pairing

TMPBASE="${TMPDIR:-/private/var/tmp}"
[ -d "$TMPBASE" ] || TMPBASE="/tmp"
WORK_DIR="$TMPBASE/aurora-stage1-enrol.$$"
mkdir -p "$WORK_DIR" || die "cannot create working directory $WORK_DIR"
chmod 700 "$WORK_DIR" 2>/dev/null || true

run_authorized() {
  ts_file="$1"
  shift
  if [ "$LAB_AUTOFILL" -eq 1 ]; then
    sh "$PTY_HELPER" --lab-autofill --cred "$CRED_FILE" --user "$OWNER" --log "$ts_file" --timeout "$TIMEOUT" -- "$@"
    return $?
  fi
  # Builtin printf pipes PASS in memory into --pass-fd 0 (zero files, zero argv, zero env).
  printf '%s\n' "$PASS" | sh "$PTY_HELPER" --user "$OWNER" --pass-fd 0 --log "$ts_file" --timeout "$TIMEOUT" -- "$@"
}

prompt_password() {
  PASS=""
  if [ ! -r "$TTY_DEV" ]; then
    die "no interactive terminal ($TTY_DEV) available for owner password prompt"
  fi
  printf 'Password for %s to authorise the Aurora update: ' "$OWNER" > "$TTY_DEV"
  if [ -t 3 ] 3<"$TTY_DEV"; then
    stty -echo < "$TTY_DEV" || die "refusing to read password with terminal echo enabled"
    TTY_ECHO_DISABLED=1
  fi
  if ! IFS= read -r PASS < "$TTY_DEV"; then
    restore_tty
    printf '\n' > "$TTY_DEV" 2>/dev/null || true
    PASS=""
    say "Aborted: no password entered. Nothing was changed."
    exit 1
  fi
  restore_tty
  printf '\n' > "$TTY_DEV" 2>/dev/null || true
  if [ -z "$PASS" ]; then
    say "Aborted: empty password. Nothing was changed."
    exit 1
  fi
}

restore_boot_default() {
  [ -n "$RESTORE_BOOT" ] || return 0
  rb="$RESTORE_BOOT"
  case "$rb" in
    /*) ;;
    *) rb="/Volumes/$rb" ;;
  esac
  if [ "$LAB_AUTOFILL" -eq 1 ]; then
    {
      IFS= read -r _lu || _lu=""
      IFS= read -r _lp || _lp=""
      printf '%s\n' "$_lp"
    } < "$CRED_FILE" | "$BLESS_BIN" --mount "$rb" --setBoot --user "$OWNER" --stdinpass >> "${LOG_FILE:-/dev/null}" 2>&1
    return $?
  fi
  printf '%s\n' "$PASS" | "$BLESS_BIN" --mount "$rb" --setBoot --user "$OWNER" --stdinpass >> "${LOG_FILE:-/dev/null}" 2>&1
}

# Execute bputil (if requested) and kmutil configure-boot with retry on wrong password.
attempt=1
bputil_done=0
if [ -z "$BPUTIL_FLAGS" ]; then
  bputil_done=1
fi

while :; do
  if [ "$LAB_AUTOFILL" -ne 1 ]; then
    prompt_password
  fi

  if [ "$bputil_done" -eq 0 ]; then
    bp_ts="$WORK_DIR/bputil-${attempt}.ts"
    run_authorized "$bp_ts" "$BPUTIL_BIN" "$BPUTIL_FLAGS" -v "$LIVE_GROUP" -u "$OWNER"
    bprc=$?
    if [ -n "$LOG_FILE" ] && [ -f "$bp_ts" ]; then
      sed '/[Pp]assword/d' "$bp_ts" >> "$LOG_FILE"
    fi
    if [ "$bprc" -ne 0 ]; then
      if [ "$LAB_AUTOFILL" -ne 1 ] && is_auth_failure_output "$bp_ts"; then
        PASS=""
        if [ "$attempt" -lt "$MAX_ATTEMPTS" ]; then
          printf 'Incorrect password for %s. Please try again.\n' "$OWNER" > "$TTY_DEV"
          attempt=$((attempt + 1))
          continue
        fi
        die "authentication failed for $OWNER after $MAX_ATTEMPTS attempts"
      fi
      PASS=""
      die "bputil $BPUTIL_FLAGS failed (rc=$bprc)"
    fi
    bputil_done=1
  fi

  km_ts="$WORK_DIR/kmutil-${attempt}.ts"
  run_authorized "$km_ts" "$KMUTIL_BIN" configure-boot "$@"
  kmrc=$?
  if [ -n "$LOG_FILE" ] && [ -f "$km_ts" ]; then
    sed '/[Pp]assword/d' "$km_ts" >> "$LOG_FILE"
  fi
  if [ "$kmrc" -eq 0 ]; then
    break
  fi

  if [ "$LAB_AUTOFILL" -ne 1 ] && is_auth_failure_output "$km_ts"; then
    PASS=""
    if [ "$attempt" -lt "$MAX_ATTEMPTS" ]; then
      printf 'Incorrect password for %s. Please try again.\n' "$OWNER" > "$TTY_DEV"
      attempt=$((attempt + 1))
      continue
    fi
    die "authentication failed for $OWNER after $MAX_ATTEMPTS attempts"
  fi
  PASS=""
  die "kmutil configure-boot failed (rc=$kmrc)"
done

if [ -n "$RESTORE_BOOT" ]; then
  restore_boot_default || die "Stage 1 enrolled, but could not restore startup disk to $RESTORE_BOOT"
fi

PASS=""
unset PASS
say "Stage 1 enrolled for $VOL ($LIVE_GROUP) by owner $OWNER."
exit 0
