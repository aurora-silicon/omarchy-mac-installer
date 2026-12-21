#if os(macOS)
  import AuroraFirmware
  import CryptoKit
  import Darwin
  import Foundation

  /// Constants for an optional app-prefetched recovery AEA carried in the
  /// handoff package. The root helper never trusts it on faith: it anchors
  /// the AEA1 prefix directly from Apple's HTTPS CDN and verifies every byte
  /// through Apple's FCS key and AEA HMAC-SHA256 authentication.
  public enum StubRecoveryPrefetch {
    public static let fileName = "stub-recovery.aea"
    public static let maximumBytes: UInt64 = 8 << 30
  }

  /// Lifecycle state of speculative qualified-stub prefetch on app open.
  public enum StubPrefetchState: Equatable, Sendable {
    case idle
    case waitingForUnmeteredNetwork
    case pausedLowDisk(requiredBytes: UInt64, availableBytes: UInt64)
    case prefetching(version: String, build: String, completedBytes: UInt64, totalBytes: UInt64)
    case ready(version: String, build: String, completedBytes: UInt64)
    case cancelled
    case discarded
    case unavailable(String)
  }

  /// Verified app-side prefetched recovery AEA ready for instant APFS clone
  /// handoff to the root helper (which independently re-anchors it against
  /// Apple's HTTPS CDN and authenticates it with Apple's FCS key).
  public struct PrefetchedStubRecovery: Equatable, Sendable {
    public let fileURL: URL
    public let sourceURL: URL
    public let sourceBytes: Int
    public let memberName: String
    public let memberBytes: Int
    public let sha256: String
    public let firmwareVersion: String
    public let firmwareBuild: String
  }

  private struct ReadyRecoveryMetadata: Codable, Equatable, Sendable {
    let sourceURL: String
    let sourceBytes: Int
    let memberName: String
    let memberBytes: Int
    let sha256: String
    let firmwareVersion: String
    let firmwareBuild: String
  }

  /// Speculatively fetches this board's qualified default macOS stub restore
  /// image members as soon as the app opens and knows the board.
  ///
  /// The target version and build are derived strictly from the signed
  /// qualification table (`NativeInspectionPolicy`), never from a hardcoded
  /// version constant. Prefetch respects metered/constrained networks, pauses
  /// on low disk space, preserves completed ranges across app quit for instant
  /// resume on next launch, and cancels and discards all speculative data if
  /// the user selects a developer stub override.
  public final class StubPrefetchOrchestrator: @unchecked Sendable {
    public static let shared = StubPrefetchOrchestrator()

    /// Speculative background prefetch keeps an extra 2 GiB safety cushion
    /// above the active installer's 4 GiB cache reserve floor.
    public static let defaultMinimumFreeBytes: UInt64 =
      NativeStubRestoreCache.reserveBytes + (2 << 30)
    public static let maximumCacheBytes: Int = 4 << 30
    static let rangeBytes = 4 << 20
    static let rangeConcurrency = 4
    private static let readyPrefix = "ready-"
    private static let readyFileName = "recovery.aea"
    private static let readyMetadataName = "ready.json"

    private let lock = NSLock()
    private let directoryProvider: @Sendable () -> URL?
    private let makeNetwork: @Sendable () -> any InstallerNetworkPathObserving
    private let makeFreeSpace: @Sendable (URL) -> any InstallerFreeSpaceChecking
    private let minimumFreeBytes: UInt64
    private let policyProvider: @Sendable () throws -> NativeInspectionPolicy
    private let factsProvider: @Sendable () throws -> NativeFirmwareSelection.Facts
    private let boardIDProvider: @Sendable () throws -> UInt64
    private let openSource: @Sendable (URL) async throws -> any FirmwareRangeReading
    private let owner: uid_t
    private let retryDelays: [Duration]
    private let sleep: @Sendable (Duration) async throws -> Void
    private let onState: @Sendable (StubPrefetchState) -> Void

    private var generation = UUID()
    private var activeTask: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    private var state: StubPrefetchState = .idle
    private var readyArtifact: PrefetchedStubRecovery?
    private var devOverrideActive = false

    public convenience init() {
      self.init(
        directoryProvider: { Self.defaultDirectory() },
        makeNetwork: { NWInstallerNetworkPathObserver() },
        makeFreeSpace: { StagingVolumeFreeSpace(directory: $0) },
        minimumFreeBytes: Self.defaultMinimumFreeBytes,
        policyProvider: { try NativeInspectionPolicy.sealed() },
        factsProvider: { try NativeFirmwareSelection.Facts.live() },
        boardIDProvider: { try NativeStubFilePlatform.live.boardID() },
        openSource: { try await FullInstallerArchive.stubSource($0) },
        owner: geteuid(),
        retryDelays: [.seconds(2), .seconds(5), .seconds(15)],
        sleep: { try await Task.sleep(for: $0) },
        onState: { _ in }
      )
    }

    init(
      directory: URL,
      makeNetwork: @escaping @Sendable () -> any InstallerNetworkPathObserving,
      makeFreeSpace: @escaping @Sendable (URL) -> any InstallerFreeSpaceChecking,
      minimumFreeBytes: UInt64 = StubPrefetchOrchestrator.defaultMinimumFreeBytes,
      policyProvider: @escaping @Sendable () throws -> NativeInspectionPolicy,
      factsProvider: @escaping @Sendable () throws -> NativeFirmwareSelection.Facts,
      boardIDProvider: @escaping @Sendable () throws -> UInt64,
      openSource: @escaping @Sendable (URL) async throws -> any FirmwareRangeReading,
      owner: uid_t = geteuid(),
      retryDelays: [Duration] = [.milliseconds(10)],
      sleep: @escaping @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
      },
      onState: @escaping @Sendable (StubPrefetchState) -> Void = { _ in }
    ) {
      self.directoryProvider = { directory }
      self.makeNetwork = makeNetwork
      self.makeFreeSpace = makeFreeSpace
      self.minimumFreeBytes = minimumFreeBytes
      self.policyProvider = policyProvider
      self.factsProvider = factsProvider
      self.boardIDProvider = boardIDProvider
      self.openSource = openSource
      self.owner = owner
      self.retryDelays = retryDelays
      self.sleep = sleep
      self.onState = onState
    }

    private init(
      directoryProvider: @escaping @Sendable () -> URL?,
      makeNetwork: @escaping @Sendable () -> any InstallerNetworkPathObserving,
      makeFreeSpace: @escaping @Sendable (URL) -> any InstallerFreeSpaceChecking,
      minimumFreeBytes: UInt64,
      policyProvider: @escaping @Sendable () throws -> NativeInspectionPolicy,
      factsProvider: @escaping @Sendable () throws -> NativeFirmwareSelection.Facts,
      boardIDProvider: @escaping @Sendable () throws -> UInt64,
      openSource: @escaping @Sendable (URL) async throws -> any FirmwareRangeReading,
      owner: uid_t,
      retryDelays: [Duration],
      sleep: @escaping @Sendable (Duration) async throws -> Void,
      onState: @escaping @Sendable (StubPrefetchState) -> Void
    ) {
      self.directoryProvider = directoryProvider
      self.makeNetwork = makeNetwork
      self.makeFreeSpace = makeFreeSpace
      self.minimumFreeBytes = minimumFreeBytes
      self.policyProvider = policyProvider
      self.factsProvider = factsProvider
      self.boardIDProvider = boardIDProvider
      self.openSource = openSource
      self.owner = owner
      self.retryDelays = retryDelays
      self.sleep = sleep
      self.onState = onState
    }

    public static func defaultDirectory() -> URL? {
      FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent(InstallerProductIdentity.appIdentifier, isDirectory: true)
        .appendingPathComponent("stub-prefetch", isDirectory: true)
    }

    public func currentState() -> StubPrefetchState {
      lock.withLock { state }
    }

    /// Starts background prefetch of this board's qualified default stub as
    /// soon as the app launches and knows the board. If a developer stub
    /// override is active, cancels and discards any speculative cache instead.
    public func beginForHost(hasDevOverride: Bool = false) {
      if hasDevOverride {
        cancelAndDiscard()
        return
      }
      lock.lock()
      devOverrideActive = false
      switch state {
      case .prefetching, .waitingForUnmeteredNetwork, .ready:
        if activeTask != nil || readyArtifact != nil {
          lock.unlock()
          return
        }
      default:
        break
      }
      let priorTask = activeTask
      let priorCleanup = cleanupTask
      let token = UUID()
      generation = token
      priorTask?.cancel()
      let task = Task.detached(priority: .utility) { [self] in
        await priorTask?.value
        await priorCleanup?.value
        await self.run(generation: token)
      }
      activeTask = task
      lock.unlock()
    }

    /// Cancels in-flight prefetch when the user starts an installation without
    /// discarding already-fetched ranges, awaiting cancellation cleanly off the
    /// cooperative thread pool so the live helper gets full network bandwidth.
    public func pauseForInstall() async {
      let (task, notify): (Task<Void, Never>?, Bool) = lock.withLock {
        generation = UUID()
        let running = activeTask
        activeTask = nil
        running?.cancel()
        if state != .discarded {
          state = .cancelled
          return (running, true)
        }
        return (running, false)
      }
      if notify { onState(.cancelled) }
      await task?.value
    }

    /// Cancels in-flight prefetch on app quit while preserving completed
    /// ranges and any ready recovery archive so the next launch resumes or
    /// reuses them without re-downloading.
    public func cancelForQuit() {
      let (task, notify): (Task<Void, Never>?, Bool) = lock.withLock {
        generation = UUID()
        let running = activeTask
        activeTask = nil
        running?.cancel()
        if state != .discarded {
          state = .cancelled
          return (running, true)
        }
        return (running, false)
      }
      if notify { onState(.cancelled) }
      guard let task else { return }
      let drained = DispatchSemaphore(value: 0)
      Task.detached(priority: .utility) {
        await task.value
        drained.signal()
      }
      _ = drained.wait(timeout: .now() + .milliseconds(250))
    }

    /// Cancels in-flight prefetch and removes all speculative stub files from
    /// disk (for example, when the user selects a developer stub override or
    /// after an installation finishes on macOS).
    public func cancelAndDiscard() {
      lock.withLock {
        devOverrideActive = true
        generation = UUID()
        let running = activeTask
        let priorCleanup = cleanupTask
        let directory = directoryProvider()
        activeTask = nil
        readyArtifact = nil
        state = .discarded
        running?.cancel()
        cleanupTask = Task.detached(priority: .utility) {
          await running?.value
          await priorCleanup?.value
          if let directory {
            Self.removeContents(of: directory)
          }
        }
      }
      onState(.discarded)
    }

    /// Awaits completion of the current prefetch and any pending discard cleanup.
    func waitUntilSettled() async {
      let (task, cleanup) = lock.withLock { (activeTask, cleanupTask) }
      await task?.value
      await cleanup?.value
    }

    /// Returns a verified app-prefetched recovery AEA if it matches the exact
    /// qualified `selection` and no developer override is active.
    func readyRecovery(for selection: NativeFirmwareSelection) -> PrefetchedStubRecovery? {
      let candidate: PrefetchedStubRecovery? = lock.withLock {
        guard !devOverrideActive else { return nil }
        return readyArtifact
      }
      guard let candidate else { return nil }
      guard candidate.sourceURL == selection.sourceURL,
        candidate.firmwareVersion == selection.version,
        selection.pin == nil || candidate.firmwareBuild == selection.pin?.build,
        selection.pin == nil || UInt64(candidate.sourceBytes) == selection.pin?.sourceBytes,
        Self.isValidLocalFile(
          candidate.fileURL, owner: owner, expectedBytes: candidate.memberBytes)
      else { return nil }
      return candidate
    }

    /// Resolves this host's default `NativeFirmwareSelection` against signed
    /// `metadata` and returns the matching prefetched recovery AEA if ready.
    public func readyRecoveryForHost(
      deviceIdentifier: String, metadata: StagedInstallerArtifact
    ) -> PrefetchedStubRecovery? {
      guard !lock.withLock({ devOverrideActive }),
        let facts = try? factsProvider(),
        let parsed = try? NativeInstallationMetadata.authenticated(metadata),
        let policy = try? policyProvider(),
        let selection = try? NativeFirmwareSelection.choose(
          deviceIdentifier: deviceIdentifier, facts: facts, metadata: parsed,
          policy: policy, stubOverride: nil)
      else { return nil }
      return readyRecovery(for: selection)
    }

    // MARK: - Background driver

    private func run(generation token: UUID) async {
      guard isCurrent(token) else { return }
      guard let directory = directoryProvider() else {
        publish(.unavailable("Speculative stub cache directory unavailable"), generation: token)
        return
      }
      do {
        try Self.ensurePrivateDirectory(directory)
      } catch {
        publish(.unavailable("Couldn't prepare stub cache directory"), generation: token)
        return
      }

      let facts: NativeFirmwareSelection.Facts
      let boardID: UInt64
      let firmware: NativeFirmwareSelection
      do {
        facts = try factsProvider()
        boardID = try boardIDProvider()
        let policy = try policyProvider()
        firmware = try NativeFirmwareSelection.chooseQualifiedDefault(
          deviceIdentifier: facts.deviceIdentifier, facts: facts, policy: policy)
      } catch {
        publish(.unavailable("Board has no qualified default stub to prefetch"), generation: token)
        return
      }
      guard NativeRestoreSourceLayout(sourceURL: firmware.sourceURL) != nil else {
        publish(.unavailable("Qualified stub source layout unsupported"), generation: token)
        return
      }

      let network = makeNetwork()
      let freeSpace = makeFreeSpace(directory)
      let version = firmware.version
      let build = firmware.stubChoice.build
      let deviceClass = String(facts.deviceIdentifier.dropFirst(6)) + "ap"

      // Check for an already-completed ready recovery artifact matching this
      // board's qualified stub URL on disk before opening the network.
      if let reused = Self.findReadyArtifact(
        in: directory, matching: firmware, owner: owner)
      {
        lock.withLock {
          guard self.generation == token, !devOverrideActive else { return }
          readyArtifact = reused
        }
        publish(
          .ready(
            version: reused.firmwareVersion, build: reused.firmwareBuild,
            completedBytes: UInt64(reused.memberBytes)),
          generation: token)
        InstallerLog.progress(
          "Reusing cached macOS \(reused.firmwareVersion) (\(reused.firmwareBuild)) stub "
            + "recovery image (\(InstallerLog.bytes(UInt64(reused.memberBytes))))",
          source: "stub-prefetch")
        return
      }

      var transientFailures = 0
      while isCurrent(token) && !Task.isCancelled {
        if !network.current().allowsPrefetch {
          publish(.waitingForUnmeteredNetwork, generation: token)
          await waitForUnmetered(network: network, generation: token)
          continue
        }
        if let shortfall = checkLowDisk(freeSpace: freeSpace) {
          publish(
            .pausedLowDisk(
              requiredBytes: shortfall.required, availableBytes: shortfall.available),
            generation: token)
          return
        }

        do {
          try await runInterruptible(network: network) {
            try await self.prefetchOnce(
              generation: token, directory: directory, firmware: firmware,
              facts: facts, boardID: boardID, deviceClass: deviceClass,
              version: version, build: build, freeSpace: freeSpace)
          }
          return
        } catch is CancellationError {
          return
        } catch PayloadPrefetchError.meteredNetwork {
          if !isCurrent(token) { return }
          publish(.waitingForUnmeteredNetwork, generation: token)
          await waitForUnmetered(network: network, generation: token)
          continue
        } catch let shortfall as MacOSFreeSpaceShortfall {
          publish(
            .pausedLowDisk(
              requiredBytes: shortfall.requiredBytes, availableBytes: shortfall.availableBytes),
            generation: token)
          return
        } catch NativeStubFileError.cacheFull {
          publish(
            .pausedLowDisk(
              requiredBytes: minimumFreeBytes, availableBytes: 0),
            generation: token)
          return
        } catch {
          if !isCurrent(token) || Task.isCancelled { return }
          if transientFailures < retryDelays.count {
            let delay = retryDelays[transientFailures]
            transientFailures += 1
            do {
              try await sleep(delay)
            } catch {
              return
            }
            continue
          }
          publish(.unavailable(String(describing: error)), generation: token)
          return
        }
      }
    }

    private func prefetchOnce(
      generation token: UUID,
      directory: URL,
      firmware: NativeFirmwareSelection,
      facts: NativeFirmwareSelection.Facts,
      boardID: UInt64,
      deviceClass: String,
      version: String,
      build: String,
      freeSpace: any InstallerFreeSpaceChecking
    ) async throws {
      try Task.checkCancellation()
      guard isCurrent(token) else { throw CancellationError() }

      let source = try await openSource(firmware.sourceURL)
      try firmware.requirePinnedSource(bytes: source.sizeBytes)
      let identity = try NativeStubRestoreCache.identity(
        url: firmware.sourceURL, bytes: source.sizeBytes)
      let identityHex = SHA256Digest(hashing: identity).hexadecimal
      let cacheRoot = NativeStubRestoreCache.root(in: directory, identity: identity)
      let readyDir = directory.appendingPathComponent(
        Self.readyPrefix + identityHex, isDirectory: true)

      NativeStubRestoreCache.prune(
        in: directory, current: cacheRoot,
        selectable: Set([firmware.sourceURL.absoluteString]),
        owner: owner, capacity: Self.maximumCacheBytes)
      Self.pruneReadyDirectories(in: directory, keeping: readyDir.lastPathComponent)

      if let reused = Self.loadReadyArtifact(
        in: readyDir, expectedURL: firmware.sourceURL, expectedSourceBytes: source.sizeBytes,
        expectedVersion: version, expectedBuild: build, owner: owner)
      {
        lock.withLock {
          guard self.generation == token, !devOverrideActive else { return }
          readyArtifact = reused
        }
        publish(
          .ready(
            version: version, build: build, completedBytes: UInt64(reused.memberBytes)),
          generation: token)
        return
      }

      let cache = try NativeStubRestoreCache(
        source: source, root: cacheRoot, owner: owner, identity: identity)
      let archive = try await IPSWArchive.open(cache)
      let plan = try await NativeStubFilePlan(
        archive: archive, source: firmware, deviceClass: deviceClass,
        boardID: boardID, chipID: facts.hardware.chipID)
      let recovery = plan.recoveryMember
      let totalBytes = UInt64(recovery.compressedSize)
      let dataOffset = try await plan.archive.dataOffset(for: recovery)

      var ranges = [(offset: Int, count: Int)]()
      var cursor = 0
      while cursor < recovery.compressedSize {
        let count = min(Self.rangeBytes, recovery.compressedSize - cursor)
        ranges.append((offset: dataOffset + cursor, count: count))
        cursor += count
      }

      InstallerLog.progress(
        "Prefetching qualified macOS \(version) (\(build)) stub recovery image "
          + "(\(InstallerLog.bytes(totalBytes)))",
        source: "stub-prefetch")
      publish(
        .prefetching(version: version, build: build, completedBytes: 0, totalBytes: totalBytes),
        generation: token)

      var completedBytes: UInt64 = 0
      var nextIndex = 0
      try await withThrowingTaskGroup(of: UInt64.self) { group in
        func enqueueNext() throws {
          guard nextIndex < ranges.count else { return }
          try Task.checkCancellation()
          if !self.isCurrent(token) { throw CancellationError() }
          if let shortfall = self.checkLowDisk(freeSpace: freeSpace) {
            throw MacOSFreeSpaceShortfall(
              requiredBytes: shortfall.required, availableBytes: shortfall.available)
          }
          let range = ranges[nextIndex]
          nextIndex += 1
          group.addTask {
            try Task.checkCancellation()
            _ = try await cache.read(offset: range.offset, count: range.count)
            return UInt64(range.count)
          }
        }

        while nextIndex < min(Self.rangeConcurrency, ranges.count) {
          try enqueueNext()
        }
        while let fetched = try await group.next() {
          completedBytes = min(totalBytes, completedBytes + fetched)
          publish(
            .prefetching(
              version: version, build: build, completedBytes: completedBytes,
              totalBytes: totalBytes),
            generation: token)
          try enqueueNext()
        }
      }

      try Task.checkCancellation()
      guard isCurrent(token) else { throw CancellationError() }

      // If the recovery member is an AEA1 image, verify its ZIP CRC-32 and
      // assemble a single private `recovery.aea` file so the root helper can
      // adopt it via instant APFS clone and AEA1 CDN-prefix anchoring.
      let prefix = try await plan.archive.readPrefix(recovery, maximumBytes: 4)
      if prefix == Data("AEA1".utf8) {
        if let shortfall = checkLowDisk(freeSpace: freeSpace) {
          throw MacOSFreeSpaceShortfall(
            requiredBytes: shortfall.required, availableBytes: shortfall.available)
        }
        let published = try await Self.publishReadyRecovery(
          member: recovery, archive: plan.archive, readyDir: readyDir,
          sourceURL: firmware.sourceURL, sourceBytes: source.sizeBytes,
          version: version, build: build, owner: owner)
        // Retire the duplicate range cache once the single assembled AEA is
        // published so speculative prefetch never doubles disk usage.
        try? await cache.retire()
        lock.withLock {
          guard self.generation == token, !devOverrideActive else { return }
          readyArtifact = published
        }
      }
      publish(
        .ready(version: version, build: build, completedBytes: UInt64(recovery.sizeBytes)),
        generation: token)
      InstallerLog.progress(
        "Qualified macOS \(version) (\(build)) stub recovery image prefetched "
          + "(\(InstallerLog.bytes(UInt64(recovery.sizeBytes))))",
        source: "stub-prefetch")
    }

    // MARK: - Helpers

    private func isCurrent(_ token: UUID) -> Bool {
      lock.withLock { generation == token && !devOverrideActive }
    }

    private func publish(_ next: StubPrefetchState, generation token: UUID) {
      let accepted: Bool = lock.withLock {
        guard generation == token, !devOverrideActive else { return false }
        state = next
        return true
      }
      if accepted { onState(next) }
    }

    private func checkLowDisk(
      freeSpace: any InstallerFreeSpaceChecking
    ) -> (required: UInt64, available: UInt64)? {
      guard let available = try? freeSpace.availableBytes() else {
        return (minimumFreeBytes, 0)
      }
      return available < minimumFreeBytes ? (minimumFreeBytes, available) : nil
    }

    private func runInterruptible(
      network: any InstallerNetworkPathObserving,
      work: @escaping @Sendable () async throws -> Void
    ) async throws {
      let stream = network.updates()
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await work() }
        group.addTask {
          for await path in stream {
            if Task.isCancelled { return }
            if !path.allowsPrefetch {
              throw PayloadPrefetchError.meteredNetwork
            }
          }
        }
        do {
          try await group.next()
          group.cancelAll()
        } catch {
          group.cancelAll()
          throw error
        }
      }
    }

    private func waitForUnmetered(
      network: any InstallerNetworkPathObserving, generation token: UUID
    ) async {
      if network.current().allowsPrefetch { return }
      for await path in network.updates() {
        if Task.isCancelled || !isCurrent(token) { return }
        if path.allowsPrefetch { return }
      }
    }

    private static func ensurePrivateDirectory(_ directory: URL) throws {
      let fm = FileManager.default
      if !fm.fileExists(atPath: directory.path) {
        try fm.createDirectory(
          at: directory, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
      }
      _ = chmod(directory.path, 0o700)
    }

    private static func removeContents(of directory: URL) {
      let fm = FileManager.default
      guard let entries = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
      for name in entries {
        try? fm.removeItem(at: directory.appendingPathComponent(name))
      }
    }

    private static func pruneReadyDirectories(in directory: URL, keeping currentName: String) {
      let fm = FileManager.default
      guard let entries = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
      for name in entries where name.hasPrefix(readyPrefix) && name != currentName {
        try? fm.removeItem(at: directory.appendingPathComponent(name))
      }
    }

    private static func findReadyArtifact(
      in directory: URL, matching firmware: NativeFirmwareSelection, owner: uid_t
    ) -> PrefetchedStubRecovery? {
      let fm = FileManager.default
      guard let entries = try? fm.contentsOfDirectory(atPath: directory.path) else { return nil }
      let expectedBuild = firmware.stubChoice.build
      for name in entries where name.hasPrefix(readyPrefix) {
        let readyDir = directory.appendingPathComponent(name, isDirectory: true)
        if let loaded = loadReadyArtifact(
          in: readyDir, expectedURL: firmware.sourceURL,
          expectedSourceBytes: firmware.pin.map { Int($0.sourceBytes) },
          expectedVersion: firmware.version, expectedBuild: expectedBuild, owner: owner)
        {
          return loaded
        }
      }
      return nil
    }

    private static func loadReadyArtifact(
      in readyDir: URL, expectedURL: URL, expectedSourceBytes: Int?,
      expectedVersion: String, expectedBuild: String, owner: uid_t
    ) -> PrefetchedStubRecovery? {
      let metadataURL = readyDir.appendingPathComponent(readyMetadataName)
      let fileURL = readyDir.appendingPathComponent(readyFileName)
      guard let data = try? Data(contentsOf: metadataURL),
        let meta = try? JSONDecoder().decode(ReadyRecoveryMetadata.self, from: data),
        meta.sourceURL == expectedURL.absoluteString,
        expectedSourceBytes == nil || meta.sourceBytes == expectedSourceBytes,
        meta.firmwareVersion == expectedVersion,
        meta.firmwareBuild == expectedBuild,
        meta.memberBytes > 0,
        isValidLocalFile(fileURL, owner: owner, expectedBytes: meta.memberBytes)
      else { return nil }
      return PrefetchedStubRecovery(
        fileURL: fileURL, sourceURL: expectedURL, sourceBytes: meta.sourceBytes,
        memberName: meta.memberName, memberBytes: meta.memberBytes, sha256: meta.sha256,
        firmwareVersion: meta.firmwareVersion, firmwareBuild: meta.firmwareBuild)
    }

    private static func isValidLocalFile(
      _ url: URL, owner: uid_t, expectedBytes: Int
    ) -> Bool {
      let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard fd >= 0 else { return false }
      defer { close(fd) }
      var info = stat()
      return fstat(fd, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
        && info.st_uid == owner && (info.st_mode & 0o022) == 0
        && info.st_nlink == 1 && info.st_size == expectedBytes
    }

    private static func publishReadyRecovery(
      member: IPSWArchiveMember, archive: IPSWArchive, readyDir: URL,
      sourceURL: URL, sourceBytes: Int, version: String, build: String, owner: uid_t
    ) async throws -> PrefetchedStubRecovery {
      try ensurePrivateDirectory(readyDir)
      let fileURL = readyDir.appendingPathComponent(readyFileName)
      let tempURL = readyDir.appendingPathComponent(".recovery-" + UUID().uuidString + ".tmp")
      let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { throw NativeStubFileError.writeFailed }
      var tempUnlinked = false
      defer {
        close(fd)
        if !tempUnlinked { unlink(tempURL.path) }
      }
      var written = 0
      let sha256 = try await archive.stream(
        member, maximumBytes: 8 << 30, maximumCompressedBytes: 8 << 30
      ) { chunk in
        try chunk.withUnsafeBytes { raw in
          guard let base = raw.baseAddress else { return }
          var offset = 0
          while offset < chunk.count {
            let n = pwrite(
              fd, base.advanced(by: offset), chunk.count - offset, off_t(written + offset))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw NativeStubFileError.writeFailed }
            offset += n
          }
        }
        written += chunk.count
      }
      guard written == member.sizeBytes, fchmod(fd, 0o400) == 0 else {
        throw NativeStubFileError.writeFailed
      }
      _ = unlink(fileURL.path)
      guard rename(tempURL.path, fileURL.path) == 0 else {
        throw NativeStubFileError.writeFailed
      }
      tempUnlinked = true
      let metadata = ReadyRecoveryMetadata(
        sourceURL: sourceURL.absoluteString, sourceBytes: sourceBytes,
        memberName: member.name, memberBytes: member.sizeBytes, sha256: sha256,
        firmwareVersion: version, firmwareBuild: build)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      let metadataURL = readyDir.appendingPathComponent(readyMetadataName)
      try encoder.encode(metadata).write(to: metadataURL, options: .atomic)
      _ = chmod(metadataURL.path, 0o600)
      guard isValidLocalFile(fileURL, owner: owner, expectedBytes: member.sizeBytes) else {
        throw NativeStubFileError.unsafeFile
      }
      return PrefetchedStubRecovery(
        fileURL: fileURL, sourceURL: sourceURL, sourceBytes: sourceBytes,
        memberName: member.name, memberBytes: member.sizeBytes, sha256: sha256,
        firmwareVersion: version, firmwareBuild: build)
    }
  }
#endif
