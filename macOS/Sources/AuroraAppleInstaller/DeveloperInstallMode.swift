#if os(macOS)
  import Foundation

  /// Developer-mode boot modes (Ryan 12-01 23:58, Follow-up C):
  /// - `proxyOnly`: stub + Stage 1 + ESP with `aura-proxy` only (waits for a host).
  /// - `chainload`: stub + Stage 1 + ESP with Stage 2 + `aura-proxy` (no distro root).
  /// - `installWithProxyMarker`: regular distro install + `aura-proxy` at ESP root.
  ///
  /// Normal user installs carry `nil` here and never write `aura-proxy`.
  public enum DeveloperInstallMode: String, CaseIterable, Codable, Equatable, Sendable {
    case proxyOnly = "proxy-only"
    case chainload = "chainload"
    case installWithProxyMarker = "install-proxy-marker"

    /// Every developer boot mode writes the empty `aura-proxy` marker file at
    /// the root of the ESP so Stage 1 opens a USB host proxy window.
    public var writesAuraProxyMarker: Bool { true }

    /// Proxy-only skips Stage 2 on the ESP; Chainload and Install write it.
    public var installsStage2: Bool { self != .proxyOnly }

    /// Only Install formats and populates the Linux root partition.
    public var installsLinuxRoot: Bool { self == .installWithProxyMarker }

    /// Startup security policy permits the USB host proxy window.
    public var permitsHostProxy: Bool { true }
  }

  /// aura's existing ESP root marker mechanism (`aura/src/chainload.c`,
  /// `aura/docs/boot-options.md`): an empty `aura-proxy` file at the root of
  /// the ESP asks Stage 1 to wait up to 15 s for a USB host before continuing.
  public enum AuraProxyMarker {
    public static let fileName = "aura-proxy"
  }

  /// Naming rules for Developer-mode stubs (Ryan 12-01 23:55: default name is
  /// "Aurora Developer", never "canary").
  public enum DeveloperStubLayout {
    public static let defaultStubName = "Aurora Developer"
    public static let maxStubNameBytes = 64

    /// Trims and validates a user-supplied APFS Startup Options volume name.
    /// Returns nil when empty or containing path/control characters.
    public static func sanitizedStubName(_ raw: String?) -> String? {
      guard let raw else { return nil }
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, trimmed.utf8.count <= maxStubNameBytes else { return nil }
      let forbidden: Set<Character> = ["/", ":", "\\", "\0"]
      guard !trimmed.contains(where: { forbidden.contains($0) || $0.isNewline }) else {
        return nil
      }
      return trimmed
    }
  }
#endif
