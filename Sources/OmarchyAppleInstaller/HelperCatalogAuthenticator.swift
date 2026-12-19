#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation

  public enum HelperInstallerVersionPolicy: String, Codable, Equatable, Sendable {
    case failClosed = "fail_closed"
    case skipWhenUnknown = "skip_when_unknown"

    public init(_ policy: InstallerVersionPolicy) {
      switch policy {
      case .failClosed:
        self = .failClosed
      case .skipWhenUnknown:
        self = .skipWhenUnknown
      }
    }

    public var installerPolicy: InstallerVersionPolicy {
      switch self {
      case .failClosed:
        return .failClosed
      case .skipWhenUnknown:
        return .skipWhenUnknown
      }
    }
  }

  /// Signed catalog envelope forwarded by the app so the privileged helper can
  /// independently verify Ed25519 authenticity, channel isolation, rollback
  /// state, installer-version minimums, and full candidate binding against its
  /// compiled-in trust root.
  public struct HelperCatalogEnvelope: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let catalogPayload: Data
    public let catalogSignature: Data
    public let expectedChannel: String?
    public let isSealedCatalog: Bool
    public let installerVersion: String?
    public let installerVersionPolicy: HelperInstallerVersionPolicy

    public init(
      schemaVersion: Int = HelperCatalogEnvelope.currentSchemaVersion,
      catalogPayload: Data,
      catalogSignature: Data,
      expectedChannel: String?,
      isSealedCatalog: Bool = false,
      installerVersion: String? = nil,
      installerVersionPolicy: HelperInstallerVersionPolicy = .failClosed
    ) {
      self.schemaVersion = schemaVersion
      self.catalogPayload = catalogPayload
      self.catalogSignature = catalogSignature
      self.expectedChannel = expectedChannel
      self.isSealedCatalog = isSealedCatalog
      self.installerVersion = installerVersion
      self.installerVersionPolicy = installerVersionPolicy
    }

    enum CodingKeys: String, CodingKey {
      case schemaVersion = "schema_version"
      case catalogPayload = "catalog_payload"
      case catalogSignature = "catalog_signature"
      case expectedChannel = "expected_channel"
      case isSealedCatalog = "is_sealed_catalog"
      case installerVersion = "installer_version"
      case installerVersionPolicy = "installer_version_policy"
    }
  }

  public enum HelperCatalogEnvelopeCodec {
    /// Upper bound for a base64-encoded 1 MiB catalog + 64-byte signature +
    /// small JSON envelope metadata.
    public static let maximumEncodedBytes = 1_638_400

    public static func encode(_ envelope: HelperCatalogEnvelope) throws -> Data {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      let data = try encoder.encode(envelope)
      guard data.count <= maximumEncodedBytes else {
        throw HelperCatalogAuthError.invalidCatalogEnvelope
      }
      return data
    }

    public static func decode(_ data: Data) throws -> HelperCatalogEnvelope {
      guard !data.isEmpty, data.count <= maximumEncodedBytes else {
        throw HelperCatalogAuthError.invalidCatalogEnvelope
      }
      guard
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else {
        throw HelperCatalogAuthError.invalidCatalogEnvelope
      }
      let requiredKeys: Set<String> = [
        "schema_version",
        "catalog_payload",
        "catalog_signature",
        "is_sealed_catalog",
        "installer_version_policy",
      ]
      let allowedKeys = requiredKeys.union(["expected_channel", "installer_version"])
      let actualKeys = Set(object.keys)
      guard requiredKeys.isSubset(of: actualKeys), actualKeys.isSubset(of: allowedKeys) else {
        throw HelperCatalogAuthError.invalidCatalogEnvelope
      }
      let envelope: HelperCatalogEnvelope
      do {
        envelope = try JSONDecoder().decode(HelperCatalogEnvelope.self, from: data)
      } catch {
        throw HelperCatalogAuthError.invalidCatalogEnvelope
      }
      guard envelope.schemaVersion == HelperCatalogEnvelope.currentSchemaVersion,
        !envelope.catalogPayload.isEmpty,
        envelope.catalogPayload.count <= InstallerReleaseCatalogFetcher.maximumCatalogBytes,
        envelope.catalogSignature.count == InstallerReleaseCatalogFetcher.signatureBytes
      else {
        throw HelperCatalogAuthError.invalidCatalogEnvelope
      }
      return envelope
    }
  }

  public struct HelperExecutionRequest: Codable, Equatable, Sendable {
    public let format: Int
    public let operation: String
    public let planDigest: String
    public let deviceIdentifier: String
    public let storeIdentifier: String
    public let layoutDigest: String
    public let candidateKind: String
    public let sourceIdentifier: String
    public let offsetBytes: UInt64
    public let lengthBytes: UInt64
    public let engineVersion: String
    public let requiredHumanSteps: [String]

    public init(
      format: Int = 1,
      operation: String,
      planDigest: String,
      deviceIdentifier: String,
      storeIdentifier: String,
      layoutDigest: String,
      candidateKind: String,
      sourceIdentifier: String,
      offsetBytes: UInt64,
      lengthBytes: UInt64,
      engineVersion: String,
      requiredHumanSteps: [String]
    ) {
      self.format = format
      self.operation = operation
      self.planDigest = planDigest
      self.deviceIdentifier = deviceIdentifier
      self.storeIdentifier = storeIdentifier
      self.layoutDigest = layoutDigest
      self.candidateKind = candidateKind
      self.sourceIdentifier = sourceIdentifier
      self.offsetBytes = offsetBytes
      self.lengthBytes = lengthBytes
      self.engineVersion = engineVersion
      self.requiredHumanSteps = requiredHumanSteps
    }

    enum CodingKeys: String, CodingKey {
      case format
      case operation
      case planDigest = "plan_digest"
      case deviceIdentifier = "device_identifier"
      case storeIdentifier = "store_identifier"
      case layoutDigest = "layout_digest"
      case candidateKind = "candidate_kind"
      case sourceIdentifier = "source_identifier"
      case offsetBytes = "offset_bytes"
      case lengthBytes = "length_bytes"
      case engineVersion = "engine_version"
      case requiredHumanSteps = "required_human_steps"
    }
  }

  public struct HelperExecutionIdentity: Codable, Equatable, Sendable {
    public let format: Int
    public let bindingDigest: String
    public let trustRootFingerprint: String
    public let catalogSequence: UInt64
    public let catalogPayloadDigest: String
    public let planDigest: String
    public let engineDigest: String
    public let metadataDigest: String
    public let payloadDigest: String
    public let repairManifestDigest: String?

    public init(
      format: Int = 1,
      bindingDigest: String,
      trustRootFingerprint: String,
      catalogSequence: UInt64,
      catalogPayloadDigest: String,
      planDigest: String,
      engineDigest: String,
      metadataDigest: String,
      payloadDigest: String,
      repairManifestDigest: String? = nil
    ) {
      self.format = format
      self.bindingDigest = bindingDigest
      self.trustRootFingerprint = trustRootFingerprint
      self.catalogSequence = catalogSequence
      self.catalogPayloadDigest = catalogPayloadDigest
      self.planDigest = planDigest
      self.engineDigest = engineDigest
      self.metadataDigest = metadataDigest
      self.payloadDigest = payloadDigest
      self.repairManifestDigest = repairManifestDigest
    }

    enum CodingKeys: String, CodingKey {
      case format
      case bindingDigest = "binding_digest"
      case trustRootFingerprint = "trust_root_fingerprint"
      case catalogSequence = "catalog_sequence"
      case catalogPayloadDigest = "catalog_payload_digest"
      case planDigest = "plan_digest"
      case engineDigest = "engine_digest"
      case metadataDigest = "metadata_digest"
      case payloadDigest = "payload_digest"
      case repairManifestDigest = "repair_manifest_digest"
    }
  }

  public struct VerifiedImportedArtifact: Equatable, Sendable {
    public let role: String
    public let fileName: String
    public let digest: String
    public let sizeBytes: UInt64

    public init(role: String, fileName: String, digest: String, sizeBytes: UInt64) {
      self.role = role
      self.fileName = fileName
      self.digest = digest
      self.sizeBytes = sizeBytes
    }

    public init(_ imported: HardenedImportedArtifact) {
      role = imported.role
      fileName = imported.fileName
      digest = imported.digest
      sizeBytes = imported.sizeBytes
    }
  }

  public struct VerifiedImportedArtifacts: Equatable, Sendable {
    public let engine: VerifiedImportedArtifact
    public let metadata: VerifiedImportedArtifact
    public let payload: VerifiedImportedArtifact
    public let repairManifest: VerifiedImportedArtifact?

    public init(
      engine: VerifiedImportedArtifact,
      metadata: VerifiedImportedArtifact,
      payload: VerifiedImportedArtifact,
      repairManifest: VerifiedImportedArtifact? = nil
    ) {
      self.engine = engine
      self.metadata = metadata
      self.payload = payload
      self.repairManifest = repairManifest
    }
  }

  public struct ObservedLiveGeometry: Equatable, Sendable {
    public let deviceIdentifier: String
    public let systemStoreIdentifier: String
    public let layoutDigest: String
    public let candidates: [ValidatedEngineCandidate]

    public init(
      deviceIdentifier: String,
      systemStoreIdentifier: String,
      layoutDigest: String,
      candidates: [ValidatedEngineCandidate]
    ) {
      self.deviceIdentifier = deviceIdentifier
      self.systemStoreIdentifier = systemStoreIdentifier
      self.layoutDigest = layoutDigest
      self.candidates = candidates
    }

    /// Recomputes the canonical layout digest from `systemStoreIdentifier` and
    /// `candidates` (sorted identically to `omarchy_execution._validate_inventory`).
    public var computedLayoutDigest: String {
      let sorted = candidates.sorted {
        if $0.offsetBytes != $1.offsetBytes {
          return $0.offsetBytes < $1.offsetBytes
        }
        return $0.kind < $1.kind
      }
      var fields = [systemStoreIdentifier]
      for candidate in sorted {
        fields.append(contentsOf: [
          candidate.kind,
          candidate.sourceIdentifier,
          String(candidate.offsetBytes),
          String(candidate.lengthBytes),
        ])
        if ["repair", "replace"].contains(candidate.kind),
          let identity = candidate.identityDigest
        {
          fields.append(identity)
        }
      }
      return InstallerDigest.lengthPrefixedSHA256(fields).rawValue
    }
  }

  public struct ObservedLiveDeviceIdentity: Equatable, Sendable {
    public let deviceIdentifier: String
    public let systemStoreIdentifier: String

    public init(deviceIdentifier: String, systemStoreIdentifier: String) {
      self.deviceIdentifier = deviceIdentifier
      self.systemStoreIdentifier = systemStoreIdentifier
    }
  }

  public protocol LiveGeometryObserving: Sendable {
    func observeLiveGeometry(
      metadataURL: URL?,
      resolvedHardwareProfile: ResolvedBoardHardwareProfile?
    ) throws -> ObservedLiveGeometry

    func observeLiveDeviceIdentity() throws -> ObservedLiveDeviceIdentity
  }

  /// Default live macOS geometry observer backed by `IOKitHostFirmwareReader`,
  /// `StorageTopologyProbe`, and `NativeInstallPlanner`.
  public struct LiveMacGeometryObserver: LiveGeometryObserving, Sendable {
    public init() {}

    public func observeLiveGeometry(
      metadataURL: URL?,
      resolvedHardwareProfile: ResolvedBoardHardwareProfile?
    ) throws -> ObservedLiveGeometry {
      let firmware = try IOKitHostFirmwareReader().read()
      let topology = try StorageTopologyProbe().probe()
      let metadata: InstallerPayloadMetadata
      if let metadataURL {
        metadata = try InstallerPayloadMetadata.load(from: metadataURL)
      } else {
        metadata = .bundledDefault
      }
      let output = try NativeInstallPlanner(signedHardwareProfile: resolvedHardwareProfile)
        .inspect(
          topology: topology,
          firmware: firmware,
          metadata: metadata,
          requireFirmwareEligibility: true
        )
      guard output.validated.support == .supported,
        let inventory = output.validated.inventory
      else {
        throw HelperCatalogAuthError.liveGeometryUnavailable
      }
      return ObservedLiveGeometry(
        deviceIdentifier: output.validated.deviceIdentifier,
        systemStoreIdentifier: inventory.systemStoreIdentifier,
        layoutDigest: inventory.layoutDigest,
        candidates: inventory.candidates
      )
    }

    public func observeLiveDeviceIdentity() throws -> ObservedLiveDeviceIdentity {
      let firmware = try IOKitHostFirmwareReader().read()
      let deviceIdentifier = try firmware.normalizedDeviceIdentifier()
      let topology = try StorageTopologyProbe().probe()
      return ObservedLiveDeviceIdentity(
        deviceIdentifier: deviceIdentifier,
        systemStoreIdentifier: topology.diskIdentifier
      )
    }
  }

  public enum HelperCatalogAuthError: Error, Equatable, Sendable {
    case missingCatalogEnvelope
    case invalidCatalogEnvelope
    case invalidTrustRoot
    case invalidCatalogSignature
    case invalidCatalogPayload
    case unsupportedCatalogSchema(Int)
    case catalogNotYetValid
    case catalogExpired
    case missingExpectedChannel
    case invalidChannel(String)
    case channelMismatch(expected: String, found: String)
    case sealedCatalogNotAllowed
    case unsafeRootAcceptanceStore
    case catalogRollback(stored: UInt64, candidate: UInt64)
    case catalogSequenceReuse(UInt64)
    case installerOutdated(current: String, minimum: String)
    case installerVersionUnavailable
    case unsupportedDevice(String)
    case hardwareCapabilityCeilingViolation(String)
    case operationMismatch
    case engineVersionMismatch
    case artifactDigestMismatch(String)
    case artifactSizeMismatch(String)
    case identityMismatch(String)
    case planDigestMismatch
    case bindingDigestMismatch
    case liveGeometryUnavailable
    case liveDeviceMismatch(expected: String, observed: String)
    case liveStoreMismatch(expected: String, observed: String)
    case liveLayoutDigestMismatch
    case liveCandidateUnavailable
    case liveExtentMismatch
  }

  public struct AuthenticatedHelperSubmission: Equatable, Sendable {
    public let catalogIdentity: AcceptedCatalogIdentity
    public let catalogSchemaVersion: Int
    public let pinnedInstaller: PinnedInstallerRecord
    public let resolvedHardwareProfile: ResolvedBoardHardwareProfile?
    /// Strictly derived from `CompiledHardwareCapabilityCeiling`; never widened
    /// by remote catalog data.
    public let allowsCustomBootArguments: Bool
    public let reconstructedPlanDigest: String
    public let reconstructedBindingDigest: String
    public let rootStoreTransition: AcceptedCatalogStoreTransition
    public let storeChannelKey: String

    public init(
      catalogIdentity: AcceptedCatalogIdentity,
      catalogSchemaVersion: Int,
      pinnedInstaller: PinnedInstallerRecord,
      resolvedHardwareProfile: ResolvedBoardHardwareProfile?,
      allowsCustomBootArguments: Bool,
      reconstructedPlanDigest: String,
      reconstructedBindingDigest: String,
      rootStoreTransition: AcceptedCatalogStoreTransition,
      storeChannelKey: String
    ) {
      self.catalogIdentity = catalogIdentity
      self.catalogSchemaVersion = catalogSchemaVersion
      self.pinnedInstaller = pinnedInstaller
      self.resolvedHardwareProfile = resolvedHardwareProfile
      self.allowsCustomBootArguments = allowsCustomBootArguments
      self.reconstructedPlanDigest = reconstructedPlanDigest
      self.reconstructedBindingDigest = reconstructedBindingDigest
      self.rootStoreTransition = rootStoreTransition
      self.storeChannelKey = storeChannelKey
    }
  }

  /// Independent privileged-helper catalog authenticator.
  ///
  /// Never trusts app-computed digests or app-side rollback state:
  /// 1. Independently verifies the Ed25519 catalog signature against the
  ///    helper's compiled-in `AppOwnedTrustRoot`.
  /// 2. Maintains a root-owned `AcceptedCatalogIdentityStore` inside the
  ///    helper's `0700` working directory alongside the app-side store, with
  ///    explicit atomic first-run initialization on upgrades from `v2.4.2` and
  ///    monotonic anti-rollback protection on subsequent runs.
  /// 3. Enforces `CompiledHardwareCapabilityCeiling` (Schema-5
  ///    `hardwareProfiles` never widen compiled capabilities or admit unlisted
  ///    boards).
  /// 4. Reconstructs the complete candidate binding (`plan_digest` and
  ///    `binding_digest`) from authenticated catalog data, verified private
  ///    artifact digests/sizes, authorized operation, and freshly observed live
  ///    geometry, rejecting any discrepancy with the incoming request/identity.
  public struct HelperCatalogAuthenticator: Sendable {
    public static let rootStoreDirectoryName = "accepted-catalogs"

    /// Raw 32-byte Ed25519 production trust root matching
    /// `Release/trust-root.ed25519.pub`. Its SHA-256 fingerprint is derived at
    /// runtime so no digest string is duplicated in source.
    static let compiledProductionPublicKeyBytes: [UInt8] = [
      0x76, 0xc8, 0xc7, 0xf6, 0xde, 0x3d, 0x64, 0xd4,
      0xe5, 0x56, 0xbc, 0x0c, 0xb0, 0x97, 0x9c, 0x5a,
      0x73, 0xef, 0x58, 0xd7, 0xb9, 0xc5, 0x32, 0x44,
      0xb4, 0x94, 0x2d, 0x9f, 0x22, 0x00, 0x9e, 0xc3,
    ]

    public static func compiledProductionTrustRoot() throws -> AppOwnedTrustRoot {
      let rawKey = Data(compiledProductionPublicKeyBytes)
      let fingerprint = SHA256Digest(hashing: rawKey).rawValue
      do {
        return try AppOwnedTrustRoot(
          rawRepresentation: rawKey,
          expectedFingerprint: fingerprint
        )
      } catch {
        throw HelperCatalogAuthError.invalidTrustRoot
      }
    }

    public static func productionDefault(
      workingDirectory: URL
    ) throws -> HelperCatalogAuthenticator {
      HelperCatalogAuthenticator(
        trustRoot: try compiledProductionTrustRoot(),
        workingDirectory: workingDirectory,
        expectedOwner: geteuid(),
        helperInstallerVersion: InstallerVersion.current(),
        installerVersionPolicy: InstallerVersionPolicy.current(),
        allowSealedCatalog: false,
        now: Date.init,
        liveGeometryObserver: LiveMacGeometryObserver()
      )
    }

    private let trustRoot: AppOwnedTrustRoot
    private let workingDirectory: URL
    private let expectedOwner: uid_t
    private let helperInstallerVersion: InstallerVersion?
    private let installerVersionPolicy: InstallerVersionPolicy
    private let allowSealedCatalog: Bool
    private let now: @Sendable () -> Date
    private let liveGeometryObserver: any LiveGeometryObserving

    public init(
      trustRoot: AppOwnedTrustRoot,
      workingDirectory: URL,
      expectedOwner: uid_t = geteuid(),
      helperInstallerVersion: InstallerVersion? = InstallerVersion.current(),
      installerVersionPolicy: InstallerVersionPolicy = InstallerVersionPolicy.current(),
      allowSealedCatalog: Bool = false,
      now: @escaping @Sendable () -> Date = Date.init,
      liveGeometryObserver: any LiveGeometryObserving = LiveMacGeometryObserver()
    ) {
      self.trustRoot = trustRoot
      self.workingDirectory = workingDirectory
      self.expectedOwner = expectedOwner
      self.helperInstallerVersion = helperInstallerVersion
      self.installerVersionPolicy = installerVersionPolicy
      self.allowSealedCatalog = allowSealedCatalog
      self.now = now
      self.liveGeometryObserver = liveGeometryObserver
    }

    /// Lightweight pre-import Ed25519 signature check so an invalid or
    /// malformed catalog envelope fails closed before cloning or streaming
    /// multi-gigabyte payload artifacts.
    public func verifyEnvelopeSignature(_ envelope: HelperCatalogEnvelope) throws {
      guard envelope.schemaVersion == HelperCatalogEnvelope.currentSchemaVersion,
        !envelope.catalogPayload.isEmpty,
        envelope.catalogPayload.count <= InstallerReleaseCatalogFetcher.maximumCatalogBytes,
        envelope.catalogSignature.count == InstallerReleaseCatalogFetcher.signatureBytes
      else {
        throw HelperCatalogAuthError.invalidCatalogEnvelope
      }
      if envelope.isSealedCatalog && !allowSealedCatalog {
        throw HelperCatalogAuthError.sealedCatalogNotAllowed
      }
      let publicKey: Curve25519.Signing.PublicKey
      do {
        publicKey = try Curve25519.Signing.PublicKey(
          rawRepresentation: trustRoot.rawRepresentation
        )
      } catch {
        throw HelperCatalogAuthError.invalidTrustRoot
      }
      guard publicKey.isValidSignature(envelope.catalogSignature, for: envelope.catalogPayload)
      else {
        throw HelperCatalogAuthError.invalidCatalogSignature
      }
    }

    /// Pre-import fail-closed check verifying signature, schema, expiry,
    /// channel consistency, sealed-catalog policy, and read-only root
    /// acceptance store rollback/reuse floors before cloning or streaming
    /// multi-gigabyte payloads. Does not mutate the root store.
    public func precheckEnvelope(_ envelope: HelperCatalogEnvelope) throws {
      try verifyEnvelopeSignature(envelope)
      let (validatedCatalog, _, _) = try validateEnvelopeAndPolicies(envelope)
      let (rootStore, _) = try resolveRootAcceptanceStore(
        validatedCatalog: validatedCatalog,
        envelope: envelope
      )
      let previouslyAccepted: AcceptedCatalogIdentity?
      do {
        previouslyAccepted = try rootStore.load()
      } catch {
        throw HelperCatalogAuthError.unsafeRootAcceptanceStore
      }
      if let stored = previouslyAccepted {
        guard validatedCatalog.acceptedIdentity.sequence >= stored.sequence else {
          throw HelperCatalogAuthError.catalogRollback(
            stored: stored.sequence,
            candidate: validatedCatalog.acceptedIdentity.sequence
          )
        }
        guard
          validatedCatalog.acceptedIdentity.sequence != stored.sequence
            || validatedCatalog.acceptedIdentity.payloadDigest == stored.payloadDigest
        else {
          throw HelperCatalogAuthError.catalogSequenceReuse(stored.sequence)
        }
      }
    }

    private func validateEnvelopeAndPolicies(
      _ envelope: HelperCatalogEnvelope
    ) throws -> (
      validatedCatalog: ValidatedSupportCatalog,
      effectivePolicy: InstallerVersionPolicy,
      parsedAppVersion: InstallerVersion?
    ) {
      guard envelope.schemaVersion == HelperCatalogEnvelope.currentSchemaVersion,
        !envelope.catalogPayload.isEmpty,
        envelope.catalogPayload.count <= InstallerReleaseCatalogFetcher.maximumCatalogBytes,
        envelope.catalogSignature.count == InstallerReleaseCatalogFetcher.signatureBytes
      else {
        throw HelperCatalogAuthError.invalidCatalogEnvelope
      }
      if envelope.isSealedCatalog && !allowSealedCatalog {
        throw HelperCatalogAuthError.sealedCatalogNotAllowed
      }

      // An unprivileged app can never relax the helper's fail-closed policy.
      let effectivePolicy: InstallerVersionPolicy =
        (installerVersionPolicy == .failClosed
          || envelope.installerVersionPolicy == .failClosed)
        ? .failClosed
        : .skipWhenUnknown

      let parsedAppVersion: InstallerVersion?
      if let rawVersion = envelope.installerVersion {
        guard let parsed = InstallerVersion(rawVersion) else {
          throw HelperCatalogAuthError.installerVersionUnavailable
        }
        parsedAppVersion = parsed
      } else {
        parsedAppVersion = nil
      }

      if helperInstallerVersion == nil && effectivePolicy == .failClosed {
        throw HelperCatalogAuthError.installerVersionUnavailable
      }

      let preambleVersion: InstallerVersion?
      switch (helperInstallerVersion, parsedAppVersion) {
      case (let helper?, let app?):
        preambleVersion = min(helper, app)
      case (let helper?, nil):
        preambleVersion = helper
      case (nil, let app?):
        preambleVersion = app
      case (nil, nil):
        preambleVersion = nil
      }

      let validatedCatalog: ValidatedSupportCatalog
      do {
        validatedCatalog = try AppleInstallerTrustCore().validateSupportCatalog(
          payload: envelope.catalogPayload,
          signature: envelope.catalogSignature,
          trustRoot: trustRoot,
          now: now(),
          expectedChannel: envelope.expectedChannel,
          previouslyAccepted: nil,
          isSealedCatalog: envelope.isSealedCatalog,
          currentInstallerVersion: preambleVersion,
          installerVersionPolicy: effectivePolicy
        )
      } catch let error as SupportCatalogError {
        throw mapCatalogError(error)
      } catch {
        throw HelperCatalogAuthError.invalidCatalogPayload
      }
      return (validatedCatalog, effectivePolicy, parsedAppVersion)
    }

    public func authenticate(
      envelope: HelperCatalogEnvelope,
      request: HelperExecutionRequest,
      identity: HelperExecutionIdentity,
      verifiedArtifacts: VerifiedImportedArtifacts,
      operation: EngineHandoffOperation,
      metadataURL: URL? = nil
    ) throws -> AuthenticatedHelperSubmission {
      // 1. Independently verify the Ed25519 signature, schema, expiry, channel
      //    consistency, forbidden privilege keys, and preamble compatibility.
      let (validatedCatalog, effectivePolicy, parsedAppVersion) =
        try validateEnvelopeAndPolicies(envelope)

      // 2. Resolve canonical rollback store namespace so a channel-signed
      //    catalog can never bypass its channel floor by omitting expectedChannel.
      let (rootStore, storeChannelKey) = try resolveRootAcceptanceStore(
        validatedCatalog: validatedCatalog,
        envelope: envelope
      )

      // 3. Enforce monotonic anti-rollback against the helper's root-owned
      //    store (nil on first-run upgrade from v2.4.2 is permitted and will be
      //    atomically initialized once full authentication succeeds).
      let previouslyAccepted: AcceptedCatalogIdentity?
      do {
        previouslyAccepted = try rootStore.load()
      } catch {
        throw HelperCatalogAuthError.unsafeRootAcceptanceStore
      }
      if let stored = previouslyAccepted {
        guard validatedCatalog.acceptedIdentity.sequence >= stored.sequence else {
          throw HelperCatalogAuthError.catalogRollback(
            stored: stored.sequence,
            candidate: validatedCatalog.acceptedIdentity.sequence
          )
        }
        guard
          validatedCatalog.acceptedIdentity.sequence != stored.sequence
            || validatedCatalog.acceptedIdentity.payloadDigest == stored.payloadDigest
        else {
          throw HelperCatalogAuthError.catalogSequenceReuse(stored.sequence)
        }
      }

      // 4. Admit the device strictly from `models` (never from hardwareProfiles)
      //    and enforce top-level + per-board installer minimum version.
      guard
        case .admitted(let pinnedInstaller) = validatedCatalog.admission(
          for: request.deviceIdentifier
        )
      else {
        throw HelperCatalogAuthError.unsupportedDevice(request.deviceIdentifier)
      }

      if let effectiveMinimum = validatedCatalog.effectiveMinimumInstallerVersion(
        for: request.deviceIdentifier
      ) {
        if let helperVersion = helperInstallerVersion {
          guard helperVersion >= effectiveMinimum else {
            throw HelperCatalogAuthError.installerOutdated(
              current: helperVersion.description,
              minimum: effectiveMinimum.description
            )
          }
        } else if effectivePolicy == .failClosed {
          throw HelperCatalogAuthError.installerVersionUnavailable
        }
        if let appVersion = parsedAppVersion {
          guard appVersion >= effectiveMinimum else {
            throw HelperCatalogAuthError.installerOutdated(
              current: appVersion.description,
              minimum: effectiveMinimum.description
            )
          }
        }
      }

      // 5. Enforce CompiledHardwareCapabilityCeiling on Schema-5 hardwareProfiles.
      let resolvedHardwareProfile = CompiledHardwareCapabilityCeiling.resolve(
        deviceIdentifier: request.deviceIdentifier,
        in: validatedCatalog
      )
      let allowsCustomBootArguments = CompiledHardwareCapabilityCeiling.allowsCustomBootArguments(
        for: request.deviceIdentifier
      )
      if let resolvedHardwareProfile {
        try enforceCompiledCeiling(
          resolvedHardwareProfile,
          expectedAllowsCustomBootArguments: allowsCustomBootArguments
        )
      }

      // 6. Validate authorized operation, required steps, engine version, and
      //    every verified private artifact against the authenticated catalog.
      try validateOperationAndArtifacts(
        operation: operation,
        request: request,
        identity: identity,
        pinnedInstaller: pinnedInstaller,
        verifiedArtifacts: verifiedArtifacts
      )

      // 7. Independently reconstruct complete candidate binding (`plan_digest`
      //    and `binding_digest`) from authenticated helper inputs and reject
      //    any discrepancy with incoming request or identity.
      let reconstructedPlanDigest = Self.reconstructPlanDigest(
        deviceIdentifier: pinnedInstaller.deviceIdentifier,
        storeIdentifier: request.storeIdentifier,
        layoutDigest: request.layoutDigest,
        candidateKind: request.candidateKind,
        sourceIdentifier: request.sourceIdentifier,
        offsetBytes: request.offsetBytes,
        lengthBytes: request.lengthBytes,
        engineVersion: request.engineVersion,
        engineDigest: pinnedInstaller.engineDigest,
        metadataDigest: pinnedInstaller.metadataDigest,
        payloadDigest: pinnedInstaller.payloadDigest,
        repairManifestDigest: pinnedInstaller.repairManifestDigest,
        requiredHumanSteps: request.requiredHumanSteps
      )
      guard request.planDigest == reconstructedPlanDigest,
        identity.planDigest == reconstructedPlanDigest
      else {
        throw HelperCatalogAuthError.planDigestMismatch
      }

      let reconstructedBindingDigest = Self.reconstructBindingDigest(
        trustRootFingerprint: trustRoot.fingerprint,
        catalogIdentity: validatedCatalog.acceptedIdentity,
        planDigest: reconstructedPlanDigest,
        deviceIdentifier: pinnedInstaller.deviceIdentifier,
        storeIdentifier: request.storeIdentifier,
        layoutDigest: request.layoutDigest,
        candidateKind: request.candidateKind,
        sourceIdentifier: request.sourceIdentifier,
        offsetBytes: request.offsetBytes,
        lengthBytes: request.lengthBytes,
        engineDigest: pinnedInstaller.engineDigest,
        metadataDigest: pinnedInstaller.metadataDigest,
        payloadDigest: pinnedInstaller.payloadDigest
      )

      guard identity.trustRootFingerprint == trustRoot.fingerprint else {
        throw HelperCatalogAuthError.identityMismatch("trust_root_fingerprint")
      }
      guard identity.catalogSequence == validatedCatalog.acceptedIdentity.sequence else {
        throw HelperCatalogAuthError.identityMismatch("catalog_sequence")
      }
      guard identity.catalogPayloadDigest == validatedCatalog.acceptedIdentity.payloadDigest else {
        throw HelperCatalogAuthError.identityMismatch("catalog_payload_digest")
      }
      guard identity.engineDigest == pinnedInstaller.engineDigest else {
        throw HelperCatalogAuthError.identityMismatch("engine_digest")
      }
      guard identity.metadataDigest == pinnedInstaller.metadataDigest else {
        throw HelperCatalogAuthError.identityMismatch("metadata_digest")
      }
      guard identity.payloadDigest == pinnedInstaller.payloadDigest else {
        throw HelperCatalogAuthError.identityMismatch("payload_digest")
      }
      guard identity.repairManifestDigest == pinnedInstaller.repairManifestDigest else {
        throw HelperCatalogAuthError.identityMismatch("repair_manifest_digest")
      }
      guard identity.bindingDigest == reconstructedBindingDigest else {
        throw HelperCatalogAuthError.bindingDigestMismatch
      }

      // 8. Validate freshly observed live geometry. Post-mutation resume
      //    (device+store check only) is permitted ONLY when a root-owned
      //    committed mutation journal already exists on disk for
      //    `reconstructedBindingDigest`, so an unprivileged caller cannot
      //    supply `retryRecoveryAuthorization` on a fresh disk to bypass
      //    full pre-mutation layout/extent verification.
      let isCommittedResume = Self.hasCommittedMutationJournal(
        workingDirectory: workingDirectory,
        bindingDigest: reconstructedBindingDigest,
        expectedOwner: expectedOwner
      )
      try validateLiveGeometry(
        request: request,
        metadataURL: metadataURL,
        resolvedHardwareProfile: resolvedHardwareProfile,
        isCommittedResume: isCommittedResume
      )

      // 9. Atomically initialize or advance the helper's root-owned acceptance
      //    store only after complete authentication succeeds.
      let transition: AcceptedCatalogStoreTransition
      do {
        transition = try rootStore.storeReturningTransition(validatedCatalog.acceptedIdentity)
      } catch SupportCatalogSequenceError.rollback(let stored, let candidate) {
        throw HelperCatalogAuthError.catalogRollback(stored: stored, candidate: candidate)
      } catch SupportCatalogSequenceError.sequenceReuse(let sequence) {
        throw HelperCatalogAuthError.catalogSequenceReuse(sequence)
      } catch {
        throw HelperCatalogAuthError.unsafeRootAcceptanceStore
      }

      return AuthenticatedHelperSubmission(
        catalogIdentity: validatedCatalog.acceptedIdentity,
        catalogSchemaVersion: validatedCatalog.schemaVersion,
        pinnedInstaller: pinnedInstaller,
        resolvedHardwareProfile: resolvedHardwareProfile,
        allowsCustomBootArguments: allowsCustomBootArguments,
        reconstructedPlanDigest: reconstructedPlanDigest,
        reconstructedBindingDigest: reconstructedBindingDigest,
        rootStoreTransition: transition,
        storeChannelKey: storeChannelKey
      )
    }

    // MARK: Canonical digest reconstruction

    public static func reconstructPlanDigest(
      deviceIdentifier: String,
      storeIdentifier: String,
      layoutDigest: String,
      candidateKind: String,
      sourceIdentifier: String,
      offsetBytes: UInt64,
      lengthBytes: UInt64,
      engineVersion: String,
      engineDigest: String,
      metadataDigest: String,
      payloadDigest: String,
      repairManifestDigest: String?,
      requiredHumanSteps: [String]
    ) -> String {
      var fields = [
        deviceIdentifier,
        storeIdentifier,
        layoutDigest,
        candidateKind,
        sourceIdentifier,
        String(offsetBytes),
        String(lengthBytes),
        engineVersion,
        engineDigest,
        metadataDigest,
        payloadDigest,
      ]
      if let repairManifestDigest {
        fields.append(repairManifestDigest)
      }
      fields.append(requiredHumanSteps.joined(separator: ","))
      return InstallerDigest.lengthPrefixedSHA256(fields).hexadecimal
    }

    public static func reconstructBindingDigest(
      trustRootFingerprint: String,
      catalogIdentity: AcceptedCatalogIdentity,
      planDigest: String,
      deviceIdentifier: String,
      storeIdentifier: String,
      layoutDigest: String,
      candidateKind: String,
      sourceIdentifier: String,
      offsetBytes: UInt64,
      lengthBytes: UInt64,
      engineDigest: String,
      metadataDigest: String,
      payloadDigest: String
    ) -> String {
      InstallerDigest.lengthPrefixedSHA256([
        "omarchy.apple.candidate-bound-plan",
        "1",
        trustRootFingerprint,
        String(catalogIdentity.sequence),
        catalogIdentity.payloadDigest,
        planDigest,
        deviceIdentifier,
        storeIdentifier,
        layoutDigest,
        candidateKind,
        sourceIdentifier,
        String(offsetBytes),
        String(lengthBytes),
        engineDigest,
        metadataDigest,
        payloadDigest,
      ]).rawValue
    }

    // MARK: Private validation helpers

    private func resolveRootAcceptanceStore(
      validatedCatalog: ValidatedSupportCatalog,
      envelope: HelperCatalogEnvelope
    ) throws -> (AcceptedCatalogIdentityStore, String) {
      let storeDirectory = try ensureRootStoreDirectory()
      if let declared = validatedCatalog.channel {
        guard let channel = ReleaseChannel(rawValue: declared) else {
          throw HelperCatalogAuthError.invalidChannel(declared)
        }
        if let expected = envelope.expectedChannel, expected != declared {
          throw HelperCatalogAuthError.channelMismatch(expected: expected, found: declared)
        }
        return (
          AcceptedCatalogIdentityStore(
            directory: storeDirectory,
            channel: channel,
            expectedOwner: expectedOwner
          ),
          channel.rawValue
        )
      }

      if let expected = envelope.expectedChannel {
        guard let channel = ReleaseChannel(rawValue: expected) else {
          throw HelperCatalogAuthError.invalidChannel(expected)
        }
        if validatedCatalog.schemaVersion >= 5 && !allowSealedCatalog {
          throw HelperCatalogAuthError.sealedCatalogNotAllowed
        }
        return (
          AcceptedCatalogIdentityStore(
            directory: storeDirectory,
            channel: channel,
            expectedOwner: expectedOwner
          ),
          channel.rawValue
        )
      }

      guard envelope.isSealedCatalog else {
        throw HelperCatalogAuthError.missingExpectedChannel
      }
      guard allowSealedCatalog else {
        throw HelperCatalogAuthError.sealedCatalogNotAllowed
      }
      return (
        AcceptedCatalogIdentityStore.sealed(
          directory: storeDirectory,
          expectedOwner: expectedOwner
        ),
        "sealed"
      )
    }

    /// Ensures `<workingDirectory>/accepted-catalogs` exists as a private `0700`
    /// directory owned by `expectedOwner` (handling first-run upgrades from
    /// `v2.4.2` where no root acceptance store directory existed yet).
    private func ensureRootStoreDirectory() throws -> URL {
      let workFD = Darwin.open(
        workingDirectory.path,
        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
      )
      guard workFD >= 0 else {
        throw HelperCatalogAuthError.unsafeRootAcceptanceStore
      }
      defer { Darwin.close(workFD) }

      var workStat = stat()
      guard fstat(workFD, &workStat) == 0,
        (workStat.st_mode & S_IFMT) == S_IFDIR,
        workStat.st_mode & 0o077 == 0,
        workStat.st_uid == expectedOwner
      else {
        throw HelperCatalogAuthError.unsafeRootAcceptanceStore
      }

      if mkdirat(workFD, Self.rootStoreDirectoryName, S_IRWXU) != 0 && errno != EEXIST {
        throw HelperCatalogAuthError.unsafeRootAcceptanceStore
      }
      _ = fsync(workFD)

      let storeFD = openat(
        workFD,
        Self.rootStoreDirectoryName,
        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
      )
      guard storeFD >= 0 else {
        throw HelperCatalogAuthError.unsafeRootAcceptanceStore
      }
      defer { Darwin.close(storeFD) }

      var storeStat = stat()
      guard fstat(storeFD, &storeStat) == 0,
        (storeStat.st_mode & S_IFMT) == S_IFDIR,
        storeStat.st_mode & 0o077 == 0,
        storeStat.st_uid == expectedOwner
      else {
        throw HelperCatalogAuthError.unsafeRootAcceptanceStore
      }

      return workingDirectory.appendingPathComponent(
        Self.rootStoreDirectoryName,
        isDirectory: true
      )
    }

    private func enforceCompiledCeiling(
      _ resolved: ResolvedBoardHardwareProfile,
      expectedAllowsCustomBootArguments: Bool
    ) throws {
      guard resolved.allowsCustomBootArguments == expectedAllowsCustomBootArguments else {
        throw HelperCatalogAuthError.hardwareCapabilityCeilingViolation("allowCustomBootArguments")
      }
      for daemon in resolved.profile.cameraDaemons {
        guard CompiledHardwareCapabilityCeiling.isAllowedCameraDaemon(daemon) else {
          throw HelperCatalogAuthError.hardwareCapabilityCeilingViolation("cameraDaemons")
        }
      }
      for setfile in resolved.profile.ispSetfiles {
        guard setfile.sizeBytes > 0,
          setfile.sizeBytes <= CompiledHardwareCapabilityCeiling.maxISPSetfileSizeBytes
        else {
          throw HelperCatalogAuthError.hardwareCapabilityCeilingViolation("ispSetfiles")
        }
      }
      for ipsw in resolved.ipsws {
        guard CompiledHardwareCapabilityCeiling.isAllowedIPSWURL(ipsw.url) else {
          throw HelperCatalogAuthError.hardwareCapabilityCeilingViolation("ipsws")
        }
      }
    }

    private func validateOperationAndArtifacts(
      operation: EngineHandoffOperation,
      request: HelperExecutionRequest,
      identity: HelperExecutionIdentity,
      pinnedInstaller: PinnedInstallerRecord,
      verifiedArtifacts: VerifiedImportedArtifacts
    ) throws {
      guard request.operation == pinnedInstaller.operation else {
        throw HelperCatalogAuthError.operationMismatch
      }
      if operation == .retryRecoveryAuthorization {
        guard pinnedInstaller.operation == "install" else {
          throw HelperCatalogAuthError.operationMismatch
        }
      }
      let expectedSteps: [String]
      if pinnedInstaller.operation == "repair-installed-system" {
        guard request.candidateKind == "repair",
          pinnedInstaller.repairManifestDigest != nil,
          verifiedArtifacts.repairManifest != nil,
          identity.repairManifestDigest != nil
        else {
          throw HelperCatalogAuthError.operationMismatch
        }
        expectedSteps = ["authenticateMachineOwner"]
      } else if pinnedInstaller.operation == "install" {
        guard ["free", "resize", "replace"].contains(request.candidateKind),
          pinnedInstaller.repairManifestDigest == nil,
          verifiedArtifacts.repairManifest == nil,
          identity.repairManifestDigest == nil
        else {
          throw HelperCatalogAuthError.operationMismatch
        }
        expectedSteps = ["enterOneTrueRecovery", "authenticateMachineOwner"]
      } else {
        throw HelperCatalogAuthError.operationMismatch
      }

      guard request.requiredHumanSteps == expectedSteps else {
        throw HelperCatalogAuthError.operationMismatch
      }
      if let pinnedVersion = pinnedInstaller.engineVersion {
        guard request.engineVersion == pinnedVersion else {
          throw HelperCatalogAuthError.engineVersionMismatch
        }
      }

      guard verifiedArtifacts.engine.digest == pinnedInstaller.engineDigest else {
        throw HelperCatalogAuthError.artifactDigestMismatch("engine")
      }
      guard verifiedArtifacts.metadata.digest == pinnedInstaller.metadataDigest else {
        throw HelperCatalogAuthError.artifactDigestMismatch("metadata")
      }
      guard verifiedArtifacts.payload.digest == pinnedInstaller.payloadDigest else {
        throw HelperCatalogAuthError.artifactDigestMismatch("payload")
      }
      if let expectedRepairDigest = pinnedInstaller.repairManifestDigest {
        guard verifiedArtifacts.repairManifest?.digest == expectedRepairDigest else {
          throw HelperCatalogAuthError.artifactDigestMismatch("repair-manifest")
        }
      }

      if let delivery = pinnedInstaller.delivery {
        guard verifiedArtifacts.engine.fileName == delivery.engine.fileName else {
          throw HelperCatalogAuthError.identityMismatch("engine_file_name")
        }
        guard verifiedArtifacts.metadata.fileName == delivery.metadata.fileName else {
          throw HelperCatalogAuthError.identityMismatch("metadata_file_name")
        }
        guard verifiedArtifacts.payload.fileName == delivery.payload.fileName else {
          throw HelperCatalogAuthError.identityMismatch("payload_file_name")
        }
        guard verifiedArtifacts.engine.sizeBytes == delivery.engine.expectedSizeBytes else {
          throw HelperCatalogAuthError.artifactSizeMismatch("engine")
        }
        guard verifiedArtifacts.metadata.sizeBytes == delivery.metadata.expectedSizeBytes else {
          throw HelperCatalogAuthError.artifactSizeMismatch("metadata")
        }
        guard verifiedArtifacts.payload.sizeBytes == delivery.payload.expectedSizeBytes else {
          throw HelperCatalogAuthError.artifactSizeMismatch("payload")
        }
        if let repairDelivery = delivery.repairManifest {
          guard verifiedArtifacts.repairManifest?.fileName == repairDelivery.fileName else {
            throw HelperCatalogAuthError.identityMismatch("repair_manifest_file_name")
          }
          guard verifiedArtifacts.repairManifest?.sizeBytes == repairDelivery.expectedSizeBytes
          else {
            throw HelperCatalogAuthError.artifactSizeMismatch("repair-manifest")
          }
        } else if verifiedArtifacts.repairManifest != nil {
          throw HelperCatalogAuthError.operationMismatch
        }
      }
    }

    private func validateLiveGeometry(
      request: HelperExecutionRequest,
      metadataURL: URL?,
      resolvedHardwareProfile: ResolvedBoardHardwareProfile?,
      isCommittedResume: Bool
    ) throws {
      if isCommittedResume {
        let observed: ObservedLiveDeviceIdentity
        do {
          observed = try liveGeometryObserver.observeLiveDeviceIdentity()
        } catch let error as HelperCatalogAuthError {
          throw error
        } catch {
          throw HelperCatalogAuthError.liveGeometryUnavailable
        }
        guard observed.deviceIdentifier == request.deviceIdentifier else {
          throw HelperCatalogAuthError.liveDeviceMismatch(
            expected: request.deviceIdentifier,
            observed: observed.deviceIdentifier
          )
        }
        guard observed.systemStoreIdentifier == request.storeIdentifier else {
          throw HelperCatalogAuthError.liveStoreMismatch(
            expected: request.storeIdentifier,
            observed: observed.systemStoreIdentifier
          )
        }
        return
      }

      let observed: ObservedLiveGeometry
      do {
        observed = try liveGeometryObserver.observeLiveGeometry(
          metadataURL: metadataURL,
          resolvedHardwareProfile: resolvedHardwareProfile
        )
      } catch let error as HelperCatalogAuthError {
        throw error
      } catch {
        throw HelperCatalogAuthError.liveGeometryUnavailable
      }

      guard observed.deviceIdentifier == request.deviceIdentifier else {
        throw HelperCatalogAuthError.liveDeviceMismatch(
          expected: request.deviceIdentifier,
          observed: observed.deviceIdentifier
        )
      }
      guard observed.systemStoreIdentifier == request.storeIdentifier else {
        throw HelperCatalogAuthError.liveStoreMismatch(
          expected: request.storeIdentifier,
          observed: observed.systemStoreIdentifier
        )
      }
      guard observed.computedLayoutDigest == observed.layoutDigest,
        observed.layoutDigest == request.layoutDigest
      else {
        throw HelperCatalogAuthError.liveLayoutDigestMismatch
      }

      let matches = observed.candidates.filter {
        $0.kind == request.candidateKind && $0.sourceIdentifier == request.sourceIdentifier
      }
      guard matches.count == 1 else {
        throw HelperCatalogAuthError.liveCandidateUnavailable
      }
      let candidate = matches[0]
      let requested = request.lengthBytes
      guard requested > 0, requested >= candidate.minimumInstallBytes else {
        throw HelperCatalogAuthError.liveExtentMismatch
      }

      let expectedOffset: UInt64
      let availableBytes: UInt64
      if ["free", "repair", "replace"].contains(candidate.kind) {
        expectedOffset = candidate.offsetBytes
        availableBytes = candidate.lengthBytes
      } else if candidate.kind == "resize" {
        guard candidate.lengthBytes >= candidate.minimumContainerBytes else {
          throw HelperCatalogAuthError.liveExtentMismatch
        }
        availableBytes = candidate.lengthBytes - candidate.minimumContainerBytes
        let (candidateEnd, overflow) = candidate.offsetBytes.addingReportingOverflow(
          candidate.lengthBytes
        )
        guard !overflow, requested <= candidateEnd else {
          throw HelperCatalogAuthError.liveExtentMismatch
        }
        expectedOffset = candidateEnd - requested
      } else {
        throw HelperCatalogAuthError.liveCandidateUnavailable
      }

      guard requested <= availableBytes,
        request.offsetBytes == expectedOffset,
        !request.offsetBytes.addingReportingOverflow(requested).overflow
      else {
        throw HelperCatalogAuthError.liveExtentMismatch
      }
      if ["repair", "replace"].contains(candidate.kind),
        requested != candidate.lengthBytes
      {
        throw HelperCatalogAuthError.liveExtentMismatch
      }
    }

    private func mapCatalogError(_ error: SupportCatalogError) -> HelperCatalogAuthError {
      switch error {
      case .invalidPublicKey:
        return .invalidTrustRoot
      case .invalidSignature:
        return .invalidCatalogSignature
      case .invalidPayload, .invalidSequence, .duplicateDeviceIdentifier:
        return .invalidCatalogPayload
      case .unsupportedSchema(let schema):
        return .unsupportedCatalogSchema(schema)
      case .installerOutdated(let current, let minimum, _):
        return .installerOutdated(current: current.description, minimum: minimum.description)
      case .installerVersionUnavailable:
        return .installerVersionUnavailable
      case .notYetValid:
        return .catalogNotYetValid
      case .expired:
        return .catalogExpired
      case .channelMismatch(let expected, let found):
        return .channelMismatch(expected: expected, found: found)
      case .invalidField(let field):
        if CompiledHardwareCapabilityCeiling.forbiddenPrivilegeKeys.contains(where: {
          field.hasSuffix(".\($0)")
        })
          || field.hasPrefix("hardwareProfiles.")
        {
          return .hardwareCapabilityCeilingViolation(field)
        }
        return .invalidCatalogPayload
      }
    }

    /// True ONLY when a root-owned persistent journal for `bindingDigest`
    /// already exists inside `workingDirectory/execution-journals` (traversed
    /// descriptor-relative with `O_NOFOLLOW`, owner, and `0700`/`0600` checks)
    /// and records at least one mutation stage (`event`, `checkpoint`, or
    /// `completion`), distinguishing a legitimate post-mutation resume from a
    /// fresh pre-mutation install.
    static func hasCommittedMutationJournal(
      workingDirectory: URL,
      bindingDigest: String,
      expectedOwner: uid_t
    ) -> Bool {
      guard
        let journalURL = EngineJournalLocator.journalURL(
          workingDirectory: workingDirectory,
          bindingDigest: bindingDigest
        )
      else {
        return false
      }
      let workFD = Darwin.open(
        workingDirectory.path,
        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
      )
      guard workFD >= 0 else { return false }
      defer { Darwin.close(workFD) }
      var workStat = stat()
      guard fstat(workFD, &workStat) == 0,
        (workStat.st_mode & S_IFMT) == S_IFDIR,
        workStat.st_mode & 0o077 == 0,
        workStat.st_uid == expectedOwner
      else {
        return false
      }

      let journalsDirName = journalURL.deletingLastPathComponent().lastPathComponent
      let journalsFD = openat(
        workFD,
        journalsDirName,
        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
      )
      guard journalsFD >= 0 else { return false }
      defer { Darwin.close(journalsFD) }
      var journalsStat = stat()
      guard fstat(journalsFD, &journalsStat) == 0,
        (journalsStat.st_mode & S_IFMT) == S_IFDIR,
        journalsStat.st_mode & 0o077 == 0,
        journalsStat.st_uid == expectedOwner
      else {
        return false
      }

      let fd = openat(
        journalsFD,
        journalURL.lastPathComponent,
        O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
      )
      guard fd >= 0 else { return false }
      defer { Darwin.close(fd) }

      var status = stat()
      guard fstat(fd, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFREG,
        status.st_mode & 0o077 == 0,
        status.st_uid == expectedOwner,
        status.st_nlink == 1,
        status.st_size > 0,
        status.st_size <= PinnedAsahiEngineExecutor.maximumTranscriptBytes
      else {
        return false
      }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      guard let data = try? handle.read(upToCount: Int(status.st_size) + 1),
        data.count == Int(status.st_size),
        data.last == 0x0A
      else {
        return false
      }
      for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
        if let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
          let type = object["type"] as? String,
          type == "event" || type == "checkpoint" || type == "completion"
        {
          return true
        }
      }
      return false
    }
  }
#endif
