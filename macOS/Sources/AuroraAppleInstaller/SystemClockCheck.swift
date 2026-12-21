#if os(macOS)
  import Foundation

  /// Classifies TLS certificate-date errors and formats the Mac's local clock for display.
  ///
  /// Relies strictly on explicit TLS certificate-date error codes and underlying SSL/Security
  /// status codes. Bare `-1200` (`secureConnectionFailed`) or bare `-1202`
  /// (`serverCertificateUntrusted`) errors without an explicit cert-date status code are never
  /// treated as clock problems.
  public enum SystemClockCheck {
    /// Underlying SSL/Security status codes that indicate a certificate validity-date mismatch.
    ///
    /// Covers `errSSLCertExpired` (`-9814`), `errSSLCertNotYetValid` (`-9815`),
    /// `errSSLPeerCertExpired` (`-9828`), `errSecCertificateExpired` (`-67818`), and
    /// `errSecCertificateNotValidYet` (`-67819`).
    private static let certificateDateStatusCodes: Set<Int> = [
      -9814, -9815, -9828, -67818, -67819,
    ]

    /// `kCFStreamErrorDomainSSL` (`3`), matched numerically without deprecated symbols.
    private static let cfStreamErrorDomainSSL = 3

    /// Returns `true` when `error` explicitly reports a TLS certificate-date failure.
    ///
    /// Matches top-level `URLError.serverCertificateHasBadDate` (`-1201`),
    /// `URLError.serverCertificateNotYetValid` (`-1204`), and any `URLError` (including
    /// `-1202` `serverCertificateUntrusted` and `-1200` `secureConnectionFailed`) whose
    /// underlying error chain or `userInfo` carries an explicit cert-date SSL/Security status
    /// code (`-9814`, `-9815`, `-9828`, `-67818`, `-67819`).
    public static func isCertificateDateError(_ error: any Error) -> Bool {
      guard let urlError = error as? URLError else {
        return false
      }
      switch urlError.code {
      case .serverCertificateHasBadDate, .serverCertificateNotYetValid:
        return true
      default:
        return hasCertificateDateUnderlyingError(urlError as NSError)
      }
    }

    /// Returns `true` when a raw `URLError.Code` value directly names a certificate-date error.
    public static func isCertificateDateURLErrorCode(_ rawCode: Int) -> Bool {
      switch rawCode {
      case URLError.serverCertificateHasBadDate.rawValue,
        URLError.serverCertificateNotYetValid.rawValue:
        return true
      default:
        return false
      }
    }

    /// Formats `date` in a clear, unambiguous Gregorian representation with timezone.
    public static func formattedLocalDate(
      _ date: Date = Date(),
      timeZone: TimeZone = .current
    ) -> String {
      let formatter = DateFormatter()
      formatter.calendar = Calendar(identifier: .gregorian)
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = timeZone
      formatter.dateFormat = "MMM d, yyyy 'at' HH:mm zzz"
      return formatter.string(from: date)
    }

    private static func hasCertificateDateUnderlyingError(
      _ error: NSError,
      depth: Int = 0
    ) -> Bool {
      guard depth < 8 else {
        return false
      }

      if error.domain == NSURLErrorDomain,
        error.code == URLError.serverCertificateHasBadDate.rawValue
          || error.code == URLError.serverCertificateNotYetValid.rawValue
      {
        return true
      }

      if let domain = (error.userInfo["_kCFStreamErrorDomainKey"] as? NSNumber)?.intValue,
        domain == cfStreamErrorDomainSSL,
        let code = (error.userInfo["_kCFStreamErrorCodeKey"] as? NSNumber)?.intValue,
        certificateDateStatusCodes.contains(code)
      {
        return true
      }

      if error.domain == NSOSStatusErrorDomain,
        certificateDateStatusCodes.contains(error.code)
      {
        return true
      }

      if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
        hasCertificateDateUnderlyingError(underlying, depth: depth + 1)
      {
        return true
      }

      if let multiple = error.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
        for child in multiple where hasCertificateDateUnderlyingError(child, depth: depth + 1) {
          return true
        }
      }

      return false
    }
  }
#endif
