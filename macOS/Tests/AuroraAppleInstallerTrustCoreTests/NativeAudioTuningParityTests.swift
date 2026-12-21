// Synthetic data only: the fixture (tests/fixtures/audio-tuning-parity) is
// a made-up system volume written by tests/audio_tuning_parity.py. No Apple
// tuning file is used or stored.
#if os(macOS)
  import Foundation
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  /// The native installer and the Python collector write the same speaker
  /// tuning bundle for the same Mac, byte for byte.
  final class NativeAudioTuningParityTests: XCTestCase {
    private typealias Inputs = NativeAudioTuningInputs

    private static let repository = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    private static let fixture = repository.appendingPathComponent(
      "tests/fixtures/audio-tuning-parity", isDirectory: true)
    private static let script = repository.appendingPathComponent("tests/audio_tuning_parity.py")

    /// The cases of tests/audio_tuning_parity.py (CASES).
    private struct Case {
      let acoustic: UInt32
      let thieleSmall: Data?
      let build: String
      let speaker: UInt32?
      let identity: Bool
    }
    private static let cases: [String: Case] = [
      "aid97": Case(
        acoustic: 97, thieleSmall: Data([2, 0, 22, 6, 1, 9]), build: "00A001", speaker: 3,
        identity: true),
      "aid98": Case(acoustic: 98, thieleSmall: nil, build: "00A002", speaker: nil, identity: false),
      "aid99": Case(
        acoustic: 99, thieleSmall: Data([7, 7, 7]), build: "25Z999", speaker: 65535,
        identity: false),
    ]

    private var directory: URL!

    override func setUpWithError() throws {
      directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("aurora-tuning-parity-" + UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
      try FileManager.default.removeItem(at: directory)
    }

    /// The fixture copied with the modes a sealed volume has (no group or
    /// world write), owned by this user; its link stays a link.
    private func copiedRoot() throws -> URL {
      let root = directory.appendingPathComponent("root", isDirectory: true)
      try FileManager.default.copyItem(
        at: Self.fixture.appendingPathComponent("root", isDirectory: true), to: root)
      for relative in try FileManager.default.subpathsOfDirectory(atPath: root.path) {
        let path = root.appendingPathComponent(relative).path
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        switch info.st_mode & S_IFMT {
        case S_IFDIR: XCTAssertEqual(chmod(path, 0o755), 0)
        case S_IFREG: XCTAssertEqual(chmod(path, 0o644), 0)
        default: break
        }
      }
      XCTAssertEqual(chmod(root.path, 0o755), 0)
      return root
    }

    /// The native bundle for one case, by path relative to the bundle.
    private func native(_ name: String, root: URL) throws -> [String: Data] {
      let entry = try XCTUnwrap(Self.cases[name])
      var acoustic = Data()
      for shift in stride(from: 0, to: 32, by: 8) {
        acoustic.append(UInt8(entry.acoustic >> shift & 0xff))
      }
      var services: [[String: Any]] = [["device UID": "Codec"]]
      if let speaker = entry.speaker {
        services.append(["device UID": "Speaker", "speakerID": NSNumber(value: speaker)])
      }
      let device = Inputs.Device(
        acousticID: try XCTUnwrap(Inputs.acousticID(acoustic)), thieleSmall: entry.thieleSmall,
        build: entry.build, speakerID: Inputs.speakerID(services),
        board: entry.identity ? Inputs.board(Data("J999AP\u{0}".utf8)) : nil,
        unitID: entry.identity
          ? Inputs.unitID(Data("SYNTHETIC0A".utf8) + Data(repeating: 0, count: 21)) : nil)
      let tree = try NativeHandoffFileTree(root, protected: true, owner: geteuid())
      let snapshot = try Inputs.snapshot(root: root, tree: tree, owner: geteuid(), device: device)
      return try Inputs.files(XCTUnwrap(snapshot), prefix: "")
    }

    private static func digests(_ bundle: [String: Data]) -> [String: String] {
      bundle.mapValues(NativeStubFileStore.hash)
    }

    func testEachCaseIsTheBundleThePythonCollectorWrites() throws {
      let expected = try XCTUnwrap(
        JSONSerialization.jsonObject(
          with: Data(contentsOf: Self.fixture.appendingPathComponent("expected.json")))
          as? [String: [String: String]])
      XCTAssertEqual(Set(expected.keys), Set(Self.cases.keys))
      let root = try copiedRoot()
      for name in Self.cases.keys.sorted() {
        let bundle = try native(name, root: root)
        let want = try XCTUnwrap(expected[name])
        XCTAssertEqual(Self.digests(bundle), want, name)
        for (path, digest) in Self.digests(bundle) where want[path] != digest {
          XCTFail(
            "\(name): \(path) differs: \(String(decoding: bundle[path] ?? Data(), as: UTF8.self))")
        }
      }
    }

    /// The Python collector itself, run on the same tree, when python3 is
    /// installed (it is on the CI runners): every file, byte for byte.
    func testThePythonCollectorWritesTheSameBytes() throws {
      let probe = Process()
      probe.executableURL = URL(fileURLWithPath: "/usr/bin/env")
      probe.arguments = ["python3", "-c", "import plistlib"]
      probe.standardOutput = FileHandle.nullDevice
      probe.standardError = FileHandle.nullDevice
      do {
        try probe.run()
        probe.waitUntilExit()
      } catch {
        throw XCTSkip("python3 is not available")
      }
      guard probe.terminationStatus == 0 else { throw XCTSkip("python3 is not available") }
      let root = try copiedRoot()
      for name in Self.cases.keys.sorted() {
        let output = directory.appendingPathComponent("python-" + name, isDirectory: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
          "python3", "-I", Self.script.path, "collect", root.path, name, output.path,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, name)
        var python = [String: Data]()
        for relative in try FileManager.default.subpathsOfDirectory(atPath: output.path) {
          var isDirectory: ObjCBool = false
          let url = output.appendingPathComponent(relative)
          guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
            !isDirectory.boolValue
          else { continue }
          python[relative] = try Data(contentsOf: url)
        }
        let bundle = try native(name, root: root)
        XCTAssertEqual(Set(bundle.keys), Set(python.keys), name)
        for (path, data) in bundle where python[path] != data {
          XCTFail(
            "\(name): \(path) differs\nnative: \(String(decoding: data, as: UTF8.self))\n"
              + "python: \(String(decoding: python[path] ?? Data(), as: UTF8.self))")
        }
      }
    }

    /// The installer never reads lsm2 parameters on macOS: even a short
    /// lsm2 preset (aid97) gets no parameter fill; Linux completes it from
    /// the pinned restore image.
    func testNoBundleCarriesAnLSM2ParameterFill() throws {
      let root = try copiedRoot()
      for name in Self.cases.keys.sorted() {
        let bundle = try native(name, root: root)
        XCTAssertNil(bundle["lsm2-param-fill.bin"], name)
        XCTAssertNotNil(bundle["lsm2-mask-lattice.bin"], name)
        let manifest = try XCTUnwrap(
          JSONSerialization.jsonObject(with: XCTUnwrap(bundle["manifest.json"]))
            as? [String: Any])
        XCTAssertNil(manifest["lsm2_param_fill"], name)
      }
    }

    // MARK: Encoders

    func testRealsAndTypesEncodeAsPlistlibDoes() throws {
      // A binary property list's float32 real is widened, as plistlib does.
      guard case .real(let widened) = try NativePythonEncoding.plist(NSNumber(value: Float(0.1)))
      else { return XCTFail("a float32 number is not a real") }
      XCTAssertEqual(widened.bitPattern, Double(Float(0.1)).bitPattern)
      XCTAssertEqual(NativePythonEncoding.repr(Double(Float(0.1))), "0.10000000149011612")
      for (value, text) in [
        (1e16, "1e+16"), (1e15, "1000000000000000.0"), (1e-05, "1e-05"), (0.0001, "0.0001"),
        (-0.0, "-0.0"), (5e-324, "5e-324"), (3.0, "3.0"), (Double.infinity, "inf"),
        (123456789.125, "123456789.125"), (1.7976931348623157e308, "1.7976931348623157e+308"),
      ] {
        XCTAssertEqual(NativePythonEncoding.repr(value), text)
      }
      guard case .bool(true) = try NativePythonEncoding.plist(NSNumber(value: true)) else {
        return XCTFail("a boolean is not a bool")
      }
      XCTAssertThrowsError(try NativePythonEncoding.escaped("a\u{1}b"))
      XCTAssertEqual(try NativePythonEncoding.escaped("a\r\nb\rc&<>"), "a\nb\nc&amp;&lt;&gt;")
      XCTAssertEqual(
        NativePythonEncoding.quoted("\u{e9}\u{1F600}\u{7f}\"\\/"),
        #""\u00e9\ud83d\ude00\u007f\"\\/""#)
    }
  }
#endif
