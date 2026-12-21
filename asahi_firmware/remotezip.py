#!/usr/bin/python3 -I
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""remotezip: random access to the members of a zip on an HTTPS server
(Apple's IPSW CDN) through HTTP range requests, so a reader can take a few
megabytes out of a 19 GB IPSW without downloading it.

    remotezip.py URL list
"""
import collections
from concurrent.futures import ThreadPoolExecutor
import http.client
import re
import ssl
import struct
import sys
import threading
import urllib.error
import urllib.parse
import urllib.request
import zlib

UA = "aurora-firmware/1"
_DEFAULT_URLOPEN = urllib.request.urlopen
_SSL_CONTEXT = ssl.create_default_context()


class _Redirect(Exception):
    pass


def _has_proxy(url):
    u = urllib.parse.urlsplit(url)
    proxies = urllib.request.getproxies()
    if not proxies:
        return False
    if u.hostname and urllib.request.proxy_bypass(u.hostname):
        return False
    return bool(proxies.get(u.scheme) or proxies.get("all"))


class _HTTPPool:
    """Thread-safe pool of keep-alive HTTP/HTTPS connections for one URL."""

    def __init__(self, url, timeout=60, max_conns=4):
        u = urllib.parse.urlsplit(url)
        self.scheme = u.scheme.lower()
        self.host = u.hostname
        self.port = u.port or (443 if self.scheme == "https" else 80)
        self.target = u.path or "/"
        if u.query:
            self.target += "?" + u.query
        self.timeout = timeout
        self.max_conns = max_conns
        self._lock = threading.Lock()
        self._idle = []
        self._closed = False

    def _new_conn(self):
        if self.scheme == "https":
            return http.client.HTTPSConnection(
                self.host, self.port, timeout=self.timeout, context=_SSL_CONTEXT
            )
        return http.client.HTTPConnection(self.host, self.port, timeout=self.timeout)

    def acquire(self):
        with self._lock:
            if self._idle:
                return self._idle.pop(), True
        return self._new_conn(), False

    def release(self, conn):
        with self._lock:
            if not self._closed and len(self._idle) < self.max_conns:
                self._idle.append(conn)
                return
        try:
            conn.close()
        except OSError:
            pass

    def close(self):
        with self._lock:
            self._closed = True
            conns, self._idle = self._idle, []
        for conn in conns:
            try:
                conn.close()
            except OSError:
                pass

    def send(self, method, headers):
        """Send one request on a pooled connection, transparently reconnecting
        once if a previously idle keep-alive socket was closed by the server."""
        conn, reused = self.acquire()
        try:
            conn.request(method, self.target, headers=headers)
            return conn, conn.getresponse()
        except (http.client.HTTPException, OSError):
            try:
                conn.close()
            except OSError:
                pass
            if not reused:
                raise
            conn = self._new_conn()
            try:
                conn.request(method, self.target, headers=headers)
                return conn, conn.getresponse()
            except Exception:
                try:
                    conn.close()
                except OSError:
                    pass
                raise


class RemoteZipError(Exception):
    pass


class RemoteZipUnavailable(RemoteZipError):
    """A range could not be transferred completely."""


def _header(headers, name):
    if headers is None:
        return None
    val = headers.get(name)
    if val is not None:
        return val
    low = name.lower()
    for k, v in headers.items():
        if k.lower() == low:
            return v
    return None


def _accepts_bytes(header):
    """Return True if Accept-Ranges advertises bytes, False if it excludes
    bytes (e.g. 'none'), or None if the header is absent/empty."""
    if not header:
        return None
    units = {u.strip().lower() for u in header.split(",") if u.strip()}
    if not units:
        return None
    return "none" not in units and "bytes" in units


_CONTENT_RANGE_RE = re.compile(r"bytes ([0-9]+)-([0-9]+)/([0-9]+)\Z", re.ASCII | re.IGNORECASE)


def _content_range_matches(header, lo, hi, total):
    """Return True if Content-Range (RFC 9110 §14.4) numerically matches
    bytes lo-hi/total with valid non-negative ASCII decimal fields."""
    if not isinstance(header, str):
        return False
    m = _CONTENT_RANGE_RE.match(header.strip(" \t"))
    if m is None:
        return False
    try:
        start, end, length = (int(g) for g in m.groups())
    except ValueError:
        return False
    return 0 <= start <= end < length and (start, end, length) == (lo, hi, total)


class RemoteFile:
    """A read-only, range-fetched file with a bounded LRU block cache and
    persistent keep-alive connections."""

    BLOCK = 1 << 20
    MAX_COALESCE_BLOCKS = 4
    MAX_WORKERS = 4
    CACHE_MAX = 512

    def __init__(self, url, timeout=60):
        self.url, self.timeout = url, timeout
        self.cache = collections.OrderedDict()
        self.fetched = 0
        self._lock = threading.Lock()
        self._pool = self._make_pool(url, timeout)
        cl, accepts = self._head()
        if cl is None:
            raise RemoteZipError("missing Content-Length")
        try:
            self.size = int(cl)
        except ValueError as e:
            raise RemoteZipError("invalid Content-Length") from e
        if self.size < 0:
            raise RemoteZipError("invalid Content-Length")
        if accepts is False:
            raise RemoteZipError("the server does not serve byte ranges")
        if accepts is None:
            self._probe_ranges()

    @classmethod
    def _make_pool(cls, url, timeout):
        if urllib.request.urlopen is not _DEFAULT_URLOPEN:
            return None
        u = urllib.parse.urlsplit(url)
        if u.scheme.lower() not in ("http", "https") or not u.hostname:
            return None
        if _has_proxy(url):
            return None
        return _HTTPPool(url, timeout=timeout, max_conns=cls.MAX_WORKERS)

    def close(self):
        if self._pool is not None:
            self._pool.close()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()

    def __del__(self):
        pool = getattr(self, "_pool", None)
        if pool is not None:
            pool.close()

    def _head(self):
        if self._pool is not None and urllib.request.urlopen is _DEFAULT_URLOPEN:
            try:
                conn, r = self._pool.send("HEAD", {"User-Agent": UA, "Connection": "keep-alive"})
                try:
                    status = r.status
                    headers = r.headers
                    if status in (301, 302, 303, 307, 308):
                        conn.close()
                        raise _Redirect()
                    if 500 <= status <= 599:
                        conn.close()
                        raise RemoteZipUnavailable(f"HEAD failed with HTTP {status}")
                    if status != 200:
                        conn.close()
                        raise urllib.error.HTTPError(self.url, status, r.reason, headers, None)
                    r.read()
                    cl = _header(headers, "Content-Length")
                    accepts = _accepts_bytes(_header(headers, "Accept-Ranges"))
                except Exception:
                    conn.close()
                    raise
                if r.will_close or not r.isclosed():
                    conn.close()
                else:
                    self._pool.release(conn)
                return cl, accepts
            except _Redirect:
                self._pool.close()
                self._pool = None
        req = urllib.request.Request(self.url, method="HEAD", headers={"User-Agent": UA})
        with urllib.request.urlopen(req, timeout=self.timeout) as r:
            cl = _header(r.headers, "Content-Length")
            accepts = _accepts_bytes(_header(r.headers, "Accept-Ranges"))
        return cl, accepts

    def _probe_ranges(self):
        if self.size <= 0:
            raise RemoteZipError("the server does not serve byte ranges")
        if self._pool is not None and urllib.request.urlopen is _DEFAULT_URLOPEN:
            try:
                conn, r = self._pool.send(
                    "GET",
                    {"User-Agent": UA, "Range": "bytes=0-0", "Accept-Encoding": "identity",
                     "Connection": "keep-alive"},
                )
                try:
                    status = r.status
                    headers = r.headers
                    if status in (301, 302, 303, 307, 308):
                        conn.close()
                        raise _Redirect()
                    if status == 416:
                        conn.close()
                        raise RemoteZipError("the server does not serve byte ranges")
                    if 500 <= status <= 599:
                        conn.close()
                        raise RemoteZipUnavailable(f"range probe failed: HTTP {status}")
                    cr = _header(headers, "Content-Range")
                    ce = (_header(headers, "Content-Encoding") or "identity").strip().lower()
                    if status != 206 or not _content_range_matches(cr, 0, 0, self.size) or ce != "identity":
                        conn.close()
                        raise RemoteZipError("the server does not serve byte ranges")
                    data = r.read(2)
                except http.client.IncompleteRead as e:
                    conn.close()
                    raise RemoteZipUnavailable(f"range probe failed: {e}") from e
                except Exception:
                    conn.close()
                    raise
                if len(data) == 0:
                    conn.close()
                    raise RemoteZipUnavailable("short range response")
                if len(data) != 1:
                    conn.close()
                    raise RemoteZipError("the server does not serve byte ranges")
                if r.will_close or not r.isclosed():
                    conn.close()
                else:
                    self._pool.release(conn)
                self.fetched += 1
                return
            except _Redirect:
                self._pool.close()
                self._pool = None
        req = urllib.request.Request(
            self.url,
            headers={"User-Agent": UA, "Range": "bytes=0-0", "Accept-Encoding": "identity"},
        )
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as r:
                status = getattr(r, "status", None)
                headers = getattr(r, "headers", None)
                cr = _header(headers, "Content-Range")
                ce = (_header(headers, "Content-Encoding") or "identity").strip().lower()
                if status != 206 or not _content_range_matches(cr, 0, 0, self.size) or ce != "identity":
                    raise RemoteZipError("the server does not serve byte ranges")
                data = r.read(2)
        except urllib.error.HTTPError as e:
            if e.code == 416:
                e.close()
                raise RemoteZipError("the server does not serve byte ranges") from e
            raise
        except http.client.IncompleteRead as e:
            raise RemoteZipUnavailable(f"range probe failed: {e}") from e
        if len(data) == 0:
            raise RemoteZipUnavailable("short range response")
        if len(data) != 1:
            raise RemoteZipError("the server does not serve byte ranges")
        self.fetched += 1

    def _fetch_range(self, lo, hi):
        want = hi - lo + 1
        use_pool = urllib.request.urlopen is _DEFAULT_URLOPEN
        for attempt in range(4):
            try:
                pool = None
                if use_pool:
                    with self._lock:
                        pool = self._pool
                if pool is not None:
                    conn, r = pool.send(
                        "GET",
                        {"User-Agent": UA, "Range": f"bytes={lo}-{hi}",
                         "Accept-Encoding": "identity", "Connection": "keep-alive"},
                    )
                    try:
                        status = r.status
                        headers = r.headers
                        if status in (301, 302, 303, 307, 308):
                            conn.close()
                            with self._lock:
                                if self._pool is pool:
                                    self._pool = None
                            pool.close()
                            use_pool = False
                            continue
                        if status == 429 or 500 <= status <= 599:
                            conn.close()
                            raise RemoteZipUnavailable(f"HTTP {status}")
                        if 400 <= status <= 499:
                            conn.close()
                            if status == 416:
                                raise RemoteZipError("the server does not serve byte ranges")
                            raise RemoteZipUnavailable(f"HTTP {status}")
                        cr = _header(headers, "Content-Range")
                        ce = (_header(headers, "Content-Encoding") or "identity").strip().lower()
                        if status != 206 or not _content_range_matches(cr, lo, hi, self.size) or ce != "identity":
                            conn.close()
                            raise RemoteZipError("the server does not serve byte ranges")
                        data = r.read(want + 1)
                    except Exception:
                        conn.close()
                        raise
                    if len(data) < want:
                        conn.close()
                        raise RemoteZipUnavailable("short range response")
                    if len(data) != want:
                        conn.close()
                        raise RemoteZipError("the server does not serve byte ranges")
                    if r.will_close or not r.isclosed():
                        conn.close()
                    else:
                        pool.release(conn)
                    return data
                req = urllib.request.Request(
                    self.url,
                    headers={"User-Agent": UA, "Range": f"bytes={lo}-{hi}", "Accept-Encoding": "identity"},
                )
                with urllib.request.urlopen(req, timeout=self.timeout) as r:
                    status = getattr(r, "status", None)
                    if status is not None:
                        headers = getattr(r, "headers", None)
                        cr = _header(headers, "Content-Range")
                        ce = (_header(headers, "Content-Encoding") or "identity").strip().lower()
                        if status != 206 or not _content_range_matches(cr, lo, hi, self.size) or ce != "identity":
                            raise RemoteZipError("the server does not serve byte ranges")
                    data = r.read(want + 1)
                if len(data) < want:
                    raise RemoteZipUnavailable("short range response")
                if len(data) != want:
                    raise RemoteZipError("the server does not serve byte ranges")
                return data
            except (OSError, http.client.HTTPException, RemoteZipUnavailable) as e:
                if attempt == 3:
                    raise RemoteZipUnavailable(f"range fetch failed: {e}") from e
        raise RemoteZipUnavailable("range fetch failed")

    def _store_blocks(self, start_block, data):
        with self._lock:
            self.fetched += len(data)
            pos = 0
            idx = start_block
            while pos < len(data):
                chunk = data[pos:pos + self.BLOCK]
                if idx in self.cache:
                    self.cache.move_to_end(idx)
                else:
                    if len(self.cache) >= self.CACHE_MAX:
                        self.cache.popitem(last=False)
                    self.cache[idx] = chunk
                pos += len(chunk)
                idx += 1

    def _fetch_run(self, start_block, end_block):
        lo = start_block * self.BLOCK
        hi = min(self.size, (end_block + 1) * self.BLOCK) - 1
        data = self._fetch_range(lo, hi)
        self._store_blocks(start_block, data)
        return data

    def _block(self, i):
        with self._lock:
            hit = self.cache.get(i)
            if hit is not None:
                self.cache.move_to_end(i)
                return hit
        return self._fetch_run(i, i)

    def _ensure_blocks(self, n, off):
        if n <= 0:
            return
        first = off // self.BLOCK
        last = (off + n - 1) // self.BLOCK
        with self._lock:
            missing = [i for i in range(first, last + 1) if i not in self.cache]
            has_pool = self._pool is not None
        if not missing:
            return
        # Coalesce consecutive missing blocks into ranges of up to
        # MAX_COALESCE_BLOCKS (4 MiB) to cut HTTP round trips.
        runs = []
        run_start = run_end = missing[0]
        for idx in missing[1:]:
            if idx == run_end + 1 and (idx - run_start + 1) <= self.MAX_COALESCE_BLOCKS:
                run_end = idx
            else:
                runs.append((run_start, run_end))
                run_start = run_end = idx
        runs.append((run_start, run_end))
        if len(runs) > 1 and has_pool and urllib.request.urlopen is _DEFAULT_URLOPEN:
            with ThreadPoolExecutor(max_workers=min(self.MAX_WORKERS, len(runs))) as ex:
                futures = [ex.submit(self._fetch_run, s, e) for s, e in runs]
                for fut in futures:
                    fut.result()
        else:
            for s, e in runs:
                self._fetch_run(s, e)

    def pread(self, n, off):
        if off < 0 or off + n > self.size:
            raise RemoteZipError("read past the end")
        if n == 0:
            return b""
        # Chunk reads that span more than CACHE_MAX blocks so prefetched
        # blocks are consumed before later blocks can evict them from LRU.
        batch_bytes = max(self.BLOCK, (self.CACHE_MAX // 2) * self.BLOCK)
        out = bytearray()
        while n:
            step = min(n, batch_bytes)
            self._ensure_blocks(step, off)
            rem = step
            while rem:
                i, o = divmod(off, self.BLOCK)
                b = self._block(i)[o:o + rem]
                out += b
                off += len(b)
                rem -= len(b)
                n -= len(b)
        return bytes(out)


class Member:
    def __init__(self, z, name, method, csize, usize, local_off):
        self.z, self.name, self.method = z, name, method
        self.csize, self.usize, self.local_off = csize, usize, local_off
        self._data_off = None

    @property
    def data_off(self):
        if self._data_off is None:
            h = self.z.f.pread(30, self.local_off)
            if h[:4] != b"PK\x03\x04":
                raise RemoteZipError(f"{self.name}: no local header")
            nl, xl = struct.unpack_from("<HH", h, 26)
            self._data_off = self.local_off + 30 + nl + xl
        return self._data_off

    def pread(self, n, off):
        """Random access; stored members only."""
        if self.method != 0:
            raise RemoteZipError(f"{self.name}: compressed member, no random access")
        if off + n > self.usize:
            raise RemoteZipError("read past the member's end")
        return self.z.f.pread(n, self.data_off + off)

    def read(self, limit=64 << 20):
        if self.usize > limit or self.csize > limit:
            raise RemoteZipError(f"{self.name}: {max(self.usize, self.csize)} bytes is over the limit")
        raw = self.z.f.pread(self.csize, self.data_off)
        if self.method == 0:
            return raw
        if self.method == 8:
            return zlib.decompress(raw, -15)
        raise RemoteZipError(f"{self.name}: compression method {self.method}")


class RemoteZip:
    def __init__(self, url):
        self.f = RemoteFile(url)
        tail_n = min(self.f.size, 1 << 16)
        tail = self.f.pread(tail_n, self.f.size - tail_n)
        e = tail.rfind(b"PK\x05\x06")
        if e < 0:
            raise RemoteZipError("no end of central directory")
        cd_n, cd_size, cd_off = struct.unpack_from("<HII", tail, e + 10)
        if cd_off == 0xFFFFFFFF or cd_n == 0xFFFF:
            loc = tail.rfind(b"PK\x06\x07")
            z64_off = struct.unpack_from("<Q", tail, loc + 8)[0]
            z = self.f.pread(56, z64_off)
            cd_n, cd_size, cd_off = struct.unpack_from("<QQQ", z, 32)
        cd = self.f.pread(cd_size, cd_off)
        self.members = {}
        p = 0
        for _ in range(cd_n):
            if cd[p:p + 4] != b"PK\x01\x02":
                raise RemoteZipError("bad central directory")
            method = struct.unpack_from("<H", cd, p + 10)[0]
            csize, usize = struct.unpack_from("<II", cd, p + 20)
            nl, xl, cl = struct.unpack_from("<HHH", cd, p + 28)
            off = struct.unpack_from("<I", cd, p + 42)[0]
            name = cd[p + 46:p + 46 + nl].decode("utf-8", "replace")
            x = cd[p + 46 + nl:p + 46 + nl + xl]
            q = 0
            while q + 4 <= len(x):
                hid, hl = struct.unpack_from("<HH", x, q)
                if hid == 1:
                    vals = list(struct.unpack_from(f"<{hl // 8}Q", x, q + 4))
                    if usize == 0xFFFFFFFF:
                        usize = vals.pop(0)
                    if csize == 0xFFFFFFFF:
                        csize = vals.pop(0)
                    if off == 0xFFFFFFFF:
                        off = vals.pop(0)
                q += 4 + hl
            self.members[name] = Member(self, name, method, csize, usize, off)
            p += 46 + nl + xl + cl


if __name__ == "__main__":
    z = RemoteZip(sys.argv[1])
    for m in sorted(z.members.values(), key=lambda m: -m.usize)[:40]:
        print(f"{m.usize:>14} m{m.method} {m.name}")
    print("fetched", z.f.fetched, "bytes")
