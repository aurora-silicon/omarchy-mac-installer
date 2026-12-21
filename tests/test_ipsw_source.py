# SPDX-License-Identifier: MIT
"""asahi_firmware.ipsw and udif_ro: the restore image source. Synthetic
data only, no network."""
import http.client
import http.server
import io
import json
import pathlib
import plistlib
import re
import struct
import sys
import threading
import types
import unittest
import urllib.error
import zipfile
import zlib
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from asahi_firmware import ipsw, remotezip, udif_ro  # noqa: E402


def manifest(build, version, boards, ext=".dmg.aea"):
    return plistlib.dumps({"ProductBuildVersion": build, "ProductVersion": version, "BuildIdentities": [
        {"Info": {"DeviceClass": f"{b}ap"}, "Manifest": {"OS": {"Info": {"Path": f"{build}-{b}{ext}"}}}}
        for b in boards]})


def zips(table):
    def open_zip(url):
        if table[url] is None:
            raise OSError("offline")
        data = table[url]
        return types.SimpleNamespace(members={"BuildManifest.plist": types.SimpleNamespace(
            usize=len(data), read=lambda n: data)})
    return open_zip


class Catalog(unittest.TestCase):
    def test_every_stub_image_the_installer_admits_is_listed(self):
        src = (ROOT / "macOS/Sources/AuroraAppleInstaller/NativeInspectionPolicySource.swift").read_text()
        policy = json.loads(src[src.index('#"""') + 4:src.index('"""#')])
        want = set()
        for f in policy["firmware"]:
            m = re.search(r"UniversalMac_([0-9.]+)_([0-9A-Z]+)_Restore\.ipsw$", f["sourceURL"])
            if m:
                want.add((f["version"], m[2], f["sourceURL"]))
        self.assertTrue(want)
        got = set(ipsw.catalog())
        self.assertTrue(want.issubset(got))
        # Releases carried for readbacks beyond the admitted stub list.
        self.assertEqual({(v, b) for v, b, _ in got - want}, {("27.0", "26A428")})
        # New stubs are macOS 27.2 only; 27.2.1 (26B131) must stay out of the catalog.
        self.assertFalse(any(v == "27.2.1" or b == "26B131" for v, b, _ in got))
        self.assertEqual(
            [b for b, _ in ipsw.images_for_version("27.2")],
            ["26B7124", "26B8125", "26B123"],
        )

    def test_versions(self):
        e = [("27.2", "26B7124", "https://a"), ("27.2", "26B123", "https://b"), ("13.5", "22G74", "https://c"),
             ("27.2", "26B123", "https://dup")]
        self.assertEqual(ipsw.images_for_version("27.2", e), [("26B7124", "https://a"), ("26B123", "https://b")])
        self.assertEqual(ipsw.images_for_version("14.0", e), [])

    def test_the_feed_is_asked_only_for_a_version_the_catalog_lacks(self):
        with mock.patch.object(ipsw, "catalog", return_value=[("27.2", "26B123", "https://b")]), \
                mock.patch.object(ipsw, "feed", return_value=[("27.3", "26C1", "https://f")]) as f:
            self.assertEqual(ipsw.images_for_version("27.2"), [("26B123", "https://b")])
            f.assert_not_called()
            self.assertEqual(ipsw.images_for_version("27.3"), [("26C1", "https://f")])
            f.assert_called_once()


class RequireAea(unittest.TestCase):
    def test_the_member_checked_is_the_member_opened(self):
        """A source that serves an AEA manifest first and a plain one later
        never gets anything but the checked member opened."""
        served = [manifest("26B123", "27.2", ["j473"]), manifest("26B123", "27.2", ["j473"], ext=".dmg")]
        fetches = []

        def open_zip(url):
            data = served[min(len(fetches), 1)]
            fetches.append(url)
            return types.SimpleNamespace(members={"BuildManifest.plist": types.SimpleNamespace(
                usize=len(data), read=lambda n: data)})
        opened = []
        with mock.patch.object(ipsw, "_open", side_effect=lambda *a: opened.append(a[3]) or ("vol", None, a[1], a[2])):
            ipsw.open_system("j473", [("26B123", "https://b")], "27.2", open_zip, require_aea=True)
        self.assertEqual(len(fetches), 1)
        self.assertEqual(opened, ["26B123-j473.dmg.aea"])
        fetches.clear()
        served.reverse()
        with mock.patch.object(ipsw, "_open", side_effect=AssertionError("opened")):
            with self.assertRaisesRegex(ipsw.IpswError, "not an Apple Encrypted Archive"):
                ipsw.open_system("j473", [("26B123", "https://b")], "27.2", open_zip, require_aea=True)


