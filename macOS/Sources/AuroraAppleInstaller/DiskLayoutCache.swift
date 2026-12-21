#if os(macOS)
  import DiskArbitration
  import Foundation

  /// Keeps the disk layout snapshot `MacRemovalDiskOperator` read last, and
  /// hands it back while nothing could have changed it.
  ///
  /// A snapshot costs a dozen or more `diskutil` queries; the slowest, `info`
  /// on the iBoot System Container, takes about 0.9 s on its own. The helper
  /// reads the layout again before and after every step and owner check, so a
  /// 2026-12-20 install read it 39 times, almost always with nothing changed
  /// in between.
  ///
  /// A kept snapshot is handed back only while all of these hold:
  ///
  /// - Disk Arbitration has reported no disk appearing, disappearing or
  ///   changing its description (partition map, size, mount, volume name)
  ///   since the snapshot's queries started. `diskutil` reads those same
  ///   facts from Disk Arbitration and IOKit, so a fresh query could not
  ///   have seen anything else.
  /// - No command that can change disks (any `diskutil` verb but a query,
  ///   `newfs_*`, `mount`, `hdiutil`, `bless --setBoot`, ...) has started in
  ///   this process since, or is still running. This covers changes Disk
  ///   Arbitration doesn't describe, such as APFS volume roles.
  /// - It is younger than `timeToLive`.
  ///
  /// A read made right before the disk is changed runs inside `fresh`, which
  /// always queries `diskutil`. Without a running Disk Arbitration session
  /// nothing is kept.
  final class DiskLayoutCache: @unchecked Sendable {
    static let shared = DiskLayoutCache(
      timeToLive: 15, watch: DiskArbitrationChanges.start)

    /// Set by `fresh`: snapshots read inside always query `diskutil`.
    @TaskLocal static var requiresFreshRead = false

    /// Reads the layout from `diskutil` inside `body`, whatever is kept. Use
    /// it for the read a disk change relies on.
    static func fresh<T>(_ body: () throws -> T) rethrows -> T {
      try $requiresFreshRead.withValue(true, operation: body)
    }

    struct Token {
      fileprivate let generation: UInt64
      /// When the read's first query started.
      fileprivate let startedAt: UInt64
    }

    /// One command that may change disks. Keeps the cache from handing out
    /// or keeping a layout until it has finished.
    final class Change: @unchecked Sendable {
      private let cache: DiskLayoutCache
      private let lock = NSLock()
      private var finished = false
      fileprivate init(_ cache: DiskLayoutCache) { self.cache = cache }
      func finish() {
        let first = lock.withLock {
          defer { finished = true }
          return !finished
        }
        if first { cache.changeFinished() }
      }
      deinit { finish() }
    }

    private struct Entry {
      let snapshot: RemovalSnapshot
      let maximumPartitions: Int
      let generation: UInt64
      /// When the read's first query started; its age counts from here.
      let readAt: UInt64
    }

    private let lock = NSLock()
    private let timeToLive: UInt64
    private let now: @Sendable () -> UInt64
    private let watch: @Sendable (@escaping @Sendable () -> Void) -> Bool
    private var watching: Bool?
    private var generation: UInt64 = 0
    private var changesRunning = 0
    private var entry: Entry?
    private(set) var hits = 0
    private(set) var reads = 0

    /// `watch` starts reporting disk changes to the closure it is given and
    /// says whether it could; tests pass one they drive themselves.
    init(
      timeToLive: TimeInterval,
      now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
      watch: @escaping @Sendable (@escaping @Sendable () -> Void) -> Bool
    ) {
      self.timeToLive = UInt64(max(0, timeToLive) * 1_000_000_000)
      self.now = now
      self.watch = watch
    }

    /// The kept snapshot and how long ago it was read, if nothing could have
    /// changed it.
    func snapshot(maximumPartitions: Int) -> (snapshot: RemovalSnapshot, age: UInt64)? {
      guard !Self.requiresFreshRead, startWatching() else { return nil }
      return lock.withLock {
        guard let entry, changesRunning == 0, entry.generation == generation,
          entry.maximumPartitions == maximumPartitions
        else { return nil }
        let age = now() &- entry.readAt
        guard age < timeToLive else { return nil }
        hits += 1
        return (entry.snapshot, age)
      }
    }

    /// Taken before a snapshot's first query.
    func begin() -> Token? {
      guard startWatching() else { return nil }
      return lock.withLock {
        reads += 1
        return changesRunning == 0 ? Token(generation: generation, startedAt: now()) : nil
      }
    }

    /// Keeps a snapshot read since `token`, unless something changed meanwhile
    /// or a read that started later has already been kept: an older read
    /// finishing last never replaces a newer one.
    func keep(_ snapshot: RemovalSnapshot, maximumPartitions: Int, since token: Token?) {
      guard let token else { return }
      lock.withLock {
        guard changesRunning == 0, token.generation == generation,
          entry.map({ $0.readAt <= token.startedAt }) ?? true
        else { return }
        entry = Entry(
          snapshot: snapshot, maximumPartitions: maximumPartitions,
          generation: generation, readAt: token.startedAt)
      }
    }

    /// Forgets the kept snapshot.
    func invalidate() {
      lock.withLock {
        generation &+= 1
        entry = nil
      }
    }

    /// Called as a tool starts. Returns the change to finish when it ends,
    /// or nil for a tool that only reads.
    func starting(_ executable: String, _ arguments: [String]) -> Change? {
      guard Self.mayChangeDisks(executable, arguments) else { return nil }
      lock.withLock {
        changesRunning += 1
        generation &+= 1
        entry = nil
      }
      return Change(self)
    }

    fileprivate func changeFinished() {
      lock.withLock {
        changesRunning = max(0, changesRunning - 1)
        generation &+= 1
        entry = nil
      }
    }

    private func startWatching() -> Bool {
      if let watching = lock.withLock({ watching }) { return watching }
      // Started outside the lock: the first report may arrive at once.
      let started = watch { [weak self] in self?.invalidate() }
      return lock.withLock {
        if watching == nil {
          watching = started
          generation &+= 1
          entry = nil
        }
        return watching ?? false
      }
    }

    /// Whether a tool run may change a disk's partitions, volumes or mounts.
    /// Only diskutil's queries and a few tools that never touch disks count
    /// as reads; anything else counts as a change.
    static func mayChangeDisks(_ executable: String, _ arguments: [String]) -> Bool {
      switch URL(fileURLWithPath: executable).lastPathComponent {
      case "diskutil":
        switch arguments.first {
        case "info", "list", "activity": return false
        case "apfs":
          let verb = arguments.dropFirst().first ?? ""
          if ["list", "listUsers", "listVolumeGroups", "listSnapshots", "listCryptoUsers"]
            .contains(verb)
          {
            return false
          }
          return !(verb == "resizeContainer" && arguments.dropFirst(3).first == "limits")
        default: return true
        }
      case "bless": return !["--getBoot", "--info"].contains(arguments.first ?? "")
      case "codesign", "pmset", "launchctl", "ps", "sysctl", "sw_vers": return false
      default: return true
      }
    }
  }

  /// Reports every disk Disk Arbitration sees appear, disappear or change
  /// its description, for as long as the process runs.
  enum DiskArbitrationChanges {
    private static let queue = DispatchQueue(label: "org.aurorasilicon.installer.disk-changes")
    nonisolated(unsafe) private static var session: DASession?
    nonisolated(unsafe) private static var report: (@Sendable () -> Void)?

    static func start(_ onChange: @escaping @Sendable () -> Void) -> Bool {
      queue.sync {
        if session != nil { return true }
        guard let created = DASessionCreate(kCFAllocatorDefault) else { return false }
        report = onChange
        DARegisterDiskAppearedCallback(
          created, nil, { _, _ in DiskArbitrationChanges.changed() }, nil)
        DARegisterDiskDisappearedCallback(
          created, nil, { _, _ in DiskArbitrationChanges.changed() }, nil)
        DARegisterDiskDescriptionChangedCallback(
          created, nil, nil, { _, _, _ in DiskArbitrationChanges.changed() }, nil)
        DASessionSetDispatchQueue(created, queue)
        session = created
        return true
      }
    }

    /// Runs on `queue`.
    private static func changed() { report?() }
  }
#endif
