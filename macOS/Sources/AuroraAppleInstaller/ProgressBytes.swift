#if os(macOS)
  /// Download readouts such as "4.1 GB of 5.3 GB" or "850 MB of 5.3 GB".
  ///
  /// Decimal units (1 GB = 1,000,000,000 bytes), like every other size the
  /// installer shows. Each number picks its own unit: below 1 GB whole
  /// megabytes, from 1 GB gigabytes with one decimal. The total is rounded;
  /// the part done is rounded down, so the readout never shows the full
  /// size while the bar is still short of the end.
  public enum ProgressBytes {
    private static let gb: UInt64 = 1_000_000_000
    private static let mb: UInt64 = 1_000_000
    private static let kb: UInt64 = 1_000

    /// "<done> of <total>". When `total` is 0 (unknown), shows only the
    /// downloaded amount. Once `completed` reaches a non-zero `total`, both
    /// read the same.
    public static func text(completed: UInt64, total: UInt64) -> String {
      guard total > 0 else { return amount(completed, roundingDown: true) }
      let totalText = amount(total, roundingDown: false)
      guard completed < total else { return "\(totalText) of \(totalText)" }
      // Next to a total of a megabyte or more, the first kilobytes read "0 MB".
      var doneText =
        completed < mb && total >= mb ? "0 MB" : amount(completed, roundingDown: true)
      // A total that rounds down (5.04 GB -> "5.0 GB") could otherwise meet
      // the part done (5.01 GB -> "5.0 GB") before the download finishes.
      if doneText == totalText { doneText = amountJustBelow(completed) }
      return "\(doneText) of \(totalText)"
    }

    /// One amount in the readout's units.
    public static func amount(_ value: UInt64, roundingDown: Bool) -> String {
      func scaled(_ unit: UInt64) -> UInt64 {
        roundingDown ? value / unit : (value + unit / 2) / unit
      }
      if value >= gb {
        let tenths = scaled(gb / 10)
        return "\(tenths / 10).\(tenths % 10) GB"
      }
      if value >= mb {
        let megabytes = scaled(mb)
        // 999.6 MB rounds to a gigabyte, not "1000 MB".
        return megabytes >= 1_000 ? "1.0 GB" : "\(megabytes) MB"
      }
      if value >= kb {
        let kilobytes = scaled(kb)
        return kilobytes >= 1_000 ? "1 MB" : "\(kilobytes) KB"
      }
      return "\(value) bytes"
    }

    /// The part done, one step (0.1 GB, 1 MB or 1 KB) below its rounded-down text.
    private static func amountJustBelow(_ value: UInt64) -> String {
      if value >= gb {
        let tenths = value / (gb / 10) - 1
        return tenths < 10 ? "999 MB" : "\(tenths / 10).\(tenths % 10) GB"
      }
      if value >= mb { return "\(max(1, value / mb) - 1) MB" }
      if value >= kb { return "\(max(1, value / kb) - 1) KB" }
      return "\(value) bytes"
    }
  }
#endif
