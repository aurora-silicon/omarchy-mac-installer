#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  /// Differential Python↔Swift parity & negative-safety test suite for Phase 6
  /// (`SwiftFirmwareCore`, `SwiftCorePeripheralParsers`, `SwiftNeoFirmwareParsers`,
  /// and `NativeSwiftOfflineFirmwareParser`).
  ///
  /// Strictly synthetic fixtures only — zero real Apple firmware, regulatory tables,
  /// or per-device factory-cache data are stored or read.
  final class SwiftFirmwareParsersTests: XCTestCase {
    private static let engine28ArchiveSHA256 =
      "0cf1aa87760f90a545298b7cef737c9b497f2cad421d79ac59f557a81f2eb146"

    private static var repoRoot: URL {
      URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    }

    private static var overlaySrcDir: URL {
      repoRoot.appendingPathComponent("Engine/overlay/src", isDirectory: true)
    }

    private var tempDirs: [URL] = []

    override func tearDown() {
      for dir in tempDirs {
        try? FileManager.default.removeItem(at: dir)
      }
      tempDirs.removeAll()
      super.tearDown()
    }

    // MARK: - Helpers

    private func makeTempDirectory(_ label: String = "phase6") throws -> URL {
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("omarchy-\(label)-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      tempDirs.append(dir)
      return dir
    }

    private func requireEngine28PythonDir() throws -> URL {
      let archivePath: String
      if let override = ProcessInfo.processInfo.environment["OMARCHY_ENGINE_28_ARCHIVE"],
        !override.isEmpty
      {
        archivePath = override
      } else {
        archivePath =
          FileManager.default.homeDirectoryForCurrentUser
          .appendingPathComponent(".cache/omarchy-engine/\(Self.engine28ArchiveSHA256)").path
      }
      guard FileManager.default.isReadableFile(atPath: archivePath) else {
        throw XCTSkip("Locked .28 engine archive absent at \(archivePath)")
      }
      let extractDir = try makeTempDirectory("engine28")
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
      process.arguments = ["-xzf", archivePath, "-C", extractDir.path, "./asahi_firmware"]
      let stderrPipe = Pipe()
      process.standardError = stderrPipe
      try process.run()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        let err = String(
          decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTFail("Failed to extract .28 asahi_firmware: \(err)")
        throw XCTSkip("Extraction failed")
      }
      return extractDir
    }

    private func runPythonJSON(
      code: String,
      arguments: [String] = [],
      pythonPaths: [URL] = []
    ) throws -> Any {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
      process.arguments = ["-c", code] + arguments
      var env = ProcessInfo.processInfo.environment
      let paths = ([Self.overlaySrcDir] + pythonPaths).map(\.path)
      env["PYTHONPATH"] = paths.joined(separator: ":")
      env["PYTHONDONTWRITEBYTECODE"] = "1"
      process.environment = env

      let stdoutPipe = Pipe()
      let stderrPipe = Pipe()
      process.standardOutput = stdoutPipe
      process.standardError = stderrPipe
      try process.run()
      let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
      let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()

      guard process.terminationStatus == 0 else {
        let stderr = String(decoding: stderrData, as: UTF8.self)
        let stdout = String(decoding: stdoutData, as: UTF8.self)
        XCTFail(
          "Python helper failed (exit \(process.terminationStatus))\nSTDERR:\n\(stderr)\nSTDOUT:\n\(stdout)"
        )
        throw NSError(domain: "PythonHelper", code: Int(process.terminationStatus))
      }
      return try JSONSerialization.jsonObject(with: stdoutData, options: [])
    }

    private func sha256Hex(_ data: Data) -> String {
      SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func assertOutputsPassStubWorkerCrossCheck(
      outputDir: URL,
      expectAsmedia: Bool
    ) throws {
      let script = """
        import json, sys
        from pathlib import Path
        import omarchy_stub_worker as w

        out = Path(sys.argv[1])
        tar_bytes = (out / "vendorfw/firmware.tar").read_bytes()
        cpio_bytes = (out / "vendorfw/firmware.cpio").read_bytes()
        manifest_bytes = (out / "vendorfw/manifest.txt").read_bytes()
        fallback_bytes = (out / "asahi/all_firmware.tar.gz").read_bytes()
        asm_path = out / "vendorfw/u-boot/asmedia/asm2214a-apple.bin"
        asm_sha = None
        if asm_path.exists():
            import hashlib
            asm_sha = hashlib.sha256(asm_path.read_bytes()).hexdigest()

        tar_inv = w._verify_firmware_tar_bytes(tar_bytes)
        cpio_entries, cpio_manifest = w._parse_cpio_entries(cpio_bytes)
        parsed_manifest, manifest_entries = w._parse_manifest_bytes(manifest_bytes)
        w._cross_check_firmware_archives(
            parsed_manifest, manifest_entries, tar_inv, cpio_entries, cpio_manifest,
            asmedia_sha256=asm_sha,
        )
        w._verify_fallback_tar_gz_bytes(fallback_bytes)

        import io, tarfile
        with tarfile.open(fileobj=io.BytesIO(fallback_bytes), mode="r:gz") as tf:
            fallback_names = sorted(m.name for m in tf.getmembers())

        print(json.dumps({
            "tar_count": len(tar_inv),
            "cpio_count": len(cpio_entries),
            "manifest_count": len(manifest_entries),
            "has_asmedia": asm_sha is not None,
            "fallback_names": fallback_names,
        }))
        """
      let obj = try XCTUnwrap(
        try runPythonJSON(code: script, arguments: [outputDir.path]) as? [String: Any]
      )
      XCTAssertEqual(obj["has_asmedia"] as? Bool, expectAsmedia)
      XCTAssertGreaterThan(obj["manifest_count"] as? Int ?? 0, 0)
    }

    // MARK: - 1. Core Binary & Archive Primitives + Differential Parity

    func testASN1DERDecoderValidTypesMalformedBoundsAndPythonParity() throws {
      let engine28 = try requireEngine28PythonDir()

      // Encode a nested DER structure covering all core types.
      let seq = ASN1DEREncoder.encodeSequence([
        ASN1DEREncoder.encodeInteger(0),
        ASN1DEREncoder.encodeInteger(127),
        ASN1DEREncoder.encodeInteger(128),
        ASN1DEREncoder.encodeInteger(-1),
        ASN1DEREncoder.encodeInteger(-128),
        ASN1DEREncoder.encodeInteger(-129),
        try ASN1DEREncoder.encodeIA5String("IM4P"),
        ASN1DEREncoder.encodeUTF8String("omarchy-utf8"),
        ASN1DEREncoder.encodeOctetString(Data([0xDE, 0xAD, 0xBE, 0xEF])),
        ASN1DEREncoder.encodeSet([
          ASN1DEREncoder.encode(tag: 0x01, content: Data([0xFF])),
          ASN1DEREncoder.encode(tag: 0x05, content: Data()),
        ]),
        ASN1DEREncoder.encodeContextConstructed(
          tagNumber: 0,
          content: ASN1DEREncoder.encodeOctetString(Data("ctx0".utf8))
        ),
        // High-tag-number form (private constructed) matching BWC2's tag pattern
        ASN1DEREncoder.encode(
          tagBytes: Data([0xFF, 0x85, 0x9A, 0xC1, 0x82, 0x59]),
          content: ASN1DEREncoder.encodeOctetString(Data("hi".utf8))
        ),
      ])

      let outer = try ASN1DERDecoder.decodeElement(in: seq, at: 0)
      XCTAssertTrue(outer.tag.isUniversal(.sequence, constructed: true))
      XCTAssertEqual(outer.end, seq.count)
      let children = try ASN1DERDecoder.decodeChildren(in: seq, of: outer)
      XCTAssertEqual(children.count, 12)
      XCTAssertEqual(try ASN1DERDecoder.decodeInt64(in: seq, element: children[0]), 0)
      XCTAssertEqual(try ASN1DERDecoder.decodeInt64(in: seq, element: children[1]), 127)
      XCTAssertEqual(try ASN1DERDecoder.decodeInt64(in: seq, element: children[2]), 128)
      XCTAssertEqual(try ASN1DERDecoder.decodeInt64(in: seq, element: children[3]), -1)
      XCTAssertEqual(try ASN1DERDecoder.decodeInt64(in: seq, element: children[4]), -128)
      XCTAssertEqual(try ASN1DERDecoder.decodeInt64(in: seq, element: children[5]), -129)
      XCTAssertEqual(try ASN1DERDecoder.decodeIA5String(in: seq, element: children[6]), "IM4P")
      XCTAssertEqual(
        try ASN1DERDecoder.decodeUTF8String(in: seq, element: children[7]), "omarchy-utf8")
      XCTAssertEqual(
        try ASN1DERDecoder.decodeOctetString(in: seq, element: children[8]),
        Data([0xDE, 0xAD, 0xBE, 0xEF]))
      XCTAssertTrue(children[9].tag.isUniversal(.set, constructed: true))
      let setChildren = try ASN1DERDecoder.decodeChildren(in: seq, of: children[9])
      XCTAssertTrue(try ASN1DERDecoder.decodeBoolean(in: seq, element: setChildren[0]))
      try ASN1DERDecoder.decodeNull(in: seq, element: setChildren[1])
      XCTAssertTrue(children[10].tag.isContextSpecific(0, constructed: true))
      XCTAssertEqual(children[11].tag.tagClass, .private)
      XCTAssertTrue(children[11].tag.isConstructed)

      // Differential verification against .28/asahi_firmware/asn1.py
      let pyScript = """
        import base64, json, sys
        from asahi_firmware import asn1
        data = base64.b64decode(sys.argv[1])
        dec = asn1.Decoder()
        dec.start(data)
        dec.enter()
        vals = []
        for _ in range(6):
            _, v = dec.read()
            vals.append(v)
        _, s1 = dec.read()
        _, s2 = dec.read()
        _, octs = dec.read()
        print(json.dumps({"ints": vals, "s1": s1, "s2": s2, "octs": octs.hex()}))
        """
      let pyResult = try XCTUnwrap(
        try runPythonJSON(
          code: pyScript,
          arguments: [seq.base64EncodedString()],
          pythonPaths: [engine28]
        ) as? [String: Any]
      )
      XCTAssertEqual(pyResult["ints"] as? [Int], [0, 127, 128, -1, -128, -129])
      XCTAssertEqual(pyResult["s1"] as? String, "IM4P")
      XCTAssertEqual(pyResult["s2"] as? String, "omarchy-utf8")
      XCTAssertEqual(pyResult["octs"] as? String, "deadbeef")

      // Malformed / OOM / stack-overflow resilience
      let malformedCases: [Data] = [
        Data(),  // empty
        Data([0x30]),  // truncated length
        Data([0x30, 0x80, 0x00, 0x00]),  // indefinite length
        Data([0x30, 0xFF, 0x01]),  // reserved 0x7f count
        Data([0x30, 0x85, 0x01, 0x00, 0x00, 0x00, 0x00]),  // >4 length bytes
        Data([0x30, 0x84, 0x7F, 0xFF, 0xFF, 0xFF]),  // 2 GiB length claim -> instant error
        Data([0x04, 0x81, 0x05, 1, 2, 3, 4, 5]),  // non-minimal long form for < 128
        Data([0x04, 0x82, 0x00, 0x80] + [UInt8](repeating: 0, count: 128)),  // leading zero length
        Data([0x30, 0x05, 0x04, 0x02, 0x01]),  // truncated content
      ]
      for bad in malformedCases {
        XCTAssertThrowsError(try ASN1DERDecoder.decodeElement(in: bad, at: 0))
      }

      // Non-minimal INTEGER rejection
      for badInt in [
        Data([0x02, 0x00]), Data([0x02, 0x02, 0x00, 0x01]), Data([0x02, 0x02, 0xFF, 0x80]),
      ] {
        let el = try ASN1DERDecoder.decodeElement(in: badInt, at: 0)
        XCTAssertThrowsError(try ASN1DERDecoder.decodeInt64(in: badInt, element: el))
      }

      // Deep nesting guard (> defaultMaxDepth)
      var nested = ASN1DEREncoder.encodeOctetString(Data([0x42]))
      for _ in 0..<(ASN1DERDecoder.defaultMaxDepth + 5) {
        nested = ASN1DEREncoder.encodeSequence([nested])
      }
      func walkDepth(_ el: ASN1Element, depth: Int) throws {
        if el.tag.isConstructed {
          let kids = try ASN1DERDecoder.decodeChildren(in: nested, of: el, depth: depth)
          for kid in kids { try walkDepth(kid, depth: depth + 1) }
        }
      }
      let top = try ASN1DERDecoder.decodeElement(in: nested, at: 0)
      XCTAssertThrowsError(try walkDepth(top, depth: 0)) { error in
        XCTAssertEqual(
          error as? SwiftFirmwareCoreError,
          .asn1DepthLimitExceeded(ASN1DERDecoder.defaultMaxDepth + 1)
        )
      }
    }

    func testIMG4UncompressedComplzssAndLZFSEDifferentialParity() throws {
      let engine28 = try requireEngine28PythonDir()

      // 1. Uncompressed IM4P & IMG4
      let rawPayload = Data("Synthetic kernel/firmware payload 0123456789\n".utf8)
      let rawIM4P = try makeIM4P(type: "krnl", description: "synthetic", payload: rawPayload)
      let rawIMG4 = try makeIMG4(im4p: rawIM4P)

      let extractedRawIM4P = try IMG4PayloadExtractor.extract(from: rawIM4P)
      XCTAssertEqual(extractedRawIM4P.type, "krnl")
      XCTAssertEqual(extractedRawIM4P.data, rawPayload)
      let extractedRawIMG4 = try IMG4PayloadExtractor.extract(from: rawIMG4)
      XCTAssertEqual(extractedRawIMG4.type, "krnl")
      XCTAssertEqual(extractedRawIMG4.data, rawPayload)

      // 2. Apple complzss LZSS round-trip (highly compressible + varied bytes)
      var lzssPlain = Data()
      for i in 0..<200 {
        lzssPlain.append(contentsOf: "OMARCHY_SYNTHETIC_LZSS_BLOCK_\(i % 7)_PAYLOAD!!".utf8)
      }
      let complzssBlob = IMG4PayloadExtractor.compressComplzss(lzssPlain)
      XCTAssertTrue(IMG4PayloadExtractor.isComplzss(complzssBlob))
      XCTAssertLessThan(complzssBlob.count, lzssPlain.count)
      let lzssIM4P = try makeIM4P(type: "krnl", description: "lzss", payload: complzssBlob)
      let lzssIMG4 = try makeIMG4(im4p: lzssIM4P)
      XCTAssertEqual(try IMG4PayloadExtractor.extract(from: lzssIM4P).data, lzssPlain)
      XCTAssertEqual(try IMG4PayloadExtractor.extract(from: lzssIMG4).data, lzssPlain)

      // Corrupted Adler-32 checksum in complzss must fail
      var badAdler = complzssBlob
      badAdler[8] ^= 0xFF
      XCTAssertThrowsError(try IMG4PayloadExtractor.decompressComplzss(badAdler))

      // 3. LZFSE (bvx2 / bvx- / bvxn) IM4P differential parity with .28/asahi_firmware/img4.py
      var lzfsePlain = Data()
      for i in 0..<512 {
        lzfsePlain.append(contentsOf: "ASAHI_SYNTHETIC_LZFSE_LINE_\(i % 13):abcdefghijkl\n".utf8)
      }
      let lzfseCompressed = try IMG4PayloadExtractor.compressLZFSE(lzfsePlain)
      // Verify Darwin Compression produced a bvx* block
      let lzfseMagic = String(decoding: lzfseCompressed.prefix(4), as: UTF8.self)
      XCTAssertTrue(["bvx2", "bvxn", "bvx-", "bvx1"].contains(lzfseMagic))

      let lzfseIM4P = try makeIM4P(
        type: "mtfw",
        description: "lzfse",
        payload: lzfseCompressed,
        compression: (type: 1, rawSize: lzfsePlain.count)
      )
      let swiftDecoded = try IMG4PayloadExtractor.extract(from: lzfseIM4P)
      XCTAssertEqual(swiftDecoded.type, "mtfw")
      XCTAssertEqual(swiftDecoded.data, lzfsePlain)

      // Also verify standalone framed LZFSE (bvx- uncompressed block + bvx$) without trailer
      let bvxUncompressedPlain = Data("bvx- synthetic uncompressed LZFSE block".utf8)
      var bvxMinus = Data("bvx-".utf8)
      appendLittleEndianUInt32(UInt32(bvxUncompressedPlain.count), to: &bvxMinus)
      bvxMinus.append(bvxUncompressedPlain)
      bvxMinus.append(contentsOf: "bvx$".utf8)
      let bvxMinusIM4P = try makeIM4P(type: "test", description: "bvx-", payload: bvxMinus)
      XCTAssertEqual(
        try IMG4PayloadExtractor.extract(from: bvxMinusIM4P).data, bvxUncompressedPlain)

      // Hostile LZFSE rawSize claim on tiny payload must fail pre-allocation validation immediately
      let hostileLZFSE = try makeIM4P(
        type: "krnl",
        description: "hostile",
        payload: Data("bvx$".utf8),
        compression: (type: 1, rawSize: 200 * 1024 * 1024)
      )
      XCTAssertThrowsError(try IMG4PayloadExtractor.extract(from: hostileLZFSE))

      // Differential comparison against .28/asahi_firmware/img4.py
      let pyScript = """
        import base64, hashlib, json, sys
        from asahi_firmware.img4 import img4p_extract
        raw_name, raw_out = img4p_extract(base64.b64decode(sys.argv[1]))
        lzfse_name, lzfse_out = img4p_extract(base64.b64decode(sys.argv[2]))
        print(json.dumps({
            "raw_name": raw_name,
            "raw_sha": hashlib.sha256(raw_out).hexdigest(),
            "lzfse_name": lzfse_name,
            "lzfse_sha": hashlib.sha256(lzfse_out).hexdigest(),
        }))
        """
      let pyOut = try XCTUnwrap(
        try runPythonJSON(
          code: pyScript,
          arguments: [rawIM4P.base64EncodedString(), lzfseIM4P.base64EncodedString()],
          pythonPaths: [engine28]
        ) as? [String: Any]
      )
      XCTAssertEqual(pyOut["raw_name"] as? String, extractedRawIM4P.type)
      XCTAssertEqual(pyOut["raw_sha"] as? String, sha256Hex(extractedRawIM4P.data))
      XCTAssertEqual(pyOut["lzfse_name"] as? String, swiftDecoded.type)
      XCTAssertEqual(pyOut["lzfse_sha"] as? String, sha256Hex(swiftDecoded.data))
    }

    func testFirmwareArchiveBuilderExactByteForByteCPIOAndHardlinkParity() throws {
      let engine28 = try requireEngine28PythonDir()
      let tmp = try makeTempDirectory("archive-parity")
      let pyDir = tmp.appendingPathComponent("py-vendorfw", isDirectory: true)
      let swiftDir = tmp.appendingPathComponent("swift-out", isDirectory: true)
      try FileManager.default.createDirectory(at: pyDir, withIntermediateDirectories: true)

      let sharedBlob = Data(repeating: 0x5A, count: 4097)
      let uniqueBlob = Data("unique-nvram-entry=1\n".utf8)
      let asmediaBlob = Data((0..<0x18000).map { UInt8($0 & 0xFF) })
      let longName =
        "brcm/brcmfmac4388c2-pcie.apple,very-long-synthetic-board-name-exercising-pax-extended-header-over-100-bytes.txt"
      XCTAssertGreaterThan(longName.utf8.count, 100)

      let inputs: [(String, Data)] = [
        ("asmedia/asm2214a-apple.bin", asmediaBlob),
        ("brcm/brcmbt4387c2-apple,j314s-u.bin", sharedBlob),
        ("brcm/brcmbt4387c2-apple,j316s-u.bin", sharedBlob),  // hardlink #1
        ("brcm/brcmfmac4387c2-pcie.apple,j314s.txt", uniqueBlob),
        (longName, sharedBlob),  // hardlink #2 + PAX > 100 bytes
      ]

      var builder = SwiftFirmwareArchiveBuilder()
      for (name, blob) in inputs {
        try builder.addFile(name: name, file: SwiftFirmwareFile(name: name, data: blob))
      }
      let outputs = try builder.writeOutputContract(
        to: swiftDir,
        fallbackEntries: [
          SwiftFallbackArchiveEntry(path: "firmware/wifi/synthetic.txt", data: uniqueBlob)
        ]
      )

      // Check output directory permission is 0700
      var outStat = stat()
      XCTAssertEqual(stat(swiftDir.path, &outStat), 0)
      XCTAssertEqual(outStat.st_mode & 0o777, 0o700)

      // Build identical vendorfw via .28/asahi_firmware/core.py FWPackage
      let specPayload = inputs.map { ["name": $0.0, "b64": $0.1.base64EncodedString()] }
      let specJSON = try JSONSerialization.data(withJSONObject: specPayload)
      let specFile = tmp.appendingPathComponent("spec.json")
      try specJSON.write(to: specFile)

      let pyScript = """
        import base64, json, sys
        from asahi_firmware.core import FWFile, FWPackage
        spec = json.loads(open(sys.argv[1]).read())
        pkg = FWPackage(sys.argv[2])
        for item in spec:
            data = base64.b64decode(item["b64"])
            pkg.add_file(item["name"], FWFile(item["name"], data))
        pkg.close()
        print(json.dumps({"manifest": pkg.manifest}))
        """
      _ = try runPythonJSON(
        code: pyScript,
        arguments: [specFile.path, pyDir.path],
        pythonPaths: [engine28]
      )

      // BYTE-FOR-BYTE parity of manifest.txt, firmware.cpio, and u-boot/asmedia/asm2214a-apple.bin!
      let pyManifest = try Data(contentsOf: pyDir.appendingPathComponent("manifest.txt"))
      let swiftManifest = try Data(
        contentsOf: swiftDir.appendingPathComponent("vendorfw/manifest.txt"))
      XCTAssertEqual(swiftManifest, pyManifest, "manifest.txt must match Python byte-for-byte")

      let pyCPIO = try Data(contentsOf: pyDir.appendingPathComponent("firmware.cpio"))
      let swiftCPIO = try Data(
        contentsOf: swiftDir.appendingPathComponent("vendorfw/firmware.cpio"))
      XCTAssertEqual(swiftCPIO, pyCPIO, "firmware.cpio must match Python byte-for-byte")

      let pyAsmedia = try Data(
        contentsOf: pyDir.appendingPathComponent("u-boot/asmedia/asm2214a-apple.bin"))
      let swiftAsmedia = try Data(
        contentsOf: swiftDir.appendingPathComponent("vendorfw/u-boot/asmedia/asm2214a-apple.bin"))
      XCTAssertEqual(swiftAsmedia, pyAsmedia)
      XCTAssertNotNil(outputs.asmediaBinary)

      // Cross-verify ALL 5 artifacts with omarchy_stub_worker's strict verifier!
      try assertOutputsPassStubWorkerCrossCheck(outputDir: swiftDir, expectAsmedia: true)

      // Determinism: a second identical run produces byte-for-byte identical tar, cpio, manifest, and tar.gz!
      let swiftDir2 = tmp.appendingPathComponent("swift-out-2", isDirectory: true)
      let outputs2 = try builder.writeOutputContract(
        to: swiftDir2,
        fallbackEntries: [
          SwiftFallbackArchiveEntry(path: "firmware/wifi/synthetic.txt", data: uniqueBlob)
        ]
      )
      XCTAssertEqual(outputs.firmwareTar.sha256, outputs2.firmwareTar.sha256)
      XCTAssertEqual(outputs.firmwareCpio.sha256, outputs2.firmwareCpio.sha256)
      XCTAssertEqual(outputs.manifestTxt.sha256, outputs2.manifestTxt.sha256)
      XCTAssertEqual(outputs.allFirmwareTarGz.sha256, outputs2.allFirmwareTarGz.sha256)
    }

    // MARK: - 2. M1 / M2 / M3 Peripheral Differential Parity

    func testBluetoothDifferentialParityWithUpstream28() throws {
      let engine28 = try requireEngine28PythonDir()
      let btDir = try makeTempDirectory("bt-parity")

      let syntheticFiles: [String: Data] = [
        "BCM4387C2_003.001.001_PCIE_macOS_J314S_USI.bin": Data("bt-j314s-u-bin".utf8),
        "BCM4387C2_003.001.001_PCIE_macOS_J314S_USI.ptb": Data("bt-j314s-u-ptb".utf8),
        "BCM4387C2_003.001.001_PCIE_macOS_J314S_AMKOR.bin": Data("bt-j314s-u-bin".utf8),  // dedup!
        "BCM4387C2_003.001.001_PCIE_macOS_J314S_AMKOR.ptb": Data("bt-j314s-a-ptb".utf8),
        "BCM4388C2_004.001.001_PCIE_macOS_Willamette_ArubaES2_MUR.bin": Data("aruba-bin".utf8),
        "BCM4388C2_004.001.001_PCIE_macOS_Willamette_ArubaES2_MUR.ptb": Data("aruba-ptb".utf8),
        "BCM4387C2_003.001.001_PCIE_J416_GEN.bin": Data("gen-bin".utf8),
        "BCM4387C2_003.001.001_PCIE_J416_GEN.ptb": Data("gen-ptb".utf8),
        "BCM4388B0_002.001.001_PCIE_Tokara_USI.bin": Data("incomplete-tokara".utf8),  // no ptb
        "BCM4387C2_003.001.001_PCIE_J314_DEV_USI.bin": Data("skip-dev".utf8),
        "BCM4387C2_003.001.001_PCIE_J314_USI.hcd": Data("skip-uart".utf8),
        "BCM4387C2_003.001.001_PCIE_J314_AMKOR_USI.bin": Data("ambiguous-vendor".utf8),
        "BCM4387C2_003.001.001_PCIE_J999_USI.ptb": Data("orphan-ptb".utf8),
      ]
      for (name, data) in syntheticFiles {
        try data.write(to: btDir.appendingPathComponent(name))
      }

      let swiftFiles = try SwiftBluetoothFirmwareParser.collect(from: btDir)
      let swiftMap = Dictionary(
        uniqueKeysWithValues: swiftFiles.map { ($0.0, sha256Hex($0.1.data)) })

      let pyScript = """
        import json, sys
        from asahi_firmware.bluetooth import BluetoothFWCollection
        col = BluetoothFWCollection(sys.argv[1])
        print(json.dumps({name: fw.sha for name, fw in sorted(col.files())}))
        """
      let pyMap = try XCTUnwrap(
        try runPythonJSON(code: pyScript, arguments: [btDir.path], pythonPaths: [engine28])
          as? [String: String]
      )
      XCTAssertEqual(swiftMap, pyMap)
      XCTAssertEqual(swiftMap.count, 9)
      XCTAssertNotNil(swiftMap["brcm/brcmbt4388c2-apple,aruba-m.bin"])
      XCTAssertNotNil(swiftMap["brcm/brcmbt4387c2-apple,j416.bin"])
      XCTAssertNotNil(swiftMap["brcm/brcmbt4388b0-apple,tokara-u.bin"])
    }

    func testWiFiAndOmarchyWiFiDifferentialParity() throws {
      let engine28 = try requireEngine28PythonDir()
      let root = try makeTempDirectory("wifi-parity")
      let recWiFi = root.appendingPathComponent("recovery-wifi", isDirectory: true)
      let sysWiFi = root.appendingPathComponent("system-wifi", isDirectory: true)

      // Recovery tree: M1/M2 C-4387__s-C2 + pruned identical SKUs + C-4388__s-C2 with dangling alias + perf/assert/_gen
      let m1Dir = recWiFi.appendingPathComponent("C-4387__s-C2", isDirectory: true)
      let c2RecDir = recWiFi.appendingPathComponent("C-4388__s-C2", isDirectory: true)
      let perfDir = recWiFi.appendingPathComponent("perf", isDirectory: true)
      try FileManager.default.createDirectory(at: m1Dir, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: c2RecDir, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: perfDir, withIntermediateDirectories: true)

      try Data("m1-trx".utf8).write(to: m1Dir.appendingPathComponent("j314s-X0.trx"))
      // Identical SKU payloads prune to apple,j314s.bin.
      try Data("m1-trx".utf8).write(to: m1Dir.appendingPathComponent("j314s-X2.trx"))
      try Data("  boardrev=0x1102\n\n ccode=US\n".utf8).write(
        to: m1Dir.appendingPathComponent("P-j314s_M-HRPN_V-u__m-1.2.txt"))
      try Data("skip-gen".utf8).write(to: m1Dir.appendingPathComponent("java_gen.trx"))
      try Data("skip-perf".utf8).write(to: perfDir.appendingPathComponent("j314s.trx"))

      // Recovery C2 has NVRAM + dangling symlink aruba.trx -> paradise.trx
      try Data("boardrev=0x2200\n".utf8).write(
        to: c2RecDir.appendingPathComponent("P-aruba_M-WLMT_V-u__m-4.9.txt"))
      try FileManager.default.createSymbolicLink(
        atPath: c2RecDir.appendingPathComponent("aruba.trx").path,
        withDestinationPath: "paradise.trx"
      )

      // Installed macOS system Wi-Fi tree has complete C2 aruba firmware + confined alias hostomel.trx -> guam.trx
      let c2SysDir = sysWiFi.appendingPathComponent("C-4388__s-C2", isDirectory: true)
      try FileManager.default.createDirectory(at: c2SysDir, withIntermediateDirectories: true)
      try Data("c2-guam-bin".utf8).write(to: c2SysDir.appendingPathComponent("guam.trx"))
      try FileManager.default.createSymbolicLink(
        atPath: c2SysDir.appendingPathComponent("hostomel.trx").path,
        withDestinationPath: "guam.trx"
      )
      try Data("c2-aruba-bin".utf8).write(to: c2SysDir.appendingPathComponent("aruba.trx"))
      try Data("c2-aruba-clm".utf8).write(to: c2SysDir.appendingPathComponent("aruba.clmb"))
      try Data("  manfid=0x2d0\n".utf8).write(
        to: c2SysDir.appendingPathComponent("P-aruba_M-WLMT_V-u__m-4.9.txt"))

      let swiftRec = try SwiftWiFiFirmwareParser.collect(
        from: recWiFi, skipUpstreamC2: false, allowConfinedSymlinkAliases: true)
      let swiftSys = try SwiftWiFiFirmwareParser.collect(
        from: sysWiFi, skipUpstreamC2: false, allowConfinedSymlinkAliases: true)
      let swiftRecMap = Dictionary(
        uniqueKeysWithValues: swiftRec.map { ($0.0, sha256Hex($0.1.data)) })
      let swiftSysMap = Dictionary(
        uniqueKeysWithValues: swiftSys.map { ($0.0, sha256Hex($0.1.data)) })

      let pyScript = """
        import json, sys
        from asahi_firmware import wifi as upstream_wifi
        import omarchy_wifi
        cls = omarchy_wifi.collection_class(upstream_wifi)
        rec = cls(sys.argv[1])
        sys_col = cls(sys.argv[2])
        rec_out = omarchy_wifi.converted(rec)
        sys_out = omarchy_wifi.converted(sys_col)
        print(json.dumps({
            "rec": {k: v.sha for k, v in sorted(rec.files())},
            "sys": {k: v.sha for k, v in sorted(sys_col.files())},
            "source_aruba": omarchy_wifi.wifi_source("aruba", sys_out, rec_out),
            "source_j314s": omarchy_wifi.wifi_source("j314s", sys_out, rec_out),
            "missing_aruba_sys": omarchy_wifi.missing_wifi(sys_out, "4388c2", "aruba"),
            "missing_aruba_rec": omarchy_wifi.missing_wifi(rec_out, "4388c2", "aruba"),
        }))
        """
      let pyRes = try XCTUnwrap(
        try runPythonJSON(
          code: pyScript,
          arguments: [recWiFi.path, sysWiFi.path],
          pythonPaths: [engine28]
        ) as? [String: Any]
      )
      XCTAssertEqual(swiftRecMap, pyRes["rec"] as? [String: String])
      XCTAssertEqual(swiftSysMap, pyRes["sys"] as? [String: String])
      XCTAssertNotNil(swiftRecMap["brcm/brcmfmac4387c2-pcie.apple,j314s.bin"])  // pruned!

      let recDataMap = Dictionary(uniqueKeysWithValues: swiftRec.map { ($0.0, $0.1.data) })
      let sysDataMap = Dictionary(uniqueKeysWithValues: swiftSys.map { ($0.0, $0.1.data) })
      XCTAssertEqual(
        SwiftWiFiFirmwareParser.selectWiFiSource(
          board: "aruba", system: sysDataMap, recovery: recDataMap
        )
        .rawValue,
        pyRes["source_aruba"] as? String
      )
      XCTAssertEqual(
        SwiftWiFiFirmwareParser.selectWiFiSource(
          board: "j314s", system: sysDataMap, recovery: recDataMap
        )
        .rawValue,
        pyRes["source_j314s"] as? String
      )
      XCTAssertEqual(
        SwiftWiFiFirmwareParser.missingWiFi(outputs: sysDataMap, chip: "4388c2", board: "aruba"),
        pyRes["missing_aruba_sys"] as? [String]
      )
      XCTAssertEqual(
        SwiftWiFiFirmwareParser.missingWiFi(outputs: recDataMap, chip: "4388c2", board: "aruba"),
        pyRes["missing_aruba_rec"] as? [String]
      )

      // IOReg wlan node parsing: Broadcom vs MediaTek MT7932 (0x14c3)
      let brcmPlist = try PropertyListSerialization.data(
        fromPropertyList: [
          [
            "compatible": Data("wlan-pcie,bcm4388\0wlan-pcie,bcm\0".utf8),
            "vendor-id": Data([0xE4, 0x14, 0x00, 0x00]),
            "module-instance": Data("aruba\0".utf8),
          ]
        ],
        format: .xml,
        options: 0
      )
      XCTAssertEqual(
        try SwiftWiFiFirmwareParser.parseBroadcomBoard(fromIORegPlist: brcmPlist), "aruba")

      let mt7932Plist = try PropertyListSerialization.data(
        fromPropertyList: [
          [
            "compatible": Data("wlan-pcie,bcm4387\0pci14c3,7932\0".utf8),
            "vendor-id": Data([0xC3, 0x14, 0x00, 0x00]),
            "module-instance": Data("izuba\0".utf8),
          ]
        ],
        format: .xml,
        options: 0
      )
      XCTAssertNil(try SwiftWiFiFirmwareParser.parseBroadcomBoard(fromIORegPlist: mt7932Plist))

      // Escaping symlink must fail closed
      let escapeDir = try makeTempDirectory("wifi-escape")
      let sub = escapeDir.appendingPathComponent("C-4388__s-C2", isDirectory: true)
      try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(
        atPath: sub.appendingPathComponent("evil.trx").path,
        withDestinationPath: "/etc/hosts"
      )
      XCTAssertThrowsError(
        try SwiftWiFiFirmwareParser.collect(from: escapeDir, allowConfinedSymlinkAliases: true)
      )
    }

    func testMultitouchDifferentialParityTrackpadTouchbarAndNeoC1FE() throws {
      let engine28 = try requireEngine28PythonDir()
      let fudDir = try makeTempDirectory("mt-parity")

      // Synthetic M2 Touch Bar + Trackpad XML (with ID/IDREF reference compression!)
      let m2XML = makeSyntheticMultitouchXML(trackpadKey: "C1FD0,0", includeTouchbar: true)
      let m2IM4P = try makeLZFSEIM4P(type: "mtfw", payload: Data(m2XML.utf8) + Data([0, 0]))
      let j493Dir = fudDir.appendingPathComponent("j493", isDirectory: true)
      try FileManager.default.createDirectory(at: j493Dir, withIntermediateDirectories: true)
      try m2IM4P.write(to: j493Dir.appendingPathComponent("Multitouch.im4p"))

      // Synthetic Neo J700 Trackpad using C1FE0,0 key
      let neoXML = makeSyntheticMultitouchXML(trackpadKey: "C1FE0,0", includeTouchbar: false)
      let neoIM4P = try makeLZFSEIM4P(type: "mtfw", payload: Data(neoXML.utf8))
      let j700Dir = fudDir.appendingPathComponent("j700", isDirectory: true)
      try FileManager.default.createDirectory(at: j700Dir, withIntermediateDirectories: true)
      try neoIM4P.write(to: j700Dir.appendingPathComponent("Multitouch.im4p"))

      let swiftFiles = try SwiftMultitouchFirmwareParser.collect(from: fudDir)
      let swiftMap = Dictionary(uniqueKeysWithValues: swiftFiles.map { ($0.0, $0.1.data) })

      let pyScript = """
        import base64, json, sys
        from asahi_firmware import multitouch
        orig = multitouch.device_key_to_kind
        def patched(key):
            if key.startswith("C1FE"):
                return multitouch.DEVICE_KIND_TRACKPAD
            return orig(key)
        multitouch.device_key_to_kind = patched
        col = multitouch.MultitouchFWCollection(sys.argv[1])
        print(json.dumps({name: base64.b64encode(fw.data).decode() for name, fw in sorted(col.files())}))
        """
      let pyRes = try XCTUnwrap(
        try runPythonJSON(code: pyScript, arguments: [fudDir.path], pythonPaths: [engine28])
          as? [String: String]
      )

      XCTAssertEqual(Set(swiftMap.keys), Set(pyRes.keys))
      XCTAssertEqual(
        Set(swiftMap.keys),
        ["apple/dfrmtfw-j493.bin", "apple/tpmtfw-j493.bin", "apple/tpmtfw-j700.bin"]
      )
      for (name, b64) in pyRes {
        let pyBytes = try XCTUnwrap(Data(base64Encoded: b64))
        XCTAssertEqual(swiftMap[name], pyBytes, "Multitouch binary mismatch for \(name)")
      }
    }

    func testKernelASMediaAndLegacyALSDifferentialParity() throws {
      let engine28 = try requireEngine28PythonDir()
      let tmp = try makeTempDirectory("kern-als")

      let asmediaPayload = Data((0..<0x18000).map { UInt8(($0 &* 7) & 0xFF) })
      let kernelIM4P = try makeSyntheticKernelcacheIM4P(asmediaPayload: asmediaPayload)
      let kernPath = tmp.appendingPathComponent("kernelcache.release.mac14")
      try kernelIM4P.write(to: kernPath)

      let swiftKernel = try SwiftKernelFirmwareParser.collect(from: tmp)
      let pyKernScript = """
        import hashlib, json, sys
        from asahi_firmware.kernel import KernelFWCollection
        col = KernelFWCollection(sys.argv[1])
        print(json.dumps({name: fw.sha for name, fw in col.files()}))
        """
      let pyKernel = try XCTUnwrap(
        try runPythonJSON(code: pyKernScript, arguments: [tmp.path], pythonPaths: [engine28])
          as? [String: String]
      )
      XCTAssertEqual(
        Dictionary(uniqueKeysWithValues: swiftKernel.map { ($0.0, $0.1.sha256) }),
        pyKernel
      )
      XCTAssertEqual(swiftKernel.first?.1.data, asmediaPayload)

      // Legacy ALS + HmCA*
      let alsCal = Data("synthetic-aop-als-cal".utf8)
      let alsPlist = try makeLegacyALSIORegPlist(calibrationData: alsCal)
      let factoryDir = tmp.appendingPathComponent("factory", isDirectory: true)
      try FileManager.default.createDirectory(at: factoryDir, withIntermediateDirectories: true)
      try Data("hmca-raw".utf8).write(to: factoryDir.appendingPathComponent("HmCA0001"))
      try Data("ignored".utf8).write(to: factoryDir.appendingPathComponent("other-file"))

      let swiftALS = try SwiftALSFirmwareParser.collectLegacy(
        fromALSIORegPlist: alsPlist,
        factoryDataDirectory: factoryDir
      )
      XCTAssertEqual(swiftALS.map(\.0), ["apple/HmCA0001", "apple/aop-als-cal.bin"])
      XCTAssertEqual(swiftALS[0].1.data, Data("hmca-raw".utf8))
      XCTAssertEqual(swiftALS[1].1.data, alsCal)
    }

    // MARK: - 3. M4 / J715 ISP Camera & C2 Wi-Fi Differential Parity

    func testISPCameraM4J715AndLegacyDifferentialParity() throws {
      let engine28 = try requireEngine28PythonDir()
      let tmp = try makeTempDirectory("isp-parity")
      let recRoot = tmp.appendingPathComponent("recovery", isDirectory: true)
      let sbin = recRoot.appendingPathComponent("usr/sbin", isDirectory: true)
      let libexec = recRoot.appendingPathComponent("usr/libexec", isDirectory: true)
      try FileManager.default.createDirectory(at: sbin, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: libexec, withIntermediateDirectories: true)

      let h13Bytes =
        makeSyntheticISPBlob(magic: 0x1820_0103, size: 0x442C, fill: 0x11)
        + Data(count: 0x1000 - ((0x442C + 63) & ~63) % 0x1000)
        + makeSyntheticISPBlob(magic: 0x1921_0106, size: 0xAD40, fill: 0x22)
      try h13Bytes.write(to: sbin.appendingPathComponent("appleh13camerad"))

      // M4/J715 + M5 IMX958 2224_01XX & 2226_02XX + Neo 1925_03XX inside usr/libexec/appleh16camerad!
      let b1925 = makeSyntheticISPBlob(magic: 0x1925_0306, size: 0xCBC0, fill: 0x33)
      let b2224 = makeSyntheticISPBlob(magic: 0x2224_0106, size: 0x6FF4, fill: 0x44)
      let b2226 = makeSyntheticISPBlob(magic: 0x2226_0201, size: 0x6FF4, fill: 0x55)
      let h16Bytes =
        padTo4K(b1925) + padTo4K(b2224) + padTo4K(b2226)
      try h16Bytes.write(to: libexec.appendingPathComponent("appleh16camerad"))

      let swiftFiles = try SwiftISPFirmwareParser.collect(
        from: recRoot.appendingPathComponent("usr/sbin"))
      let swiftMap = Dictionary(uniqueKeysWithValues: swiftFiles.map { ($0.0, $0.1.data) })

      let pyScript = """
        import hashlib, json, sys
        from asahi_firmware import isp as upstream_isp
        import omarchy_isp
        col = omarchy_isp.collection_class(upstream_isp)(sys.argv[1])
        print(json.dumps({name: fw.sha for name, fw in sorted(col.files())}))
        """
      let pyMap = try XCTUnwrap(
        try runPythonJSON(
          code: pyScript,
          arguments: [recRoot.appendingPathComponent("usr/sbin").path],
          pythonPaths: [engine28]
        ) as? [String: String]
      )
      XCTAssertEqual(swiftMap.mapValues { sha256Hex($0) }, pyMap)
      XCTAssertEqual(swiftMap["apple/isp_2224_01XX.dat"]?.count, 28672)
      XCTAssertEqual(swiftMap["apple/isp_2226_02XX.dat"]?.count, 28672)
      XCTAssertEqual(swiftMap["apple/isp_1925_03XX.dat"]?.count, 52160)

      // Verify truncated setfile fails closed
      let truncated = b2224.dropLast()
      XCTAssertThrowsError(try SwiftISPFirmwareParser.extract(from: Data(truncated)))

      // Verify conflicting copies across sbin and libexec fail closed
      try makeSyntheticISPBlob(magic: 0x2224_0106, size: 0x6FF4, fill: 0x99).write(
        to: sbin.appendingPathComponent("appleh16camerad")
      )
      XCTAssertThrowsError(try SwiftISPFirmwareParser.collect(from: recRoot))
    }

    func testEndToEndM4J715DecoupledCameraAndSystemC2WiFiFallback() throws {
      let tmp = try makeTempDirectory("m4-j715-e2e")
      let recFw = tmp.appendingPathComponent("rec-fw", isDirectory: true)
      let recWiFi = recFw.appendingPathComponent("wifi/C-4388__s-C2", isDirectory: true)
      let recBT = recFw.appendingPathComponent("bluetooth", isDirectory: true)
      let sysWiFiRoot = tmp.appendingPathComponent("sys-wifi", isDirectory: true)
      let sysWiFi = sysWiFiRoot.appendingPathComponent("C-4388__s-C2", isDirectory: true)
      let camRoot = tmp.appendingPathComponent("cam-root", isDirectory: true)
      let camLibexec = camRoot.appendingPathComponent("usr/libexec", isDirectory: true)
      let fudDir = tmp.appendingPathComponent("fud", isDirectory: true)
      let j715Fud = fudDir.appendingPathComponent("j715", isDirectory: true)
      let outDir = tmp.appendingPathComponent("out", isDirectory: true)

      for dir in [recWiFi, recBT, sysWiFi, camLibexec, j715Fud] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      }

      // Recovery lacks C2 aruba.trx; installed system Wi-Fi has complete aruba firmware
      try Data("boardrev=0x22\n".utf8).write(
        to: recWiFi.appendingPathComponent("P-aruba_M-WLMT_V-u__m-4.9.txt"))
      try Data("sys-aruba-trx".utf8).write(to: sysWiFi.appendingPathComponent("aruba.trx"))
      try Data("sys-aruba-clm".utf8).write(to: sysWiFi.appendingPathComponent("aruba.clmb"))
      try Data("boardrev=0x22\n".utf8).write(
        to: sysWiFi.appendingPathComponent("P-aruba_M-WLMT_V-u__m-4.9.txt"))

      try Data("aruba-bt-bin".utf8).write(
        to: recBT.appendingPathComponent("BCM4388C2_004.001_PCIE_macOS_Willamette_Aruba_USI.bin"))
      try Data("aruba-bt-ptb".utf8).write(
        to: recBT.appendingPathComponent("BCM4388C2_004.001_PCIE_macOS_Willamette_Aruba_USI.ptb"))

      // J715 IMX958 camera daemon in usr/libexec ONLY (no appleh13camerad, not j700ap!)
      let j715Daemon =
        padTo4K(makeSyntheticISPBlob(magic: 0x2224_0106, size: 0x6FF4, fill: 0xA1))
        + padTo4K(makeSyntheticISPBlob(magic: 0x2226_0201, size: 0x6FF4, fill: 0xB2))
      try j715Daemon.write(to: camLibexec.appendingPathComponent("appleh16camerad"))

      let j715MT = try makeLZFSEIM4P(
        type: "mtfw",
        payload: Data(
          makeSyntheticMultitouchXML(trackpadKey: "C1FD0,0", includeTouchbar: false).utf8)
      )
      try j715MT.write(to: j715Fud.appendingPathComponent("Multitouch.im4p"))

      let wlanPlist = try PropertyListSerialization.data(
        fromPropertyList: [
          [
            "compatible": Data("wlan-pcie,bcm4387\0wlan-pcie,bcm\0".utf8),
            "vendor-id": Data([0xE4, 0x14, 0x00, 0x00]),
            "module-instance": Data("aruba\0".utf8),
          ]
        ],
        format: .xml,
        options: 0
      )

      let input = SwiftOfflineFirmwareInputDescriptor(
        deviceClass: "j715ap",
        recoveryFirmwareDirectory: recFw,
        installedSystemWiFiDirectory: sysWiFiRoot,
        fudFirmwareDirectory: fudDir,
        recoveryCameraRoot: camRoot,
        wlanIORegPlist: wlanPlist
      )
      let result = try NativeSwiftOfflineFirmwareParser().parse(
        input: input, outputDirectory: outDir)
      XCTAssertEqual(result.boardFamily, .m4)
      XCTAssertEqual(result.selectedWiFiSource, .system)
      XCTAssertEqual(result.broadcomBoard, "aruba")
      XCTAssertTrue(
        result.outputs.manifestLines.contains(where: { $0.contains("apple/isp_2224_01XX.dat") }))
      XCTAssertTrue(
        result.outputs.manifestLines.contains(where: { $0.contains("apple/isp_2226_02XX.dat") }))
      XCTAssertTrue(
        result.outputs.manifestLines.contains(where: {
          $0.contains("brcm/brcmfmac4388c2-pcie.apple,aruba.bin")
        })
      )
      try assertOutputsPassStubWorkerCrossCheck(outputDir: outDir, expectAsmedia: false)
    }

    // MARK: - 4. Neo / J700 Differential Parity (ALS, Mesa FSC2, MT7932 + J7RP Policy)

    func testNeoALSDifferentialParityIncludingUnsignedGainSteps() throws {
      // Includes issue #214 gain step 32793 (> Int16.max)
      let lsci = makeSyntheticLSCI(
        coefficients: [32768, 65536, 16384, -8192, 131072],
        gains: [2026, 4111, 32460, 2040, 4143, 32793]
      )
      let plistData = try PropertyListSerialization.data(
        fromPropertyList: [
          [
            "IORegistryEntryName": "root",
            "IORegistryEntryChildren": [
              [
                "IORegistryEntryName": "exbright",
                "LSCI": lsci,
              ]
            ],
          ]
        ],
        format: .xml,
        options: 0
      )

      let (swiftFile, swiftRaw) = try SwiftALSFirmwareParser.collectNeo(
        fromExbrightIORegPlist: plistData)
      XCTAssertEqual(swiftRaw, lsci)
      XCTAssertEqual(swiftFile.data.count, 80)

      let pyScript = """
        import base64, json, sys
        import omarchy_als
        raw = omarchy_als.from_ioreg(base64.b64decode(sys.argv[1]))
        cal = omarchy_als.calibration(raw)
        print(json.dumps({"raw": base64.b64encode(raw).decode(), "cal": base64.b64encode(cal).decode()}))
        """
      let pyRes = try XCTUnwrap(
        try runPythonJSON(code: pyScript, arguments: [plistData.base64EncodedString()])
          as? [String: String]
      )
      XCTAssertEqual(swiftRaw, Data(base64Encoded: pyRes["raw"] ?? ""))
      XCTAssertEqual(swiftFile.data, Data(base64Encoded: pyRes["cal"] ?? ""))

      // Reject zero gain step
      let badLSCI = makeSyntheticLSCI(coefficients: [1, 2, 3, 4, 5], gains: [0, 1, 2, 3, 4, 5])
      XCTAssertThrowsError(try SwiftALSFirmwareParser.compileNeoCalibration(lsci: badLSCI))
    }

    func testNeoMesaFSC2DifferentialParityAndZeroRootKeyInvariant() throws {
      let tmp = try makeTempDirectory("mesa-parity")
      let factoryDir = tmp.appendingPathComponent("factory", isDirectory: true)
      try FileManager.default.createDirectory(at: factoryDir, withIntermediateDirectories: true)

      let seal = try makeSyntheticMesaSeal()
      let trust = Data("synthetic-trust-object-bundle".utf8)
      let trustDigestUpper = sha256Hex(trust).uppercased()
      let fsc2IMG4 = try makeSyntheticMesaIMG4(
        kind: "FSC2", payload: Data("CALB".utf8) + Data(repeating: 0x5A, count: 256))
      let decoyMSRk = try makeSyntheticMesaIMG4(
        kind: "MSRk", payload: Data("PRIVATE_ROOT_KEY_DO_NOT_READ".utf8))

      try seal.write(to: factoryDir.appendingPathComponent("seal-0000"))
      try trust.write(to: factoryDir.appendingPathComponent("trustobject-\(trustDigestUpper)"))
      try trust.write(to: factoryDir.appendingPathComponent("trustobject-current"))
      // Plant a decoy MSRk file to prove SwiftMesaFirmwareParser NEVER reads or emits it!
      try decoyMSRk.write(to: factoryDir.appendingPathComponent("MSRk-0000"))

      let iscBlob = Data(count: 4096) + fsc2IMG4 + Data(repeating: 0xFF, count: 2048)
      let iscFile = tmp.appendingPathComponent("isc.bin")
      try iscBlob.write(to: iscFile)

      let swiftFiles = try SwiftMesaFirmwareParser.collect(
        iscContainerFile: iscFile,
        factoryDirectory: factoryDir
      )
      XCTAssertEqual(swiftFiles.map(\.0), ["apple/mesacal-j700.bin"])
      XCTAssertFalse(swiftFiles.contains(where: { $0.0.contains("msrk") }))

      let pyScript = """
        import base64, json, sys
        import omarchy_mesa
        res = omarchy_mesa.collect(sys.argv[1], factory=sys.argv[2])
        print(json.dumps({k: base64.b64encode(v).decode() for k, v in res.items()}))
        """
      let pyRes = try XCTUnwrap(
        try runPythonJSON(code: pyScript, arguments: [iscFile.path, factoryDir.path])
          as? [String: String]
      )
      let expectedCal = try XCTUnwrap(Data(base64Encoded: pyRes["apple/mesacal-j700.bin"] ?? ""))
      XCTAssertEqual(
        swiftFiles[0].1.data, expectedCal, "Resealed Mesa FSC2 must match Python byte-for-byte")

      // Verify FSCl comb record is preserved verbatim
      let fsclIMG4 = try makeSyntheticMesaIMG4(
        kind: "FSCl",
        payload: Data("CALB".utf8) + Data(repeating: 0x33, count: 128),
        manifestText: "IM4M FSCl"
      )
      let fsclComb = ASN1DEREncoder.encodeSequence([
        try ASN1DEREncoder.encodeIA5String("comb"),
        ASN1DEREncoder.encodeSequence([
          try ASN1DEREncoder.encodeIA5String("fdrd"),
          ASN1DEREncoder.encodeOctetString(fsclIMG4),
        ]),
        ASN1DEREncoder.encodeSequence([try ASN1DEREncoder.encodeIA5String("secb")]),
      ])
      let fsclResult = try SwiftMesaFirmwareParser.collect(
        iscContainerData: Data(count: 1024) + fsclComb,
        factoryDirectory: factoryDir
      )
      XCTAssertEqual(fsclResult[0].1.data, fsclComb)

      // Verify MSRk combined envelope is explicitly rejected by validateSealedCalibration
      let msrkComb = ASN1DEREncoder.encodeSequence([
        try ASN1DEREncoder.encodeIA5String("comb"),
        ASN1DEREncoder.encodeSequence([
          try ASN1DEREncoder.encodeIA5String("fdrd"),
          ASN1DEREncoder.encodeOctetString(decoyMSRk),
        ]),
        ASN1DEREncoder.encodeSequence([
          try ASN1DEREncoder.encodeIA5String("secb"),
          ASN1DEREncoder.encodeOctetString(trust),
        ]),
      ])
      XCTAssertThrowsError(try SwiftMesaFirmwareParser.validateSealedCalibration(msrkComb))
    }

    func testNeoMT7932AndJ7RPPolicyCompilerByteForByteDifferentialParity() throws {
      let tmp = try makeTempDirectory("mt7932-parity")
      let radioRoot = tmp.appendingPathComponent("radio-root", isDirectory: true)
      let chosenPlist = try populateSyntheticNeoRadioRoot(at: radioRoot)

      let swiftAll = try SwiftMT7932FirmwareParser.collect(
        fromRoot: radioRoot,
        chosenPlistData: chosenPlist,
        includePolicy: true,
        policyPins: .unpinnedSynthetic
      )

      let chosenFile = tmp.appendingPathComponent("chosen.plist")
      try chosenPlist.write(to: chosenFile)

      let pyScript = """
        import base64, json, plistlib, sys
        import omarchy_mt7932 as mt
        import omarchy_mt7932_policy as pol
        root = sys.argv[1]
        chosen = plistlib.loads(open(sys.argv[2], "rb").read())
        if isinstance(chosen, list):
            chosen = chosen[0]
        base = mt.collect(root, chosen=chosen, policy=False)
        tables = pol.read_tables(root + "/" + mt.IZUBA)
        policies = pol.derive(tables, pins=None, input_pins=None, inventory_pin=None)
        combined = {**base, **policies}
        print(json.dumps({
            "files": {k: base64.b64encode(v).decode() for k, v in sorted(combined.items())},
            "inventory_digest": pol.inventory_digest(policies),
        }))
        """
      let pyRes = try XCTUnwrap(
        try runPythonJSON(code: pyScript, arguments: [radioRoot.path, chosenFile.path])
          as? [String: Any]
      )
      let pyFiles = try XCTUnwrap(pyRes["files"] as? [String: String])
      let pyInvDigest = try XCTUnwrap(pyRes["inventory_digest"] as? String)

      XCTAssertEqual(Set(swiftAll.keys), Set(pyFiles.keys))
      // Verify all synthetic countries were compiled: XZ, US, CA, GB, KR, AU, JP, IN
      for expected in [
        "mediatek/mt7932/policy/world-XZ.bin",
        "mediatek/mt7932/policy/US.bin",
        "mediatek/mt7932/policy/CA.bin",
        "mediatek/mt7932/policy/GB.bin",
        "mediatek/mt7932/policy/KR.bin",
        "mediatek/mt7932/policy/AU.bin",
        "mediatek/mt7932/policy/JP.bin",
        "mediatek/mt7932/policy/IN.bin",
        "mediatek/mt7932/config-original.bin",
        "mediatek/mt7932/oca2.bin",
        "mediatek/j700-mt7932-bdaddr.bin",
      ] {
        XCTAssertNotNil(swiftAll[expected], "Missing expected output \(expected)")
      }

      for (path, b64) in pyFiles {
        let pyBytes = try XCTUnwrap(Data(base64Encoded: b64))
        XCTAssertEqual(
          swiftAll[path],
          pyBytes,
          "MT7932/J7RP output mismatch for \(path)"
        )
      }

      let swiftPoliciesOnly = swiftAll.filter { $0.key.hasPrefix("mediatek/mt7932/policy/") }
      XCTAssertEqual(SwiftMT7932PolicyCompiler.inventoryDigest(swiftPoliciesOnly), pyInvDigest)

      // Negative parser gate test: tampered country code or size rejected with -EINVAL (-22)
      var tamperedUS = try XCTUnwrap(swiftAll["mediatek/mt7932/policy/US.bin"])
      XCTAssertEqual(SwiftMT7932PolicyCompiler.policyParse(tamperedUS, alpha2: Data("US".utf8)), 0)
      XCTAssertEqual(
        SwiftMT7932PolicyCompiler.policyParse(tamperedUS, alpha2: Data("CA".utf8)),
        -SwiftMT7932PolicyCompiler.einval
      )
      tamperedUS.append(0x00)
      XCTAssertEqual(
        SwiftMT7932PolicyCompiler.policyParse(tamperedUS, alpha2: Data("US".utf8)),
        -SwiftMT7932PolicyCompiler.einval
      )
    }

    // MARK: - 5. End-to-End Orchestrator: M1–M3 + Neo Required-vs-Optional Rules & Symlink Safety

    func testEndToEndM1M2M3OfflineParser5ArtifactContract() throws {
      let tmp = try makeTempDirectory("m1-e2e")
      let recFw = tmp.appendingPathComponent("rec-fw", isDirectory: true)
      let wifiDir = recFw.appendingPathComponent("wifi/C-4387__s-C2", isDirectory: true)
      let btDir = recFw.appendingPathComponent("bluetooth", isDirectory: true)
      let camRoot = tmp.appendingPathComponent("cam", isDirectory: true)
      let camSbin = camRoot.appendingPathComponent("usr/sbin", isDirectory: true)
      let fudDir = tmp.appendingPathComponent("fud", isDirectory: true)
      let j314Fud = fudDir.appendingPathComponent("j314s", isDirectory: true)
      let factoryDir = tmp.appendingPathComponent("factory", isDirectory: true)
      let outDir = tmp.appendingPathComponent("out", isDirectory: true)

      for dir in [wifiDir, btDir, camSbin, j314Fud, factoryDir] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      }

      try Data("m1-trx".utf8).write(to: wifiDir.appendingPathComponent("j314s.trx"))
      try Data("m1-clm".utf8).write(to: wifiDir.appendingPathComponent("j314s.clmb"))
      try Data("boardrev=0x11\n".utf8).write(
        to: wifiDir.appendingPathComponent("P-j314s_M-HRPN_V-u__m-1.0.txt"))
      try Data("bt-bin".utf8).write(
        to: btDir.appendingPathComponent("BCM4387C2_003.001_PCIE_macOS_J314S_USI.bin"))
      try Data("bt-ptb".utf8).write(
        to: btDir.appendingPathComponent("BCM4387C2_003.001_PCIE_macOS_J314S_USI.ptb"))
      try makeSyntheticISPBlob(magic: 0x1820_0103, size: 0x442C, fill: 0x10).write(
        to: camSbin.appendingPathComponent("appleh13camerad"))
      try makeLZFSEIM4P(
        type: "mtfw",
        payload: Data(
          makeSyntheticMultitouchXML(trackpadKey: "C1FD0,0", includeTouchbar: false).utf8)
      ).write(to: j314Fud.appendingPathComponent("Multitouch.im4p"))
      let kernelURL = tmp.appendingPathComponent("kernelcache.release.mac13")
      try makeSyntheticKernelcacheIM4P(asmediaPayload: Data(repeating: 0x42, count: 0x18000))
        .write(to: kernelURL)
      try Data("hmca-m1".utf8).write(to: factoryDir.appendingPathComponent("HmCA0001"))

      let alsPlist = try makeLegacyALSIORegPlist(calibrationData: Data("m1-als".utf8))
      let wlanPlist = try PropertyListSerialization.data(
        fromPropertyList: [
          [
            "compatible": Data("wlan-pcie,bcm4387\0wlan-pcie,bcm\0".utf8),
            "module-instance": Data("j314s\0".utf8),
          ]
        ],
        format: .xml,
        options: 0
      )

      let input = SwiftOfflineFirmwareInputDescriptor(
        deviceClass: "j314sap",
        recoveryFirmwareDirectory: recFw,
        fudFirmwareDirectory: fudDir,
        recoveryCameraRoot: camRoot,
        kernelcachePath: kernelURL,
        wlanIORegPlist: wlanPlist,
        alsIORegPlist: alsPlist,
        factoryDataDirectory: factoryDir
      )
      let res = try NativeSwiftOfflineFirmwareParser().parse(input: input, outputDirectory: outDir)
      XCTAssertEqual(res.boardFamily, .m1)
      XCTAssertEqual(res.selectedWiFiSource, .recovery)
      XCTAssertNotNil(res.outputs.asmediaBinary)
      XCTAssertTrue(res.warnings.isEmpty)
      try assertOutputsPassStubWorkerCrossCheck(outputDir: outDir, expectAsmedia: true)
    }

    func testEndToEndNeoJ700RequiredVsOptionalPeripheralRulesAndSymlinkRejection() throws {
      let fixture = try makeFullSyntheticNeoFixture()
      let parser = NativeSwiftOfflineFirmwareParser()

      // 1. Full Neo success with BOTH radio and touch-id required
      let outFull = try makeTempDirectory("neo-out-full")
      let resFull = try parser.parse(
        input: fixture.descriptor(required: [.radio, .touchID]),
        outputDirectory: outFull
      )
      XCTAssertEqual(resFull.boardFamily, .neo)
      XCTAssertTrue(resFull.warnings.isEmpty)
      XCTAssertTrue(
        resFull.outputs.manifestLines.contains(where: { $0.contains("apple/mesacal-j700.bin") }))
      XCTAssertTrue(
        resFull.outputs.manifestLines.contains(where: {
          $0.contains("mediatek/mt7932/policy/world-XZ.bin")
        })
      )
      XCTAssertTrue(
        resFull.outputs.manifestLines.contains(where: { $0.contains("apple/tpmtfw-j700.bin") }))
      XCTAssertTrue(
        resFull.outputs.manifestLines.contains(where: { $0.contains("apple/j700-aop-als-cal.bin") })
      )
      // Strictly ZERO MSRk root keys in vendorfw!
      XCTAssertFalse(
        resFull.outputs.manifestLines.contains(where: { $0.lowercased().contains("msrk") }))
      try assertOutputsPassStubWorkerCrossCheck(outputDir: outFull, expectAsmedia: false)

      // 2. Optional radio with corrupted policy table -> keeps Bluetooth & base Wi-Fi, drops policy + records warning!
      let brokenPolicyRoot = try makeTempDirectory("neo-broken-policy")
      _ = try populateSyntheticNeoRadioRoot(at: brokenPolicyRoot)
      try Data("BROKEN VERSION\n".utf8).write(
        to: brokenPolicyRoot.appendingPathComponent(
          "\(SwiftMT7932FirmwareParser.izubaSubpath)/\(SwiftMT7932PolicyCompiler.powerName)"
        )
      )
      let outOptPolicy = try makeTempDirectory("neo-out-opt-policy")
      let resOptPolicy = try parser.parse(
        input: fixture.descriptor(required: [], radioRootOverride: brokenPolicyRoot),
        outputDirectory: outOptPolicy
      )
      XCTAssertTrue(
        resOptPolicy.outputs.manifestLines.contains(where: {
          $0.contains("mediatek/j700-mt7932-bdaddr.bin")
        })
      )
      XCTAssertFalse(
        resOptPolicy.outputs.manifestLines.contains(where: {
          $0.contains("mediatek/mt7932/policy/")
        })
      )
      XCTAssertEqual(resOptPolicy.warnings.map(\.code), [.neoWiFiPolicyOptionalUnavailable])

      // 3. Required radio with corrupted policy table -> FAILS HARD!
      let outReqPolicy = try makeTempDirectory("neo-out-req-policy")
      XCTAssertThrowsError(
        try parser.parse(
          input: fixture.descriptor(required: [.radio], radioRootOverride: brokenPolicyRoot),
          outputDirectory: outReqPolicy
        )
      ) { error in
        guard case .neoRadioFirmwareFailed = error as? NativeSwiftOfflineFirmwareError else {
          XCTFail("Expected neoRadioFirmwareFailed, got \(error)")
          return
        }
      }

      // 4. Touch ID optional vs required when sensor present (spi2) but ISC container has no calibration
      let emptyISC = try makeTempDirectory("neo-empty-isc").appendingPathComponent("isc.bin")
      try Data(count: 4096).write(to: emptyISC)

      let outOptTouch = try makeTempDirectory("neo-out-opt-touch")
      let resOptTouch = try parser.parse(
        input: fixture.descriptor(required: [], iscOverride: emptyISC),
        outputDirectory: outOptTouch
      )
      XCTAssertFalse(
        resOptTouch.outputs.manifestLines.contains(where: { $0.contains("apple/mesacal-j700.bin") })
      )
      XCTAssertEqual(resOptTouch.warnings.map(\.code), [.neoTouchIDOptionalUnavailable])

      let outReqTouch = try makeTempDirectory("neo-out-req-touch")
      XCTAssertThrowsError(
        try parser.parse(
          input: fixture.descriptor(required: [.touchID], iscOverride: emptyISC),
          outputDirectory: outReqTouch
        )
      ) { error in
        guard case .neoTouchIDFailed = error as? NativeSwiftOfflineFirmwareError else {
          XCTFail("Expected neoTouchIDFailed, got \(error)")
          return
        }
      }

      // 5. Neo variant WITHOUT built-in spi2 sensor skips Touch ID cleanly even when touch-id is required!
      let noSpi2ArmIO = try PropertyListSerialization.data(
        fromPropertyList: [
          [
            "IORegistryEntryName": "arm-io@10000000",
            "IORegistryEntryChildren": [["IORegistryEntryName": "spi0@1000"]],
          ]
        ],
        format: .xml,
        options: 0
      )
      let outNoSensor = try makeTempDirectory("neo-out-no-spi2")
      let resNoSensor = try parser.parse(
        input: fixture.descriptor(
          required: [.touchID], iscOverride: emptyISC, armIOOverride: noSpi2ArmIO),
        outputDirectory: outNoSensor
      )
      XCTAssertTrue(resNoSensor.warnings.isEmpty)
      XCTAssertFalse(
        resNoSensor.outputs.manifestLines.contains(where: { $0.contains("apple/mesacal-j700.bin") })
      )

      // 6. Symlink planted in pre-acquired input directory -> fails closed!
      let symlinkedFactory = try makeTempDirectory("neo-symlink-factory")
      try FileManager.default.createSymbolicLink(
        atPath: symlinkedFactory.appendingPathComponent("seal-0000").path,
        withDestinationPath: "/etc/hosts"
      )
      let outSymlink = try makeTempDirectory("neo-out-symlink")
      XCTAssertThrowsError(
        try parser.parse(
          input: fixture.descriptor(required: [], factoryOverride: symlinkedFactory),
          outputDirectory: outSymlink
        )
      ) { error in
        guard case .invalidInputDescriptor = error as? NativeSwiftOfflineFirmwareError else {
          XCTFail("Expected invalidInputDescriptor, got \(error)")
          return
        }
      }
    }

    // MARK: - Synthetic Fixture Builders

    private func makeIM4P(
      type: String,
      description: String,
      payload: Data,
      compression: (type: Int, rawSize: Int)? = nil
    ) throws -> Data {
      var elements: [Data] = [
        try ASN1DEREncoder.encodeIA5String("IM4P"),
        try ASN1DEREncoder.encodeIA5String(type),
        try ASN1DEREncoder.encodeIA5String(description),
        ASN1DEREncoder.encodeOctetString(payload),
      ]
      if let compression {
        elements.append(
          ASN1DEREncoder.encodeSequence([
            ASN1DEREncoder.encodeInteger(Int64(compression.type)),
            ASN1DEREncoder.encodeInteger(Int64(compression.rawSize)),
          ])
        )
      }
      return ASN1DEREncoder.encodeSequence(elements)
    }

    private func makeLZFSEIM4P(type: String, payload: Data) throws -> Data {
      let compressed = try IMG4PayloadExtractor.compressLZFSE(payload)
      return try makeIM4P(
        type: type,
        description: "synthetic",
        payload: compressed,
        compression: (type: 1, rawSize: payload.count)
      )
    }

    private func makeIMG4(im4p: Data) throws -> Data {
      let manifest = ASN1DEREncoder.encodeContextConstructed(
        tagNumber: 0,
        content: ASN1DEREncoder.encodeSequence([try ASN1DEREncoder.encodeIA5String("IM4M")])
      )
      return ASN1DEREncoder.encodeSequence([
        try ASN1DEREncoder.encodeIA5String("IMG4"),
        im4p,
        manifest,
      ])
    }

    private func makeSyntheticISPBlob(magic: UInt32, size: Int, fill: UInt8) -> Data {
      let aligned = (size + 63) & ~63
      var data = Data(repeating: fill, count: aligned)
      writeBigEndianUInt32(magic, to: &data, at: 0)
      writeBigEndianUInt32(1, to: &data, at: 4)
      writeBigEndianUInt32(0, to: &data, at: 8)
      writeBigEndianUInt32(0, to: &data, at: 12)
      writeBigEndianUInt32(0x0100_0000, to: &data, at: 16)
      writeBigEndianUInt32(0x0001_0000, to: &data, at: 20)
      writeBigEndianUInt32(0, to: &data, at: 24)
      writeBigEndianUInt32(0x03C0_0000, to: &data, at: 28)
      return data
    }

    private func padTo4K(_ data: Data) -> Data {
      let rem = data.count % 0x1000
      return rem == 0 ? data : data + Data(count: 0x1000 - rem)
    }

    private func makeSyntheticMultitouchXML(trackpadKey: String, includeTouchbar: Bool) -> String {
      let blobB64 = Data([0x10, 0x20, 0x30, 0x40, 0x50]).base64EncodedString()
      let initB64 = Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE]).base64EncodedString()
      let binB64 = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06]).base64EncodedString()
      var touchbarSection = ""
      if includeTouchbar {
        touchbarSection = """
            <key>C1FB0,0</key>
            <array>
              <dict>
                <key>Type</key><string>Config</string>
                <key>Config</key>
                <dict>
                  <key>SPI Config</key>
                  <dict>
                    <key>Init Payload</key><data>\(initB64)</data>
                  </dict>
                </dict>
              </dict>
              <dict>
                <key>Type</key><string>Binary</string>
                <key>Address</key><integer>4096</integer>
                <key>Payload</key><data>\(binB64)</data>
              </dict>
              <dict>
                <key>Type</key><string>Property</string>
                <key>Address</key><integer>8192</integer>
              </dict>
              <dict>
                <key>Type</key><string>RequestCalibration</string>
              </dict>
              <dict>
                <key>Type</key><string>ReadModifyWrite</string>
                <key>Address</key><integer>12288</integer>
                <key>Mask</key><integer>255</integer>
                <key>Value</key><integer>17</integer>
              </dict>
            </array>
          """
      }
      return """
        <dict>
          <key>\(trackpadKey)</key>
          <array>
            <dict>
              <key>Type</key><string>Config</string>
              <key>Config</key>
              <dict>
                <key>Flag</key><true/>
                <key>SmallInt</key><integer>7</integer>
                <key>ByteInt</key><integer>200</integer>
                <key>ShortInt</key><integer>40000</integer>
                <key>WordInt</key><integer>100000</integer>
                <key>LongStringKeyValueTestField</key><string>this_string_exceeds_24_bytes_for_0x78_path</string>
                <key>SharedData</key><data ID="1">\(blobB64)</data>
                <key>RefData</key><data IDREF="1"/>
                <key>Interface Config</key>
                <array>
                  <dict>
                    <key>HIDRecorder Descriptor</key><data>\(blobB64)</data>
                  </dict>
                  <dict>
                    <key>bInterfaceNumber</key><integer>2</integer>
                    <key>Descriptor</key><data>\(blobB64)</data>
                  </dict>
                </array>
              </dict>
            </dict>
          </array>
          \(touchbarSection)
          <key>UNKNOWN_KEY</key>
          <array/>
        </dict>
        """
    }

    private func makeSyntheticKernelcacheIM4P(asmediaPayload: Data) throws -> Data {
      var kernel = Data(repeating: 0x90, count: 256)
      kernel.append(contentsOf: "2214A_RCFG".utf8)
      kernel.append(Data(count: 0x2F - 10))
      appendLittleEndianUInt32(UInt32(asmediaPayload.count), to: &kernel)
      kernel.append(asmediaPayload)
      kernel.append(Data(repeating: 0xCC, count: 128))
      return try makeLZFSEIM4P(type: "krnl", payload: kernel)
    }

    private func makeLegacyALSIORegPlist(calibrationData: Data) throws -> Data {
      let tree: [[String: Any]] = [
        [
          "IORegistryEntryChildren": [
            [
              "IORegistryEntryChildren": [
                [
                  "IORegistryEntryChildren": [
                    [
                      "CalibrationData": calibrationData
                    ]
                  ]
                ]
              ]
            ]
          ]
        ]
      ]
      return try PropertyListSerialization.data(fromPropertyList: tree, format: .xml, options: 0)
    }

    private func makeSyntheticLSCI(coefficients: [Int32], gains: [UInt16]) -> Data {
      var data = Data(count: 156)
      data[0] = 0x05
      data[1] = 0x04
      data[4] = 156
      data[5] = 0
      for (idx, coeff) in coefficients.enumerated() {
        let bits = UInt32(bitPattern: coeff)
        let base = 28 + idx * 4
        data[base] = UInt8(bits & 0xFF)
        data[base + 1] = UInt8((bits >> 8) & 0xFF)
        data[base + 2] = UInt8((bits >> 16) & 0xFF)
        data[base + 3] = UInt8((bits >> 24) & 0xFF)
      }
      let offsets = [58, 62, 66, 60, 64, 68]
      for (offset, val) in zip(offsets, gains) {
        data[offset] = UInt8(val & 0xFF)
        data[offset + 1] = UInt8((val >> 8) & 0xFF)
      }
      return data
    }

    private func makeSyntheticMesaSeal() throws -> Data {
      ASN1DEREncoder.encodeSequence([
        try ASN1DEREncoder.encodeIA5String("IM4M"),
        ASN1DEREncoder.encodeInteger(0),
        ASN1DEREncoder.encodeOctetString(Data("synthetic-sealing-manifest".utf8)),
      ])
    }

    private func makeSyntheticMesaIMG4(
      kind: String,
      payload: Data,
      manifestText: String = "IM4M"
    ) throws -> Data {
      let im4p = ASN1DEREncoder.encodeSequence([
        try ASN1DEREncoder.encodeIA5String("IM4P"),
        try ASN1DEREncoder.encodeIA5String(kind),
        try ASN1DEREncoder.encodeIA5String("mesa"),
        ASN1DEREncoder.encodeOctetString(payload),
      ])
      let manifest = ASN1DEREncoder.encodeContextConstructed(
        tagNumber: 0,
        content: ASN1DEREncoder.encodeSequence([try ASN1DEREncoder.encodeIA5String(manifestText)])
      )
      return ASN1DEREncoder.encodeSequence([
        try ASN1DEREncoder.encodeIA5String("IMG4"),
        im4p,
        manifest,
      ])
    }

    private func makeSyntheticBWC2(fields: [(String, Data)]) throws -> Data {
      var setItems: [Data] = []
      for (name, blob) in fields {
        let reversedTag = Data(name.utf8.reversed())
        let fieldSeq = ASN1DEREncoder.encodeSequence([
          ASN1DEREncoder.encode(tag: 0x02, content: reversedTag),
          try ASN1DEREncoder.encodeIA5String("."),
          ASN1DEREncoder.encodeOctetString(blob),
        ])
        setItems.append(fieldSeq)
      }
      let keyed = ASN1DEREncoder.encode(
        tagBytes: Data([0xFF, 0x85, 0x9A, 0xC1, 0x82, 0x59]),
        content: ASN1DEREncoder.encodeSet(setItems)
      )
      let payload = ASN1DEREncoder.encodeSequence([
        ASN1DEREncoder.encode(tag: 0x02, content: Data("2CWB".utf8)),
        ASN1DEREncoder.encode(tag: 0x02, content: Data([0x03, 0x00, 0x03, 0x00])),
        keyed,
      ])
      let im4p = try makeIM4P(type: "BWC2", description: "1.0", payload: payload)
      return try makeIMG4(im4p: im4p)
    }

    private func makeSyntheticOCA2() -> Data {
      let entries: [(UInt16, Data)] = [
        (0x1001, Data(repeating: 0x61, count: 20)),
        (0x2001, Data(repeating: 0x62, count: 30)),
      ]
      let end = 16 + 20 * entries.count
      var records = Data()
      var bodies = Data()
      var offset = end
      for (kind, body) in entries {
        let length = 8 + body.count
        var chunk = Data()
        appendBigEndianUInt16(kind, to: &chunk)
        appendBigEndianUInt16(12, to: &chunk)
        appendBigEndianUInt32(UInt32(length), to: &chunk)
        chunk.append(body)
        let sum = chunk.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        appendBigEndianUInt16(kind, to: &records)
        appendBigEndianUInt16(12, to: &records)
        appendBigEndianUInt32(UInt32(offset), to: &records)
        appendBigEndianUInt32(UInt32(length), to: &records)
        appendBigEndianUInt32(sum, to: &records)
        records.append(Data(count: 4))
        bodies.append(chunk)
        offset += length
      }
      var out = Data("BLOB".utf8)
      appendBigEndianUInt32(UInt32(end), to: &out)
      appendBigEndianUInt16(12, to: &out)
      appendBigEndianUInt16(UInt16(entries.count), to: &out)
      out.append(Data(count: 4))
      out.append(records)
      out.append(bodies)
      return out
    }

    private func makeSyntheticPTX() -> Data {
      let sections: [(UInt32, Data)] = [
        (0x101, Data(repeating: 0x70, count: 14)),
        (0x201, Data(repeating: 0x71, count: 44)),
        (0x301, Data(repeating: 0x72, count: 44)),
        (0x401, Data()),
      ]
      var records = Data()
      var bodies = Data()
      var offset: UInt32 = 96
      for (kind, body) in sections {
        let sum = body.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        appendLittleEndianUInt32(kind, to: &records)
        appendLittleEndianUInt32(offset, to: &records)
        appendLittleEndianUInt32(UInt32(body.count), to: &records)
        appendLittleEndianUInt32(sum, to: &records)
        appendLittleEndianUInt32(0, to: &records)
        bodies.append(body)
        offset += UInt32(body.count)
      }
      var out = Data("BLOB".utf8)
      appendLittleEndianUInt32(96, to: &out)
      appendLittleEndianUInt16(1, to: &out)
      appendLittleEndianUInt16(4, to: &out)
      appendLittleEndianUInt32(0, to: &out)
      out.append(records)
      out.append(bodies)
      return out
    }

    private func makeSyntheticIzubaConfig() -> String {
      let keys = ["Sta5gBw", "DisRoaming"] + (0..<62).map { "Key\($0)" }
      var lines = ["# Synthetic IZUBA config", ""]
      for (idx, key) in keys.enumerated() {
        lines.append("\(key) \(idx % 3)")
      }
      return lines.joined(separator: "\n") + "\n"
    }

    /// Generates rich synthetic 5-table inputs exercising bonded channels, CDD, 1SS pad,
    /// pass1/pass2/bit31 bitmap, DSA base-8 + 6g overwrite, and all window classes.
    private func makeSyntheticPolicyTables() -> [String: Data] {
      let countries = ["XZ", "US", "CA", "GB", "KR", "AU", "JP", "IN"]

      // Power table
      var powerParts = [
        SwiftMT7932PolicyCompiler.pinnedVersion[SwiftMT7932PolicyCompiler.powerName]!,
        "<Ver:03>",
      ]
      for (cIdx, country) in countries.enumerated() {
        var block = ["[\(country)]"]
        for name in SwiftMT7932PolicyCompiler.groups {
          let cols = SwiftMT7932PolicyCompiler.powerColumns[name]!
          block.append("<\(name), \(cols.joined(separator: ", "))>")
          let baseVal = 20 + cIdx
          let plainVals = (0..<cols.count).map { idx -> String in
            // Trigger 1SS pad on vht20..vht160 (col 0 >= col 10 + 10)
            if idx == 0 { return String(baseVal + 14) }
            return String(baseVal)
          }
          block.append("ch001,\(plainVals.joined(separator: ","))")
          block.append("ch014,\(plainVals.joined(separator: ","))")
          block.append("ch036,\(plainVals.joined(separator: ","))")
          block.append("ch038,\(plainVals.joined(separator: ","))")
          block.append("ch040,\(plainVals.joined(separator: ","))")
          block.append("ch042,\(plainVals.joined(separator: ","))")
          block.append("ch050,\(plainVals.joined(separator: ","))")
          if name == "ofdm" {
            // Exercise bonded + cdd paths and Y (0x7f) sentinel on ch042-038
            block.append(
              "ch038-cdd,\(Array(repeating: "18", count: cols.count).joined(separator: ","))")
            block.append(
              "ch042-038,\(Array(repeating: "17", count: cols.count).joined(separator: ","))")
            block.append(
              "ch042-038-cdd,\(Array(repeating: "16", count: cols.count).joined(separator: ","))")
            block.append(
              "ch050-038,\(Array(repeating: "15", count: cols.count).joined(separator: ","))")
            block.append(
              "ch050-038-cdd,\(Array(repeating: "14", count: cols.count).joined(separator: ","))")
            block.append(
              "ch050-042,\(Array(repeating: "Y", count: cols.count).joined(separator: ","))")
          } else if name == "vht20" || name == "ru242" {
            block.append(
              "ch042-038,\(Array(repeating: "19", count: cols.count).joined(separator: ","))")
          }
          block.append("</\(name)>")
        }
        powerParts.append(block.joined(separator: "\r\n"))
      }
      let powerText = powerParts.joined(separator: "\r\n") + "\r\n"

      // SAR table
      var sarParts = [
        SwiftMT7932PolicyCompiler.pinnedVersion[SwiftMT7932PolicyCompiler.sarName]!,
        "<Ver:01>",
      ]
      let sarCols = SwiftMT7932PolicyCompiler.sarColumns
      for (cIdx, country) in countries.enumerated() {
        var block = ["[\(country)]", "<tab, \(sarCols.joined(separator: ", "))>"]
        for sub in 1...20 {
          block.append("subband\(sub),\(cIdx + 1),\(cIdx + 2),\(cIdx + 3),\(cIdx + 4)")
        }
        block.append("</tab>")
        sarParts.append(block.joined(separator: "\r\n"))
      }
      let sarText = sarParts.joined(separator: "\r\n") + "\r\n"

      // Common-path backoff table
      var commonParts = [
        SwiftMT7932PolicyCompiler.pinnedVersion[SwiftMT7932PolicyCompiler.commonName]!
      ]
      for (cIdx, country) in countries.enumerated() {
        commonParts.append(
          "[\(country)]\r\n<common_path_backoff, backoff>\r\nch001,\(cIdx)\r\nch013,-2\r\n</common_path_backoff>"
        )
      }
      let commonText = commonParts.joined(separator: "\r\n") + "\r\n"

      // DB table (2gCC + 6gCC): AU has 1 in 2gCC overwritten by 3/1/2 (=2) in 6gCC!
      func makeDBBlock(name: String, count: Int, rows: [(String, String)]) -> String {
        let header = "<\(name),\((0..<count).map { "c\($0)" }.joined(separator: ","))>"
        var lines = [header]
        for (label, field75) in rows {
          var cells = Array(repeating: "1", count: count)
          cells[75] = field75
          lines.append("\(label),\(cells.joined(separator: ",")),")
        }
        lines.append("</end>")
        return lines.joined(separator: "\r\n")
      }
      let twoGRows: [(String, String)] = [
        ("XZ", "0"), ("US", "1"), ("CA", "1"), ("GB", "1"),
        ("KR", "1"), ("AU", "1"), ("JP", "1"), ("IN", "1"),
      ]
      let sixGRows: [(String, String)] = [("AU", "3/1/2")]
      let dbText =
        [
          SwiftMT7932PolicyCompiler.pinnedVersion[SwiftMT7932PolicyCompiler.dbName]!,
          makeDBBlock(name: "2gCC", count: 76, rows: twoGRows),
          makeDBBlock(name: "6gCC", count: 116, rows: sixGRows),
        ].joined(separator: "\r\n") + "\r\n"

      // SDB table
      var sdbLines = [
        SwiftMT7932PolicyCompiler.pinnedVersion[SwiftMT7932PolicyCompiler.sdbName]!,
        "<sdb, \(SwiftMT7932PolicyCompiler.sdbColumns.joined(separator: ", "))>",
      ]
      for sub in 1...17 {
        let row = (0..<12).map { $0 == 0 ? "x" : String((sub + $0) % 10) }.joined(separator: ",")
        sdbLines.append("subband\(sub),\(row)")
      }
      sdbLines.append("</sdb>")
      let sdbText = sdbLines.joined(separator: "\r\n") + "\r\n"

      return [
        SwiftMT7932PolicyCompiler.powerName: Data(powerText.utf8),
        SwiftMT7932PolicyCompiler.sarName: Data(sarText.utf8),
        SwiftMT7932PolicyCompiler.commonName: Data(commonText.utf8),
        SwiftMT7932PolicyCompiler.dbName: Data(dbText.utf8),
        SwiftMT7932PolicyCompiler.sdbName: Data(sdbText.utf8),
      ]
    }

    private func populateSyntheticNeoRadioRoot(at root: URL) throws -> Data {
      let izuba = root.appendingPathComponent(
        SwiftMT7932FirmwareParser.izubaSubpath, isDirectory: true)
      let bt = root.appendingPathComponent(
        SwiftMT7932FirmwareParser.bluetoothSubpath, isDirectory: true)
      let factory = root.appendingPathComponent(
        SwiftMT7932FirmwareParser.factoryDataSubpath, isDirectory: true)
      for dir in [izuba, bt, factory] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      }

      try Data("wifi-patch".utf8).write(
        to: izuba.appendingPathComponent(SwiftMT7932FirmwareParser.wifiPatch))
      try Data("wifi-ram".utf8).write(
        to: izuba.appendingPathComponent(SwiftMT7932FirmwareParser.wifiRAM))
      try (Data("BLOB".utf8) + Data(repeating: 0x11, count: 408)).write(
        to: izuba.appendingPathComponent("IZUBA_PPR_MT7932.bin"))
      try Data(makeSyntheticIzubaConfig().utf8).write(
        to: izuba.appendingPathComponent("IZUBA_wifi.cfg"))
      for (name, data) in makeSyntheticPolicyTables() {
        try data.write(to: izuba.appendingPathComponent(name))
      }

      let btBlob =
        Data(repeating: 0x01, count: 64) + Data(count: 16) + SwiftMT7932FirmwareParser.btTrailer
        + Data(count: 8)
      for name in SwiftMT7932FirmwareParser.btFirmware {
        try btBlob.write(to: bt.appendingPathComponent(name))
      }
      try makeSyntheticPTX().write(to: bt.appendingPathComponent(SwiftMT7932FirmwareParser.btPTX))

      let bwc2 = try makeSyntheticBWC2(fields: [
        ("OCA2", makeSyntheticOCA2()),
        ("WCAL", Data("BLOB".utf8) + Data(repeating: 0x22, count: 32)),
        ("BCAL", Data(repeating: 0x33, count: 64)),
      ])
      try bwc2.write(to: factory.appendingPathComponent("BWC2-0000"))

      return try PropertyListSerialization.data(
        fromPropertyList: [["mac-address-bluetooth0": Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66])]],
        format: .xml,
        options: 0
      )
    }

    private struct SyntheticNeoFixture {
      let recFw: URL
      let fudDir: URL
      let camRoot: URL
      let factoryDir: URL
      let radioRoot: URL
      let iscFile: URL
      let alsPlist: Data
      let chosenPlist: Data
      let armIOPlist: Data

      func descriptor(
        required: Set<SwiftNeoRequiredPeripheral>,
        radioRootOverride: URL? = nil,
        iscOverride: URL? = nil,
        armIOOverride: Data? = nil,
        factoryOverride: URL? = nil
      ) -> SwiftOfflineFirmwareInputDescriptor {
        SwiftOfflineFirmwareInputDescriptor(
          deviceClass: "j700ap",
          requiredNeoPeripherals: required,
          recoveryFirmwareDirectory: recFw,
          fudFirmwareDirectory: fudDir,
          recoveryCameraRoot: camRoot,
          alsIORegPlist: alsPlist,
          factoryDataDirectory: factoryOverride ?? factoryDir,
          neoRadioRoot: radioRootOverride ?? radioRoot,
          neoChosenIORegPlist: chosenPlist,
          neoArmIOIORegPlist: armIOOverride ?? armIOPlist,
          neoISCContainerPath: iscOverride ?? iscFile,
          policyPinConfiguration: .unpinnedSynthetic
        )
      }
    }

    private func makeFullSyntheticNeoFixture() throws -> SyntheticNeoFixture {
      let root = try makeTempDirectory("neo-full-fixture")
      let recFw = root.appendingPathComponent("rec-fw", isDirectory: true)
      let recWiFi = recFw.appendingPathComponent("wifi/C-4388__s-C2", isDirectory: true)
      let recBT = recFw.appendingPathComponent("bluetooth", isDirectory: true)
      let fudDir = root.appendingPathComponent("fud", isDirectory: true)
      let j700Fud = fudDir.appendingPathComponent("j700", isDirectory: true)
      let camRoot = root.appendingPathComponent("cam", isDirectory: true)
      let camSbin = camRoot.appendingPathComponent("usr/sbin", isDirectory: true)
      let camLibexec = camRoot.appendingPathComponent("usr/libexec", isDirectory: true)
      let radioRoot = root.appendingPathComponent("radio-root", isDirectory: true)
      let factoryDir = radioRoot.appendingPathComponent(
        SwiftMT7932FirmwareParser.factoryDataSubpath, isDirectory: true)

      for dir in [recWiFi, recBT, j700Fud, camSbin, camLibexec] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      }

      try Data("boardrev=0x1\n".utf8).write(
        to: recWiFi.appendingPathComponent("P-aruba_M-WLMT_V-u__m-4.9.txt"))
      try Data("bt-placeholder".utf8).write(
        to: recBT.appendingPathComponent("BCM4387C2_003.001_PCIE_J314S_USI.bin"))

      // Neo C1FE0,0 trackpad
      let mtIM4P = try makeLZFSEIM4P(
        type: "mtfw",
        payload: Data(
          makeSyntheticMultitouchXML(trackpadKey: "C1FE0,0", includeTouchbar: false).utf8)
      )
      try mtIM4P.write(to: j700Fud.appendingPathComponent("Multitouch.im4p"))

      // Neo required ISP sensors: 1921, 1922, 1925 across h13 + h16
      let h13 =
        padTo4K(makeSyntheticISPBlob(magic: 0x1921_0106, size: 0xAD40, fill: 0x11))
        + padTo4K(makeSyntheticISPBlob(magic: 0x1922_0201, size: 0xAD40, fill: 0x22))
      try h13.write(to: camSbin.appendingPathComponent("appleh13camerad"))
      try padTo4K(makeSyntheticISPBlob(magic: 0x1925_0306, size: 0xCBC0, fill: 0x33))
        .write(to: camLibexec.appendingPathComponent("appleh16camerad"))

      // Radio root + BWC2 + Mesa seal/trust + decoy MSRk
      let chosenPlist = try populateSyntheticNeoRadioRoot(at: radioRoot)
      let seal = try makeSyntheticMesaSeal()
      let trust = Data("neo-synthetic-trust".utf8)
      try seal.write(to: factoryDir.appendingPathComponent("seal-0000"))
      try trust.write(
        to: factoryDir.appendingPathComponent("trustobject-\(sha256Hex(trust).uppercased())"))
      try trust.write(to: factoryDir.appendingPathComponent("trustobject-current"))
      try makeSyntheticMesaIMG4(kind: "MSRk", payload: Data("FORBIDDEN_MSRK".utf8))
        .write(to: factoryDir.appendingPathComponent("MSRk-0000"))

      let iscFile = root.appendingPathComponent("isc.bin")
      let fsc2 = try makeSyntheticMesaIMG4(
        kind: "FSC2", payload: Data("CALB".utf8) + Data(repeating: 0x5A, count: 256))
      try (Data(count: 4096) + fsc2).write(to: iscFile)

      let lsci = makeSyntheticLSCI(
        coefficients: [32768, 65536, 16384, -8192, 131072],
        gains: [2040, 4080, 32640, 1785, 3825, 32793]
      )
      let alsPlist = try PropertyListSerialization.data(
        fromPropertyList: [["IORegistryEntryName": "exbright", "LSCI": lsci]],
        format: .xml,
        options: 0
      )
      let armIOPlist = try PropertyListSerialization.data(
        fromPropertyList: [
          [
            "IORegistryEntryName": "arm-io@10000000",
            "IORegistryEntryChildren": [
              ["IORegistryEntryName": "spi0@1000"],
              ["IORegistryEntryName": "spi2@2000"],
            ],
          ]
        ],
        format: .xml,
        options: 0
      )

      return SyntheticNeoFixture(
        recFw: recFw,
        fudDir: fudDir,
        camRoot: camRoot,
        factoryDir: factoryDir,
        radioRoot: radioRoot,
        iscFile: iscFile,
        alsPlist: alsPlist,
        chosenPlist: chosenPlist,
        armIOPlist: armIOPlist
      )
    }
  }
#endif
