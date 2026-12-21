#if os(macOS)
  import AuroraFirmware
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class NativeInstallerCLITests: XCTestCase {
    private static func der(_ tag: UInt8, _ value: Data) -> Data {
      if value.count < 0x80 { return Data([tag, UInt8(value.count)]) + value }
      if value.count < 0x100 { return Data([tag, 0x81, UInt8(value.count)]) + value }
      return Data([tag, 0x82, UInt8(value.count >> 8), UInt8(value.count & 0xff)]) + value
    }

    private static func text(_ value: String) -> Data { der(0x16, Data(value.utf8)) }

    private static func payload(_ type: String) -> Data {
      der(0x30, text("IM4P") + text(type) + text("1.0") + der(4, Data("CALB synthetic".utf8)))
    }

    private static func record(_ type: String) -> Data {
      let manifest = der(0x30, text("IM4M") + der(2, Data([0])) + der(4, Data("factory".utf8)))
      return der(0x30, text("IMG4") + payload(type) + der(0xa0, manifest))
    }

    private static let seal = der(
      0x30, text("IM4M") + der(2, Data([0])) + der(4, Data("sealing".utf8)))
    private static let trust = Data(repeating: 0x5a, count: 300)

    private static func sealed(_ type: String) -> Data {
      let image = der(0x30, text("IMG4") + payload(type) + der(0xa0, seal))
      return der(
        0x30,
        text("comb") + der(0x30, text("fdrd") + der(4, image))
          + der(0x30, text("secb") + der(4, trust)))
    }

    func testHelpAndUnknownSubcommand() async throws {
      let help = try await NativeInstallerCLI.run(arguments: ["--help"])
      let text = try XCTUnwrap(String(data: help, encoding: .utf8))
      XCTAssertTrue(text.contains("dry-run"))
      XCTAssertTrue(text.contains("install-conf"))
      XCTAssertTrue(text.contains("sensor"))
      XCTAssertTrue(text.contains("vendorfw"))

      do {
        _ = try await NativeInstallerCLI.run(arguments: ["bogus"])
        XCTFail("Expected UsageError")
      } catch is NativeInstallerCLI.UsageError {
      }
    }

    func testInstallConfCreateAndVerify() async throws {
      let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: temp) }

      let out = temp.appendingPathComponent("install.conf")
      let written = try await NativeInstallerCLI.run(arguments: [
        "install-conf", "--encrypt", "1", "--lane", "edge", "--out", out.path,
      ])
      XCTAssertEqual(String(data: written, encoding: .utf8), "format=1\nencrypt=1\nlane=edge\n")
      XCTAssertEqual(try Data(contentsOf: out), written)

      let verified = try await NativeInstallerCLI.run(arguments: [
        "install-conf", "--verify", out.path,
      ])
      let report =
        try JSONSerialization.jsonObject(with: verified) as? [String: Any]
      XCTAssertEqual(report?["encrypt"] as? Bool, true)
      XCTAssertEqual(report?["lane"] as? String, "edge")
      XCTAssertEqual(report?["bytes"] as? Int, written.count)
    }

    func testSensorSubcommandResealsFSC2AndPreservesCombinedRecord() async throws {
      let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: temp) }

      // 1. Standalone FSC2 record in --records dir is resealed under seal + trust.
      let recDir = temp.appendingPathComponent("records")
      try FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
      try Self.record("FSC2").write(to: recDir.appendingPathComponent("FSC2-001122"))
      try Self.seal.write(to: recDir.appendingPathComponent("seal-001122"))
      try Self.trust.write(to: recDir.appendingPathComponent("trustobject-current"))
      let outResealed = temp.appendingPathComponent("mesacal-resealed.bin")
      let resealOut = try await NativeInstallerCLI.run(arguments: [
        "sensor", "--records", recDir.path, "--out", outResealed.path,
      ])
      let resealReport =
        try JSONSerialization.jsonObject(with: resealOut) as? [String: Any]
      XCTAssertEqual(resealReport?["unchanged"] as? Bool, false)
      let resealedBytes = try Data(contentsOf: outResealed)
      XCTAssertEqual(resealedBytes, Self.sealed("FSC2"))
      XCTAssertEqual(try SignedSensorInputs.preparedCalibration(resealedBytes), resealedBytes)
      let attrs = try FileManager.default.attributesOfItem(atPath: outResealed.path)
      XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

      // 2. Already-combined calibration passed via explicit flags stays byte-identical.
      let combinedFile = temp.appendingPathComponent("fscl")
      let sealFile = temp.appendingPathComponent("seal")
      let trustFile = temp.appendingPathComponent("trust")
      try Self.sealed("FSC2").write(to: combinedFile)
      try Self.seal.write(to: sealFile)
      try Self.trust.write(to: trustFile)
      let outKept = temp.appendingPathComponent("mesacal-kept.bin")
      let keptOut = try await NativeInstallerCLI.run(arguments: [
        "sensor", "--calibration", combinedFile.path, "--seal", sealFile.path,
        "--trust", trustFile.path, "--out", outKept.path,
      ])
      let keptReport =
        try JSONSerialization.jsonObject(with: keptOut) as? [String: Any]
      XCTAssertEqual(keptReport?["unchanged"] as? Bool, true)
      XCTAssertEqual(try Data(contentsOf: outKept), Self.sealed("FSC2"))
    }

    func testParseBasePackageVerifiesFilesLinksAndSourceProvenance() throws {
      let sharedBytes = Data("shared-wifi-payload".utf8)
      let otherBytes = Data("other-controller-payload".utf8)
      let archives = try FirmwarePackageBuilder.build([
        FirmwarePackageInput(
          name: "asmedia/asm2214a-apple.bin", bytes: otherBytes, source: "stub:kernel"),
        FirmwarePackageInput(name: "brcm/a.bin", bytes: sharedBytes, source: "ipsw:25G83"),
        FirmwarePackageInput(name: "brcm/b.bin", bytes: sharedBytes, source: "ipsw:25G83"),
      ])
      let manifest = try XCTUnwrap(String(data: archives.manifest, encoding: .utf8))
      XCTAssertTrue(manifest.contains("LINK brcm/b.bin brcm/a.bin SOURCE ipsw:25G83"))

      // Works with SOURCE-annotated manifests (#302).
      let parsedWithSource = try NativeInstallerCLI.parseBasePackage(
        cpioData: archives.cpio, manifestText: manifest)
      XCTAssertEqual(parsedWithSource["asmedia/asm2214a-apple.bin"], otherBytes)
      XCTAssertEqual(parsedWithSource["brcm/a.bin"], sharedBytes)
      XCTAssertEqual(parsedWithSource["brcm/b.bin"], sharedBytes)

      // Also works with plain 4-field FILE / 3-field LINK manifests and zero-size regular files.
      let plainArchives = try FirmwarePackageBuilder.build([
        FirmwarePackageInput(name: "brcm/a.bin", bytes: sharedBytes),
        FirmwarePackageInput(name: "brcm/b.bin", bytes: sharedBytes),
        FirmwarePackageInput(name: "empty.bin", bytes: Data()),
      ])
      let plainManifest = try XCTUnwrap(String(data: plainArchives.manifest, encoding: .utf8))
      let parsedPlain = try NativeInstallerCLI.parseBasePackage(
        cpioData: plainArchives.cpio, manifestText: plainManifest)
      XCTAssertEqual(parsedPlain["brcm/b.bin"], sharedBytes)
      XCTAssertEqual(parsedPlain["empty.bin"], Data())

      // Rejects tampered digest.
      let tampered = plainManifest.replacingOccurrences(of: "SHA256 ", with: "SHA256 deadbeef")
      XCTAssertThrowsError(
        try NativeInstallerCLI.parseBasePackage(
          cpioData: plainArchives.cpio, manifestText: tampered))
    }
  }
#endif
