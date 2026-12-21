#if os(macOS)
  import Darwin
  import Foundation
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  final class NativeToolFailureTests: XCTestCase {
    func testDetailKeepsTheLastTwoLinesAndMasksWhatIdentifiesTheMac() {
      let text = """
        Started partitioning on disk0s3
        password=hunter2

        Error: -69825: Wrapper unable to create partition on /dev/rdisk4s2
        UUID 0F5C7A52-6D2E-4B8E-9A51-2C6A0D3B9E11 on C02XK1ABJGH5
        """
      XCTAssertEqual(
        NativeToolFailure.detail(Data(text.utf8), truncated: false),
        "Error: -69825: Wrapper unable to create partition on [disk] UUID [UUID] on [serial]")
      XCTAssertNil(NativeToolFailure.detail(Data(" \n\n".utf8), truncated: false))
      XCTAssertEqual(
        NativeToolFailure.detail(Data("passphrase: s3cret\n".utf8), truncated: false),
        "passphrase: [redacted]")
      // Ordinary words, error codes and names that only contain "disk" stay.
      XCTAssertEqual(
        NativeToolFailure.masked("Ramdisk2 failed: -69606 ERRORS 0x8000000A disk"),
        "Ramdisk2 failed: -69606 ERRORS 0x8000000A disk")
      let long = String(repeating: "x", count: 500)
      let cut = NativeToolFailure.detail(Data(long.utf8), truncated: false)
      XCTAssertEqual(cut?.count, NativeToolFailure.maximumDetailCharacters)
      XCTAssertEqual(cut?.first, "…")
    }

    func testSummaryNamesTheActionToolAndItsWords() {
      XCTAssertEqual(
        NativeToolFailure(
          action: "The new startup partition couldn't be formatted", tool: "newfs_msdos",
          status: 1, detail: "newfs_msdos: /dev/[disk]: Resource busy"
        ).summary,
        "The new startup partition couldn't be formatted: newfs_msdos stopped with code 1: "
          + "newfs_msdos: /dev/[disk]: Resource busy")
      XCTAssertEqual(
        NativeToolFailure(
          action: "A new partition couldn't be created", tool: "diskutil", status: 9,
          signaled: true, detail: nil
        ).summary,
        "A new partition couldn't be created: diskutil was stopped by signal 9.")
    }

    func testPartitionCommandReportsTheToolsOwnError() throws {
      XCTAssertThrowsError(
        try NativeOSPartitionPlatform.live.command(
          "/bin/sh", ["-c", "echo working; echo 'Error: -69825: no room on disk7s4' >&2; exit 3"],
          FileHandle.nullDevice)
      ) {
        XCTAssertEqual(
          $0 as? NativeToolFailure,
          NativeToolFailure(
            action: "A new partition couldn't be created", tool: "sh", status: 3,
            detail: "Error: -69825: no room on [disk]"))
      }
      // A tool that explains itself only on standard output is still quoted.
      XCTAssertThrowsError(
        try NativeOSPartitionPlatform.live.command(
          "/bin/sh", ["-c", "echo 'Could not find disk: disk99'; exit 1"], FileHandle.nullDevice)
      ) {
        XCTAssertEqual(($0 as? NativeToolFailure)?.detail, "Could not find disk: [disk]")
      }
      XCTAssertNoThrow(
        try NativeOSPartitionPlatform.live.command(
          "/bin/sh", ["-c", "echo fine >&2"], FileHandle.nullDevice))
    }

    func testRestoreImageDecoderReportsItsOwnError() throws {
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "native-tool-failure-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: directory) }
      // The decoder is run as `<executable> <input> <digest> <output>`; with
      // /bin/sh the input is the script.
      let script = directory.appendingPathComponent("decoder.sh")
      try Data("echo 'digest mismatch for input' >&2\nexit 2\n".utf8).write(to: script)
      XCTAssertThrowsError(
        try NativeStubDecoder.run(
          executable: URL(fileURLWithPath: "/bin/sh"), input: script, digest: "00",
          output: directory.appendingPathComponent("output.dmg"), lease: FileHandle.nullDevice)
      ) {
        XCTAssertEqual(
          ($0 as? NativeToolFailure)?.summary,
          "The macOS restore image couldn't be unpacked: sh stopped with code 2: "
            + "digest mismatch for input")
      }
    }
  }
#endif