class Find(unittest.TestCase):
    IMAGES = [("26B7124", "https://a"), ("26B123", "https://b")]

    def test_first_image_carrying_the_board(self):
        oz = zips({"https://a": manifest("26B7124", "27.2", ["j999"]),
                   "https://b": manifest("26B123", "27.2", ["j473", "j713"])})
        self.assertEqual(ipsw.find("j713", self.IMAGES, "27.2", oz), ("26B123", "https://b", "26B123-j713.dmg.aea"))
        with self.assertRaisesRegex(ipsw.IpswError, "carries board j000"):
            ipsw.find("j000", self.IMAGES, "27.2", oz)

    def test_an_image_that_is_not_what_it_is_listed_as(self):
        oz = zips({"https://a": manifest("26B131", "27.2.1", ["j713"]), "https://b": b""})
        with self.assertRaises(ipsw.IpswError):
            ipsw.find("j713", self.IMAGES, "27.2", oz)
        oz = zips({"https://a": manifest("26B7124", "27.1", ["j713"]), "https://b": b""})
        with self.assertRaises(ipsw.IpswError):
            ipsw.find("j713", self.IMAGES, "27.2", oz)

    def test_unknown_version_and_offline(self):
        with self.assertRaisesRegex(ipsw.IpswError, "no restore image of macOS 99.0"):
            ipsw.find("j713", [], "99.0")
        with self.assertRaises(ipsw.IpswUnavailable):
            ipsw.find("j713", self.IMAGES, "27.2", zips({"https://a": None}))

    def test_per_entry_version_and_preferred_build(self):
        entries = [
            ("26B123", "https://a"),
            ("26B131", "https://b", "27.2.1"),
            ("26B8125", "https://c"),
        ]
        oz = zips({
            "https://a": manifest("26B123", "27.2", ["j713"]),
            "https://b": manifest("26B131", "27.2.1", ["j713"]),
            "https://c": manifest("26B8125", "27.2", ["k114c"]),
        })
        self.assertEqual(ipsw.find("j713", entries, "27.2", oz)[0], "26B123")
        self.assertEqual(ipsw.find("j713", entries, "27.2", oz, preferred_build="26B131")[0], "26B131")
        # An unpinned preferred_build is ignored and keeps the listed order.
        self.assertEqual(ipsw.find("j713", entries, "27.2", oz, preferred_build="26B999")[0], "26B123")
        # Per-entry version mismatch still refuses.
        bad = zips({"https://b": manifest("26B131", "27.2", ["j713"])})
        with self.assertRaises(ipsw.IpswError):
            ipsw.find("j713", entries, "27.2", bad, preferred_build="26B131")


class Src:
    def __init__(self, data):
        self.data = data

    def pread(self, n, off):
        return self.data[off:off + n]


def udif(chunks, name="Apple_APFS", total=None):
    """A UDIF image: chunks = [(kind, data or sector count)]."""
    fork, entries, sec = b"", [], 0
    for kind, v in chunks:
        if kind in (udif_ro.ZERO, udif_ro.IGNORE):
            cnt, blob = v, b""
        else:
            cnt = len(v) // 512
            blob = zlib.compress(v) if kind == udif_ro.ZLIB else v
        entries.append(struct.pack(">IIQQQQ", kind, 0, sec, cnt, len(fork), len(blob)))
        fork += blob
        sec += cnt
    entries.append(struct.pack(">IIQQQQ", udif_ro.END, 0, sec, 0, len(fork), 0))
    mish = b"mish" + struct.pack(">IQQQ", 1, 0, total if total is not None else sec, 0) + bytes(200 - 32) \
        + struct.pack(">I", len(entries)) + b"".join(entries)
    xml = plistlib.dumps({"resource-fork": {"blkx": [{"Name": f"disk image ({name} : 2)", "Data": mish}]}})
    koly = bytearray(512)
    koly[:4] = b"koly"
    struct.pack_into(">QQ", koly, 24, 0, len(fork))
    struct.pack_into(">QQ", koly, 216, len(fork), len(xml))
    img = fork + xml + bytes(koly)
    return Src(img), len(img)


