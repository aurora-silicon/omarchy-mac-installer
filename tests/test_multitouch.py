# SPDX-License-Identifier: MIT
import unittest

from asahi_firmware import multitouch


class MultitouchDeviceKeyTest(unittest.TestCase):
    def test_device_key_to_kind_recognizes_c1fd_c1fe_and_c1fb(self):
        self.assertEqual(
            multitouch.device_key_to_kind("C1FD0001"),
            multitouch.DEVICE_KIND_TRACKPAD,
        )
        self.assertEqual(
            multitouch.device_key_to_kind("C1FE0001"),
            multitouch.DEVICE_KIND_TRACKPAD,
        )
        self.assertEqual(
            multitouch.device_key_to_kind("C1FB0001"),
            multitouch.DEVICE_KIND_TOUCHBAR,
        )
        self.assertEqual(
            multitouch.device_key_to_kind("C1FA0001"),
            multitouch.DEVICE_KIND_UNKNOWN,
        )


if __name__ == "__main__":
    unittest.main()
