#if os(macOS)
  import Foundation
  import AuroraAppleInstallerTrustCore

  /// Consumes the advisory journal stream the helper forwards while the engine
  /// runs, and turns it into display state.
  ///
  /// Two rules keep this display-only:
  /// 1. Every mutation is re-validated with the public
  ///    `validateEngineTranscript(_:)`, the same decoder the authoritative
  ///    post-run path uses; nothing is displayed that the trust core rejected.
  /// 2. A validation failure sets `degraded` and freezes the last good state.
  ///    It never throws, never fails the install, and never cancels anything —
  ///    the authoritative outcome still arrives on the XPC reply path.
  public struct LiveInstallJournalModel: Sendable {
    public static let stagePhases = [
      "apfs_preparation", "stub_and_esp", "awaiting_recovery",
    ]

    private static let phaseOrder = [
      "preflight": 0,
      "apfs_preparation": 1,
      "stub_and_esp": 2,
      "awaiting_recovery": 3,
      "boot_policy": 4,
      "media_handoff": 5,
      // A recorded journal phase name; it predates the Aurora name.
      "omarchy_install": 6,
    ]

    public private(set) var raw = Data()
    public private(set) var degraded = false
    public private(set) var checkpoints = [ValidatedEngineCheckpoint]()
    public private(set) var completion: EngineCompletionOutcome?
    public private(set) var lastEventName: String?
    public private(set) var feed = [JournalFeedLine]()
    /// The preparation step under way, an index into
    /// `PlainLanguage.installPreparationSteps`.
    public private(set) var preparationStep = 0
    /// Short live detail for the active step, such as APFS resize progress.
    /// Advisory display text only: it never alters trust-validated journal state.
    public private(set) var statusDetail: String?
    /// When the active APFS preparation step ("Making room on the disk") began.
    public private(set) var makingRoomStartedAt: Date?

    public init() {}

    /// Updates the advisory secondary detail shown under the active step.
    public mutating func updateStatusDetail(_ detail: String?) {
      let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
      statusDetail = trimmed?.isEmpty == false ? trimmed : nil
    }

    /// Moves the preparation on to `step`. Steps only move forward, so a late
    /// report never undoes a later step.
    public mutating func prepare(step: Int) {
      preparationStep = max(
        preparationStep, min(max(step, 0), PlainLanguage.installPreparationSteps.count - 1))
    }

    /// A step the helper reported starting. Steps outside the preparation,
    /// and steps this app doesn't know, change nothing.
    public mutating func prepare(helperStep name: String) {
      guard let step = PlainLanguage.installPreparationStep(forHelperStep: name) else { return }
      prepare(step: step)
    }

    /// Whether the checks are still under way: the helper hasn't written the
    /// installation's first journal record.
    public var isPreparing: Bool { raw.isEmpty && completion == nil }

    /// Whether this run resets Linux in place, keeping Stage 1. The session
    /// sets it from the approved plan before the run starts, so the list of
    /// steps is known from the first moment.
    public var preservesStage1 = false
    /// Whether this run only stages a new boot loader, on Reset's plan.
    public var updatesBootLoader = false

    /// Every step of the run, in order: the checks made before anything
    /// changes, then the stages that change the disk. One fixed list for the
    /// whole run; the Install screen never swaps it for another.
    public var stepLabels: [String] {
      if updatesBootLoader { return PlainLanguage.bootLoaderUpdateSteps }
      return preservesStage1 || isPreservedReset
        ? PlainLanguage.resetSteps : PlainLanguage.installSteps
    }

    /// The step under way in `stepLabels`.
    public var stepIndex: Int {
      isPreparing
        ? PlainLanguage.installStep(forPreparationCheck: preparationStep)
        : PlainLanguage.installCheckSteps + stageIndex
    }

    /// 1 for each step in `stepLabels` that is done, otherwise 0.
    public var stepFractions: [Double] {
      (0..<PlainLanguage.installCheckSteps).map { $0 < stepIndex ? 1 : 0 } + stageFractions
    }

    public var currentPhase: String? {
      if let highest = checkpoints.max(by: { left, right in
        (Self.phaseOrder[left.phase] ?? -1) < (Self.phaseOrder[right.phase] ?? -1)
      }) {
        return highest.phase
      }
      return nil
    }

    private var isPreservedReset: Bool {
      lastEventName == "preserved_reinstall_started"
        || checkpoints.contains { $0.phase == "preserved_reinstall" }
    }

    /// Whether the active step is making room on the disk (APFS preparation).
    public var isMakingRoomOnDisk: Bool {
      let labels = stepLabels
      let index = stepIndex
      let fractions = stepFractions
      guard labels.indices.contains(index) else { return false }
      let completed = fractions.indices.contains(index) && fractions[index] >= 1
      return !completed && labels[index] == PlainLanguage.installMakingRoomStep
    }

    public mutating func consume(_ chunk: Data, at date: Date = Date()) {
      guard !chunk.isEmpty else {
        return
      }
      if !raw.isEmpty, Self.beginsAtFirstSequence(chunk) {
        raw = chunk
      } else {
        raw.append(chunk)
      }
      revalidate(at: date)
    }

    public mutating func reset() {
      raw = Data()
      degraded = false
      checkpoints = []
      completion = nil
      lastEventName = nil
      feed = []
      preparationStep = 0
      statusDetail = nil
      makingRoomStartedAt = nil
      preservesStage1 = false
      updatesBootLoader = false
    }

    /// The number of the stage currently being worked on (0-based), derived
    /// from the highest checkpoint reached plus the last started event.
    public var stageIndex: Int {
      if isPreservedReset { return 0 }
      let completedStages = Self.stagePhases.filter { phase in
        checkpoints.contains { $0.phase == phase }
      }.count
      if completion != nil {
        return max(0, Self.stagePhases.count - 1)
      }
      return min(completedStages, Self.stagePhases.count - 1)
    }

    public var stageFractions: [Double] {
      if isPreservedReset { return [completion == nil ? 0 : 1] }
      return Self.stagePhases.map { phase in
        checkpoints.contains { $0.phase == phase } ? 1 : 0
      }
    }

    /// The most recent thing the engine actually reported: the phase of the
    /// last started event when it is at or beyond the last checkpoint,
    /// otherwise the last completed checkpoint's phase.
    public var phaseTitle: String {
      if isPreservedReset {
        return checkpoints.contains { $0.identifier == "preserved-install-written" }
          ? "Finishing reset…" : "Resetting Linux…"
      }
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
      return PlainLanguage.installPreparing
    }

    public func display(startedAt: Date) -> InstallProgressDisplay {
      InstallProgressDisplay(
        phaseTitle: phaseTitle,
        stepIndex: stepIndex,
        stepFractions: stepFractions,
        stepLabels: stepLabels,
        feed: feed,
        degraded: degraded,
        startedAt: startedAt,
        statusDetail: completion == nil ? statusDetail : nil,
        makingRoomStartedAt: isMakingRoomOnDisk ? makingRoomStartedAt : nil
      )
    }

    private mutating func revalidate(at date: Date) {
      guard raw.last == 0x0A else {
        degraded = true
        return
      }
      guard
        let validated = try? AppleInstallerTrustCore()
          .validateEngineTranscript(raw)
      else {
        degraded = true
        return
      }
      degraded = false
      checkpoints = validated.checkpoints
      completion = validated.completion
      rebuildFeed()
      if isMakingRoomOnDisk {
        if makingRoomStartedAt == nil {
          makingRoomStartedAt = date
        }
      } else {
        makingRoomStartedAt = nil
      }
    }

    private mutating func rebuildFeed() {
      var lines = [JournalFeedLine]()
      var lastEvent: String?
      for (index, line) in Self.lines(in: raw).enumerated() {
        guard let envelope = Self.envelope(line) else {
          continue
        }
        switch envelope.type {
        case "event":
          guard let name = envelope.name else { continue }
          lastEvent = name
          lines.append(
            JournalFeedLine(
              id: index,
              kind: .event,
              text: PlainLanguage.eventSummary(name)
            )
          )
        case "checkpoint":
          guard let identifier = envelope.identifier else { continue }
          let evidence =
            envelope.evidenceDigest.map {
              " · verification \(PlainLanguage.shortDigest($0))"
            } ?? ""
          lines.append(
            JournalFeedLine(
              id: index,
              kind: .checkpoint,
              text: PlainLanguage.checkpointSummary(identifier) + " ✓" + evidence
            )
          )
        case "completion":
          guard let outcome = envelope.outcome else { continue }
          lines.append(
            JournalFeedLine(
              id: index,
              kind: .completion,
              text: "Result: "
                + outcome.replacingOccurrences(
                  of: "_",
                  with: " "
                )
            )
          )
        default:
          continue
        }
      }
      feed = lines
      lastEventName = lastEvent
    }

    private static func phase(forEvent event: String?) -> String? {
      switch event {
      case "apfs_preparation_started": "apfs_preparation"
      case "stub_and_esp_started": "stub_and_esp"
      case "recovery_handoff_started": "awaiting_recovery"
      default: nil
      }
    }

    private static func beginsAtFirstSequence(_ chunk: Data) -> Bool {
      guard let first = lines(in: chunk).first,
        let envelope = envelope(first)
      else {
        return false
      }
      return envelope.sequence == 1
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

    private static func envelope(_ line: Data) -> JournalEnvelope? {
      guard
        let object = try? JSONSerialization.jsonObject(with: line)
          as? [String: Any]
      else {
        return nil
      }
      let payload = object["payload"] as? [String: Any]
      return JournalEnvelope(
        sequence: object["sequence"] as? Int,
        type: object["type"] as? String ?? "",
        name: payload?["name"] as? String,
        identifier: payload?["identifier"] as? String,
        evidenceDigest: payload?["evidence_digest"] as? String,
        outcome: payload?["outcome"] as? String
      )
    }

    private struct JournalEnvelope {
      let sequence: Int?
      let type: String
      let name: String?
      let identifier: String?
      let evidenceDigest: String?
      let outcome: String?
    }
  }
#endif
