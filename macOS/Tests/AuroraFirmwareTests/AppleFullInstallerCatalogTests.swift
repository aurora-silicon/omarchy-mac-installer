import Foundation
import XCTest

@testable import AuroraFirmware

/// Synthetic catalogs and distribution files only; nothing from Apple.
final class AppleFullInstallerCatalogTests: XCTestCase {
  private static func package(_ id: String) -> String {
    "https://swcdn.apple.com/content/downloads/00/00/\(id)/x/InstallAssistant.pkg"
  }
  private static func distribution(_ id: String) -> String {
    "https://swdist.apple.com/content/downloads/00/00/\(id)/x/\(id).English.dist"
  }

  private static func catalog(_ ids: [String]) throws -> Data {
    var products = [String: Any]()
    for (index, id) in ids.enumerated() {
      products[id] = [
        "Packages": [["URL": package(id), "Size": 1000 + index]],
        "Distributions": ["English": distribution(id)],
        "PostDate": Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index)),
      ]
    }
    return try PropertyListSerialization.data(
      fromPropertyList: ["Products": products], format: .xml, options: 0)
  }

  private static func dist(build: String, version: String, devices: [String]) -> Data {
    Data(
      ("<installer-gui-script><auxinfo><dict><key>BUILD</key><string>\(build)</string>"
        + "<key>VERSION</key><string>\(version)</string></dict></auxinfo><script>"
        + "var supportedDeviceIDs = [\(devices.map { "'\($0)'" }.joined(separator: ", "))];"
        + "</script></installer-gui-script>").utf8)
  }

  private static func fetcher(
    catalog: Data, distributions: [String: Result<Data, any Error>]
  ) -> @Sendable (URL, Int) async throws -> Data? {
    { url, _ in
      if url.host == "swscan.apple.com" { return catalog }
      guard let id = url.pathComponents.dropLast(2).last, let result = distributions[id] else {
        return nil
      }
      return try result.get()
    }
  }

  func testAnUnrelatedFailureDoesNotHideTheMatch() async throws {
    let catalog = try Self.catalog(["A", "B", "C"])
    let fetch = Self.fetcher(
      catalog: catalog,
      distributions: [
        "A": .failure(URLError(.timedOut)),
        "B": .success(Self.dist(build: "26B131", version: "27.2.1", devices: ["J413AP"])),
        "C": .success(Self.dist(build: "25G342", version: "26.7.3", devices: ["J413AP"])),
      ])
    let found = try await AppleFullInstallerCatalog.resolve(
      "27.2.1", deviceClass: "j413ap", fetch: fetch)
    XCTAssertEqual(found.build, "26B131")
    XCTAssertEqual(found.packageURL.absoluteString, Self.package("B"))
  }

  func testAnIncompleteLookupIsNotAConfirmedNoMatch() async throws {
    let catalog = try Self.catalog(["A", "B"])
    let failing = Self.fetcher(
      catalog: catalog,
      distributions: [
        "A": .failure(URLError(.timedOut)),
        "B": .success(Self.dist(build: "25G342", version: "26.7.3", devices: ["J413AP"])),
      ])
    do {
      _ = try await AppleFullInstallerCatalog.resolve(
        "27.2.1", deviceClass: "j413ap", fetch: failing)
      XCTFail("resolved")
    } catch {
      XCTAssertTrue("\(error)".contains("could not be checked completely"), "\(error)")
    }
    let complete = Self.fetcher(
      catalog: catalog,
      distributions: [
        "A": .success(Self.dist(build: "26B131", version: "27.2.1", devices: ["J999AP"])),
        "B": .success(Self.dist(build: "25G342", version: "26.7.3", devices: ["J413AP"])),
      ])
    do {
      _ = try await AppleFullInstallerCatalog.resolve(
        "27.2.1", deviceClass: "j413ap", fetch: complete)
      XCTFail("resolved for a board the distribution doesn't list")
    } catch {
      XCTAssertTrue("\(error)".contains("has no full macOS installer"), "\(error)")
    }
  }

  func testCancellationEndsTheLookup() async throws {
    let catalog = try Self.catalog(["A"])
    let fetch: @Sendable (URL, Int) async throws -> Data? = { url, _ in
      if url.host == "swscan.apple.com" { return catalog }
      throw CancellationError()
    }
    do {
      _ = try await AppleFullInstallerCatalog.resolve("27.2.1", deviceClass: "j413ap", fetch: fetch)
      XCTFail("resolved")
    } catch {
      XCTAssertTrue(error is CancellationError, "\(error)")
    }
  }

  func testOneDeadlineCancelsRequestsInFlight() async throws {
    final class Seen: @unchecked Sendable {
      let lock = NSLock()
      var cancelled = 0
    }
    let seen = Seen()
    let catalog = try Self.catalog(["A", "B", "C"])
    let fetch: @Sendable (URL, Int) async throws -> Data? = { url, _ in
      if url.host == "swscan.apple.com" { return catalog }
      do {
        try await Task.sleep(for: .seconds(30))
      } catch {
        seen.lock.withLock { seen.cancelled += 1 }
        throw error
      }
      return nil
    }
    let started = ContinuousClock.now
    do {
      _ = try await AppleFullInstallerCatalog.resolve(
        "27.2.1", deviceClass: "j413ap", budget: .milliseconds(200), fetch: fetch)
      XCTFail("resolved")
    } catch {
      XCTAssertTrue("\(error)".contains("did not answer"), "\(error)")
    }
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(10))
    XCTAssertEqual(seen.lock.withLock { seen.cancelled }, 3)
    // The catalog itself is inside the same deadline.
    let slowCatalog: @Sendable (URL, Int) async throws -> Data? = { _, _ in
      try await Task.sleep(for: .seconds(30))
      return nil
    }
    do {
      _ = try await AppleFullInstallerCatalog.resolve(
        "27.2.1", deviceClass: "j413ap", budget: .milliseconds(200), fetch: slowCatalog)
      XCTFail("resolved")
    } catch {
      XCTAssertTrue("\(error)".contains("did not answer"), "\(error)")
    }
  }

  func testOnlyXMLCatalogsAreParsed() throws {
    let binary = try PropertyListSerialization.data(
      fromPropertyList: ["Products": [String: Any]()], format: .binary, options: 0)
    XCTAssertThrowsError(try AppleFullInstallerCatalog.products(binary))
    XCTAssertThrowsError(try AppleFullInstallerCatalog.products(Data("{ Products = {}; }".utf8)))
    XCTAssertEqual(try AppleFullInstallerCatalog.products(try Self.catalog(["A"])).count, 1)
  }

  func testPackageReadsStayWithinTheRangeReaderBudget() async throws {
    final class Recording: FirmwareRangeReading, @unchecked Sendable {
      let sizeBytes = 20 << 20
      var largest = 0
      func read(offset: Int, count: Int) async throws -> Data {
        largest = max(largest, count)
        return Data(count: count)
      }
    }
    let source = Recording()
    let slice = try FirmwareRangeSlice(source, offset: 1, count: 18 << 20)
    let bytes = try await slice.read(offset: 0, count: 17 << 20)
    XCTAssertEqual(bytes.count, 17 << 20)
    XCTAssertLessThanOrEqual(source.largest, installerPackageReadBytes)
    XCTAssertLessThanOrEqual(installerPackageReadBytes, 8 << 20)
  }
}
