# SPDX-License-Identifier: MIT
"""Test the installed optional Stage 1 preparation package with synthetic data."""

from dataclasses import replace
from hashlib import sha256
import io
import json
from pathlib import Path
import struct
import sys
import unittest
import warnings
import zipfile

sys.path.insert(0, str(Path(sys.argv.pop(1)).resolve()))
import aurora_stage1 as stage

ESP = '11111111-2222-3333-4444-555555555555'
TARGET = 'm1n1/boot.bin'
VERSION = '1.0.0b42'
INFO = dict(project='aurora-silicon/aura', variant='stage1', commit='f' * 40, version=VERSION)


def image():
    data = bytearray(32768)

    def put(offset, value):
        data[offset:offset + len(value)] = value

    put(64, b'chosen.aurora,aura-stage1-version=' + VERSION.encode() + b'\0')
    put(256, b'AURORA-S1-CFG01\0' + struct.pack('<II', 1, 0))
    put(0x808, b'AURALOAD')
    put(len(data) - 8, b'STACKBOT')
    return bytes(data)


def bundle(raw, wrapper=None, info=INFO, duplicate=False):
    if wrapper is None:
        wrapper = stage.boot.wrap(raw)
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, 'w', zipfile.ZIP_DEFLATED) as z:
        z.writestr('aura.bin', raw)
        z.writestr('aura-boot.macho', wrapper)
        z.writestr('BUILD-INFO.json', json.dumps(info))
        if duplicate:
            with warnings.catch_warnings():
                warnings.simplefilter('ignore', UserWarning)
                z.writestr('aura.bin', raw)

    def member(data):
        return stage.Member(len(data), sha256(data).hexdigest())

    data = buffer.getvalue()
    return data, stage.Release(VERSION, INFO['commit'], sha256(data).hexdigest(),
                               member(raw), member(wrapper))


class Stage1PairTests(unittest.TestCase):
    def test_identifiers_follow_the_configured_raw_image(self):
        raw = image()
        filled = stage.configuration.fill(raw, ESP, TARGET, 0)
        result = stage.prepare(*bundle(raw), ESP, TARGET)
        self.assertEqual(result, stage.boot.wrap(filled))
        self.assertNotEqual(result, stage.boot.wrap(raw).replace(raw, filled))
        self.assertNotEqual(result, stage.prepare(*bundle(raw), ESP, 'alternate/boot.bin'))

    def test_requires_all_pins(self):
        data, pins = bundle(image())
        for wrong in (replace(pins, archive_digest='0' * 64),
                      replace(pins, commit='0' * 40), replace(pins, version='1.0.0b43'),
                      replace(pins, raw=replace(pins.raw, digest='0' * 64)),
                      replace(pins, macho=replace(pins.macho, digest='0' * 64)),
                      replace(pins, raw=replace(pins.raw, size=42)),
                      replace(pins, macho=replace(pins.macho, size=42))):
            with self.subTest(pins=wrong), self.assertRaises(ValueError):
                stage.prepare(data, wrong, ESP, TARGET)

    def test_refuses_incompatible_members_even_with_matching_hashes(self):
        raw = image()
        filled = stage.configuration.fill(raw, ESP, TARGET, 0)
        for bad in (bundle(raw, stage.boot.wrap(filled)), bundle(filled),
                    bundle(raw, duplicate=True), bundle(raw, info=dict(INFO, variant='stage2')),
                    bundle(raw.replace(b'1.0.0b42', b'1.0.0b41'))):
            with self.subTest(pins=bad[1]), self.assertRaises(ValueError):
                stage.prepare(*bad, ESP, TARGET)

    def test_invalid_destination(self):
        for uuid, path in (('unknown', TARGET), (ESP, '../boot.bin'), (ESP, '/boot.bin')):
            with self.subTest(uuid=uuid, path=path), self.assertRaises(ValueError):
                stage.prepare(*bundle(image()), uuid, path)


if __name__ == '__main__':
    unittest.main()
