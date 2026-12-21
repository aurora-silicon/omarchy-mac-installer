#if os(macOS)
  import Foundation

  /// A macOS tool the installer ran ended with an error. It keeps the tool's
  /// own last words from its error output, redacted, so the person sees why
  /// it stopped and not only that it did.
  struct NativeToolFailure: Error, Equatable, Sendable {
    /// What the installer was doing, such as "A new partition couldn't be created".
    let action: String
    /// The tool's file name, such as `diskutil`.
    let tool: String
    /// The exit code, or the signal number when `signaled`.
    let status: Int32
    let signaled: Bool
    /// The tool's last error lines after redaction; nil when it wrote none.
    let detail: String?

    static let detailLines = 2
    static let maximumDetailCharacters = 300

    init(action: String, tool: String, status: Int32, signaled: Bool = false, detail: String?) {
      self.action = action
      self.tool = tool
      self.status = status
      self.signaled = signaled
      self.detail = detail
    }

    /// The failure of a finished `process`, quoting what it wrote to
    /// `standardError` (or, when that is empty, to `standardOutput`).
    init(
      action: String, executable: String, process: Process, standardError: Data,
      truncated: Bool, standardOutput: Data = Data(), secrets: [Data] = []
    ) {
      let said =
        Self.detail(standardError, truncated: truncated, secrets: secrets)
        ?? Self.detail(standardOutput, truncated: false, secrets: secrets)
      self.init(
        action: action, tool: URL(fileURLWithPath: executable).lastPathComponent,
        status: process.terminationStatus,
        signaled: process.terminationReason == .uncaughtSignal, detail: said)
    }

    /// The sentence the person sees.
    var summary: String {
      let ended =
        signaled ? "\(tool) was stopped by signal \(status)" : "\(tool) stopped with code \(status)"
      return "\(action): \(ended)" + (detail.map { ": \($0)" } ?? ".")
    }

    /// The last non-empty lines of `data`, redacted like engine error output
    /// and masked for display, at most `maximumDetailCharacters` long.
    static func detail(_ data: Data, truncated: Bool, secrets: [Data] = []) -> String? {
      let text = EngineStandardErrorRedactor.redact(data, truncated: truncated, secrets: secrets)
      let lines = text.split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
      guard !lines.isEmpty else { return nil }
      let joined = masked(lines.suffix(detailLines).joined(separator: " "))
      guard joined.count > maximumDetailCharacters else { return joined }
      return "…" + joined.suffix(maximumDetailCharacters - 1)
    }

    /// Text shown on screen leaves out what identifies this Mac or its disks:
    /// UUIDs, disk identifiers and serial-number-like words. The installer
    /// log keeps the tool's own text.
    static func masked(_ text: String) -> String {
      var text = text
      for (pattern, replacement) in [
        (#"\b[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\b"#, "[UUID]"),
        (#"(?:/dev/)?(?<![A-Za-z0-9])r?disk[0-9]+(?:s[0-9]+)*\b"#, "[disk]"),
        (#"\b(?=[A-Z0-9]*[0-9])(?=[A-Z0-9]*[A-Z])[A-Z0-9]{10,12}\b"#, "[serial]"),
      ] {
        text = text.replacingOccurrences(
          of: pattern, with: replacement, options: .regularExpression)
      }
      return text
    }
  }
#endif
