# SPDX-License-Identifier: MIT
"""Wi-Fi collector on synthetic trees: a file it cannot place is left out
and the rest of the tree is still collected."""
import pathlib, sys, tempfile, unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from asahi_firmware.wifi import WiFiFWCollection  # noqa: E402

GOOD = {
    "C-4387__s-C2/maui.trx": b"firmware",
    "C-4387__s-C2/P-maui-X3_M-XXXX_V-u__m-3.1.txt": b"boardrev=0x1\nmacaddr = 00:00\n",
}
GOOD_NAMES = ["brcm/brcmfmac4387c2-pcie.apple,maui.bin",
              "brcm/brcmfmac4387c2-pcie.apple,maui.txt"]


class Names(unittest.TestCase):
    def collect(self, extra):
        with tempfile.TemporaryDirectory() as tmp:
            for name, data in {**GOOD, **extra}.items():
                path = pathlib.Path(tmp) / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
            with self.assertLogs("asahi_firmware.wifi", "WARNING") as logs:
                files = dict(WiFiFWCollection(tmp).files())
        return files, logs.output

    def test_well_named_tree(self):
        with tempfile.TemporaryDirectory() as tmp:
            for name, data in GOOD.items():
                path = pathlib.Path(tmp) / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
            with self.assertNoLogs("asahi_firmware.wifi", "WARNING"):
                files = dict(WiFiFWCollection(tmp).files())
        self.assertEqual(sorted(files), GOOD_NAMES)
        self.assertEqual(files[GOOD_NAMES[1]].data, b"boardrev=0x1\nmacaddr= 00:00\n")

    def check(self, extra, mention):
        files, logs = self.collect(extra)
        self.assertEqual(sorted(files), GOOD_NAMES)
        self.assertEqual(len(logs), len(extra), logs)
        for line in logs:
            self.assertIn(mention, line)

    def test_name_without_key_value_parts(self):
        self.check({"C-4387__s-C2/notes.txt": b"a=b\n"}, "notes.txt")

    def test_unknown_key(self):
        self.check({"C-4387__s-C2/maui_Z-new.trx": b"other"}, "Z-new")

    def test_file_outside_a_chip_directory(self):
        self.check({"fiji.trx": b"other", "extra/fiji.trx": b"other",
                    "C-4387/fiji.trx": b"other"}, ".trx")

    def test_nvram_that_does_not_parse(self):
        self.check({"C-4387__s-C2/P-fiji_M-XXXX.txt": b"no separator\n",
                    "C-4387__s-C2/P-bali_M-XXXX.txt": b"key=\xff\xfe\n"}, "NVRAM")

    def test_macos_appledouble_and_ds_store_are_ignored_silently(self):
        sidecars = {
            ".DS_Store": b"finder",
            "._C-4387__s-C2": b"\x00\x05\x16\x07sidecar",
            "._ignored/maui.trx": b"\x00\x05\x16\x07sidecar",
            "C-4387__s-C2/.DS_Store": b"finder",
            "C-4387__s-C2/._maui.trx": b"\x00\x05\x16\x07sidecar",
            "C-4387__s-C2/._P-maui-X3_M-XXXX_V-u__m-3.1.txt": b"\x00\x05\x16\x07sidecar",
            "C-4387__s-C2/._okinawa.clmb": b"\x00\x05\x16\x07sidecar",
        }
        with tempfile.TemporaryDirectory() as tmp:
            for name, data in {**GOOD, **sidecars}.items():
                path = pathlib.Path(tmp) / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
            with self.assertNoLogs("asahi_firmware.wifi", "WARNING"):
                files = dict(WiFiFWCollection(tmp).files())
        self.assertEqual(sorted(files), GOOD_NAMES)


class NotRegularFiles(unittest.TestCase):
    """Only regular files (or links to them) are read: an alias that leads
    to a socket or a FIFO, or a socket in the tree, is skipped."""

    def collect(self, make, sub=""):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp, sub) if sub else pathlib.Path(tmp)
            for name, data in GOOD.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
            make(root / "C-4387__s-C2")
            files = dict(WiFiFWCollection(str(root)).files())
        self.assertEqual(sorted(files), GOOD_NAMES)

    def _bind_relative_socket(self, chip, name):
        import os, socket
        sock = socket.socket(socket.AF_UNIX)
        self.addCleanup(sock.close)
        prev = os.getcwd()
        try:
            os.chdir(chip)
            sock.bind(name)
        finally:
            os.chdir(prev)

    def _make_socket_and_links(self, chip):
        import os
        self._bind_relative_socket(chip, "fiji.trx")
        os.symlink("fiji.trx", chip / "bali.trx")
        os.symlink("..", chip / "dir.trx")

    def test_sockets_and_links_to_them_are_skipped(self):
        self.collect(self._make_socket_and_links)

    def test_sockets_under_long_directory_are_skipped(self):
        import os
        before = os.getcwd()
        self.collect(self._make_socket_and_links, sub=f"{'a' * 60}/{'b' * 60}")
        self.assertEqual(os.getcwd(), before)

    def test_socket_bind_failure_restores_cwd(self):
        import os
        before = os.getcwd()
        with tempfile.TemporaryDirectory() as tmp:
            chip = pathlib.Path(tmp)
            (chip / "fiji.trx").write_bytes(b"occupied")
            with self.assertRaises(OSError):
                self._bind_relative_socket(chip, "fiji.trx")
        self.assertEqual(os.getcwd(), before)

    def test_link_to_a_fifo_is_skipped(self):
        # Before: open() of the FIFO blocked the collector.
        import os
        def make(chip):
            os.mkfifo(chip / "fifo")
            os.symlink("fifo", chip / "bali.trx")
        self.collect(make)


if __name__ == "__main__":
    unittest.main()
