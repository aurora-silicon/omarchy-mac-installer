#!/bin/bash
# SPDX-License-Identifier: MIT
# Pack image-builder/firmware-ordering/aurora-vendor-order.install with the real mkinitcpio
# against a real kernel module tree (aurora-installer#274), inside an Arch Linux container:
#   docker run --rm -v "$PWD:/src:ro" archlinux:latest bash /src/macOS/test/initcpio-vendor-order.sh
# Case "absent":  the kernel has no Neo Wi-Fi module; the image must build without it.
# Case "present": the kernel has it; the image must carry it (control for the optional form).
# Case "no-world": neither the module nor the Neo regulatory file; the image must still build.
# The Apple Silicon modules (aop, aop_als, mt7932_fullmac) do not exist in this x86 kernel, so
# the fixture installs a real module file under each name and runs depmod.
set -euo pipefail
src=${SRC:-/src}
hook="$src/macOS/image-builder/firmware-ordering/aurora-vendor-order.install"
[[ -r $hook ]] || { echo "no hook at $hook" >&2; exit 2; }

pacman -Sy --noconfirm --needed mkinitcpio linux >/dev/null
kver=$(ls /usr/lib/modules | head -1)
mods=/usr/lib/modules/$kver
donor=$(find "$mods/kernel" -name 'dummy.ko*' | head -1)
[[ -n $donor ]] || { echo "no donor module in $mods" >&2; exit 2; }
ext=${donor##*/dummy}

install -Dm644 "$hook" /usr/lib/initcpio/install/aurora-vendor-order
for f in /usr/lib/modprobe.d/aurora-firmware-order.conf \
  /usr/lib/omarchy/initcpio/aurora-peripheral-firmware.sh \
  /usr/lib/systemd/system/aurora-peripheral-firmware.service \
  /usr/lib/omarchy/initcpio/aurora-vendor-order-cryptsetup.conf; do
  install -Dm644 /dev/null "$f"
done
world=/usr/lib/firmware/mediatek/mt7932/policy/world-XZ.bin
printf 'HOOKS=(base aurora-vendor-order)\nMODULES=()\nBINARIES=()\nFILES=()\nCOMPRESSION=cat\n' >/tmp/vo.conf

set_modules() {
  rm -rf "$mods/extra"
  install -d "$mods/extra"
  for m in "$@"; do cp "$donor" "$mods/extra/$m$ext"; done
  depmod "$kver"
}

pack() {
  local name=$1 rc=0
  mkinitcpio -c /tmp/vo.conf -k "$kver" -g "/tmp/$name.img" >"/tmp/$name.log" 2>&1 || rc=$?
  echo "$name: mkinitcpio rc=$rc"
  grep -E 'ERROR|WARNING' "/tmp/$name.log" || true
  [[ $rc == 0 ]] || return 1
  lsinitcpio "/tmp/$name.img" >"/tmp/$name.list"
}

fail=0
has() { grep -q "$2" "/tmp/$1.list"; }

install -Dm644 /dev/null "$world"
set_modules aop aop_als
if pack absent; then
  if has absent 'mt7932_fullmac'; then echo "FAIL absent: image carries mt7932_fullmac"; fail=1; else echo "PASS absent"; fi
  has absent "${world#/}" || { echo "FAIL absent: world-XZ missing from the image"; fail=1; }
else
  echo "FAIL absent: image did not build"; fail=1
fi

set_modules aop aop_als mt7932_fullmac
if pack present; then
  if has present "extra/mt7932_fullmac$ext"; then echo "PASS present"; else echo "FAIL present: module not packed"; fail=1; fi
  has present "extra/aop$ext" || { echo "FAIL present: aop not packed"; fail=1; }
else
  echo "FAIL present: image did not build"; fail=1
fi

rm -f "$world"
set_modules aop aop_als
if pack no-world; then echo "PASS no-world"; else echo "FAIL no-world: image did not build"; fail=1; fi

exit $fail
