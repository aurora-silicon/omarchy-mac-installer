# SPDX-License-Identifier: MIT
"""File-backed upgrade experiment. Called under the fixture writer lock."""

import hashlib
import json
import os
import re
import stat
import tempfile
from pathlib import Path


def read_regular(path):
    try:
        mode = path.lstat().st_mode
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(mode):
        raise ValueError("unexpected progress file type")
    return path.read_bytes()


def begin(upgrade, path, state):
    """Resume publication only for the same initial attempt, before any APFS writes."""
    if not re.fullmatch("[a-f0-9]{64}", state.get("image_attempt", "")) or "rollback_verified" in state:
        raise ValueError("expected a new image attempt")
    record = Path(upgrade.state_path())
    saved = read_regular(record)
    progress = read_regular(path)
    if saved is None:
        if progress is not None:
            raise ValueError("previous progress still present")
        upgrade.save_state(state)
        saved = read_regular(record)
    if saved is None or json.loads(saved) != state:
        raise ValueError("different saved attempt")
    binding = hashlib.sha256(saved).hexdigest()
    initial = f"test-v1 {binding} - -\n".encode()
    if progress is None:
        # A failed flush must not leave an empty active file blocking retry.
        # Publish without replacing any other writer's progress.
        with tempfile.NamedTemporaryFile(dir=path.parent) as stream:
            stream.write(initial)
            stream.flush()
            os.fsync(stream.fileno())
            os.link(stream.name, path)
    elif progress != initial:
        raise ValueError("progress already advanced or changed")
    else:
        with path.open("rb") as stream:
            os.fsync(stream.fileno())
    upgrade.sync_directory(path.parent)


def archive(upgrade, path):
    """Retire the writer's last known bytes after verified rollback, before removing state."""
    saved = upgrade.load_state()
    expected = saved.get("image_progress", "")
    if saved.get("rollback_verified") is not True or not re.fullmatch("[a-f0-9]{64}", expected):
        raise ValueError("unverified rollback")
    target = path.with_name(f"{path.name}.{expected}.done")
    active = read_regular(path)
    previous = read_regular(target)
    if active is None and previous is None:
        raise ValueError("missing progress")
    for data in (active, previous):
        if data is not None and hashlib.sha256(data).hexdigest() != expected:
            raise ValueError("progress changed")
    if active is not None:
        if previous is None:
            os.link(path, target)
        elif not path.samefile(target):
            raise ValueError("unrelated archive")
        # The archive must survive a crash before the active name disappears.
        upgrade.sync_directory(path.parent)
        path.unlink()
    upgrade.sync_directory(path.parent)
    return target
