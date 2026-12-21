import Foundation

/// Phase lines keep the macOS installer's `phase=... wall_ns=...` form, carry
/// no free text, and the saved log keeps other sessions and stays bounded.
@main struct Check {
  static func main() throws {
    var now: TimeInterval = 100
    let boot = Date(timeIntervalSince1970: 1_000_000)
    var wallNow = Date(timeIntervalSince1970: 1_000_042.5)
    let timing = RecoveryTiming(
      session: "abcd1234", clock: { now }, wall: { wallNow }, bootTime: boot)
    var sunk: [String] = []
    timing.sink = { sunk.append($0) }

    timing.launched()
    precondition(
      timing.sessionLines[0].hasSuffix(
        "session=abcd1234 event=launch since_launch_s=0.000 since_boot_s=42.500 boot=1970-01-12T13:46:40.000Z"
      ), "launch line: \(timing.sessionLines[0])")

    now = 101.25
    timing.mark("Window Shown!")
    precondition(
      timing.sessionLines[1].hasSuffix("event=window_shown_ since_launch_s=1.250"),
      "milestone names are cleaned: \(timing.sessionLines[1])")

    timing.measure("verify") { now += 0.5 }
    precondition(
      timing.sessionLines[2].hasSuffix(
        "phase=verify wall_ns=500000000 completed=true since_launch_s=1.750"),
      "measured phase: \(timing.sessionLines[2])")

    struct Stop: Error {}
    do {
      try timing.measure("enroll_kmutil") {
        now += 2
        throw Stop()
      }
      preconditionFailure("the error must pass through")
    } catch is Stop {}
    precondition(
      timing.sessionLines[3].contains("phase=enroll_kmutil wall_ns=2000000000 completed=false"),
      "a failed phase is recorded as not completed: \(timing.sessionLines[3])")

    timing.begin("wait_for_install")
    now += 10
    timing.end("wait_for_install")
    timing.end("never_started")
    precondition(timing.sessionLines.count == 5, "an unopened phase adds nothing")
    precondition(
      timing.sessionLines[4].contains("phase=wait_for_install wall_ns=10000000000 completed=true"),
      "begin/end: \(timing.sessionLines[4])")
    precondition(
      sunk.count == 5 && sunk.allSatisfy { $0.hasPrefix("performance: ") },
      "every line reaches the Installer Log: \(sunk)")

    // Saving keeps earlier sessions, replaces this session's earlier save,
    // and stays within the size limit at a line boundary.
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "aurora-recovery-timing-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("aurora/logs/recovery-timing.log")
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("old session=00000000 event=launch\n".utf8).write(to: file)
    precondition(timing.save(to: file), "save")
    wallNow = wallNow.addingTimeInterval(5)
    timing.mark("restart_requested")
    precondition(timing.save(to: file), "second save")
    let saved = try String(contentsOf: file, encoding: .utf8)
      .split(separator: "\n").map(String.init)
    precondition(saved.count == 7, "one earlier line and six of this session: \(saved)")
    precondition(saved[0] == "old session=00000000 event=launch", "earlier session kept")
    precondition(saved[6].contains("event=restart_requested"), "latest line last")

    let long = (0..<100).map { "line \($0) " + String(repeating: "x", count: 40) }
    let cut = RecoveryTiming.merged(existing: "", session: long, limit: 1000)
    precondition(cut.utf8.count <= 1000, "bounded: \(cut.utf8.count)")
    precondition(
      cut.hasPrefix("line ")
        && cut.hasSuffix("line 99 " + String(repeating: "x", count: 40) + "\n"),
      "cut at a line boundary, newest kept")
    print("PASS Recovery phase timing lines, failure marking, saving and size limit")
  }
}
