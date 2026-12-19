#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  /// Head-to-head differential parity and security test suite comparing
  /// Adapter A (`PythonOfflineFirmwareParserAdapter` invoking the real offline
  /// Python worker against the locked `.28` `asahi_firmware` archive +
  /// `Engine/overlay/src`) and Adapter B (`SwiftOfflineFirmwareParserAdapter`
  /// running Phase 6's pure-Swift parsers) on the EXACT SAME
  /// `AcquiredFirmwareBundle` produced by `PrivilegedFirmwareAcquisition`.
  ///
  /// Strictly synthetic fixtures only — zero real Apple firmware, regulatory
  /// tables, or per-device factory-cache data are stored or read.
  final class FirmwareAdapterABParityTests: XCTestCase {
    private static let engine28ArchiveSHA256 =
      "0cf1aa87760f90a545298b7cef737c9b497f2cad421d79ac59f557a81f2eb146"

    private var tempRoot: URL!

    override func setUpWithError() throws {
      try super.setUpWithError()
      let base = FileManager.default.temporaryDirectory.appendingPathComponent(
        "omarchy-fw-ab-parity-\(UUID().uuidString.lowercased())",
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

    private func sha256FileHex(atPath path: String) throws -> String {
      let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
      defer { try? handle.close() }
      var hasher = SHA256()
      while true {
        let chunk = handle.readData(ofLength: 1 << 20)
        if chunk.isEmpty { break }
        hasher.update(data: chunk)
      }
      return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func findPython3URL() -> URL {
      for candidate in ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
      where FileManager.default.isExecutableFile(atPath: candidate) {
        return URL(fileURLWithPath: candidate)
      }
      return URL(fileURLWithPath: "/usr/bin/python3")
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
        if ProcessInfo.processInfo.environment["OMARCHY_REQUIRE_ENGINE_28"] == "1" {
          XCTFail("Locked .28 engine archive required at \(archivePath)")
        }
        throw XCTSkip("Locked .28 engine archive absent at \(archivePath)")
      }
      let actualSHA = try sha256FileHex(atPath: archivePath)
      XCTAssertEqual(actualSHA, Self.engine28ArchiveSHA256)
      guard actualSHA == Self.engine28ArchiveSHA256 else {
        throw NSError(domain: "Engine28Integrity", code: 1)
      }

      let extractDir = try makePrivateDir("engine28-\(UUID().uuidString.prefix(8))")
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
      process.arguments = [
        "-xzf", archivePath,
        "-C", extractDir.path,
        "--exclude", "./Frameworks",
        "--exclude", "./bin",
        "--exclude", "./boot",
      ]
      let stderrPipe = Pipe()
      process.standardError = stderrPipe
      try process.run()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        let err = String(
          decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(),
          as: UTF8.self
        )
        XCTFail("Failed to extract .28 engine python modules: \(err)")
        throw NSError(domain: "Engine28Extract", code: Int(process.terminationStatus))
      }
      return extractDir
    }

    private func makeAdapterA(engine28Dir: URL) -> PythonOfflineFirmwareParserAdapter {
      let overlaySrc = repoRootURL().appendingPathComponent("Engine/overlay/src", isDirectory: true)
      return PythonOfflineFirmwareParserAdapter(
        pythonExecutableURL: findPython3URL(),
        workerModuleSearchPaths: [overlaySrc, engine28Dir],
        timeout: 30
      )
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

    private func makeIM4P(name: String, payload: Data, desc: String = "synthetic") -> Data {
      der(
        0x30,
        der(0x16, Data("IM4P".utf8))
          + der(0x16, Data(name.utf8))
          + der(0x16, Data(desc.utf8))
          + der(0x04, payload)
      )
    }

    private func makeSyntheticKernelcache(asmediaPayload: Data? = nil) -> Data {
      let payload = asmediaPayload ?? Data(repeating: 0xAB, count: 0x18000)
      var raw = Data("KERNEL_PREFIX".utf8)
      raw.append(Data("2214A_RCFG".utf8))
      raw.append(Data(repeating: 0, count: 0x2F - 10))
      var sizeLE = UInt32(payload.count).littleEndian
      withUnsafeBytes(of: &sizeLE) { raw.append(contentsOf: $0) }
      raw.append(payload)
      return makeIM4P(name: "krnl", payload: raw)
    }

    private func makeTrackpadMTFWIM4P(deviceKey: String) -> Data {
      let xml =
        "<dict><key>\(deviceKey)</key><array>"
        + "<dict><key>Type</key><string>Config</string>"
        + "<key>Config</key><dict><key>Interface Config</key><array>"
        + "<dict><key>bInterfaceNumber</key><integer>0</integer></dict>"
        + "</array></dict></dict></array></dict>"
      return makeIM4P(name: "mtfw", payload: Data(xml.utf8))
    }

    private func makeLSCIBlob() -> Data {
      var bytes = [UInt8](repeating: 0, count: 156)
      bytes[0] = 0x05
      bytes[1] = 0x04
      bytes[4] = 156
      bytes[5] = 0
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

    private func assertZeroLeftoverScratchDirectories(in directory: URL) throws {
      let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      let scratch = names.filter { $0.hasPrefix(".omarchy-fw-parse-") }
      XCTAssertEqual(scratch, [], "leftover scratch directories found: \(scratch)")
    }

    // MARK: - 1. M1 Pro: Adapter A (.28 Python) vs Adapter B (Pure Swift) Exact Parity

    func testAdapterAVsAdapterBExactParityOnM1ProWithHardlinksAndHmCA() throws {
      let engine28Dir = try requireEngine28PythonDir()
      let stagingParent = try makePrivateDir("ab-m1-acq")
      let outA = try makePrivateDir("ab-m1-out-a")
      let outB = try makePrivateDir("ab-m1-out-b")

      let reader = ParityMockLiveFirmwareReader()
      let sharedWiFi = Data("IDENTICAL_WIFI_BLOB_VERIFYING_TAR_HARDLINK_AND_CPIO_NLINK".utf8)
      reader.recoveryInputs = LiveRecoveryInputTree(
        wifiFiles: [
          LiveCapturedFileSource(relativePath: "C-4387__s-C2/j314s.trx", data: sharedWiFi),
          LiveCapturedFileSource(relativePath: "C-4387__s-C2/j314s.clmb", data: sharedWiFi),
          LiveCapturedFileSource(
            relativePath: "C-4387__s-C2/P-j314s_M-SPPR.txt",
            data: Data("  ccode=US\r\nboardrev=0x1100\r\n".utf8)
          ),
        ],
        bluetoothFiles: [
          LiveCapturedFileSource(
            relativePath: "bcm4387c2_PCIE_j314s_USI.bin",
            data: Data("bt-bin-m1pro".utf8)
          ),
          LiveCapturedFileSource(
            relativePath: "bcm4387c2_PCIE_j314s_USI.ptb",
            data: Data("bt-ptb-m1pro".utf8)
          ),
        ],
        cameraDaemons: [
          LiveCapturedFileSource(
            relativePath: "usr/sbin/appleh13camerad",
            data: makeISPBlob(magic: 0x1921_0106, size: 0xAD40, fill: 0x41)
          )
        ]
      )
      reader.ipswInputs = LiveIPSWInputTree(
        fudFirmwareFiles: [
          LiveCapturedFileSource(
            relativePath: "j314s/Multitouch.im4p",
            data: makeTrackpadMTFWIM4P(deviceKey: "C1FD0,0")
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
                ["IORegistryEntryChildren": [["CalibrationData": Data("ALS_CAL_M1PRO".utf8)]]]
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

      let adapterA = makeAdapterA(engine28Dir: engine28Dir)
      let adapterB = SwiftOfflineFirmwareParserAdapter()

      let resultA = try adapterA.parse(bundle: bundle, outputDirectory: outA)
      let resultB = try adapterB.parse(bundle: bundle, outputDirectory: outB)

      let parity = try FirmwareOutputParityReport.compare(
        baselineOutputDirectory: outA,
        baselineLabel: "adapter-a-python28",
        candidateOutputDirectory: outB,
        candidateLabel: "adapter-b-swift"
      )
      XCTAssertTrue(parity.isExactMatch, "Adapter A vs B parity diffs: \(parity.differences)")
      XCTAssertEqual(resultA.manifestTxt.sha256, resultB.manifestTxt.sha256)
      XCTAssertEqual(resultA.firmwareCPIO.sha256, resultB.firmwareCPIO.sha256)
      XCTAssertEqual(resultA.optionalASMediaBinary?.sha256, resultB.optionalASMediaBinary?.sha256)
      XCTAssertEqual(resultA.warnings, resultB.warnings)
      XCTAssertEqual(
        resultB.paritySnapshot.tarEntries.values.filter { $0.kind == .hardlink }.count,
        1
      )
      XCTAssertEqual(
        resultB.paritySnapshot.cpioEntries.values.filter { $0.nlink == 2 }.count,
        2
      )
      // Strictly zero MSRk-* ever read or emitted.
      XCTAssertFalse(reader.openedFactoryNames.contains("MSRk-0000"))
      XCTAssertFalse(
        resultB.paritySnapshot.manifestEntries.keys.contains { $0.lowercased().contains("msrk") }
      )
      try assertZeroLeftoverScratchDirectories(in: tempRoot)
    }

    // MARK: - 2. M4 J715: Decoupled H16 IMX958 + Installed-System Wi-Fi Fallback + Recovery ASMedia

    func testAdapterAVsAdapterBExactParityOnM4J715DecoupledH16AndInstalledSystemWiFiFallback()
      throws
    {
      let engine28Dir = try requireEngine28PythonDir()
      let stagingParent = try makePrivateDir("ab-j715-acq")
      let outA = try makePrivateDir("ab-j715-out-a")
      let outB = try makePrivateDir("ab-j715-out-b")

      let reader = ParityMockLiveFirmwareReader()
      // Recovery lacks C-4388__s-C2 j715 Wi-Fi; sealed read-only installed macOS carries it.
      reader.recoveryInputs = LiveRecoveryInputTree(
        wifiFiles: [
          LiveCapturedFileSource(
            relativePath: "C-4387__s-C2/j314s.trx",
            data: Data("recovery-other-board".utf8)
          )
        ],
        bluetoothFiles: [
          LiveCapturedFileSource(
            relativePath: "bcm4388c2_PCIE_j715_USI.bin",
            data: Data("j715-bt-bin".utf8)
          ),
          LiveCapturedFileSource(
            relativePath: "bcm4388c2_PCIE_j715_USI.ptb",
            data: Data("j715-bt-ptb".utf8)
          ),
        ],
        cameraDaemons: [
          LiveCapturedFileSource(
            relativePath: "usr/libexec/appleh16camerad",
            data: makeISPBlob(magic: 0x2224_0106, size: 0x6FF4, fill: 0x61)
              + makeISPBlob(magic: 0x2226_0201, size: 0x6FF4, fill: 0x62)
              + makeISPBlob(magic: 0x1921_0106, size: 0xAD40, fill: 0x63)
          )
        ],
        multitouchFiles: [
          LiveCapturedFileSource(
            relativePath: "tpmtfw-j715.bin",
            data: Data("raw-recovery-mt-j715".utf8)
          )
        ],
        alsFiles: [
          LiveCapturedFileSource(
            relativePath: "aop-als-cal.bin",
            data: Data("RECOVERY_ALS_J715".utf8)
          )
        ],
        asmediaFiles: [
          LiveCapturedFileSource(
            relativePath: "asm2214a-apple.bin",
            data: Data(repeating: 0xCD, count: 0x18000)
          )
        ]
      )
      reader.installedSystemWiFi = LiveInstalledSystemWiFiTree(
        sourceVolumeReadOnly: true,
        files: [
          LiveCapturedFileSource(
            relativePath: "C-4388__s-C2/j715.trx",
            data: Data("j715-wifi-bin-from-macos".utf8)
          ),
          LiveCapturedFileSource(
            relativePath: "C-4388__s-C2/j715.clmb",
            data: Data("j715-wifi-clm-from-macos".utf8)
          ),
          LiveCapturedFileSource(
            relativePath: "C-4388__s-C2/P-j715_M-SPPR.txt",
            data: Data("macaddr=00:11:22:33:44:55\r\nccode=AU\r\n".utf8)
          ),
        ]
      )
      reader.ioregSnapshots[.wlan] = try makePlist([
        [
          "IORegistryEntryName": "wlan",
          "compatible": Data("wlan-pcie,bcm4388\0".utf8),
          "vendor-id": Data([0xE4, 0x14, 0x00, 0x00]),
          "module-instance": Data("j715\0".utf8),
        ]
      ])

      let host = FirmwareHostMetadata(
        deviceClass: "j715ap",
        deviceIdentifier: "apple,j715",
        chipID: "0x6041",
        macOSVersion: "26.6.2",
        sfrVersion: "26.6.83.0.0,0",
        requiredPeripherals: [.wifi, .bluetooth, .camera, .multitouch, .asmedia, .als]
      )
      let bundle = try PrivilegedFirmwareAcquisition().acquire(
        request: FirmwareAcquisitionRequest.standard(for: host),
        reader: reader,
        stagingParentDirectory: stagingParent
      )

      let adapterA = makeAdapterA(engine28Dir: engine28Dir)
      let adapterB = SwiftOfflineFirmwareParserAdapter()

      let resultA = try adapterA.parse(bundle: bundle, outputDirectory: outA)
      let resultB = try adapterB.parse(bundle: bundle, outputDirectory: outB)

      let parity = try FirmwareOutputParityReport.compare(
        baselineOutputDirectory: outA,
        baselineLabel: "adapter-a-python28",
        candidateOutputDirectory: outB,
        candidateLabel: "adapter-b-swift"
      )
      XCTAssertTrue(parity.isExactMatch, "J715 Adapter A vs B diffs: \(parity.differences)")
      XCTAssertEqual(resultA.manifestTxt.sha256, resultB.manifestTxt.sha256)
      XCTAssertEqual(resultA.firmwareCPIO.sha256, resultB.firmwareCPIO.sha256)
      XCTAssertNotNil(resultB.paritySnapshot.manifestEntries["apple/isp_2224_01XX.dat"])
      XCTAssertNotNil(resultB.paritySnapshot.manifestEntries["apple/isp_2226_02XX.dat"])
      XCTAssertNotNil(
        resultB.paritySnapshot.manifestEntries["brcm/brcmfmac4388c2-pcie.apple,j715.bin"]
      )
      XCTAssertNotNil(resultB.optionalASMediaBinary)
      try assertZeroLeftoverScratchDirectories(in: tempRoot)
    }

    // MARK: - 3. MacBook Neo (J700): 3 ISP + C1FE + LSCI + Carved & Resealed Mesa FSC2 + Zero MSRk

    func testAdapterAVsAdapterBExactParityOnMacBookNeoWithCarvedMesaFSC2Reseal() throws {
      let engine28Dir = try requireEngine28PythonDir()
      let stagingParent = try makePrivateDir("ab-neo-acq")
      let outA = try makePrivateDir("ab-neo-out-a")
      let outB = try makePrivateDir("ab-neo-out-b")

      let fsc2 = makeSyntheticFSC2IMG4()
      let seal = makeSyntheticSeal()
      let trust = Data("TRUST_OBJECT_PAYLOAD_SYNTHETIC_NEO".utf8)
      let trustSHA = sha256Hex(trust)

      let reader = ParityMockLiveFirmwareReader()
      reader.iscPartitionBytes =
        Data(repeating: 0x00, count: 128) + fsc2 + Data(repeating: 0xFF, count: 128)
      reader.factoryEntries = [
        LiveFactoryEntryDescriptor(name: "seal-0001", sizeBytes: UInt64(seal.count)),
        LiveFactoryEntryDescriptor(
          name: "trustobject-\(trustSHA)",
          sizeBytes: UInt64(trust.count)
        ),
        LiveFactoryEntryDescriptor(name: "trustobject-current", sizeBytes: UInt64(trust.count)),
        LiveFactoryEntryDescriptor(name: "MSRk-0000", sizeBytes: 16),
      ]
      reader.factoryBlobs = [
        "seal-0001": seal,
        "trustobject-\(trustSHA)": trust,
        "trustobject-current": trust,
        "MSRk-0000": Data("TOPSECRET_MSRK!!".utf8),
      ]
      reader.recoveryInputs = LiveRecoveryInputTree(
        cameraDaemons: [
          LiveCapturedFileSource(
            relativePath: "usr/libexec/appleh16camerad",
            data: makeISPBlob(magic: 0x1921_0106, size: 0xAD40, fill: 0x21)
              + makeISPBlob(magic: 0x1922_0201, size: 0xAD40, fill: 0x22)
              + makeISPBlob(magic: 0x1925_0306, size: 0xCBC0, fill: 0x25)
          )
        ]
      )
      reader.ipswInputs = LiveIPSWInputTree(
        fudFirmwareFiles: [
          LiveCapturedFileSource(
            relativePath: "j700/Multitouch.im4p",
            data: makeTrackpadMTFWIM4P(deviceKey: "C1FE0,0")
          )
        ]
      )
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
        requiredPeripherals: [.touchID],
        optionalPeripherals: [.radio]
      )
      let bundle = try PrivilegedFirmwareAcquisition().acquire(
        request: FirmwareAcquisitionRequest.standard(for: host),
        reader: reader,
        stagingParentDirectory: stagingParent
      )

      let adapterA = makeAdapterA(engine28Dir: engine28Dir)
      let adapterB = SwiftOfflineFirmwareParserAdapter()

      let resultA = try adapterA.parse(bundle: bundle, outputDirectory: outA)
      let resultB = try adapterB.parse(bundle: bundle, outputDirectory: outB)

      let parity = try FirmwareOutputParityReport.compare(
        baselineOutputDirectory: outA,
        baselineLabel: "adapter-a-python28",
        candidateOutputDirectory: outB,
        candidateLabel: "adapter-b-swift"
      )
      XCTAssertTrue(parity.isExactMatch, "Neo Adapter A vs B diffs: \(parity.differences)")
      XCTAssertEqual(resultA.manifestTxt.sha256, resultB.manifestTxt.sha256)
      XCTAssertEqual(resultA.firmwareCPIO.sha256, resultB.firmwareCPIO.sha256)
      XCTAssertNotNil(resultB.paritySnapshot.manifestEntries["apple/mesacal-j700.bin"])
      XCTAssertNotNil(resultB.paritySnapshot.manifestEntries["apple/tpmtfw-j700.bin"])
      XCTAssertNotNil(resultB.paritySnapshot.manifestEntries["apple/j700-aop-als-cal.bin"])
      XCTAssertEqual(
        Set(resultA.warnings.map(\.code)),
        Set(["neo_radio_optional_unavailable"])
      )
      XCTAssertEqual(
        Set(resultB.warnings.map(\.code)),
        Set(["neo_radio_optional_unavailable"])
      )
      XCTAssertFalse(reader.openedFactoryNames.contains("MSRk-0000"))
      XCTAssertFalse(
        resultB.paritySnapshot.manifestEntries.keys.contains { $0.lowercased().contains("msrk") }
      )
      try assertZeroLeftoverScratchDirectories(in: tempRoot)
    }

    // MARK: - 4. Adapter B Security & Fail-Closed Contract Tests

    func testAdapterBEnforcesSecurityBoundariesFailClosedAndCleansScratch() throws {
      let stagingParent = try makePrivateDir("ab-sec-acq")
      let reader = ParityMockLiveFirmwareReader()
      reader.recoveryInputs = LiveRecoveryInputTree(
        cameraDaemons: [
          LiveCapturedFileSource(
            relativePath: "usr/libexec/appleh16camerad",
            data: makeISPBlob(magic: 0x1921_0106, size: 0xAD40, fill: 0x21)
              + makeISPBlob(magic: 0x1922_0201, size: 0xAD40, fill: 0x22)
              + makeISPBlob(magic: 0x1925_0306, size: 0xCBC0, fill: 0x25)
          )
        ]
      )
      reader.ipswInputs = LiveIPSWInputTree(
        fudFirmwareFiles: [
          LiveCapturedFileSource(
            relativePath: "j700/Multitouch.im4p",
            data: makeTrackpadMTFWIM4P(deviceKey: "C1FE0,0")
          )
        ]
      )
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
        requiredPeripherals: [.radio, .touchID]
      )
      let bundle = try PrivilegedFirmwareAcquisition().acquire(
        request: FirmwareAcquisitionRequest.standard(for: host),
        reader: reader,
        stagingParentDirectory: stagingParent
      )

      let adapterB = SwiftOfflineFirmwareParserAdapter()

      // 1. Overlapping bundle and outputDirectory fails closed.
      XCTAssertThrowsError(
        try adapterB.parse(bundle: bundle, outputDirectory: bundle.bundleDirectoryURL)
      ) { error in
        guard case .overlappingPaths = error as? OfflineFirmwareParserError else {
          return XCTFail("expected overlappingPaths, got \(error)")
        }
      }

      // 2. Non-empty outputDirectory fails closed.
      let nonEmptyOut = try makePrivateDir("ab-sec-nonempty")
      try Data("stale".utf8).write(to: nonEmptyOut.appendingPathComponent("stale.txt"))
      XCTAssertThrowsError(try adapterB.parse(bundle: bundle, outputDirectory: nonEmptyOut)) {
        error in
        guard case .outputDirectoryNotEmpty = error as? OfflineFirmwareParserError else {
          return XCTFail("expected outputDirectoryNotEmpty, got \(error)")
        }
      }

      // 3. Stale manifestSHA256 rejected as bundleDigestChanged.
      let staleBundle = AcquiredFirmwareBundle(
        bundleDirectoryURL: bundle.bundleDirectoryURL,
        manifest: bundle.manifest,
        manifestSHA256: String(repeating: "0", count: 64),
        totalBytes: bundle.totalBytes
      )
      let staleOut = try makePrivateDir("ab-sec-stale")
      XCTAssertThrowsError(try adapterB.parse(bundle: staleBundle, outputDirectory: staleOut)) {
        error in
        XCTAssertEqual(error as? OfflineFirmwareParserError, .bundleDigestChanged)
      }

      // 4. Required Neo radio missing -> fails closed, leaves outputDirectory empty & zero scratch dirs.
      let reqOut = try makePrivateDir("ab-sec-req-fail")
      XCTAssertThrowsError(try adapterB.parse(bundle: bundle, outputDirectory: reqOut)) { error in
        guard case .nativeParserFailed(let code, _) = error as? OfflineFirmwareParserError else {
          return XCTFail("expected nativeParserFailed, got \(error)")
        }
        XCTAssertEqual(code, "neo_radio_firmware_failed")
      }
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: reqOut.path), [])

      // 5. Post-acquisition file tamper rejected during bundle validation.
      let camURL = bundle.bundleDirectoryURL.appendingPathComponent(
        "recovery_inputs/usr/libexec/appleh16camerad"
      )
      try Data("TAMPERED".utf8).write(to: camURL)
      _ = chmod(camURL.path, 0o600)
      let tamperOut = try makePrivateDir("ab-sec-tamper")
      XCTAssertThrowsError(try adapterB.parse(bundle: bundle, outputDirectory: tamperOut)) {
        error in
        guard
          case .bundleValidationFailed(.sizeMismatch) = error as? OfflineFirmwareParserError
        else {
          return XCTFail("expected bundleValidationFailed(.sizeMismatch), got \(error)")
        }
      }
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tamperOut.path), [])
      try assertZeroLeftoverScratchDirectories(in: tempRoot)
    }
  }

  // MARK: - Local Mock Live Host Reader

  private final class ParityMockLiveFirmwareReader: LiveFirmwareInputReading, @unchecked Sendable {
    var ioregSnapshots: [IORegSnapshotKind: Data] = [:]
    var iscPartitionBytes: Data?
    var factoryEntries: [LiveFactoryEntryDescriptor] = []
    var factoryBlobs: [String: Data] = [:]
    var recoveryInputs = LiveRecoveryInputTree()
    var ipswInputs = LiveIPSWInputTree()
    var installedSystemWiFi: LiveInstalledSystemWiFiTree?
    var openedFactoryNames: [String] = []

    func readISCPartitionImage(maxBytes: UInt64) throws -> Data? {
      guard let data = iscPartitionBytes else { return nil }
      guard UInt64(data.count) <= maxBytes else {
        throw FirmwareAcquisitionManifestError.totalByteLimitExceeded(
          bytes: UInt64(data.count),
          limit: maxBytes
        )
      }
      return data
    }

    func listFactoryDataEntries() throws -> [LiveFactoryEntryDescriptor] {
      factoryEntries
    }

    func readFactoryDataEntry(named name: String, maxBytes: UInt64) throws -> Data {
      openedFactoryNames.append(name)
      guard let data = factoryBlobs[name] else {
        throw PrivilegedFirmwareAcquisitionError.emptyInput(name)
      }
      guard UInt64(data.count) <= maxBytes else {
        throw FirmwareAcquisitionManifestError.categoryByteLimitExceeded(
          category: .iscFactory,
          bytes: UInt64(data.count),
          limit: maxBytes
        )
      }
      return data
    }

    func readIORegSnapshot(_ kind: IORegSnapshotKind, maxBytes: UInt64) throws -> Data? {
      ioregSnapshots[kind]
    }

    func readRecoveryInputs(maxBytes: UInt64) throws -> LiveRecoveryInputTree {
      recoveryInputs
    }

    func readIPSWInputs(maxBytes: UInt64) throws -> LiveIPSWInputTree {
      ipswInputs
    }

    func readInstalledSystemWiFi(maxBytes: UInt64) throws -> LiveInstalledSystemWiFiTree? {
      installedSystemWiFi
    }
  }
#endif
