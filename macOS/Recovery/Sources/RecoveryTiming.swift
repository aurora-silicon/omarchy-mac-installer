import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Where Recovery spends its time: one line per finished phase or milestone,
/// in the macOS installer's `performance: phase=... wall_ns=...` form, so a
/// run's Recovery step can be compared with its macOS step and its first boot.
///
/// The lines carry phase names, durations and wall-clock times only: never
/// command output, user names, passwords or volume identifiers.
final class RecoveryTiming {
  static let shared = RecoveryTiming()

  /// What the timing log keeps of earlier sessions; older lines are dropped.
  static let maximumBytes = 64 * 1024

  private let lock = NSLock()
  private let session: String
  private let start: TimeInterval
  private let clock: () -> TimeInterval
  private let wall: () -> Date
  private let bootTime: Date?
  private var lines: [String] = []
  private var open: [String: TimeInterval] = [:]
  /// Each new line, for the Installer Log.
  var sink: ((String) -> Void)?

  init(
    session: String = String(UUID().uuidString.prefix(8)).lowercased(),
    clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    wall: @escaping () -> Date = { Date() },
    bootTime: Date? = RecoveryTiming.kernelBootTime()
  ) {
    self.session = session
    self.clock = clock
    self.wall = wall
    self.bootTime = bootTime
    start = clock()
  }

  /// When this Recovery's kernel started, so the first line shows how long
  /// recoveryOS took to open the app.
  static func kernelBootTime() -> Date? {
    #if canImport(Darwin)
      var value = timeval()
      var size = MemoryLayout<timeval>.size
      var name: [Int32] = [CTL_KERN, KERN_BOOTTIME]
      guard sysctl(&name, 2, &value, &size, nil, 0) == 0, value.tv_sec > 0 else { return nil }
      let seconds = TimeInterval(value.tv_sec) + TimeInterval(value.tv_usec) / 1e6
      return Date(timeIntervalSince1970: seconds)
    #else
      return nil
    #endif
  }

  static func isoTime(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(identifier: "UTC")
    return formatter.string(from: date)
  }

  /// Only names made of letters, digits and `_` reach the log.
  static func clean(_ name: String) -> String {
    let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789_")
    let lowered = name.lowercased().map { allowed.contains($0) ? $0 : "_" }
    return String(lowered.prefix(48))
  }

  private func record(_ text: String) {
    let line = "\(Self.isoTime(wall())) session=\(session) \(text)"
    lock.lock()
    lines.append(line)
    let sink = self.sink
    lock.unlock()
    sink?("performance: " + text)
  }

  /// The first line of a session: how long recoveryOS ran before the app
  /// started, when the kernel reports its start time.
  func launched() {
    let now = wall()
    var text = "event=launch since_launch_s=0.000"
    if let bootTime, now >= bootTime {
      text += String(format: " since_boot_s=%.3f", now.timeIntervalSince(bootTime))
      text += " boot=\(Self.isoTime(bootTime))"
    }
    record(text)
  }

  /// A moment worth placing on the timeline, such as a button press.
  func mark(_ milestone: String) {
    let elapsed = clock() - start
    record("event=\(Self.clean(milestone)) since_launch_s=" + String(format: "%.3f", elapsed))
  }

  /// Opens a phase that another call finishes, such as a wait for the person.
  func begin(_ phase: String) {
    let now = clock()
    lock.lock()
    open[Self.clean(phase)] = now
    lock.unlock()
  }

  /// Closes a phase `begin` opened; a phase never opened is ignored.
  func end(_ phase: String, completed: Bool = true) {
    let name = Self.clean(phase)
    let now = clock()
    lock.lock()
    let started = open.removeValue(forKey: name)
    lock.unlock()
    guard let started else { return }
    finish(name, from: started, to: now, completed: completed)
  }

  /// Times `body` as `phase`; a thrown error ends it with `completed=false`.
  @discardableResult
  func measure<T>(_ phase: String, _ body: () throws -> T) rethrows -> T {
    let started = clock()
    do {
      let value = try body()
      finish(Self.clean(phase), from: started, to: clock(), completed: true)
      return value
    } catch {
      finish(Self.clean(phase), from: started, to: clock(), completed: false)
      throw error
    }
  }

  private func finish(_ name: String, from: TimeInterval, to: TimeInterval, completed: Bool) {
    let nanoseconds = UInt64(max(0, to - from) * 1e9)
    record(
      "phase=\(name) wall_ns=\(nanoseconds) completed=\(completed) since_launch_s="
        + String(format: "%.3f", to - start))
  }

  /// This session's lines, oldest first.
  var sessionLines: [String] {
    lock.lock()
    defer { lock.unlock() }
    return lines
  }

  /// `existing` followed by this session's lines, cut at a line boundary to
  /// the last `maximumBytes`.
  static func merged(existing: String, session: [String], limit: Int = maximumBytes) -> String {
    var text = existing
    if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
    for line in session { text += line + "\n" }
    var bytes = Array(text.utf8)
    if bytes.count > limit {
      bytes = Array(bytes.suffix(limit))
      if let newline = bytes.firstIndex(of: UInt8(ascii: "\n")) {
        bytes = Array(bytes[(newline + 1)...])
      }
    }
    return String(decoding: bytes, as: UTF8.self)
  }

  /// Adds this session's lines to the log at `url`, replacing the lines an
  /// earlier save of this session wrote. Best effort: timing never stops setup.
  @discardableResult
  func save(to url: URL) -> Bool {
    let marker = " session=\(session) "
    let previous = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    let others = previous.split(separator: "\n", omittingEmptySubsequences: true)
      .filter { !$0.contains(marker) }
      .joined(separator: "\n")
    let text = Self.merged(existing: others, session: sessionLines)
    do {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: url, options: .atomic)
      return true
    } catch {
      return false
    }
  }
}
