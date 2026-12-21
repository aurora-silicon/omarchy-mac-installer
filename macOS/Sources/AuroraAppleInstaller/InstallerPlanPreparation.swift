#if os(macOS)
  import Foundation

  public enum InstallerPlanPreparationError:
    Error, Equatable, Sendable
  {
    case unsupportedDevice(String)
    case inventoryUnavailable
    case freshInspectionRequired
    case engineVersionUnavailable
    case preservedReinstallUnavailable
    /// The space chosen on the Partitions screen is gone, changed, or would
    /// reach an installation that stays.
    case targetUnavailable
    /// This Mac's boot firmware is older than every OS firmware the release
    /// allows; it must update to this macOS version first.
    case macOSUpdateRequired(version: String)
    /// This Mac runs the macOS the release needs, but its boot firmware or
    /// Recovery is older than the release's entry: `check` names which, with
    /// the version this Mac has and the one needed.
    case firmwareBelowRelease(version: String, check: String, detected: String, required: String)
    /// No compatible boot firmware could be selected for this Mac.
    case firmwareUnavailable
    /// The firmware this Mac needs comes only as an OTA update archive this
    /// installer cannot prepare: one whose Recovery image patches an earlier
    /// one.
    case firmwareArchiveUnsupported(version: String)
    /// This Mac boots a Mach-O Stage 1, and the release's metadata says its
    /// images don't carry one, or the Stage 2 it loads, for this Mac.
    case releaseLacksMachOStartup
    /// A developer's macOS stub override can't be used on this Mac.
    case stubOverrideRefused(String)
  }

  public protocol InstallerPlanExecuting: Sendable {
    func plan(
      inspection: ValidatedEngineTranscript,
      request: NativePlanRequest,
      identity: NativePlanIdentity
    ) async throws -> Data
  }

  public struct InstallerPlanPreparationRequest: Sendable {
    public let host: AppleSiliconHostInspection
    public let release: PreparedInstallerRelease
    public let configuration: InstallerReleaseConfiguration
    public let inspectionTranscript: Data
    public let candidate: ValidatedEngineCandidate
    public let requestedLengthBytes: UInt64
    public let validationTime: Date
    public let previouslyAcceptedCatalog: AcceptedCatalogIdentity?
    /// A developer's macOS stub pick for a fresh installation, or `nil` for
    /// the policy's default.
    public let stubOverride: StubOverrideChoice?
    /// A developer's boot mode (`proxy-only`, `chainload`, or
    /// `install-proxy-marker`), or `nil` for a normal user installation.
    public let developerInstallMode: DeveloperInstallMode?
    /// Optional Startup Options stub name for a developer install.
    public let developerStubName: String?
    /// Optional local custom Mach-O Aura Stage 1 binary for Developer mode.
    public let developerStage1URL: URL?
    /// Optional local custom Aura Stage 2 binary for Developer mode.
    public let developerStage2URL: URL?

    public init(
      host: AppleSiliconHostInspection,
      release: PreparedInstallerRelease,
      configuration: InstallerReleaseConfiguration,
      inspectionTranscript: Data,
      candidate: ValidatedEngineCandidate,
      requestedLengthBytes: UInt64,
      validationTime: Date,
      previouslyAcceptedCatalog: AcceptedCatalogIdentity? = nil,
      stubOverride: StubOverrideChoice? = nil,
      developerInstallMode: DeveloperInstallMode? = nil,
      developerStubName: String? = nil,
      developerStage1URL: URL? = nil,
      developerStage2URL: URL? = nil
    ) {
      self.stubOverride = stubOverride
      self.developerInstallMode = developerInstallMode
      self.developerStubName = DeveloperStubLayout.sanitizedStubName(developerStubName)
      self.developerStage1URL = developerStage1URL
      self.developerStage2URL = developerStage2URL
      self.host = host
      self.release = release
      self.configuration = configuration
      self.inspectionTranscript = inspectionTranscript
      self.candidate = candidate
      self.requestedLengthBytes = requestedLengthBytes
      self.validationTime = validationTime
      self.previouslyAcceptedCatalog = previouslyAcceptedCatalog
    }
  }

  public struct PreparedInstallerPlanExecution: Sendable {
    public let review: InstallerPlanReview
    public let candidateRequest: ClosedEngineCandidateRequest
    /// The developer stub pick the plan was made with; the handoff carries it.
    public let stubOverride: StubOverrideChoice?
    /// Developer boot mode carried into the handoff package (`nil` for normal).
    public let developerInstallMode: DeveloperInstallMode?
    /// Developer stub Startup Options name (`nil` for normal).
    public let developerStubName: String?
    /// Custom Mach-O Aura Stage 1 binary carried into the handoff package.
    public let developerStage1URL: URL?
    /// Custom Aura Stage 2 binary carried into the handoff package.
    public let developerStage2URL: URL?

    fileprivate init(
      review: InstallerPlanReview,
      candidateRequest: ClosedEngineCandidateRequest,
      stubOverride: StubOverrideChoice? = nil,
      developerInstallMode: DeveloperInstallMode? = nil,
      developerStubName: String? = nil,
      developerStage1URL: URL? = nil,
      developerStage2URL: URL? = nil
    ) {
      self.review = review
      self.candidateRequest = candidateRequest
      self.stubOverride = stubOverride
      self.developerInstallMode = developerInstallMode
      self.developerStubName = developerStubName
      self.developerStage1URL = developerStage1URL
      self.developerStage2URL = developerStage2URL
    }
  }

  public struct InstallerPlanPreparationCoordinator: Sendable {
    private let trustCore: AppleInstallerTrustCore
    private let planner: any InstallerPlanExecuting
    private let reviewCoordinator: InstallerPlanReviewCoordinator

    public init() {
      trustCore = AppleInstallerTrustCore()
      planner = NativeInstallerPlanner()
      reviewCoordinator = InstallerPlanReviewCoordinator()
    }

    init(planner: any InstallerPlanExecuting) {
      trustCore = AppleInstallerTrustCore()
      self.planner = planner
      reviewCoordinator = InstallerPlanReviewCoordinator()
    }

    public func prepare(
      _ request: InstallerPlanPreparationRequest
    ) async throws -> InstallerPlanReview {
      try await prepareExecution(request).review
    }

    public func prepareExecution(
      _ request: InstallerPlanPreparationRequest
    ) async throws -> PreparedInstallerPlanExecution {
      let inspection = try trustCore.validateEngineTranscript(
        request.inspectionTranscript
      )
      let deviceIdentifier = request.host.identity.deviceIdentifier
      guard inspection.deviceIdentifier == deviceIdentifier,
        inspection.support == .supported
      else {
        throw InstallerPlanPreparationError.unsupportedDevice(
          deviceIdentifier
        )
      }
      guard let inventory = inspection.inventory else {
        throw InstallerPlanPreparationError.inventoryUnavailable
      }
      guard inspection.plan == nil, inspection.checkpoints.isEmpty,
        inspection.completion == nil
      else { throw InstallerPlanPreparationError.freshInspectionRequired }
      guard let engineVersion = request.release.assets.installer.engineVersion
      else {
        throw InstallerPlanPreparationError.engineVersionUnavailable
      }

      let planRequest = try NativePlanRequest(
        inventory: inventory,
        candidate: request.candidate,
        requestedLengthBytes: request.requestedLengthBytes
      )
      let planIdentity = try NativePlanIdentity(
        engineVersion: engineVersion,
        installer: request.release.assets.installer
      )
      let planningTranscript = try await planner.plan(
        inspection: inspection, request: planRequest, identity: planIdentity)
      let review = try reviewCoordinator.prepare(
        InstallerPlanReviewRequest(
          host: request.host,
          release: request.release,
          configuration: request.configuration,
          planningTranscript: planningTranscript,
          validationTime: request.validationTime,
          previouslyAcceptedCatalog: request.previouslyAcceptedCatalog
        )
      )
      let candidateRequest = ClosedEngineCandidateRequest(
        planningTranscript: planningTranscript,
        catalogPayload: request.release.catalogDocuments.payload,
        catalogSignature: request.release.catalogDocuments.signature,
        trustRoot: request.configuration.trustRoot,
        validationTime: request.validationTime,
        previouslyAcceptedCatalog: request.previouslyAcceptedCatalog,
        minimumCatalogSequence: request.release.minimumCatalogSequence
      )
      let isFresh = planRequest.candidateKind != "reinstall"
      return PreparedInstallerPlanExecution(
        review: review,
        candidateRequest: candidateRequest,
        stubOverride: isFresh ? request.stubOverride : nil,
        developerInstallMode: isFresh ? request.developerInstallMode : nil,
        developerStubName: isFresh ? request.developerStubName : nil,
        developerStage1URL: request.developerStage1URL,
        developerStage2URL: isFresh ? request.developerStage2URL : nil
      )
    }
  }
#endif
