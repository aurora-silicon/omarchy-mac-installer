#!/bin/bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

python3 - "$ROOT/Packaging/pkg/scripts/postinstall" <<'PY'
import os
from pathlib import Path
import subprocess
import sys
import tempfile

source = Path(sys.argv[1]).read_text()
start = source.index('if [[ -f "$PLIST"')
end = source.index('APP="/Applications/', start)
with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    # launchd stand-in: the old service stays registered for $LINGER prints
    # after bootout; bootstrap succeeds unless $BOOTSTRAP_FAILS is set, and is
    # refused while the old service is still registered.
    stub = root / "launchctl"
    stub.write_text("""#!/bin/bash
echo "$1" >> "$CALLS"
case $1 in
  bootout) exit 0 ;;
  print)
    if grep -q '^bootstrap$' "$CALLS"; then
      [[ $FAULT != registration ]]
      exit $?
    fi
    prints=$(grep -c '^print$' "$CALLS")
    (( prints > LINGER )) && exit 1
    exit 0 ;;
  bootstrap)
    prints=$(grep -c '^print$' "$CALLS")
    (( prints > LINGER )) || { echo 'Bootstrap failed: 5: Input/output error'; exit 5; }
    [[ -z $BOOTSTRAP_FAILS ]] || { echo 'Bootstrap failed: 37'; exit 37; }
    exit 0 ;;
esac
exit 2
""")
    stub.chmod(0o755)
    script = root / "probe.sh"
    body = source[start:end].replace("/bin/launchctl", '"$STUB"')
    body = body.replace("/bin/sleep 0.1", "/bin/true")
    body = body.replace("/usr/bin/logger", "/bin/true")
    script.write_text("""#!/bin/bash
set -u
LABEL=fixture
HELPER=/fixture/helper
CHOWN=chown_stub
CHMOD=chmod_stub
PLIST_BUDDY=plist_stub
chown_stub() { [[ $1 == -h && $2 == root:wheel && $3 == "$PLIST" && $FAULT != owner ]]; }
chmod_stub() { [[ $1 == 0644 && $2 == "$PLIST" && $FAULT != mode ]]; }
secure_helper() { [[ $1 == "$HELPER" && $FAULT != helper ]]; }
plist_stub() {
  [[ $1 == -c && $3 == "$PLIST" && $FAULT != unreadable ]] || return 1
  case $2 in
    'Print :Label') [[ $FAULT == label ]] && echo other || echo "$LABEL" ;;
    'Print :Program') [[ $FAULT == program ]] && echo /old/helper || echo "$HELPER" ;;
    *) return 1 ;;
  esac
}
""" + body)
    plist = root / "fixture job.plist"
    plist.touch()
    link = root / "link.plist"
    link.symlink_to(plist)
    calls = root / "calls"
    base = dict(os.environ, CALLS=str(calls), STUB=str(stub), PLIST=str(plist),
                LINGER="0", BOOTSTRAP_FAILS="", FAULT="")
    for fault in ("owner", "mode", "label", "program", "unreadable", "link", "helper", "registration"):
        calls.write_text("")
        env = dict(base, FAULT=fault, PLIST=str(link if fault == "link" else plist))
        result = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True)
        made = calls.read_text().split()
        assert result.returncode == 1, (fault, made, result.stderr)
        if fault == "registration":
            assert made[-2:] == ["bootstrap", "print"] and "did not register" in result.stderr
        else:
            assert not made, (fault, made)
    # (old service lingers for N prints, bootstrap fails, exit status, bootstraps run)
    for linger, fails, status, bootstraps in [
        (0, "", 0, 1),     # gone at once: one bootstrap
        (5, "", 0, 1),     # still tearing down: wait, then one bootstrap
        (99, "", 0, 1),    # gone after 10 s: still waiting, one bootstrap
        (249, "", 0, 1),   # gone on the last check: still one bootstrap
        (251, "", 1, 0),   # still there after every check: fail
        (1000, "", 1, 0),  # never goes: fail without bootstrapping over it
        (0, "1", 1, 1),    # a real bootstrap failure is reported, not retried
    ]:
        calls.write_text("")
        env = dict(base, LINGER=str(linger), BOOTSTRAP_FAILS=fails)
        result = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True)
        assert result.returncode == status, (linger, fails, result.stderr)
        made = calls.read_text().split()
        assert made[0] == "bootout", made
        assert made.count("bootstrap") == bootstraps, (linger, made)
        if bootstraps:
            assert "Input/output error" not in result.stderr, result.stderr
print("PASS: validate the installed job before bootout, bootstrap once and verify registration")
PY
