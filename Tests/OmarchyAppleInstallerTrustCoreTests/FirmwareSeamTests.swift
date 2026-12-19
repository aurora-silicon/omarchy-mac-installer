#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class FirmwareSeamTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
      try super.setUpWithError()
      let base = FileManager.default.temporaryDirectory.appendingPathComponent(
        "omarchy-fw-seam-tests-\(UUID().uuidString.lowercased())",
        isDirectory: true
      )
      try FileManager.default.createDirectory(
        at: base,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      guard let real = FirmwareBundlePOSIX.realpathString(at: base.path) else {
        XCTFail("could not resolve tempRoot")
        return
      }
      tempRoot = URL(fileURLWithPath: real, isDirectory: true)
      _ = chmod(tempRoot.path, 0o700)
    }

    override func tearDownWithError() throws {
      if let tempRoot {
        try? FileManager.default.removeItem(at: tempRoot)
      }
      try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func repoRootURL() -> URL {
      // Tests/OmarchyAppleInstallerTrustCoreTests/FirmwareSeamTests.swift -> repo root
      URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    }

    private func makePrivateDir(_ name: String) throws -> URL {
      let dir = tempRoot.appendingPathComponent(name, isDirectory: true)
      try FileManager.default.createDirectory(
        at: dir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      _ = chmod(dir.path, 0o700)
      return dir
    }

    private func sha256Hex(_ data: Data) -> String {
      SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeISPBlob(magic: UInt32, size: Int, fill: UInt8) -> Data {
      let aligned = (size + 63) & ~63
      var data = Data()
      let words: [UInt32] = [magic, 1, 0, 0, 0x0100_0000, 0x0001_0000, 0, 0x03C0_0000]
      for w in words {
        var be = w.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
      }
      data.append(Data(repeating: fill, count: aligned - 32))
      let rem = data.count % 0x1000
      if rem != 0 {
        data.append(Data(repeating: 0, count: 0x1000 - rem))
      }
      return data
    }

    private func makeSyntheticKernelcache(asmediaPayload: Data? = nil) -> Data {
      let payload = asmediaPayload ?? Data(repeating: 0xAB, count: 0x18000)
      var data = Data("KERNEL_PREFIX".utf8)
      data.append(Data("2214A_RCFG".utf8))
      data.append(Data(repeating: 0, count: 0x2F - 10))
      var sizeLE = UInt32(payload.count).littleEndian
      withUnsafeBytes(of: &sizeLE) { data.append(contentsOf: $0) }
      data.append(payload)
      return data
    }

    private func makeLSCIBlob() -> Data {
      var bytes = [UInt8](repeating: 0, count: 156)
      bytes[0] = 0x05
      bytes[1] = 0x04
      bytes[4] = 156
      bytes[5] = 0
      // Five signed Q16 coefficients at offset 28
      let coeffs: [Int32] = [65536, 131072, -32768, 65536, 0]
      for (i, c) in coeffs.enumerated() {
        var le = c.littleEndian
        withUnsafeBytes(of: &le) { buf in
          for (j, b) in buf.enumerated() { bytes[28 + i * 4 + j] = b }
        }
      }
      for offset in [58, 60, 62, 64, 66, 68] {
        bytes[offset] = 255
        bytes[offset + 1] = 0
      }
      return Data(bytes)
    }

    private func makePlist(_ object: Any) throws -> Data {
      try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
    }

    private func der(_ tag: UInt8, _ body: Data) -> Data {
      var out = Data([tag])
      let n = body.count
      if n < 0x80 {
        out.append(UInt8(n))
      } else {
        var lenBytes: [UInt8] = []
        var rem = n
        while rem > 0 {
          lenBytes.insert(UInt8(rem & 0xFF), at: 0)
          rem >>= 8
        }
        out.append(0x80 | UInt8(lenBytes.count))
        out.append(contentsOf: lenBytes)
      }
      out.append(body)
      return out
    }

    private func makeSyntheticFSC2IMG4() -> Data {
      let payload = Data("CALB".utf8) + Data(repeating: 0x5A, count: 300)
      let im4p = der(
        0x30,
        der(0x16, Data("IM4P".utf8))
          + der(0x16, Data("FSC2".utf8))
          + der(0x16, Data("mesa".utf8))
          + der(0x04, payload)
      )
      let manifest = der(0xA0, der(0x30, der(0x16, Data("IM4M".utf8))))
      return der(0x30, der(0x16, Data("IMG4".utf8)) + im4p + manifest)
    }

    private func makeSyntheticSeal() -> Data {
      der(
        0x30,
        der(0x16, Data("IM4M".utf8))
          + der(0x02, Data([0]))
          + der(0x04, Data("sealing manifest".utf8))
      )
    }

    private func writeMinimalReferenceAsahiFirmwarePackage(at parentDir: URL) throws -> URL {
      let pkgRoot = parentDir.appendingPathComponent("ref_asahi_pkg", isDirectory: true)
      let pkgDir = pkgRoot.appendingPathComponent("asahi_firmware", isDirectory: true)
      try FileManager.default.createDirectory(
        at: pkgDir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      try "".write(
        to: pkgDir.appendingPathComponent("__init__.py"),
        atomically: true,
        encoding: .utf8
      )

      let cpioPy = """
        import os.path, tarfile

        class CPIO:
            DIR = 0o040755
            FILE = 0o100644
            def __init__(self, filename):
                self.fd = open(filename, "wb")
                self.closed = False
                self.dirs = set()
                self.inode = 1
                self.nlink = {}
                self.nlinkoff = {}
                self.inodemap = {}
            def cpio_hdr(self, name, mode, size, target=None):
                if target is not None:
                    inode = self.inodemap[target]
                    self.nlink[inode] += 1
                    p = self.fd.tell()
                    for i in self.nlinkoff[inode]:
                        self.fd.seek(i)
                        self.fd.write(b"%08x" % self.nlink[inode])
                    self.fd.seek(p)
                else:
                    inode = self.inode
                    self.inode += 1
                    self.nlink[inode] = 1
                    self.nlinkoff[inode] = []
                self.inodemap[name] = inode
                p = self.fd.tell()
                if p & 3:
                    self.fd.write(bytes(4 - (p & 3)))
                self.fd.write(b"070701")
                self.nlinkoff[inode].append(self.fd.tell() + 8 * 4)
                hdr = [inode, mode, 0, 0, self.nlink[inode], 0, size, 0, 0, 0, 0, len(name) + 1, 0]
                self.fd.write(b"".join(b"%08x" % i for i in hdr))
                self.fd.write(name.encode("ascii") + b"\\x00")
                p = self.fd.tell()
                if p & 3:
                    self.fd.write(bytes(4 - (p & 3)))
            def addfile(self, ti, fd):
                path = ""
                for i in ti.name.split("/")[:-1]:
                    if not i:
                        continue
                    path = os.path.join(path, i)
                    if path not in self.dirs:
                        self.cpio_hdr(path, self.DIR, 0)
                        self.dirs.add(path)
                if ti.type == tarfile.LNKTYPE:
                    self.cpio_hdr(ti.name, self.FILE, 0, ti.linkname)
                elif ti.type == tarfile.REGTYPE:
                    self.cpio_hdr(ti.name, self.FILE, ti.size)
                    self.fd.write(fd.read())
            def close(self):
                if self.closed:
                    return
                self.closed = True
                self.cpio_hdr("TRAILER!!!", self.FILE, 0)
                self.fd.close()
        """
      try cpioPy.write(
        to: pkgDir.appendingPathComponent("cpio.py"),
        atomically: true,
        encoding: .utf8
      )

      let corePy = """
        import io, os, tarfile
        from hashlib import sha256
        from . import cpio

        UBOOT_FILES = {"asmedia/asm2214a-apple.bin"}

        class FWFile:
            def __init__(self, name, data):
                self.name = name
                self.data = data
                self.sha = sha256(data).hexdigest()

        class FWPackage:
            def __init__(self, path):
                self.closed = False
                self.path = path
                self.tarfile = tarfile.open(os.path.join(path, "firmware.tar"), mode="w")
                self.cpiofile = cpio.CPIO(os.path.join(path, "firmware.cpio"))
                self.hashes = {}
                self.manifest = []
            def add_file(self, name, data):
                ti = tarfile.TarInfo(name)
                fd = None
                if data.sha in self.hashes:
                    ti.type = tarfile.LNKTYPE
                    ti.linkname = self.hashes[data.sha]
                    self.manifest.append(f"LINK {name} {ti.linkname}")
                else:
                    ti.type = tarfile.REGTYPE
                    ti.size = len(data.data)
                    fd = io.BytesIO(data.data)
                    self.hashes[data.sha] = name
                    self.manifest.append(f"FILE {name} SHA256 {data.sha}")
                self.tarfile.addfile(ti, fd)
                if fd is not None:
                    fd.seek(0)
                ti.name = os.path.join("vendorfw", ti.name)
                if ti.linkname:
                    ti.linkname = os.path.join("vendorfw", ti.linkname)
                self.cpiofile.addfile(ti, fd)
                if name in UBOOT_FILES:
                    out = os.path.join(self.path, "u-boot", name)
                    os.makedirs(os.path.dirname(out), exist_ok=True)
                    with open(out, "wb") as f:
                        f.write(data.data)
            def add_files(self, it):
                for name, data in it:
                    self.add_file(name, data)
            def close(self):
                if self.closed:
                    return
                self.closed = True
                ti = tarfile.TarInfo("vendorfw/.vendorfw.manifest")
                ti.type = tarfile.REGTYPE
                buf = io.BytesIO("".join(i + "\\n" for i in self.manifest).encode("ascii"))
                ti.size = len(buf.getvalue())
                self.cpiofile.addfile(ti, buf)
                self.tarfile.close()
                self.cpiofile.close()
                with open(os.path.join(self.path, "manifest.txt"), "w", encoding="utf-8") as f:
                    for i in self.manifest:
                        f.write(i + "\\n")
        """
      try corePy.write(
        to: pkgDir.appendingPathComponent("core.py"),
        atomically: true,
        encoding: .utf8
      )

      let wifiPy = """
        from .core import FWFile

        class FWNode:
            def __init__(self, this=None, leaves=None):
                self.this = this
                self.leaves = {} if leaves is None else leaves

        class WiFiFWCollection:
            EXTMAP = {"trx": "bin", "txt": "txt", "clmb": "clm_blob", "txcb": "txcap_blob", "sig": "sig"}
            DIMS = ["C", "s", "P", "M", "V", "m", "A"]
            def __init__(self, source_path):
                self.root = FWNode()
                self.load(source_path)
            def process_nvram(self, data):
                return data
            def files(self):
                out = []
                def walk(node, path):
                    if node.this is not None:
                        ext, chip, step = path[0], path[1].lower(), path[2].lower()
                        rest = path[3:]
                        board = rest[0].lower() if rest else ""
                        suffix = "-" + "-".join(rest[1:]) if len(rest) > 1 else ""
                        if board:
                            name = f"brcm/brcmfmac{chip}{step}-pcie.apple,{board}{suffix}.{self.EXTMAP[ext]}"
                        else:
                            name = f"brcm/brcmfmac{chip}{step}-pcie.apple.{self.EXTMAP[ext]}"
                        out.append((name, node.this))
                    for k, child in sorted(node.leaves.items()):
                        walk(child, path + [k])
                walk(self.root, [])
                return out
        """
      try wifiPy.write(
        to: pkgDir.appendingPathComponent("wifi.py"),
        atomically: true,
        encoding: .utf8
      )

      let btPy = """
        import os
        from pathlib import Path
        from .core import FWFile

        class BluetoothFWCollection:
            VENDORMAP = {"AMKOR": "a", "MUR": "m", "USI": "u", "GEN": None}
            def __init__(self, source_path):
                self._files = []
                for fname in sorted(os.listdir(source_path)):
                    root, ext = os.path.splitext(fname)
                    if ext not in (".bin", ".ptb"):
                        continue
                    parts = root.split("_")
                    if not parts[0].lower().startswith("bcm"):
                        continue
                    chip_step = parts[0].lower()[3:]
                    pcie_idx = parts.index("PCIE")
                    board = parts[pcie_idx + 1].lower()
                    vendor = next((v for k, v in self.VENDORMAP.items() if k in parts), None)
                    base = f"brcm/brcmbt{chip_step}-apple,{board}"
                    if vendor:
                        base += f"-{vendor}"
                    self._files.append((base + ext, FWFile(fname, (Path(source_path) / fname).read_bytes())))
            def files(self):
                return self._files
        """
      try btPy.write(
        to: pkgDir.appendingPathComponent("bluetooth.py"),
        atomically: true,
        encoding: .utf8
      )

      let ispPy = """
        from collections import namedtuple
        from .core import FWFile

        SetFile = namedtuple("SetFile", "sensor magic name size")
        ISP_SETFILES = (
            SetFile(0x558, 0x19210101, "1921_01XX", 0x100),
            SetFile(0x558, 0x19220201, "1922_02XX", 0x100),
        )

        class ISPFWCollection:
            def __init__(self, source_path):
                self.fwfiles = []
                self.load(source_path)
            def files(self):
                return self.fwfiles
        """
      try ispPy.write(
        to: pkgDir.appendingPathComponent("isp.py"),
        atomically: true,
        encoding: .utf8
      )

      let mtPy = """
        from pathlib import Path
        import plistlib
        from .core import FWFile

        DEVICE_KIND_TRACKPAD = "trackpad"
        DEVICE_KIND_TOUCHBAR = "touchbar"
        DEVICE_KIND_UNKNOWN = "unknown"

        def device_key_to_kind(key):
            if key.startswith("C1FD"):
                return DEVICE_KIND_TRACKPAD
            if key.startswith("C1FB"):
                return DEVICE_KIND_TOUCHBAR
            return DEVICE_KIND_UNKNOWN

        class MultitouchFWCollection:
            def __init__(self, source_path):
                self.fwfiles = []
                root = Path(source_path)
                if not root.exists():
                    return
                for machine in sorted(root.iterdir()):
                    if not machine.name.startswith("j") or not machine.is_dir():
                        continue
                    mtfw = machine / "Multitouch.im4p"
                    if not mtfw.is_file():
                        continue
                    plist = plistlib.loads(mtfw.read_bytes())
                    for key, val in sorted(plist.items()):
                        if device_key_to_kind(key) == DEVICE_KIND_TRACKPAD:
                            name = f"apple/tpmtfw-{machine.name}.bin"
                            self.fwfiles.append((name, FWFile(name, bytes(val))))
            def files(self):
                return self.fwfiles
        """
      try mtPy.write(
        to: pkgDir.appendingPathComponent("multitouch.py"),
        atomically: true,
        encoding: .utf8
      )

      let kernelPy = """
        from pathlib import Path
        import struct
        from .core import FWFile

        class KernelFWCollection:
            def __init__(self, source_path):
                raw = Path(source_path).read_bytes()
                off = raw.index(b"2214A_RCFG")
                size = struct.unpack("<I", raw[off + 0x2F : off + 0x33])[0]
                blob = raw[off + 0x33 : off + 0x33 + size]
                self.fwfiles = [("asmedia/asm2214a-apple.bin", FWFile("asmedia/asm2214a-apple.bin", blob))]
            def files(self):
                return self.fwfiles
        """
      try kernelPy.write(
        to: pkgDir.appendingPathComponent("kernel.py"),
        atomically: true,
        encoding: .utf8
      )

      try "".write(
        to: pkgDir.appendingPathComponent("asmedia.py"),
        atomically: true,
        encoding: .utf8
      )

      return pkgRoot
    }

    private func findPython3URL() -> URL {
      for candidate in ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"] {
        if FileManager.default.isExecutableFile(atPath: candidate) {
          return URL(fileURLWithPath: candidate)
        }
      }
      return URL(fileURLWithPath: "/usr/bin/python3")
    }

    // MARK: - Mock Live Host Reader

    private final class MockLiveFirmwareReader: LiveFirmwareInputReading, @unchecked Sendable {
      var iscImage: Data?
      var factoryEntries: [LiveFactoryEntryDescriptor] = []
      var factoryBlobs: [String: Data] = [:]
      var readFactoryNames: [String] = []
      var ioregSnapshots: [IORegSnapshotKind: Data] = [:]
      var recoveryInputs = LiveRecoveryInputTree()
      var ipswInputs = LiveIPSWInputTree()
      var systemWiFi: LiveInstalledSystemWiFiTree?
      var errorOnRecovery: Error?

      func readISCPartitionImage(maxBytes: UInt64) throws -> Data? {
        iscImage
      }

      func listFactoryDataEntries() throws -> [LiveFactoryEntryDescriptor] {
        factoryEntries
      }

      func readFactoryDataEntry(named name: String, maxBytes: UInt64) throws -> Data {
        readFactoryNames.append(name)
        guard let data = factoryBlobs[name] else {
          throw PrivilegedFirmwareAcquisitionError.emptyInput(name)
        }
        return data
      }

      func readIORegSnapshot(_ kind: IORegSnapshotKind, maxBytes: UInt64) throws -> Data? {
        ioregSnapshots[kind]
      }

      func readRecoveryInputs(maxBytes: UInt64) throws -> LiveRecoveryInputTree {
        if let errorOnRecovery { throw errorOnRecovery }
        return recoveryInputs
      }

      func readIPSWInputs(maxBytes: UInt64) throws -> LiveIPSWInputTree {
        ipswInputs
      }

      func readInstalledSystemWiFi(maxBytes: UInt64) throws -> LiveInstalledSystemWiFiTree? {
        systemWiFi
      }
    }

    // MARK: - 1. PrivilegedFirmwareAcquisition & Manifest Security Tests

    func testAcquisitionIgnoresRootKeysAndCapturesAllowlistedInputsCleanly() throws {
      let stagingParent = try makePrivateDir("acq-parent")
      let reader = MockLiveFirmwareReader()
      let seal = makeSyntheticSeal()
      let trust = Data("synthetic trust object".utf8)
      let trustName = "trustobject-\(sha256Hex(trust))"

      reader.iscImage = Data(repeating: 0, count: 128) + makeSyntheticFSC2IMG4()
      reader.factoryEntries = [
        LiveFactoryEntryDescriptor(name: "MSRk-0000", sizeBytes: 64),
        LiveFactoryEntryDescriptor(name: "root_key.bin", sizeBytes: 64),
        LiveFactoryEntryDescriptor(name: "sep-secret", sizeBytes: 64),
        LiveFactoryEntryDescriptor(name: "private_key.der", sizeBytes: 64),
        LiveFactoryEntryDescriptor(name: "appv-0000", sizeBytes: 64),
        LiveFactoryEntryDescriptor(name: "seal-0000", sizeBytes: UInt64(seal.count)),
        LiveFactoryEntryDescriptor(name: trustName, sizeBytes: UInt64(trust.count)),
        LiveFactoryEntryDescriptor(name: "trustobject-current", sizeBytes: UInt64(trust.count)),
      ]
      reader.factoryBlobs = [
        "MSRk-0000": Data("MUST_NEVER_BE_READ".utf8),
        "seal-0000": seal,
        trustName: trust,
        "trustobject-current": trust,
      ]
      reader.ioregSnapshots[.exbrightLSCI] = try makePlist([
        ["IORegistryEntryName": "exbright", "LSCI": makeLSCIBlob()]
      ])
      reader.ioregSnapshots[.armIOSPI2] = try makePlist([
        [
          "IORegistryEntryName": "arm-io",
          "IORegistryEntryChildren": [["IORegistryEntryName": "spi2@385108000"]],
        ]
      ])

      let host = FirmwareHostMetadata(
        deviceClass: "j700ap",
        deviceIdentifier: "apple,j700",
        chipID: "0x8140",
        macOSVersion: "26.6.2",
        sfrVersion: "26.6.83.0.0,0",
        requiredPeripherals: [],
        optionalPeripherals: [.radio, .touchID]
      )
      let request = FirmwareAcquisitionRequest.standard(for: host)
      let bundle = try PrivilegedFirmwareAcquisition().acquire(
        request: request,
        reader: reader,
        stagingParentDirectory: stagingParent
      )

      // Collector NEVER even read MSRk-0000 / root_key / sep / private_key / appv!
      XCTAssertFalse(reader.readFactoryNames.contains("MSRk-0000"))
      XCTAssertFalse(reader.readFactoryNames.contains("root_key.bin"))
      XCTAssertFalse(reader.readFactoryNames.contains("sep-secret"))
      XCTAssertFalse(reader.readFactoryNames.contains("private_key.der"))
      XCTAssertFalse(reader.readFactoryNames.contains("appv-0000"))
      XCTAssertEqual(
        bundle.manifest.iscFactory.sealRecord?.relativePath, "isc_factory/factory/seal-0000")
      XCTAssertEqual(bundle.manifest.iscFactory.trustObject?.sha256, sha256Hex(trust))
      XCTAssertEqual(bundle.manifest.iscFactory.trustObjectCurrent?.sha256, sha256Hex(trust))

      // Re-validation passes cleanly.
      let revalidated = try FirmwareAcquisitionManifest.validateBundle(
        at: bundle.bundleDirectoryURL)
      XCTAssertEqual(revalidated, bundle)
    }

    func testAcquisitionRejectsForbiddenKeysSymlinksNonReadOnlyWiFiAndCleansUpOnError() throws {
      let stagingParent = try makePrivateDir("acq-reject")
      let host = FirmwareHostMetadata(
        deviceClass: "j314sap",
        deviceIdentifier: "apple,j314s",
        chipID: "0x6000",
        macOSVersion: "26.6.2",
        sfrVersion: "26.6.83.0.0,0"
      )
      let acq = PrivilegedFirmwareAcquisition()
      let reader = MockLiveFirmwareReader()

      for forbidden in ["MSRk-0000", "root_key", "sep", "private_key"] {
        let req = FirmwareAcquisitionRequest(host: host, explicitFactoryRecordNames: [forbidden])
        XCTAssertThrowsError(
          try acq.acquire(request: req, reader: reader, stagingParentDirectory: stagingParent)
        ) { error in
          XCTAssertEqual(
            error as? PrivilegedFirmwareAcquisitionError,
            .forbiddenKeyRequested(forbidden)
          )
        }
      }

      // Symlink input rejected & staging directory cleaned up completely!
      reader.recoveryInputs = LiveRecoveryInputTree(
        bluetoothFiles: [
          LiveCapturedFileSource(
            relativePath: "bcm4387c2_PCIE_j314s_USI.bin",
            data: Data("bt".utf8),
            isSymlink: true
          )
        ]
      )
      XCTAssertThrowsError(
        try acq.acquire(
          request: FirmwareAcquisitionRequest(host: host, collectInstalledSystemWiFi: false),
          reader: reader,
          stagingParentDirectory: stagingParent
        )
      ) { error in
        XCTAssertEqual(
          error as? PrivilegedFirmwareAcquisitionError,
          .symlinkInputRejected("bcm4387c2_PCIE_j314s_USI.bin")
        )
      }
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stagingParent.path), [])

      // Non-read-only installedSystemWiFi rejected & cleaned up.
      reader.recoveryInputs = LiveRecoveryInputTree()
      reader.systemWiFi = LiveInstalledSystemWiFiTree(
        sourceVolumeReadOnly: false,
        files: [
          LiveCapturedFileSource(relativePath: "C-4388__s-C2/aruba.trx", data: Data("x".utf8))
        ]
      )
      XCTAssertThrowsError(
        try acq.acquire(
          request: FirmwareAcquisitionRequest(host: host, collectInstalledSystemWiFi: true),
          reader: reader,
          stagingParentDirectory: stagingParent
        )
      ) { error in
        XCTAssertEqual(
          error as? PrivilegedFirmwareAcquisitionError,
          .nonReadOnlySystemWiFiVolume
        )
      }
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stagingParent.path), [])
    }

    func testManifestValidatorRejectsTamperingSymlinksHardlinksUnlistedFilesAndCaps() throws {
      let stagingParent = try makePrivateDir("val-sec")
      let reader = MockLiveFirmwareReader()
      reader.recoveryInputs = LiveRecoveryInputTree(
        bluetoothFiles: [
          LiveCapturedFileSource(
            relativePath: "bcm4387c2_PCIE_j314s_USI.bin",
            data: Data("bluetooth-firmware".utf8)
          )
        ]
      )
      let host = FirmwareHostMetadata(
        deviceClass: "j314sap",
        deviceIdentifier: "apple,j314s",
        chipID: "0x6000",
        macOSVersion: "26.6.2",
        sfrVersion: "26.6.83.0.0,0"
      )
      let bundle = try PrivilegedFirmwareAcquisition().acquire(
        request: FirmwareAcquisitionRequest(host: host, collectInstalledSystemWiFi: false),
        reader: reader,
        stagingParentDirectory: stagingParent
      )

      // 1. Byte cap enforcement
      let tinyLimits = FirmwareCaptureLimits(maxRecoveryInputsBytes: 4)
      XCTAssertThrowsError(
        try FirmwareAcquisitionManifest.validateBundle(
          at: bundle.bundleDirectoryURL,
          limits: tinyLimits
        )
      ) { error in
        guard
          case .categoryByteLimitExceeded(.recoveryInput, _, 4) =
            error as? FirmwareAcquisitionManifestError
        else {
          return XCTFail("unexpected error: \(error)")
        }
      }

      // 2. Unlisted file rejection
      let extraURL = bundle.bundleDirectoryURL.appendingPathComponent("recovery_inputs/extra.bin")
      try Data("x".utf8).write(to: extraURL)
      _ = chmod(extraURL.path, 0o600)
      XCTAssertThrowsError(
        try FirmwareAcquisitionManifest.validateBundle(at: bundle.bundleDirectoryURL)
      ) { error in
        XCTAssertEqual(
          error as? FirmwareAcquisitionManifestError,
          .unlistedBundleEntry("recovery_inputs/extra.bin")
        )
      }
      try FileManager.default.removeItem(at: extraURL)

      // 3. Symlink rejection
      let linkURL = bundle.bundleDirectoryURL.appendingPathComponent("recovery_inputs/sym")
      try FileManager.default.createSymbolicLink(
        atPath: linkURL.path, withDestinationPath: "/etc/hosts")
      XCTAssertThrowsError(
        try FirmwareAcquisitionManifest.validateBundle(at: bundle.bundleDirectoryURL)
      ) { error in
        XCTAssertEqual(
          error as? FirmwareAcquisitionManifestError,
          .symlinkEncountered("recovery_inputs/sym")
        )
      }
      try FileManager.default.removeItem(at: linkURL)

      // 4. Hardlink rejection (st_nlink > 1)
      let btURL = bundle.bundleDirectoryURL.appendingPathComponent(
        "recovery_inputs/bluetooth/bcm4387c2_PCIE_j314s_USI.bin"
      )
      let hardlink = tempRoot.appendingPathComponent("external-hardlink.bin")
      XCTAssertEqual(Darwin.link(btURL.path, hardlink.path), 0)
      XCTAssertThrowsError(
        try FirmwareAcquisitionManifest.validateBundle(at: bundle.bundleDirectoryURL)
      ) { error in
        guard case .hardlinkedFile(_, let nlink) = error as? FirmwareAcquisitionManifestError else {
          return XCTFail("unexpected error: \(error)")
        }
        XCTAssertEqual(nlink, 2)
      }
      try FileManager.default.removeItem(at: hardlink)

      // 5. Digest mismatch rejection
      try Data("TAMPERED-FIRMWARE!".utf8).write(to: btURL)
      _ = chmod(btURL.path, 0o600)
      XCTAssertThrowsError(
        try FirmwareAcquisitionManifest.validateBundle(at: bundle.bundleDirectoryURL)
      ) { error in
        guard case .digestMismatch = error as? FirmwareAcquisitionManifestError else {
          return XCTFail("unexpected error: \(error)")
        }
      }

      // 6. Duplicate JSON key rejection in acquisition-manifest.json
      let manifestURL = bundle.bundleDirectoryURL.appendingPathComponent(
        FirmwareAcquisitionManifest.manifestFileName
      )
      try Data("{\"schema_version\": 1, \"schema_version\": 1}".utf8).write(to: manifestURL)
      _ = chmod(manifestURL.path, 0o600)
      XCTAssertThrowsError(
        try FirmwareAcquisitionManifest.validateBundle(at: bundle.bundleDirectoryURL)
      ) { error in
        XCTAssertEqual(
          error as? FirmwareAcquisitionManifestError,
          .duplicateJSONKey("schema_version")
        )
      }
    }

    // MARK: - 2. End-to-End Round-Trip: Acquisition -> Adapter A -> Real Python Worker -> Verifier + Parity

    func testEndToEndM1ProAcquisitionToPythonWorkerToContractVerifierAndParity() throws {
      let stagingParent = try makePrivateDir("e2e-m1-acq")
      let outputDirA = try makePrivateDir("e2e-m1-out-a")
      let outputDirB = try makePrivateDir("e2e-m1-out-b")
      let pkgParent = try makePrivateDir("e2e-m1-pkg")
      let refPkgRoot = try writeMinimalReferenceAsahiFirmwarePackage(at: pkgParent)

      let reader = MockLiveFirmwareReader()
      let sharedWiFi = Data("IDENTICAL_WIFI_BLOB_TESTING_HARDLINK_AND_NLINK".utf8)
      reader.recoveryInputs = LiveRecoveryInputTree(
        wifiFiles: [
          LiveCapturedFileSource(relativePath: "C-4387__s-C2/j314s.trx", data: sharedWiFi),
          LiveCapturedFileSource(relativePath: "C-4387__s-C2/j314s.clmb", data: sharedWiFi),
          LiveCapturedFileSource(
            relativePath: "C-4387__s-C2/P-j314s_M-SPPR.txt",
            data: Data("nvram=1\n".utf8)
          ),
        ],
        bluetoothFiles: [
          LiveCapturedFileSource(
            relativePath: "bcm4387c2_PCIE_j314s_USI.bin",
            data: Data("bt-bin-bytes".utf8)
          ),
          LiveCapturedFileSource(
            relativePath: "bcm4387c2_PCIE_j314s_USI.ptb",
            data: Data("bt-ptb-bytes".utf8)
          ),
        ],
        cameraDaemons: [
          LiveCapturedFileSource(
            relativePath: "usr/sbin/appleh13camerad",
            data: makeISPBlob(magic: 0x1921_0101, size: 0x100, fill: 0x41)
          )
        ]
      )
      reader.ipswInputs = LiveIPSWInputTree(
        fudFirmwareFiles: [
          LiveCapturedFileSource(
            relativePath: "j314s/Multitouch.im4p",
            data: try makePlist(["C1FD0,0": Data("trackpad-j314s".utf8)])
          )
        ],
        kernelcache: LiveCapturedFileSource(
          relativePath: "kernelcache.release.mac13g",
          data: makeSyntheticKernelcache()
        )
      )
      reader.ioregSnapshots[.wlan] = try makePlist([
        [
          "IORegistryEntryName": "wlan",
          "compatible": Data("wlan-pcie,bcm4387\0".utf8),
          "vendor-id": Data([0xE4, 0x14, 0x00, 0x00]),
          "module-instance": Data("j314s\0".utf8),
        ]
      ])
      reader.ioregSnapshots[.als] = try makePlist([
        [
          "IORegistryEntryName": "als",
          "IORegistryEntryChildren": [
            [
              "IORegistryEntryChildren": [
                ["IORegistryEntryChildren": [["CalibrationData": Data("ALS_CAL".utf8)]]]
              ]
            ]
          ],
        ]
      ])
      reader.factoryEntries = [
        LiveFactoryEntryDescriptor(name: "HmCA0001", sizeBytes: 12),
        LiveFactoryEntryDescriptor(name: "MSRk-0000", sizeBytes: 12),
      ]
      reader.factoryBlobs = [
        "HmCA0001": Data("HMCA_RAW_CAL".utf8),
        "MSRk-0000": Data("FORBIDDENKEY".utf8),
      ]

      let host = FirmwareHostMetadata(
        deviceClass: "j314sap",
        deviceIdentifier: "apple,j314s",
        chipID: "0x6000",
        macOSVersion: "26.6.2",
        sfrVersion: "26.6.83.0.0,0",
        requiredPeripherals: [.wifi, .bluetooth, .camera, .multitouch, .asmedia, .als]
      )
      let bundle = try PrivilegedFirmwareAcquisition().acquire(
        request: FirmwareAcquisitionRequest.standard(for: host),
        reader: reader,
        stagingParentDirectory: stagingParent
      )

      let overlaySrc = repoRootURL().appendingPathComponent("Engine/overlay/src", isDirectory: true)
      let adapter = PythonOfflineFirmwareParserAdapter(
        pythonExecutableURL: findPython3URL(),
        workerModuleSearchPaths: [overlaySrc, refPkgRoot],
        timeout: 30
      )

      let parsedA = try adapter.parse(bundle: bundle, outputDirectory: outputDirA)
      let parsedB = try adapter.parse(bundle: bundle, outputDirectory: outputDirB)

      XCTAssertEqual(parsedA.deviceClass, "j314sap")
      XCTAssertEqual(parsedA.paritySnapshot, parsedB.paritySnapshot)
      XCTAssertNotNil(parsedA.optionalASMediaBinary)
      XCTAssertTrue(parsedA.manifestEntryCount >= 8)

      // Confirm intentional TAR hardlink + CPIO nlink == 2 on duplicated Wi-Fi blob!
      let hardlinks = parsedA.paritySnapshot.tarEntries.values.filter { $0.kind == .hardlink }
      XCTAssertEqual(hardlinks.count, 1)
      let nlinkTwoCPIO = parsedA.paritySnapshot.cpioEntries.values.filter { $0.nlink == 2 }
      XCTAssertEqual(nlinkTwoCPIO.count, 2)

      // Confirm deterministic parity report across two independent runs!
      let parity = try FirmwareOutputParityReport.compare(
        baselineOutputDirectory: outputDirA,
        baselineLabel: "run-a",
        candidateOutputDirectory: outputDirB,
        candidateLabel: "run-b"
      )
      XCTAssertTrue(parity.isExactMatch, "unexpected diffs: \(parity.differences)")

      // Confirm tampering with optional ASMedia binary fails FirmwareOutputContractVerifier!
      let asmURL = outputDirA.appendingPathComponent("vendorfw/u-boot/asmedia/asm2214a-apple.bin")
      try Data(repeating: 0x11, count: 0x18000).write(to: asmURL)
      _ = chmod(asmURL.path, 0o600)
      XCTAssertThrowsError(try FirmwareOutputContractVerifier.verify(outputDirectory: outputDirA)) {
        error in
        guard case .asmediaMismatch = error as? FirmwareOutputContractError else {
          return XCTFail("expected asmediaMismatch, got \(error)")
        }
      }
    }

    func testEndToEndJ715DecoupledH16AndNeoRequiredOptionalRulesThroughAdapterA() throws {
      let stagingParent = try makePrivateDir("e2e-neo-acq")
      let pkgParent = try makePrivateDir("e2e-neo-pkg")
      let refPkgRoot = try writeMinimalReferenceAsahiFirmwarePackage(at: pkgParent)
      let overlaySrc = repoRootURL().appendingPathComponent("Engine/overlay/src", isDirectory: true)
      let adapter = PythonOfflineFirmwareParserAdapter(
        pythonExecutableURL: findPython3URL(),
        workerModuleSearchPaths: [overlaySrc, refPkgRoot],
        timeout: 30
      )

      // 1. Neo with optional radio & touch-id missing -> succeeds with sanitized warnings.
      let neoReader = MockLiveFirmwareReader()
      neoReader.recoveryInputs = LiveRecoveryInputTree(
        cameraDaemons: [
          LiveCapturedFileSource(
            relativePath: "usr/libexec/appleh16camerad",
            data: makeISPBlob(magic: 0x1921_0101, size: 0x100, fill: 0x21)
              + makeISPBlob(magic: 0x1922_0201, size: 0x100, fill: 0x22)
              + makeISPBlob(magic: 0x1925_0306, size: 0xCBC0, fill: 0x25)
          )
        ]
      )
      neoReader.ipswInputs = LiveIPSWInputTree(
        fudFirmwareFiles: [
          LiveCapturedFileSource(
            relativePath: "j700/Multitouch.im4p",
            data: try makePlist(["C1FE0,0": Data("neo-trackpad".utf8)])
          )
        ]
      )
      neoReader.ioregSnapshots[.exbrightLSCI] = try makePlist([
        ["IORegistryEntryName": "exbright", "LSCI": makeLSCIBlob()]
      ])
      neoReader.ioregSnapshots[.armIOSPI2] = try makePlist([
        [
          "IORegistryEntryName": "arm-io",
          "IORegistryEntryChildren": [["IORegistryEntryName": "spi2@385108000"]],
        ]
      ])

      let optionalHost = FirmwareHostMetadata(
        deviceClass: "j700ap",
        deviceIdentifier: "apple,j700",
        chipID: "0x8140",
        macOSVersion: "26.6.2",
        sfrVersion: "26.6.83.0.0,0",
        requiredPeripherals: [],
        optionalPeripherals: [.radio, .touchID]
      )
      let optBundle = try PrivilegedFirmwareAcquisition().acquire(
        request: FirmwareAcquisitionRequest.standard(for: optionalHost),
        reader: neoReader,
        stagingParentDirectory: stagingParent
      )
      let optOut = try makePrivateDir("e2e-neo-opt-out")
      let optResult = try adapter.parse(bundle: optBundle, outputDirectory: optOut)
      XCTAssertEqual(
        Set(optResult.warnings.map(\.code)),
        Set(["neo_radio_optional_unavailable", "neo_touch_id_optional_unavailable"])
      )
      XCTAssertNotNil(optResult.paritySnapshot.manifestEntries["apple/tpmtfw-j700.bin"])
      XCTAssertNotNil(optResult.paritySnapshot.manifestEntries["apple/j700-aop-als-cal.bin"])
      XCTAssertNotNil(optResult.paritySnapshot.manifestEntries["apple/isp_1925_03XX.dat"])

      // 2. Same Neo bundle with `radio` REQUIRED -> fails closed & leaves outputDirectory empty!
      let requiredHost = FirmwareHostMetadata(
        deviceClass: "j700ap",
        deviceIdentifier: "apple,j700",
        chipID: "0x8140",
        macOSVersion: "26.6.2",
        sfrVersion: "26.6.83.0.0,0",
        requiredPeripherals: [.radio],
        optionalPeripherals: [.touchID]
      )
      let reqBundle = try PrivilegedFirmwareAcquisition().acquire(
        request: FirmwareAcquisitionRequest.standard(for: requiredHost),
        reader: neoReader,
        stagingParentDirectory: stagingParent
      )
      let reqOut = try makePrivateDir("e2e-neo-req-out")
      XCTAssertThrowsError(try adapter.parse(bundle: reqBundle, outputDirectory: reqOut)) { error in
        guard case .workerFailed(let code, _, let status) = error as? OfflineFirmwareParserError
        else {
          return XCTFail("expected workerFailed, got \(error)")
        }
        XCTAssertEqual(code, "neo_radio_firmware_failed")
        XCTAssertEqual(status, 1)
      }
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: reqOut.path), [])
    }

    func testParityComparatorDetectsDifferencesAndIgnoresSyntheticCPIOInodeNumbers() throws {
      let base = FirmwareOutputParitySnapshot(
        manifestEntries: [
          "brcm/a.bin": .file(sha256: String(repeating: "a", count: 64)),
          "brcm/b.bin": .link(target: "brcm/a.bin"),
        ],
        tarEntries: [
          "brcm/a.bin": NormalizedTarEntry(
            kind: .regularFile,
            sha256: String(repeating: "a", count: 64),
            linkTarget: nil,
            sizeBytes: 10,
            mode: 0o644
          ),
          "brcm/b.bin": NormalizedTarEntry(
            kind: .hardlink,
            sha256: nil,
            linkTarget: "brcm/a.bin",
            sizeBytes: 0,
            mode: 0o644
          ),
        ],
        cpioEntries: [
          "vendorfw/brcm/a.bin": NormalizedCPIOEntry(
            isDirectory: false,
            sha256: String(repeating: "a", count: 64),
            sizeBytes: 10,
            mode: 0o100644,
            nlink: 2,
            hardlinkGroupCanonicalMember: "vendorfw/brcm/a.bin"
          ),
          "vendorfw/brcm/b.bin": NormalizedCPIOEntry(
            isDirectory: false,
            sha256: String(repeating: "a", count: 64),
            sizeBytes: 10,
            mode: 0o100644,
            nlink: 2,
            hardlinkGroupCanonicalMember: "vendorfw/brcm/a.bin"
          ),
        ],
        asmediaSHA256: nil,
        fallbackArchiveEntries: [:]
      )

      let exact = FirmwareOutputParityReport.compare(baseline: base, candidate: base)
      XCTAssertTrue(exact.isExactMatch)

      let mutated = FirmwareOutputParitySnapshot(
        manifestEntries: base.manifestEntries,
        tarEntries: base.tarEntries,
        cpioEntries: [
          "vendorfw/brcm/a.bin": NormalizedCPIOEntry(
            isDirectory: false,
            sha256: String(repeating: "a", count: 64),
            sizeBytes: 10,
            mode: 0o100644,
            nlink: 1,
            hardlinkGroupCanonicalMember: "vendorfw/brcm/a.bin"
          ),
          "vendorfw/brcm/b.bin": NormalizedCPIOEntry(
            isDirectory: false,
            sha256: String(repeating: "a", count: 64),
            sizeBytes: 10,
            mode: 0o100644,
            nlink: 1,
            hardlinkGroupCanonicalMember: "vendorfw/brcm/b.bin"
          ),
        ],
        asmediaSHA256: String(repeating: "b", count: 64),
        fallbackArchiveEntries: [:]
      )
      let diffReport = FirmwareOutputParityReport.compare(baseline: base, candidate: mutated)
      XCTAssertFalse(diffReport.isExactMatch)
      XCTAssertTrue(
        diffReport.differences.contains {
          if case .cpioHardlinkGroupMismatch = $0 { return true }
          return false
        }
      )
      XCTAssertTrue(
        diffReport.differences.contains {
          if case .cpioNlinkMismatch = $0 { return true }
          return false
        }
      )
      XCTAssertTrue(
        diffReport.differences.contains {
          if case .asmediaDigestMismatch = $0 { return true }
          return false
        }
      )
    }

    func testVerifierRejectsCorruptGzipAndBrokenTarHardlinkAndCPIOTrailingGarbage() throws {
      // 1. Corrupt gzip CRC/magic
      XCTAssertThrowsError(
        try FirmwareOutputContractVerifier.gunzipVerified(
          Data("not-gzip-at-all-bytes".utf8),
          maxDecompressedBytes: 1_024
        )
      ) { error in
        guard case .invalidGzipStream = error as? FirmwareOutputContractError else {
          return XCTFail("expected invalidGzipStream, got \(error)")
        }
      }

      // 2. Broken CPIO trailing garbage after TRAILER!!!
      var cpio = Data()
      func appendCPIOHeader(name: String, mode: UInt32, size: UInt32, inode: UInt32, nlink: UInt32)
      {
        let pad = (4 - (cpio.count & 3)) & 3
        cpio.append(Data(repeating: 0, count: pad))
        let hdr = String(
          format: "070701%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x",
          inode,
          mode,
          0,
          0,
          nlink,
          0,
          size,
          0,
          0,
          0,
          0,
          name.utf8.count + 1,
          0
        )
        cpio.append(Data(hdr.utf8))
        cpio.append(Data(name.utf8))
        cpio.append(0)
        let namePad = (4 - (cpio.count & 3)) & 3
        cpio.append(Data(repeating: 0, count: namePad))
      }
      appendCPIOHeader(name: "vendorfw/a.bin", mode: 0o100644, size: 3, inode: 1, nlink: 1)
      cpio.append(Data("abc".utf8))
      appendCPIOHeader(name: "TRAILER!!!", mode: 0o100644, size: 0, inode: 2, nlink: 1)
      cpio.append(Data("JUNK".utf8))

      XCTAssertThrowsError(try FirmwareOutputContractVerifier.parseAndValidateCPIO(cpio)) { error in
        guard case .invalidCPIOArchive = error as? FirmwareOutputContractError else {
          return XCTFail("expected invalidCPIOArchive, got \(error)")
        }
      }

      // 3. TAR symlink member rejected
      var tarHeader = [UInt8](repeating: 0, count: 512)
      let nameBytes = Array("brcm/evil".utf8)
      for (i, b) in nameBytes.enumerated() { tarHeader[i] = b }
      let modeBytes = Array("0000644\0".utf8)
      for (i, b) in modeBytes.enumerated() { tarHeader[100 + i] = b }
      let sizeBytes = Array("00000000000\0".utf8)
      for (i, b) in sizeBytes.enumerated() { tarHeader[124 + i] = b }
      tarHeader[156] = 0x32  // SYMTYPE '2'
      let targetBytes = Array("/etc/passwd".utf8)
      for (i, b) in targetBytes.enumerated() { tarHeader[157 + i] = b }
      for i in 148..<156 { tarHeader[i] = 0x20 }
      let sum = tarHeader.reduce(UInt64(0)) { $0 + UInt64($1) }
      let csumBytes = Array(String(format: "%06o\0 ", sum).utf8)
      for (i, b) in csumBytes.enumerated() { tarHeader[148 + i] = b }
      var tarData = Data(tarHeader)
      tarData.append(Data(repeating: 0, count: 1024))

      XCTAssertThrowsError(
        try FirmwareOutputContractVerifier.parseAndValidateTar(
          tarData,
          label: "firmware.tar",
          requireRegularFiles: true
        )
      ) { error in
        guard case .unsafeTarMember = error as? FirmwareOutputContractError else {
          return XCTFail("expected unsafeTarMember, got \(error)")
        }
      }
    }

    func testAdapterARealLocked28AsahiFirmwareEndToEndWhenCachePresent() throws {
      let cachedEngine = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(
          ".cache/omarchy-engine/0cf1aa87760f90a545298b7cef737c9b497f2cad421d79ac59f557a81f2eb146")
      guard FileManager.default.fileExists(atPath: cachedEngine.path) else {
        throw XCTSkip("locked .28 engine archive not cached on this machine")
      }

      let pkgDir = try makePrivateDir("real-28-asahi-pkg")
      // Extract ONLY asahi_firmware/*.py from the locked .28 archive.
      let extractScript = """
        import tarfile, sys
        from pathlib import Path
        out = Path(sys.argv[2])
        with tarfile.open(sys.argv[1], "r:*") as tf:
            for m in tf.getmembers():
                clean = m.name.lstrip("./")
                if clean.startswith("asahi_firmware/") and clean.endswith(".py") and "/._" not in clean:
                    dest = out / clean
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    dest.write_bytes(tf.extractfile(m).read())
        """
      _ = try BoundedProcessRunner.run(
        executable: findPython3URL().path,
        arguments: ["-B", "-s", "-c", extractScript, cachedEngine.path, pkgDir.path],
        timeout: 30
      )

      let stagingParent = try makePrivateDir("real-28-acq")
      let outputDir = try makePrivateDir("real-28-out")
      let reader = MockLiveFirmwareReader()
      let btBlob = Data("REAL_28_SYNTHETIC_BT_FIRMWARE".utf8)
      reader.recoveryInputs = LiveRecoveryInputTree(
        bluetoothFiles: [
          LiveCapturedFileSource(relativePath: "bcm4388c2_PCIE_aruba_USI.bin", data: btBlob),
          LiveCapturedFileSource(relativePath: "bcm4388c2_PCIE_aruba_USI.ptb", data: btBlob),
        ],
        cameraDaemons: [
          LiveCapturedFileSource(
            relativePath: "usr/libexec/appleh16camerad",
            data: makeISPBlob(magic: 0x2224_0106, size: 0x6FF4, fill: 0x55)
          )
        ]
      )
      let host = FirmwareHostMetadata(
        deviceClass: "j715ap",
        deviceIdentifier: "apple,j715",
        chipID: "0x8132",
        macOSVersion: "26.6.2",
        sfrVersion: "26.6.83.0.0,0",
        requiredPeripherals: [.bluetooth, .camera]
      )
      let bundle = try PrivilegedFirmwareAcquisition().acquire(
        request: FirmwareAcquisitionRequest(host: host, collectInstalledSystemWiFi: false),
        reader: reader,
        stagingParentDirectory: stagingParent
      )

      let overlaySrc = repoRootURL().appendingPathComponent("Engine/overlay/src", isDirectory: true)
      let adapter = PythonOfflineFirmwareParserAdapter(
        pythonExecutableURL: findPython3URL(),
        workerModuleSearchPaths: [overlaySrc, pkgDir],
        timeout: 30
      )
      let parsed = try adapter.parse(bundle: bundle, outputDirectory: outputDir)
      XCTAssertEqual(parsed.deviceClass, "j715ap")
      XCTAssertEqual(
        parsed.paritySnapshot.manifestEntries["brcm/brcmbt4388c2-apple,aruba-u.ptb"],
        .link(target: "brcm/brcmbt4388c2-apple,aruba-u.bin")
      )
      XCTAssertNotNil(parsed.paritySnapshot.manifestEntries["apple/isp_2224_01XX.dat"])
    }

    func testAdapterAScrubbedEnvironmentTimeoutBundleContinuityAndDisjointChecks() throws {
      let stagingParent = try makePrivateDir("adapter-sec-acq")
      let reader = MockLiveFirmwareReader()
      reader.recoveryInputs = LiveRecoveryInputTree(
        bluetoothFiles: [
          LiveCapturedFileSource(
            relativePath: "bcm4387c2_PCIE_j314s_USI.bin",
            data: Data("bt-payload".utf8)
          )
        ]
      )
      let host = FirmwareHostMetadata(
        deviceClass: "j314sap",
        deviceIdentifier: "apple,j314s",
        chipID: "0x6000",
        macOSVersion: "26.6.2",
        sfrVersion: "26.6.83.0.0,0"
      )
      let bundle = try PrivilegedFirmwareAcquisition().acquire(
        request: FirmwareAcquisitionRequest(host: host, collectInstalledSystemWiFi: false),
        reader: reader,
        stagingParentDirectory: stagingParent
      )

      // 1. Overlapping bundle & outputDirectory rejected before spawning worker.
      let overlaySrc = repoRootURL().appendingPathComponent("Engine/overlay/src", isDirectory: true)
      let adapter = PythonOfflineFirmwareParserAdapter(
        pythonExecutableURL: findPython3URL(),
        workerModuleSearchPaths: [overlaySrc],
        timeout: 10
      )
      XCTAssertThrowsError(
        try adapter.parse(bundle: bundle, outputDirectory: bundle.bundleDirectoryURL)
      ) { error in
        guard case .overlappingPaths = error as? OfflineFirmwareParserError else {
          return XCTFail("expected overlappingPaths, got \(error)")
        }
      }

      // 2. Non-empty outputDirectory rejected before spawning worker.
      let nonEmptyOut = try makePrivateDir("non-empty-out")
      try Data("x".utf8).write(to: nonEmptyOut.appendingPathComponent("stale.txt"))
      XCTAssertThrowsError(try adapter.parse(bundle: bundle, outputDirectory: nonEmptyOut)) {
        error in
        guard case .outputDirectoryNotEmpty = error as? OfflineFirmwareParserError else {
          return XCTFail("expected outputDirectoryNotEmpty, got \(error)")
        }
      }

      // 3. Scrubbed environment check: inject a secret into parent process env
      // and confirm a probe worker never observes it while receiving PYTHONDONTWRITEBYTECODE=1
      // and isolated 0700 HOME / TMPDIR.
      let envProbeDir = try makePrivateDir("env-probe-mod")
      let secretKey =
        "OMARCHY_SEAM_TEST_SECRET_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
      setenv(secretKey, "super-secret-value", 1)
      defer { unsetenv(secretKey) }
      let probeWorker = """
        import json, os, stat, sys
        def main():
            assert os.environ.get("PYTHONDONTWRITEBYTECODE") == "1"
            assert os.environ.get("PYTHONNOUSERSITE") == "1"
            assert \(String(reflecting: secretKey)) not in os.environ
            for k in ("HOME", "TMPDIR"):
                p = os.environ[k]
                assert stat.S_IMODE(os.stat(p).st_mode) == 0o700
            sys.exit(7)
        if __name__ == "__main__":
            main()
        """
      try probeWorker.write(
        to: envProbeDir.appendingPathComponent("omarchy_offline_firmware_worker.py"),
        atomically: true,
        encoding: .utf8
      )
      let probeAdapter = PythonOfflineFirmwareParserAdapter(
        pythonExecutableURL: findPython3URL(),
        workerModuleSearchPaths: [envProbeDir],
        timeout: 10
      )
      let probeOut = try makePrivateDir("env-probe-out")
      XCTAssertThrowsError(try probeAdapter.parse(bundle: bundle, outputDirectory: probeOut)) {
        error in
        guard case .workerFailed(_, _, let status) = error as? OfflineFirmwareParserError else {
          return XCTFail("expected workerFailed with exit 7, got \(error)")
        }
        XCTAssertEqual(status, 7)
      }

      // 4. Timeout enforcement check.
      let sleepDir = try makePrivateDir("sleep-mod")
      try "import time; time.sleep(10)\n".write(
        to: sleepDir.appendingPathComponent("omarchy_offline_firmware_worker.py"),
        atomically: true,
        encoding: .utf8
      )
      let sleepAdapter = PythonOfflineFirmwareParserAdapter(
        pythonExecutableURL: findPython3URL(),
        workerModuleSearchPaths: [sleepDir],
        timeout: 0.25
      )
      let sleepOut = try makePrivateDir("sleep-out")
      XCTAssertThrowsError(try sleepAdapter.parse(bundle: bundle, outputDirectory: sleepOut)) {
        error in
        guard case .processTimedOut = error as? OfflineFirmwareParserError else {
          return XCTFail("expected processTimedOut, got \(error)")
        }
      }
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sleepOut.path), [])

      // 5. Bundle continuity check: different manifestSHA256 fails closed.
      let staleBundle = AcquiredFirmwareBundle(
        bundleDirectoryURL: bundle.bundleDirectoryURL,
        manifest: bundle.manifest,
        manifestSHA256: String(repeating: "0", count: 64),
        totalBytes: bundle.totalBytes
      )
      XCTAssertThrowsError(try adapter.parse(bundle: staleBundle, outputDirectory: sleepOut)) {
        error in
        XCTAssertEqual(error as? OfflineFirmwareParserError, .bundleDigestChanged)
      }
    }

    func testVerifierHandlesPAXLongPathsAndRejectsGzipDecompressionBombs() throws {
      // Build a real Python PAX TAR with >100-char regular path + hardlink,
      // and a real gzip stream exceeding a tight maxDecompressedBytes limit.
      let pythonScript = """
        import gzip, io, sys, tarfile
        mode = sys.argv[1]
        if mode == "pax":
            buf = io.BytesIO()
            long_a = "brcm/" + ("very_long_segment_" * 7) + "primary.bin"
            long_b = "brcm/" + ("very_long_segment_" * 7) + "hardlink.bin"
            payload = b"PAX_PAYLOAD_BYTES"
            with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as tf:
                ti = tarfile.TarInfo(long_a)
                ti.size = len(payload)
                tf.addfile(ti, io.BytesIO(payload))
                lnk = tarfile.TarInfo(long_b)
                lnk.type = tarfile.LNKTYPE
                lnk.linkname = long_a
                tf.addfile(lnk)
            sys.stdout.buffer.write(buf.getvalue())
        elif mode == "bomb":
            sys.stdout.buffer.write(gzip.compress(b"A" * 65536))
        """
      let paxTarData = try BoundedProcessRunner.run(
        executable: findPython3URL().path,
        arguments: ["-B", "-s", "-c", pythonScript, "pax"],
        timeout: 15
      )
      let parsed = try FirmwareOutputContractVerifier.parseAndValidateTar(
        paxTarData,
        label: "pax.tar",
        requireRegularFiles: true
      )
      let longA = "brcm/" + String(repeating: "very_long_segment_", count: 7) + "primary.bin"
      let longB = "brcm/" + String(repeating: "very_long_segment_", count: 7) + "hardlink.bin"
      XCTAssertEqual(parsed[longA]?.kind, .regularFile)
      XCTAssertEqual(parsed[longB]?.kind, .hardlink)
      XCTAssertEqual(parsed[longB]?.linkTarget, longA)

      let bombData = try BoundedProcessRunner.run(
        executable: findPython3URL().path,
        arguments: ["-B", "-s", "-c", pythonScript, "bomb"],
        timeout: 15
      )
      XCTAssertThrowsError(
        try FirmwareOutputContractVerifier.gunzipVerified(bombData, maxDecompressedBytes: 1_024)
      ) { error in
        guard case .gzipDecompressionLimitExceeded = error as? FirmwareOutputContractError else {
          return XCTFail("expected gzipDecompressionLimitExceeded, got \(error)")
        }
      }
    }
  }
#endif