class Udif(unittest.TestCase):
    def test_incomplete_http_range_keeps_the_udif_source_retryable(self):
        url = "https://updates.cdn-apple.com/example.ipsw"
        build = "22G74"
        manifest_data = manifest(build, "13.5", ["j413"], ext=".dmg")

        def open_url(request, **kwargs):
            if request.get_method() == "HEAD":
                response = io.BytesIO()
                response.headers = {"Content-Length": "1024", "Accept-Ranges": "bytes"}
                return response
            if reported_by_http:
                raise http.client.IncompleteRead(bytes(1023), 1)
            return io.BytesIO(bytes(1023))

        for reported_by_http in (False, True):
            with self.subTest(reported_by_http=reported_by_http), \
                    mock.patch.object(remotezip.urllib.request, "urlopen", side_effect=open_url) as fetch:
                remote = remotezip.RemoteFile(url)
                archive = types.SimpleNamespace(members={
                    "BuildManifest.plist": types.SimpleNamespace(usize=len(manifest_data),
                                                               read=lambda n: manifest_data),
                    f"{build}-j413.dmg": types.SimpleNamespace(method=0, usize=1024, pread=remote.pread),
                })
                with self.assertRaisesRegex(ipsw.IpswUnavailable, "range fetch failed"):
                    ipsw.open_system("j413", [(build, url)], "13.5", open_zip=lambda _: archive)
                self.assertEqual(fetch.call_count, 6)  # Two HEADs and four range attempts.

    def test_a_failed_property_list_read_stays_retryable(self):
        src, size = udif([(udif_ro.RAW, bytes(512))])
        xml_off = struct.unpack_from(">Q", src.data, size - 512 + 216)[0]

        class Cut(Src):
            def pread(self, n, off):
                if off == xml_off:
                    raise remotezip.RemoteZipUnavailable("range fetch failed: cut")
                return super().pread(n, off)
        with self.assertRaises(remotezip.RemoteZipUnavailable):
            udif_ro.Partition(Cut(src.data), size)
        archive = types.SimpleNamespace(members={
            "BuildManifest.plist": types.SimpleNamespace(usize=0, read=lambda n: manifest("22G74", "13.5", ["j413"], ext=".dmg")),
            "22G74-j413.dmg": types.SimpleNamespace(method=0, usize=size, pread=Cut(src.data).pread),
        })
        with mock.patch.object(ipsw.aea_ro, "Ranges"):
            with self.assertRaisesRegex(ipsw.IpswUnavailable, "range fetch failed"):
                ipsw.open_system("j413", [("22G74", "https://updates.cdn-apple.com/x.ipsw")], "13.5",
                                 open_zip=lambda _: archive)

    def test_reads_across_chunk_kinds(self):
        a, c = bytes(range(256)) * 4, b"\x07" * 1024
        src, size = udif([(udif_ro.RAW, a), (udif_ro.ZERO, 2), (udif_ro.ZLIB, c), (udif_ro.IGNORE, 1)])
        p = udif_ro.Partition(src, size)
        self.assertEqual(p.size, 512 * 7)
        self.assertEqual(p.pread(p.size, 0), a + bytes(1024) + c + bytes(512))
        self.assertEqual(p.pread(10, 1020), a[1020:] + bytes(6))

    def test_malformed_images_are_errors(self):
        with self.assertRaises(udif_ro.UdifError):
            udif_ro.Partition(Src(bytes(1024)), 1024)
        src, size = udif([(udif_ro.RAW, bytes(512))], name="Apple_HFS")
        with self.assertRaises(udif_ro.UdifError):
            udif_ro.Partition(src, size)
        src, size = udif([(udif_ro.RAW, bytes(512))], total=5)
        with self.assertRaises(udif_ro.UdifError):
            udif_ro.Partition(src, size)
        src, size = udif([(0x80000006, bytes(512))])
        with self.assertRaisesRegex(udif_ro.UdifError, "not supported"):
            udif_ro.Partition(src, size)
        src, size = udif([(udif_ro.RAW, bytes(512))])
        with self.assertRaises(udif_ro.UdifError):
            udif_ro.Partition(src, size).pread(1, 512)


