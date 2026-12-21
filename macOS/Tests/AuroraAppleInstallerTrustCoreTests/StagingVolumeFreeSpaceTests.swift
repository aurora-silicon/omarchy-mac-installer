#if os(macOS)
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class StagingVolumeFreeSpaceTests: XCTestCase {
    private let folder = URL(fileURLWithPath: "/staging", isDirectory: true)

    private struct ImportantUsageFailed: Error {}

    func testPositiveImportantUsageReadingIsUsedAsIs() throws {
      var consulted = false
      let available = try StagingVolumeFreeSpace.availableBytes(
        at: folder,
        importantCapacity: { _ in 42_000_000_000 },
        filesystemCapacity: { _ in
          consulted = true
          return 7
        })
      XCTAssertEqual(available, 42_000_000_000)
      XCTAssertFalse(consulted)
    }

    func testMissingZeroOrNegativeImportantUsageFallsBackToTheFilesystem() throws {
      let readings: [Int64?] = [nil, 0, -1, Int64.min]
      for reading in readings {
        let available = try StagingVolumeFreeSpace.availableBytes(
          at: folder,
          importantCapacity: { _ in reading },
          filesystemCapacity: { _ in 30_000_000_000 })
        XCTAssertEqual(
          available, 30_000_000_000, "important-use reading \(String(describing: reading))")
      }
    }

    func testThrowingImportantUsageQueryFallsBackToTheFilesystem() throws {
      let available = try StagingVolumeFreeSpace.availableBytes(
        at: folder,
        importantCapacity: { _ in throw ImportantUsageFailed() },
        filesystemCapacity: { _ in 30_000_000_000 })
      XCTAssertEqual(available, 30_000_000_000)
    }

    func testMeasuredZeroFromTheFilesystemStaysZero() throws {
      let available = try StagingVolumeFreeSpace.availableBytes(
        at: folder,
        importantCapacity: { _ in 0 },
        filesystemCapacity: { _ in 0 })
      XCTAssertEqual(available, 0)
    }

    func testUnreadableFilesystemIsAnExplicitError() {
      XCTAssertThrowsError(
        try StagingVolumeFreeSpace.availableBytes(
          at: folder,
          importantCapacity: { _ in nil },
          filesystemCapacity: { _ in nil })
      ) { error in
        XCTAssertEqual(error as? PayloadPrefetchError, .capacityUnavailable(path: "/staging"))
        XCTAssertFalse(PayloadPrefetchFailure.reason(for: error).isEmpty)
      }
    }

    /// A real folder on the test host's own volume: with no important-use
    /// reading, statfs on the same folder gives a positive figure, and the
    /// log names both readings and the folder.
    func testFallbackOnADisposableFolderReportsFreeSpaceAndLogsBothReadings() throws {
      let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(
          "aurora-staging-free-space-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: directory) }
      let log = InstallerLogBuffer(capacity: 16)
      let available = try InstallerLog.$taskBuffer.withValue(log) {
        try StagingVolumeFreeSpace.availableBytes(
          at: directory,
          importantCapacity: { _ in 0 },
          filesystemCapacity: NativeStubRestoreCache.freeBytes)
      }
      XCTAssertGreaterThan(available, 0)
      let important = try StagingVolumeFreeSpace.importantUsageCapacity(directory)
      let lines = log.snapshot().map(\.message)
      let line = try XCTUnwrap(lines.first { $0.contains("Staging free space") })
      XCTAssertTrue(line.contains("important-use capacity 0 bytes"), line)
      XCTAssertTrue(line.contains("using filesystem free space \(available) bytes"), line)
      print(
        "staging-free-space: folder=\(directory.lastPathComponent) statfs=\(available) "
          + "important-use=\(important.map(String.init) ?? "none") log=\(line)")
    }
  }
#endif
