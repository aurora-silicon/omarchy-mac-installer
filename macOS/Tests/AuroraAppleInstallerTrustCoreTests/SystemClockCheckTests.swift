#if os(macOS)
  import CryptoKit
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class SystemClockCheckTests: XCTestCase {
    private let sampleNow = Date(timeIntervalSince1970: 1_797_662_400)
    private let utc = TimeZone(secondsFromGMT: 0)!

    func testFormattedLocalDateIsClearAndDeterministic() {
      let formatted = SystemClockCheck.formattedLocalDate(sampleNow, timeZone: utc)
      XCTAssertTrue(
        formatted == "Dec 19, 2026 at 06:40 GMT" || formatted == "Dec 19, 2026 at 06:40 UTC",
        "Unexpected formatted date: \(formatted)"
      )
    }

    func testCertificateDateErrorMatchesTopLevelAndUnderlyingCertDateStatuses() {
      // Explicit top-level TLS cert-date URLError codes always trigger.
      XCTAssertTrue(
        SystemClockCheck.isCertificateDateError(URLError(.serverCertificateNotYetValid))
      )
      XCTAssertTrue(
        SystemClockCheck.isCertificateDateError(URLError(.serverCertificateHasBadDate))
      )
      XCTAssertTrue(
        SystemClockCheck.isCertificateDateURLErrorCode(
          URLError.serverCertificateNotYetValid.rawValue
        )
      )
      XCTAssertTrue(
        SystemClockCheck.isCertificateDateURLErrorCode(
          URLError.serverCertificateHasBadDate.rawValue
        )
      )

      // On macOS, URLSession commonly surfaces expired/not-yet-valid certs as -1202
      // (serverCertificateUntrusted) or -1200 (secureConnectionFailed) with an underlying
      // SSL/Security cert-date status code.
      for topLevel: URLError.Code in [.serverCertificateUntrusted, .secureConnectionFailed] {
        for statusCode in [-9814, -9815, -9828, -67818, -67819] {
          let osStatusUnderlying = NSError(domain: NSOSStatusErrorDomain, code: statusCode)
          let osStatusError = URLError(
            topLevel,
            userInfo: [NSUnderlyingErrorKey: osStatusUnderlying]
          )
          XCTAssertTrue(
            SystemClockCheck.isCertificateDateError(osStatusError),
            "\(topLevel.rawValue) + OSStatus \(statusCode) should trigger"
          )

          let cfStreamError = URLError(
            topLevel,
            userInfo: [
              "_kCFStreamErrorDomainKey": NSNumber(value: 3),
              "_kCFStreamErrorCodeKey": NSNumber(value: statusCode),
            ]
          )
          XCTAssertTrue(
            SystemClockCheck.isCertificateDateError(cfStreamError),
            "\(topLevel.rawValue) + kCFStreamErrorDomainSSL \(statusCode) should trigger"
          )

          let nestedCFNetworkError = NSError(
            domain: "kCFErrorDomainCFNetwork",
            code: topLevel.rawValue,
            userInfo: [
              "_kCFStreamErrorDomainKey": NSNumber(value: 3),
              "_kCFStreamErrorCodeKey": NSNumber(value: statusCode),
            ]
          )
          let nestedURLError = URLError(
            topLevel,
            userInfo: [NSUnderlyingErrorKey: nestedCFNetworkError]
          )
          XCTAssertTrue(
            SystemClockCheck.isCertificateDateError(nestedURLError),
            "\(topLevel.rawValue) + nested CFNetwork \(statusCode) should trigger"
          )
        }
      }

      // Bare -1200 and bare -1202 (without a cert-date underlying code) must NOT match.
      XCTAssertFalse(
        SystemClockCheck.isCertificateDateError(URLError(.secureConnectionFailed))
      )
      XCTAssertFalse(
        SystemClockCheck.isCertificateDateError(URLError(.serverCertificateUntrusted))
      )
      XCTAssertFalse(
        SystemClockCheck.isCertificateDateURLErrorCode(URLError.secureConnectionFailed.rawValue)
      )
      XCTAssertFalse(
        SystemClockCheck.isCertificateDateURLErrorCode(
          URLError.serverCertificateUntrusted.rawValue
        )
      )

      // Unrelated SSL errors (e.g. untrusted chain / MITM) on -1202 or -1200 must NOT match.
      for topLevel: URLError.Code in [.serverCertificateUntrusted, .secureConnectionFailed] {
        let unrelatedSSL = URLError(
          topLevel,
          userInfo: [
            "_kCFStreamErrorDomainKey": NSNumber(value: 3),
            "_kCFStreamErrorCodeKey": NSNumber(value: -9807),
          ]
        )
        XCTAssertFalse(
          SystemClockCheck.isCertificateDateError(unrelatedSSL),
          "\(topLevel.rawValue) + unrelated SSL -9807 should not match"
        )
      }

      // Ordinary network/DNS/timeout errors never match.
      for code: URLError.Code in [
        .notConnectedToInternet, .timedOut, .cannotFindHost, .networkConnectionLost,
      ] {
        XCTAssertFalse(
          SystemClockCheck.isCertificateDateError(URLError(code)),
          "\(code) should not match as cert-date error"
        )
      }
    }

    func testCatalogFetcherPreservesCertificateDateFailures() async throws {
      let config = try makeConfiguration()

      let untrustedCertExpired = URLError(
        .serverCertificateUntrusted,
        userInfo: [
          "_kCFStreamErrorDomainKey": NSNumber(value: 3),
          "_kCFStreamErrorCodeKey": NSNumber(value: -9814),
        ]
      )
      let untrustedNotYetValid = URLError(
        .serverCertificateUntrusted,
        userInfo: [
          NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -67819)
        ]
      )
      let securePeerCertExpired = URLError(
        .secureConnectionFailed,
        userInfo: [
          NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -9828)
        ]
      )

      let certDateErrors: [(URLError, Int)] = [
        (URLError(.serverCertificateNotYetValid), URLError.serverCertificateNotYetValid.rawValue),
        (URLError(.serverCertificateHasBadDate), URLError.serverCertificateHasBadDate.rawValue),
        (untrustedCertExpired, URLError.serverCertificateUntrusted.rawValue),
        (untrustedNotYetValid, URLError.serverCertificateUntrusted.rawValue),
        (securePeerCertExpired, URLError.secureConnectionFailed.rawValue),
      ]
      for (error, expectedCode) in certDateErrors {
        let fetcher = InstallerReleaseCatalogFetcher(
          downloader: FailingReleaseDownloader(error: error)
        )
        do {
          _ = try await fetcher.fetch(configuration: config, channel: .testing)
          XCTFail("Expected certificate-date error for \(error.code)")
        } catch let thrown as InstallerReleaseConfigurationError {
          XCTAssertEqual(thrown, .catalogCertificateDateInvalid(expectedCode))
        }
      }

      // Offline, bare -1200, and bare -1202 stay catalogUnreachable.
      for code: URLError.Code in [
        .notConnectedToInternet, .timedOut, .secureConnectionFailed, .serverCertificateUntrusted,
      ] {
        let fetcher = InstallerReleaseCatalogFetcher(
          downloader: FailingReleaseDownloader(error: URLError(code))
        )
        do {
          _ = try await fetcher.fetch(configuration: config, channel: .testing)
          XCTFail("Expected catalogUnreachable for \(code)")
        } catch let thrown as InstallerReleaseConfigurationError {
          XCTAssertEqual(thrown, .catalogUnreachable(code.rawValue))
        }
      }
    }

    func testPayloadPrefetchFailureShowsFormattedDateAndSecurityWarningOnlyForCertDateErrors() {
      let formattedDate = SystemClockCheck.formattedLocalDate(sampleNow, timeZone: utc)
      let untrustedExpired = URLError(
        .serverCertificateUntrusted,
        userInfo: [
          "_kCFStreamErrorDomainKey": NSNumber(value: 3),
          "_kCFStreamErrorCodeKey": NSNumber(value: -9814),
        ]
      )
      let untrustedNotYetValid = URLError(
        .serverCertificateUntrusted,
        userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -67819)]
      )

      for certError in [
        URLError(.serverCertificateNotYetValid),
        URLError(.serverCertificateHasBadDate),
        untrustedExpired,
        untrustedNotYetValid,
      ] {
        let message = PayloadPrefetchFailure.reason(
          for: certError,
          now: sampleNow,
          timeZone: utc
        )
        XCTAssertTrue(message.contains("couldn’t verify"))
        XCTAssertTrue(message.contains(formattedDate))
        XCTAssertTrue(message.contains("System Settings → General → Date & Time"))
        XCTAssertTrue(
          message.contains(
            "If this date and time is correct, do not change it — your network connection may not be secure."
          )
        )
        XCTAssertFalse(message.localizedCaseInsensitiveContains("sntp"))
      }

      for unrelated: URLError in [
        URLError(.notConnectedToInternet),
        URLError(.timedOut),
        URLError(.secureConnectionFailed),
        URLError(.serverCertificateUntrusted),
      ] {
        let message = PayloadPrefetchFailure.reason(
          for: unrelated,
          now: sampleNow,
          timeZone: utc
        )
        XCTAssertFalse(message.contains("Date & Time"), "\(unrelated.code) should stay generic")
        XCTAssertFalse(message.localizedCaseInsensitiveContains("sntp"))
        XCTAssertTrue(message.hasPrefix("The download was interrupted:"))
      }
    }

    // MARK: Helpers

    private func makeConfiguration() throws -> InstallerReleaseConfiguration {
      let publicKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
      let trustRoot = try AppOwnedTrustRoot(
        rawRepresentation: publicKey,
        expectedFingerprint: "sha256:"
          + SHA256.hash(data: publicKey).map { String(format: "%02x", $0) }.joined()
      )
      let endpoints = ReleaseChannelEndpoints(
        endpoints: Dictionary(
          uniqueKeysWithValues: ReleaseChannel.allCases.map {
            let url = "https://releases.example.com/channels/\($0.rawValue)/catalog.signed.json"
            return ($0, URL(string: url)!)
          }
        )
      )!
      return InstallerReleaseConfiguration(
        channels: endpoints,
        defaultChannel: .testing,
        trustRoot: trustRoot,
        helperMachServiceName: InstallerProductIdentity.helperMachServiceName,
        helperCodeSigningRequirement: "identifier \"\(InstallerProductIdentity.helperIdentifier)\""
      )
    }
  }

  private struct FailingReleaseDownloader: ReleaseDocumentDownloading {
    let error: any Error

    func download(
      from url: URL,
      maximumBytes: Int,
      role: String
    ) async throws -> Data {
      throw error
    }
  }
#endif