class _MockResponse:
    def __init__(self, status=200, headers=None, body=b"", forbid_read=False):
        self.status = status
        self.headers = headers or {}
        self._buf = io.BytesIO(body)
        self._forbid_read = forbid_read
        self.closed = False

    def read(self, n=-1):
        if self._forbid_read:
            raise AssertionError("body read must not happen on non-206 response")
        return self._buf.read(n)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.closed = True


def _make_zip_bytes():
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        zf.writestr("BuildManifest.plist", b"manifest-payload", compress_type=zipfile.ZIP_STORED)
        zf.writestr("compressed.txt", b"hello-compressed-" * 32, compress_type=zipfile.ZIP_DEFLATED)
    return buf.getvalue()


class RemoteFileRanges(unittest.TestCase):
    URL = "https://updates.cdn-apple.com/example.ipsw"

    def test_head_accept_ranges_bytes_skips_probe(self):
        calls = []

        def open_url(request, **kwargs):
            calls.append((request.get_method(), request.get_header("Range")))
            return _MockResponse(200, {"Content-Length": "400", "Accept-Ranges": "bytes"})

        with mock.patch.object(remotezip.urllib.request, "urlopen", side_effect=open_url):
            rf = remotezip.RemoteFile(self.URL)
        self.assertEqual(rf.size, 400)
        self.assertEqual(calls, [("HEAD", None)])

    def test_head_without_accept_ranges_probes_and_succeeds_on_206(self):
        payload = bytes(range(64)) * 8
        calls = []

        def open_url(request, **kwargs):
            calls.append((request.get_method(), request.get_header("Range"),
                          request.get_header("Accept-encoding")))
            if request.get_method() == "HEAD":
                return _MockResponse(200, {"content-length": str(len(payload))})
            rng = request.get_header("Range")
            lo, hi = (int(x) for x in rng.removeprefix("bytes=").split("-"))
            return _MockResponse(
                206,
                {"content-range": f"bytes {lo}-{hi}/{len(payload)}", "content-length": str(hi - lo + 1)},
                payload[lo:hi + 1],
            )

        with mock.patch.object(remotezip.urllib.request, "urlopen", side_effect=open_url):
            rf = remotezip.RemoteFile(self.URL)
            self.assertEqual(rf.size, len(payload))
            self.assertEqual(rf.pread(16, 32), payload[32:48])
        self.assertEqual(calls[0], ("HEAD", None, None))
        self.assertEqual(calls[1], ("GET", "bytes=0-0", "identity"))
        self.assertEqual(calls[2], ("GET", f"bytes=0-{len(payload) - 1}", "identity"))

    def test_head_accept_ranges_none_rejects_without_probing(self):
        calls = []

        def open_url(request, **kwargs):
            calls.append(request.get_method())
            if request.get_method() == "HEAD":
                return _MockResponse(200, {"Content-Length": "400", "Accept-Ranges": "none"})
            return _MockResponse(200, {"Content-Length": "400"}, b"x" * 400, forbid_read=True)

        with mock.patch.object(remotezip.urllib.request, "urlopen", side_effect=open_url):
            with self.assertRaisesRegex(remotezip.RemoteZipError, "does not serve byte ranges"):
                remotezip.RemoteFile(self.URL)
        self.assertEqual(calls, ["HEAD"])

    def test_probe_200_rejects_without_reading_body(self):
        probe_resp = _MockResponse(200, {"Content-Length": "400"}, b"x" * 400, forbid_read=True)

        def open_url(request, **kwargs):
            if request.get_method() == "HEAD":
                return _MockResponse(200, {"Content-Length": "400"})
            return probe_resp

        with mock.patch.object(remotezip.urllib.request, "urlopen", side_effect=open_url):
            with self.assertRaisesRegex(remotezip.RemoteZipError, "does not serve byte ranges"):
                remotezip.RemoteFile(self.URL)
        self.assertTrue(probe_resp.closed)

    def test_probe_bad_content_range_encoding_or_body_rejected(self):
        bad_probes = [
            ("missing_cr", _MockResponse(206, {"Content-Length": "1"}, b"a")),
            ("wrong_span", _MockResponse(206, {"Content-Range": "bytes 0-99/400"}, b"a")),
            ("wrong_total", _MockResponse(206, {"Content-Range": "bytes 0-0/999"}, b"a")),
            ("star_total", _MockResponse(206, {"Content-Range": "bytes 0-0/*"}, b"a")),
            ("gzip_encoding", _MockResponse(206, {"Content-Range": "bytes 0-0/400", "Content-Encoding": "gzip"}, b"a")),
            ("oversized_body", _MockResponse(206, {"Content-Range": "bytes 0-0/400"}, b"ab")),
        ]
        for label, probe_resp in bad_probes:
            with self.subTest(label=label):
                def open_url(request, **kwargs):
                    if request.get_method() == "HEAD":
                        return _MockResponse(200, {"Content-Length": "400"})
                    return probe_resp

                with mock.patch.object(remotezip.urllib.request, "urlopen", side_effect=open_url):
                    with self.assertRaisesRegex(remotezip.RemoteZipError, "does not serve byte ranges"):
                        remotezip.RemoteFile(self.URL)
                self.assertTrue(probe_resp.closed)

    def test_probe_416_rejected_and_transient_errors_stay_retryable(self):
        def open_416(request, **kwargs):
            if request.get_method() == "HEAD":
                return _MockResponse(200, {"Content-Length": "400"})
            raise urllib.error.HTTPError(self.URL, 416, "Range Not Satisfiable", {}, io.BytesIO())

        with mock.patch.object(remotezip.urllib.request, "urlopen", side_effect=open_416):
            with self.assertRaises(remotezip.RemoteZipError) as ctx:
                remotezip.RemoteFile(self.URL)
        self.assertNotIsInstance(ctx.exception, remotezip.RemoteZipUnavailable)

        for label, exc in (
            ("incomplete", http.client.IncompleteRead(b"", 1)),
            ("short_body", None),
            ("http_503", urllib.error.HTTPError(self.URL, 503, "Service Unavailable", {}, io.BytesIO())),
        ):
            with self.subTest(label=label):
                def open_transient(request, **kwargs):
                    if request.get_method() == "HEAD":
                        return _MockResponse(200, {"Content-Length": "400"})
                    if exc is not None:
                        raise exc
                    return _MockResponse(206, {"Content-Range": "bytes 0-0/400"}, b"")

                try:
                    with mock.patch.object(remotezip.urllib.request, "urlopen", side_effect=open_transient):
                        with self.assertRaises((remotezip.RemoteZipUnavailable, OSError)):
                            remotezip.RemoteFile(self.URL)
                finally:
                    if isinstance(exc, urllib.error.HTTPError):
                        exc.close()

    def test_block_fetch_200_rejects_without_reading_body(self):
        calls = []

        def open_url(request, **kwargs):
            calls.append(request.get_method())
            if request.get_method() == "HEAD":
                return _MockResponse(200, {"Content-Length": "400", "Accept-Ranges": "bytes"})
            return _MockResponse(200, {"Content-Length": "400"}, b"x" * 400, forbid_read=True)

        with mock.patch.object(remotezip.urllib.request, "urlopen", side_effect=open_url):
            rf = remotezip.RemoteFile(self.URL)
            with self.assertRaisesRegex(remotezip.RemoteZipError, "does not serve byte ranges"):
                rf.pread(10, 0)
        self.assertEqual(calls, ["HEAD", "GET"])

    def test_loopback_http_server_without_accept_ranges_reads_zip(self):
        data = _make_zip_bytes()

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                pass

            def do_HEAD(self):
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()

            def do_GET(self):
                rng = self.headers.get("Range")
                if not rng or not rng.startswith("bytes="):
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                    return
                lo, hi = (int(x) for x in rng.removeprefix("bytes=").split("-"))
                chunk = data[lo:hi + 1]
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {lo}-{hi}/{len(data)}")
                self.send_header("Content-Length", str(len(chunk)))
                self.end_headers()
                self.wfile.write(chunk)

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            url = f"http://127.0.0.1:{server.server_address[1]}/test.ipsw"
            z = remotezip.RemoteZip(url)
            self.assertEqual(z.members["BuildManifest.plist"].read(), b"manifest-payload")
            self.assertEqual(z.members["compressed.txt"].read(), b"hello-compressed-" * 32)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)

    def test_content_range_leading_zeros_accepted_in_probe_and_block(self):
        payload = b"0123456789abcdef"

        def open_url(request, **kwargs):
            if request.get_method() == "HEAD":
                return _MockResponse(200, {"Content-Length": "0016"})
            rng = request.get_header("Range")
            if rng == "bytes=0-0":
                return _MockResponse(206, {"Content-Range": "bytes 0000-0000/0016"}, payload[:1])
            return _MockResponse(206, {"Content-Range": " BYTES 0000-0015/0016 "}, payload)

        with mock.patch.object(remotezip.urllib.request, "urlopen", side_effect=open_url):
            rf = remotezip.RemoteFile(self.URL)
            self.assertEqual(rf.size, 16)
            self.assertEqual(rf.pread(4, 0), b"0123")
            self.assertEqual(rf.pread(4, 12), b"cdef")

    def test_loopback_four_byte_transfer_with_leading_zero_content_range(self):
        payload = b"ABCD"
        for send_accept_ranges in (False, True):
            with self.subTest(send_accept_ranges=send_accept_ranges):
                class Handler(http.server.BaseHTTPRequestHandler):
                    protocol_version = "HTTP/1.1"

                    def log_message(self, fmt, *args):
                        pass

                    def do_HEAD(self):
                        self.send_response(200)
                        self.send_header("Content-Length", "0004")
                        if send_accept_ranges:
                            self.send_header("Accept-Ranges", "bytes")
                        self.end_headers()

                    def do_GET(self):
                        rng = self.headers.get("Range")
                        lo, hi = (int(x) for x in rng.removeprefix("bytes=").split("-"))
                        chunk = payload[lo:hi + 1]
                        self.send_response(206)
                        self.send_header("Content-Range", f"bytes {lo:04d}-{hi:04d}/{len(payload):04d}")
                        self.send_header("Content-Length", str(len(chunk)))
                        self.end_headers()
                        self.wfile.write(chunk)

                server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
                thread = threading.Thread(target=server.serve_forever, daemon=True)
                thread.start()
                try:
                    url = f"http://127.0.0.1:{server.server_address[1]}/four.bin"
                    rf = remotezip.RemoteFile(url)
                    self.assertEqual(rf.size, 4)
                    self.assertEqual(rf.pread(4, 0), payload)
                finally:
                    server.shutdown()
                    server.server_close()
                    thread.join(timeout=5)

    def test_content_range_malformed_and_out_of_bounds_rejected(self):
        self.assertTrue(remotezip._content_range_matches("bytes 0000-0003/0016", 0, 3, 16))
        self.assertTrue(remotezip._content_range_matches("bytes 0000-0000/0016", 0, 0, 16))
        self.assertTrue(remotezip._content_range_matches("\tBYTES 00-03/016 ", 0, 3, 16))
        bad_headers = [
            None,
            "",
            "bytes 0000-0004/0016",   # wrong range
            "bytes 0002-0001/0016",   # start > end
            "bytes 0000-0016/0016",   # end >= total
            "bytes 0000-0003/0003",   # end >= total
            "bytes -0-3/16",          # negative sign
            "bytes +0-3/16",          # plus sign
            "bytes 0-3/16\n",         # trailing newline
            "bytes  0-3/16",          # extra space
            "bytes 0 - 3/16",         # spaces around dash
            "bytes a-3/16",           # non-digit
            "bytes \u0660-\u0663/\u0661\u0666",  # non-ASCII digits
            "byte\u017f 0-3/16",      # non-ASCII casefold of 's'
            "bytes 0-3/*",            # unknown complete-length
            "items 0-3/16",           # wrong unit
        ]
        for hdr in bad_headers:
            with self.subTest(header=hdr):
                self.assertFalse(remotezip._content_range_matches(hdr, 0, 3, 16))

        # Verify leading-zero headers still enforce body read bounds and mismatched spans.
        for label, probe_resp in (
            ("leading_zero_wrong_span", _MockResponse(206, {"Content-Range": "bytes 0000-0001/0016"}, b"a")),
            ("leading_zero_end_ge_total", _MockResponse(206, {"Content-Range": "bytes 0000-0016/0016"}, b"a")),
            ("non_ascii_digits", _MockResponse(206, {"Content-Range": "bytes \u0660-\u0660/\u0661\u0666"}, b"a")),
            ("leading_zero_oversized_body", _MockResponse(206, {"Content-Range": "bytes 0000-0000/0016"}, b"ab")),
        ):
            with self.subTest(label=label):
                def open_url(request, **kwargs):
                    if request.get_method() == "HEAD":
                        return _MockResponse(200, {"Content-Length": "16"})
                    return probe_resp

                with mock.patch.object(remotezip.urllib.request, "urlopen", side_effect=open_url):
                    with self.assertRaisesRegex(remotezip.RemoteZipError, "does not serve byte ranges"):
                        remotezip.RemoteFile(self.URL)
                self.assertTrue(probe_resp.closed)

    def test_loopback_keepalive_reuses_connection_and_coalesces_blocks(self):
        # 3.5 MiB synthetic payload so multi-block coalescing and non-adjacent
        # keep-alive reads are exercised over a real loopback HTTP/1.1 server.
        block = remotezip.RemoteFile.BLOCK
        payload = bytes(range(256)) * ((3 * block + 512) // 256)
        connections = 0
        ranges_seen = []
        lock = threading.Lock()

        class TrackingServer(http.server.ThreadingHTTPServer):
            def process_request(self, request, client_address):
                nonlocal connections
                with lock:
                    connections += 1
                super().process_request(request, client_address)

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                pass

            def do_HEAD(self):
                self.send_response(200)
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Accept-Ranges", "bytes")
                self.end_headers()

            def do_GET(self):
                rng = self.headers.get("Range")
                lo, hi = (int(x) for x in rng.removeprefix("bytes=").split("-"))
                with lock:
                    ranges_seen.append((lo, hi))
                chunk = payload[lo:hi + 1]
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {lo}-{hi}/{len(payload)}")
                self.send_header("Content-Length", str(len(chunk)))
                self.end_headers()
                self.wfile.write(chunk)

        server = TrackingServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            url = f"http://127.0.0.1:{server.server_address[1]}/coalesce.ipsw"
            with remotezip.RemoteFile(url) as rf:
                # One 2.5 MiB read across blocks 0, 1, 2 coalesces into 1 range.
                got = rf.pread(2 * block + 4096, 128)
                self.assertEqual(got, payload[128:128 + 2 * block + 4096])
                # A second read in block 3 reuses the same keep-alive socket.
                tail = rf.pread(256, 3 * block + 16)
                self.assertEqual(tail, payload[3 * block + 16:3 * block + 272])
            self.assertEqual(ranges_seen, [(0, 3 * block - 1), (3 * block, len(payload) - 1)])
            self.assertEqual(connections, 1)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)

    def test_loopback_pool_rejects_200_without_reading_body_or_retrying(self):
        payload = b"x" * 4096
        gets = 0
        lock = threading.Lock()

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                pass

            def do_HEAD(self):
                self.send_response(200)
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Accept-Ranges", "bytes")
                self.end_headers()

            def do_GET(self):
                nonlocal gets
                with lock:
                    gets += 1
                self.send_response(200)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                try:
                    self.wfile.write(payload)
                except OSError:
                    pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            url = f"http://127.0.0.1:{server.server_address[1]}/no-range.ipsw"
            with remotezip.RemoteFile(url) as rf:
                with self.assertRaisesRegex(remotezip.RemoteZipError, "does not serve byte ranges"):
                    rf.pread(16, 0)
            self.assertEqual(gets, 1)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)


if __name__ == "__main__":
    unittest.main()
