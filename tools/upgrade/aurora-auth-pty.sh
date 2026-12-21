#!/bin/sh
# SPDX-License-Identifier: MIT
# aurora-auth-pty.sh - zero-leak PTY helper for bputil/kmutil in macOS Recovery (1TR).
#
# Usage (default interactive/pipe mode — zero credential files):
#   printf '%s\n' "$PASS" | aurora-auth-pty.sh --log TS --user OWNER --pass-fd 0 [--timeout N] -- CMD [ARGS...]
#
# Usage (lab auto-fill ONLY when --lab-autofill is explicitly passed):
#   aurora-auth-pty.sh --lab-autofill --cred FILE --log TS [--timeout N] -- CMD [ARGS...]
#
# Security boundaries:
# - Never writes the password to any file, log, environment variable, or NVRAM.
# - Never passes the password on any external command's argv (no sed s/$PASS/...).
# - Rejects --cred unless --lab-autofill is explicitly set.
# - Scrubs the output typescript using shell builtins only so the password never
#   appears in any file or process command line.

set -u

TS=""
OWNER=""
PASS_FD=""
CRED=""
LAB_AUTOFILL=0
TIMEOUT=300
EPASS=""

cleanup() {
  EPASS=""
  unset EPASS
  [ -n "${PIDF:-}" ] && rm -f "$PIDF" 2>/dev/null || true
  [ -n "${DONE:-}" ] && rm -f "$DONE" 2>/dev/null || true
}
trap cleanup EXIT INT TERM HUP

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

while [ $# -gt 0 ]; do
  case "$1" in
    --log)
      [ $# -ge 2 ] || { echo "aurora-auth-pty: --log requires an argument" >&2; exit 2; }
      TS="$2"; shift 2 ;;
    --user)
      [ $# -ge 2 ] || { echo "aurora-auth-pty: --user requires an argument" >&2; exit 2; }
      OWNER="$2"; shift 2 ;;
    --pass-fd)
      [ $# -ge 2 ] || { echo "aurora-auth-pty: --pass-fd requires an argument" >&2; exit 2; }
      PASS_FD="$2"; shift 2 ;;
    --lab-autofill)
      LAB_AUTOFILL=1; shift ;;
    --cred)
      [ $# -ge 2 ] || { echo "aurora-auth-pty: --cred requires an argument" >&2; exit 2; }
      CRED="$2"; shift 2 ;;
    --timeout)
      [ $# -ge 2 ] || { echo "aurora-auth-pty: --timeout requires an argument" >&2; exit 2; }
      TIMEOUT="$2"; shift 2 ;;
    --)
      shift; break ;;
    *)
      echo "aurora-auth-pty: unknown argument: $1" >&2; exit 2 ;;
  esac
done

[ -n "$TS" ] && [ $# -ge 1 ] || {
  echo "usage: aurora-auth-pty.sh --log TS --user OWNER --pass-fd 0 [--timeout N] -- CMD [ARGS...]" >&2
  exit 2
}

case "$TIMEOUT" in
  ""|*[!0-9]*) echo "aurora-auth-pty: invalid --timeout" >&2; exit 2 ;;
esac

if [ -n "$CRED" ] && [ "$LAB_AUTOFILL" -ne 1 ]; then
  echo "aurora-auth-pty: --cred is refused without explicit --lab-autofill" >&2
  exit 2
fi

if [ "$LAB_AUTOFILL" -eq 1 ]; then
  if [ -n "$PASS_FD" ]; then
    echo "aurora-auth-pty: cannot combine --lab-autofill with --pass-fd" >&2
    exit 2
  fi
  [ -n "$CRED" ] && [ -f "$CRED" ] || {
    echo "aurora-auth-pty: --lab-autofill requires an existing --cred file" >&2
    exit 3
  }
  # Verify mode 600 (BSD/Darwin stat -f vs GNU stat -c).
  case "$(uname -s 2>/dev/null || echo unknown)" in
    Darwin|*BSD*)
      cmode=$(stat -f '%Lp' "$CRED" 2>/dev/null || echo "")
      cown=$(stat -f '%u' "$CRED" 2>/dev/null || echo "")
      ;;
    *)
      cmode=$(stat -c '%a' "$CRED" 2>/dev/null || echo "")
      cown=$(stat -c '%u' "$CRED" 2>/dev/null || echo "")
      ;;
  esac
  if [ "$cmode" != "600" ]; then
    echo "aurora-auth-pty: credential file must be mode 600 (is ${cmode:-unknown})" >&2
    exit 3
  fi
  if [ "$(id -u)" -eq 0 ] && [ "$cown" != "0" ]; then
    echo "aurora-auth-pty: credential file must be owned by root (uid=${cown:-unknown})" >&2
    exit 3
  fi
  {
    IFS= read -r cred_user || cred_user=""
    IFS= read -r EPASS || EPASS=""
  } < "$CRED"
  if [ -z "$OWNER" ]; then
    OWNER="$cred_user"
  elif [ "$OWNER" != "$cred_user" ]; then
    echo "aurora-auth-pty: --user does not match lab credential file user" >&2
    exit 3
  fi
