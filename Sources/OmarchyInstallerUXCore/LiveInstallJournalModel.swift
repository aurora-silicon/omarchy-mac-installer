#if os(macOS)
  import Foundation
  import OmarchyAppleInstallerTrustCore

  /// Consumes the advisory journal stream the helper forwards while the engine
  /// runs, and turns it into display state.
  ///
  /// Two rules keep this display-only:
  /// 1. Every newly appended line is incrementally validated with
  ///    `EngineTranscriptStreamDecoder`, sharing the exact contract rules of
  ///    the authoritative `validateEngineTranscript(_:)` post-run path without
  ///    re-decoding earlier lines on every chunk.
  /// 2. A validation failure sets `degraded` and freezes the last good state.
  ///    It never throws, never fails the install, and never cancels anything —
  ///    the authoritative outcome still arrives on the XPC reply path.
  public struct LiveInstallJournalModel: Sendable {
    public static let stagePhases = [
      "apfs_preparation", "stub_and_esp", "awaiting_recovery",
    ]

    private static let phaseOrder = [
      "preflight": 0,
      "existing_removal": 1,
      "apfs_preparation": 2,
      "stub_and_esp": 3,
      "awaiting_recovery": 4,
      "boot_policy": 5,
      "media_handoff": 6,
      "omarchy_install": 7,
    ]

    public private(set) var raw = Data()
    public private(set) var degraded = false
    public private(set) var checkpoints = [ValidatedEngineCheckpoint]()
    public private(set) var completion: EngineCompletionOutcome?
    public private(set) var lastEventName: String?
    public private(set) var planCandidateKind: String?
    public private(set) var shrinkStartedAt: Date?
    public private(set) var totalShrinkSeconds: TimeInterval = 0
    public private(set) var feed = [JournalFeedLine]()

    private var streamDecoder = EngineTranscriptStreamDecoder()
    private var pendingFragment = Data()
    private var pendingSequenceReset = false
    private var hasPermanentCorruption = false
    private var shrinkStartedMonotonic: TimeInterval?

    /// Total number of transcript lines decoded by the incremental validator
    /// since initialization or the most recent reset/sequence-1 replay.
    public var decodedLineCount: Int {
      streamDecoder.decodedLineCount
    }

    public init() {}

    public var currentPhase: String? {
      if let highest = checkpoints.max(by: { left, right in
        (Self.phaseOrder[left.phase] ?? -1) < (Self.phaseOrder[right.phase] ?? -1)
      }) {
        return highest.phase
      }
      return nil
    }

    public mutating func consume(
      _ chunk: Data,
      at now: Date = Date(),
      monotonicNow: TimeInterval? = nil
    ) {
      guard !chunk.isEmpty else {
        return
      }
      let monotonic = monotonicNow ?? now.timeIntervalSinceReferenceDate

      if !raw.isEmpty, Self.beginsAtFirstSequence(chunk) {
        raw = chunk
        pendingFragment = Data()
        pendingSequenceReset = false
        hasPermanentCorruption = false
        consumeFreshTranscript(chunk, at: now, monotonicNow: monotonic)
        return
      }

      raw.append(chunk)
      guard !hasPermanentCorruption else {
        degraded = true
        return
      }

      let combined: Data
      if pendingFragment.isEmpty {
        combined = chunk
      } else {
        var merged = pendingFragment
        merged.append(chunk)
        combined = merged
      }

      guard combined.last == 0x0A else {
        pendingFragment = combined
        degraded = true
        return
      }
      pendingFragment = Data()

      if pendingSequenceReset {
        pendingSequenceReset = false
        consumeFreshTranscript(combined, at: now, monotonicNow: monotonic)
        return
      }

      do {
        let records = try streamDecoder.append(combined)
        degraded = false
        apply(records, at: now, monotonicNow: monotonic)
      } catch {
        degraded = true
        hasPermanentCorruption = true
      }
    }

    public mutating func reset() {
      raw = Data()
      degraded = false
      checkpoints = []
      completion = nil
      lastEventName = nil
      planCandidateKind = nil
      shrinkStartedAt = nil
      shrinkStartedMonotonic = nil
      totalShrinkSeconds = 0
      feed = []
      streamDecoder.reset()
      pendingFragment = Data()
      pendingSequenceReset = false
      hasPermanentCorruption = false
    }

    /// True while a resize plan is actively shrinking macOS (`apfs_preparation_started`
    /// emitted, `apfs-target-prepared` not yet reached, and no completion).
    public var isShrinkingMacOS: Bool {
      planCandidateKind == "resize"
        && lastEventName == "apfs_preparation_started"
        && !checkpoints.contains(where: { $0.identifier == "apfs-target-prepared" })
        && completion == nil
    }

    public var stageFractions: [Double] {
      Self.stagePhases.map { phase in
        checkpoints.contains { $0.phase == phase } ? 1 : 0
      }
    }

    /// The most recent thing the engine actually reported: the phase of the
    /// last started event when it is at or beyond the last checkpoint,
    /// otherwise the last completed checkpoint's phase.
    public var phaseTitle: String {
      let eventPhase = Self.phase(forEvent: lastEventName)
      let checkpointPhase = currentPhase
      let eventOrder = eventPhase.flatMap { Self.phaseOrder[$0] } ?? -1
      let checkpointOrder = checkpointPhase.flatMap { Self.phaseOrder[$0] } ?? -1

      if completion != nil {
        return PlainLanguage.installPhaseTitle(
          forPhase: checkpointPhase ?? eventPhase
        )
      }
      if let eventPhase, eventOrder >= checkpointOrder {
        return PlainLanguage.installPhaseTitle(forPhase: eventPhase)
      }
      if let checkpointPhase {
        return PlainLanguage.installPhaseTitle(forPhase: checkpointPhase)
      }
      return PlainLanguage.installPhaseTitle(forPhase: "preflight")
    }

    public func display(startedAt: Date) -> InstallProgressDisplay {
      InstallProgressDisplay(
        phaseTitle: phaseTitle,
        stageFractions: stageFractions,
        feed: feed,
        degraded: degraded,
        startedAt: startedAt,
        isShrinkingMacOS: isShrinkingMacOS,
        shrinkStartedAt: shrinkStartedAt
      )
    }

    private mutating func consumeFreshTranscript(
      _ data: Data,
      at now: Date,
      monotonicNow: TimeInterval
    ) {
      guard data.last == 0x0A else {
        pendingFragment = data
        pendingSequenceReset = true
        degraded = true
        return
      }
      var freshDecoder = EngineTranscriptStreamDecoder()
      do {
        let records = try freshDecoder.append(data)
        streamDecoder = freshDecoder
        degraded = false
        hasPermanentCorruption = false
        checkpoints = []
        completion = nil
        lastEventName = nil
        planCandidateKind = nil
        shrinkStartedAt = nil
        shrinkStartedMonotonic = nil
        totalShrinkSeconds = 0
        feed = []
        apply(records, at: now, monotonicNow: monotonicNow)
      } catch {
        degraded = true
        hasPermanentCorruption = true
      }
    }

    private mutating func apply(
      _ records: [ValidatedEngineJournalRecord],
      at now: Date,
      monotonicNow: TimeInterval
    ) {
      for entry in records {
        let lineIndex = Int(entry.sequence - 1)
        switch entry.record {
        case .inspection, .inventory:
          break
        case .plan(let plan):
          planCandidateKind = plan.candidateKind
        case .event(_, let name):
          lastEventName = name
          feed.append(
            JournalFeedLine(
              id: lineIndex,
              kind: .event,
              text: PlainLanguage.eventSummary(name)
            )
          )
        case .checkpoint(let checkpoint):
          checkpoints.append(checkpoint)
          let evidence = " · verification \(PlainLanguage.shortDigest(checkpoint.evidenceDigest))"
          feed.append(
            JournalFeedLine(
              id: lineIndex,
              kind: .checkpoint,
              text: PlainLanguage.checkpointSummary(checkpoint.identifier) + " ✓" + evidence
            )
          )
        case .completion(let outcome):
          completion = outcome
          feed.append(
            JournalFeedLine(
              id: lineIndex,
              kind: .completion,
              text: "Result: "
                + outcome.rawValue.replacingOccurrences(
                  of: "_",
                  with: " "
                )
            )
          )
        }
      }

      if isShrinkingMacOS {
        if shrinkStartedAt == nil {
          shrinkStartedAt = now
          shrinkStartedMonotonic = monotonicNow
        }
      } else if let startedMonotonic = shrinkStartedMonotonic {
        totalShrinkSeconds += max(0, monotonicNow - startedMonotonic)
        shrinkStartedAt = nil
        shrinkStartedMonotonic = nil
      }
    }

    private static func phase(forEvent event: String?) -> String? {
      switch event {
      case "existing_removal_started": "existing_removal"
      case "apfs_preparation_started": "apfs_preparation"
      case "stub_and_esp_started": "stub_and_esp"
      case "recovery_handoff_started": "awaiting_recovery"
      default: nil
      }
    }

    private static func beginsAtFirstSequence(_ chunk: Data) -> Bool {
      guard let first = firstNonEmptyLine(in: chunk),
        let object = try? JSONSerialization.jsonObject(with: first) as? [String: Any],
        let sequence = object["sequence"] as? Int
      else {
        return false
      }
      return sequence == 1
    }

    private static func firstNonEmptyLine(in data: Data) -> Data? {
      var start = data.startIndex
      while start < data.endIndex {
        if let newline = data[start...].firstIndex(of: 0x0A) {
          if newline > start {
            return Data(data[start..<newline])
          }
          start = data.index(after: newline)
        } else {
          return Data(data[start...])
        }
      }
      return nil
    }

    /// Newline-delimited records without their terminators. Empty lines are
    /// skipped; a trailing record with no newline is still returned.
    public static func lines(in data: Data) -> [Data] {
      var result = [Data]()
      var start = data.startIndex
      while let newline = data[start...].firstIndex(of: 0x0A) {
        if newline > start {
          result.append(Data(data[start..<newline]))
        }
        start = data.index(after: newline)
      }
      if start < data.endIndex {
        result.append(Data(data[start...]))
      }
      return result
    }
  }

  /// Incrementally parsed live-journal state shared between the execution
  /// environment (for monotonic shrink-duration tracking) and `InstallerSession`
  /// (for UI progress rendering) so each appended chunk is decoded once.
  public struct LiveInstallJournalUpdate: Sendable {
    public let model: LiveInstallJournalModel

    public init(model: LiveInstallJournalModel) {
      self.model = model
    }
  }

  /// Thread-safe single-parser journal stream that decodes incoming chunks once
  /// incrementally and shares parsed snapshots with UI consumers while tracking
  /// monotonic APFS shrink duration.
  public final class LiveInstallJournalStream: @unchecked Sendable {
    private let lock = NSLock()
    private var model = LiveInstallJournalModel()

    public init() {}

    @discardableResult
    public func consume(
      _ chunk: Data,
      at now: Date = Date(),
      monotonicNow: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> LiveInstallJournalUpdate {
      lock.withLock {
        model.consume(chunk, at: now, monotonicNow: monotonicNow)
        return LiveInstallJournalUpdate(model: model)
      }
    }

    public var snapshot: LiveInstallJournalModel {
      lock.withLock { model }
    }

    public var totalShrinkSeconds: TimeInterval {
      lock.withLock { model.totalShrinkSeconds }
    }
  }
#endif
