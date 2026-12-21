# Firmware inventory check

Run `python3 tools/check-firmware-inventory.py INVENTORY ESP` from the repository root using Python 3.11 or newer with a read-only view of the installed ESP. The check exits unsuccessfully if an expected file is missing, empty, repeated or differs from the expected SHA-256. It reports counts without printing machine-specific record names or digests.

Prepare the inventory independently for the installation under test. Supply a JSON object with two maps, `local` and `vendor`. Each map uses archive-relative filenames as keys and lowercase SHA-256 digests as values. Repeated keys invalidate the inventory.

- For `local`, use the machine's own Hardware FactoryData records under `com.apple.factorydata/` in `aurora/all_firmware.tar.gz` or, if absent, `asahi/all_firmware.tar.gz`. Include camera `iCCl` records and local sealing or trust records where present. Keep the inventory and archive private.
- For `vendor`, use the expected output of the firmware conversion from the admitted matching IPSW, plus the expected output of any local calibration conversion. List the exact outputs required by the hardware under test in `vendorfw/firmware.tar`. Derive expectations from independent source inputs, never from the archives being checked.

FactoryData records must be regular files. The vendor packager can store identical outputs as hard links. List both names and their expected digests. The checker accepts a vendor hard link only when it points directly to an earlier, verified regular file with the same expected digest.

## Complete camera and FactoryData check

For fresh installation rows, run `python3 tools/check-firmware-inventory.py --complete-factory-isp INVENTORY ESP`. Include every regular file from the unit's Hardware FactoryData cache and every `apple/isp_*.dat` setfile from the matching restore image. Both sets must be nonempty. A camera-equipped Mac can have zero `iCCl` records. In that case an unexpected camera record on the ESP fails the check.

This mode reports missing, extra, differing and invalid counts separately. Unlisted files outside those two sets are ignored. Additional listed files are still checked. Without this option the checker accepts partial inventories and ignores all unlisted files.

Treat an unreadable or unverified source as an incomplete test row. Hash matching verifies collection and conversion. Kernel calibration application and inputs handed through the device tree require separate runtime rows.

## Touchscreen firmware

When the selected restore identity includes `Ap,TouchASICFW`, include `apple/tpkiwifw-<machine>.bin` in the vendor inventory. Compute the expected HIDF from the matching restore component and this Mac’s own GpCD record using the native Kiwi converter. The raw IM4P alone cannot satisfy this check. Include the GpCD record in the local inventory if present.

The standalone `asahi-fwextract` rebuild reads the selected component through `fud_firmware/<machine>/Ap,TouchASICFW.im4p` in this Mac’s fallback archive. It uses each local value that passes the image’s property checks and keeps the image default for other properties. Without a selected component it produces no touchscreen image. If the selected component cannot be converted or the archive has ambiguous inputs, the rebuild fails before replacing the previous vendor package.