else
  if [ "$PASS_FD" != "0" ]; then
    echo "aurora-auth-pty: --pass-fd 0 is required in interactive/pipe mode" >&2
    exit 2
  fi
  IFS= read -r EPASS || EPASS=""
fi

if ! validate_username "$OWNER"; then
  echo "aurora-auth-pty: invalid owner username" >&2
  exit 3
fi
if [ -z "$EPASS" ]; then
  echo "aurora-auth-pty: empty password refused" >&2
  exit 3
fi

# Temp coordination files hold ONLY PID / empty marker — NEVER credentials.
TMPBASE="${TMPDIR:-/private/var/tmp}"
[ -d "$TMPBASE" ] || TMPBASE="/tmp"
PIDF="$TMPBASE/aurora-auth-pty.$$.pid"
DONE="$TMPBASE/aurora-auth-pty.$$.done"
rm -f "$PIDF" "$DONE" 2>/dev/null || true
: > "$TS"

# True once a fixed substring appears in the typescript.
seen() {
  [ -n "$(sed -n "/$1/p" "$TS" 2>/dev/null)" ]
}

# True when the typescript's last unfinished line contains stem and ends with ':'.
prompt() {
  l=$(sed -n '$p' "$TS" 2>/dev/null | tr -d '\r')
  case "$l" in
    *"$1"*:|*"$1"*": ") return 0 ;;
  esac
  return 1
}

nap() {
  sleep 0.2 2>/dev/null || sleep 1
}

# Event-driven answerer: writes answers into the PTY pipe using shell builtins only.
answers() {
  sy=0; su=0; sp=0; grace=0
  while :; do
    [ -f "$DONE" ] && break
    if [ $sy -eq 0 ] && { seen "y or n" || seen 'y\/n' || seen 'yes\/no' || seen '\[y\/n\]'; }; then
      printf 'y\n'
      sy=1
    fi
    if [ $su -eq 0 ] && { prompt "sername" || prompt "ser name" || prompt "uthorized user"; }; then
      printf '%s\n' "$OWNER"
      su=1
    fi
    if [ $sp -eq 0 ] && prompt "assword"; then
      # Brief pause lets the child's getpass() complete TCSAFLUSH/echo-off.
      nap
      printf '%s\n' "$EPASS"
      sp=1
    fi
    if [ $sp -eq 1 ]; then
      grace=$((grace + 1))
      [ $grace -ge 5 ] && break
    fi
    nap
  done
}

# Watchdog kills the child process group on timeout.
(
  t=0
  while [ ! -f "$DONE" ]; do
    if [ "$t" -ge "$TIMEOUT" ]; then
      p=$(sed -n 1p "$PIDF" 2>/dev/null || true)
      if [ -n "$p" ]; then
        kill -TERM "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true
        sleep 2
        kill -KILL "-$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || true
      fi
      break
    fi
    sleep 1
    t=$((t + 1))
  done
) &
WD=$!

run_pty() {
  if [ -n "${AURORA_PTY_RUNNER:-}" ]; then
    "$AURORA_PTY_RUNNER" "$TS" "$PIDF" "$@"
    return $?
  fi
  # macOS Recovery uses BSD script(1): script -q -t 0 <file> <cmd> [args...]
  script -q -t 0 "$TS" /bin/sh -c "echo \$\$ > \"$PIDF\"; exec \"\$@\"" sh "$@"
}

answers | {
  run_pty "$@"
  rc=$?
  : > "$DONE"
  exit $rc
}
rc=$?

kill "$WD" 2>/dev/null || true
wait "$WD" 2>/dev/null || true

# Zero-leak scrub using shell builtins ONLY (never pass $EPASS on external argv!).
# Preserves non-secret diagnostic messages such as "Incorrect password" so the
# caller can retry cleanly while redacting any line containing the secret itself.
if [ -f "$TS" ]; then
  TS_CLEAN="${TS}.clean.$$"
  : > "$TS_CLEAN"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *"$EPASS"*)
        printf '[redacted]\n' >> "$TS_CLEAN"
        ;;
      *)
        printf '%s\n' "$line" >> "$TS_CLEAN"
        ;;
    esac
  done < "$TS"
  mv -f "$TS_CLEAN" "$TS"
fi

EPASS=""
unset EPASS
exit "$rc"
