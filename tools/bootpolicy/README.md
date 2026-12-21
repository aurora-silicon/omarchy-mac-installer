# bootpolicy: LocalPolicy files on iSCPreboot from Linux

`iscp.py` reads and writes the per-volume-group `LocalPolicy` files on the iSCPreboot volume (`<group UUID>/LocalPolicy/<nonce hash>.img4`, `.recovery.img4`) from Linux, using the `apfuse` CLI from apfs-linux-rs on the unmounted partition. It is the disk half of creating or re-signing a boot policy without macOS. The SEP half (getting the policies signed) is separate work and is not in this directory.

## What the writer guarantees

- It claims the block device with `O_RDWR|O_EXCL` for the whole write interval: no write runs on a mounted or already-claimed device, and nothing can mount it meanwhile.
- Every file goes in as a temp, is read back and compared, then renamed to its final name. A failure at any point removes only what this call provably made: the temp only if its own create succeeded, the final only if its rename was attempted, the temp moved and the final holds exactly its bytes. A temp or final written by anything else is kept. If ownership or the cleanup cannot be verified, the writer raises and says the state is unknown or incomplete; it never reports a clean state it has not checked.
- It never overwrites an existing name and refuses to run over a stale temp.
- `remove()` refuses any file of the blessed generation and refuses to run without a valid blessed nonce hash (48 bytes or 96 hex digits), so a rollback cannot delete the policy iBoot currently boots. `residue()` lists anything left of a proposed generation and raises if the group cannot be listed, so a rollback is only called clean after a real check.

## Order a policy commit must follow

These are the safety rules the writer was built for. They come from committing policies from Linux on a Mac mini (M2) and a MacBook Air (M2).

1. Back up the GPT and the whole iSCPreboot partition to another disk first.
2. Check each policy file you depend on (by its own hash), not a hash of the whole device: the device changes with every checkpoint.
3. Re-sign the policy of every volume group that has one, not only the new group. Committing a new nonce invalidates every policy signed for the old one; a group left out stops booting.
4. Stage all new-generation files, read them back, and check every new pair before the commit. If anything fails, roll back with `remove()` and confirm with `residue()`.
5. After the commit request, if its result is unknown, do not reboot: find out whether the nonce moved first.
6. Never make a new volume group the boot default until it has a main policy as well as its recovery policy. With only a recovery policy, the Mac loops at power-on and Startup Options does not open.

## Tests

`python3 -m unittest tests/test_bootpolicy_iscp.py` runs the guards against an in-memory fake `apfuse`. It touches no device.
