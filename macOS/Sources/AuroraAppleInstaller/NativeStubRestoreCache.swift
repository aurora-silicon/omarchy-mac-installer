#if os(macOS)
  import AuroraFirmware
  import Darwin
  import Foundation

  /// Verified ranges of a restore image, each with a private checksum record,
  /// in one cache per image named by the digest of its source: the image's
  /// URL and length. Every attempt and installation that reads that image
  /// shares the cache, whatever its plan, so nothing is downloaded twice.
  ///
  /// Ranges of 64 KiB or more are kept exactly as read. Smaller reads, mostly
  /// the ZIP local headers of small members stored next to each other, go
  /// through aligned windows of `windowBytes`: one request and one kept range
  /// serve every such read inside a window.
  ///
  /// A cache outlives jobs. It is removed only when its image is no longer
  /// one the installer can select, or, least recently used first, while all
  /// caches together exceed `maximumRetainedBytes`.
  actor NativeStubRestoreCache: FirmwareRangeReading {
    static let prefix = "native-restore-cache-"
    /// Earlier installers named a cache after the approved plan, so a new
    /// plan for the same image started from nothing. Those are adopted.
    static let planPrefix = "native-stub-cache-"
    static let maximumRetainedBytes = 8 << 30
    static let reserveBytes: UInt64 = 4 << 30
    static let windowBytes = 1 << 20
    static let maximumMemoryWindows = 32

    nonisolated let sizeBytes: Int
    private let source: any FirmwareRangeReading
    private let root: URL
    private let tree: NativeHandoffFileTree
    private let owner: uid_t
    private final class SharedFetch: @unchecked Sendable {
      private final class WaiterToken: @unchecked Sendable {
        private let lock = NSLock()
        private var released = false

        func claim() -> Bool {
          lock.withLock {
            guard !released else { return false }
            released = true
            return true
          }
        }
      }

      let task: Task<Data, Error>
      private let lock = NSLock()
      private var waiters = 0
      private var cancelled = false

      init(task: Task<Data, Error>) {
        self.task = task
      }

      func tryAcquire() -> (@Sendable (Bool) -> Void)? {
        let acquired = lock.withLock { () -> Bool in
          guard !cancelled else { return false }
          waiters += 1
          return true
        }
        guard acquired else { return nil }
        let token = WaiterToken()
        return { cancelIfLast in
          guard token.claim() else { return }
          let shouldCancel = self.lock.withLock { () -> Bool in
            guard self.waiters > 0 else { return false }
            self.waiters -= 1
            guard cancelIfLast && self.waiters == 0 else { return false }
            self.cancelled = true
            return true
          }
          if shouldCancel {
            self.task.cancel()
          }
        }
      }
    }

    private var retained = 0
    private var reserved = 0
    private var pending = [String: SharedFetch]()
    private var memory = [String: Data]()
    private var memoryOrder = [String]()

    init(source: any FirmwareRangeReading, root: URL, owner: uid_t, identity: Data) throws {
      self.source = source
      self.root = root
      self.owner = owner
      sizeBytes = source.sizeBytes
      if mkdir(root.path, 0o700) != 0 && errno != EEXIST { throw NativeStubFileError.unsafeFile }
      tree = try NativeHandoffFileTree(root, protected: true, owner: owner)
      var info = stat()
      guard lstat(root.path, &info) == 0, info.st_mode & 0o077 == 0 else {
        throw NativeStubFileError.unsafeFile
      }
      // The directory's modification time records the cache's last use.
      guard utimes(root.path, nil) == 0 else { throw NativeStubFileError.unsafeFile }
      let marker = root.appendingPathComponent("identity.json")
      if FileManager.default.fileExists(atPath: marker.path) {
        guard try tree.read("identity.json", maximum: 65536) == identity else {
          throw NativeStubFileError.invalidPlan
        }
      } else {
        try identity.write(to: marker, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
      }
      let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
      guard files.count <= 8193 else { throw NativeStubFileError.cacheFull }
      retained = 0
      for name in files where name.hasSuffix(".bin") {
        let descriptor = try tree.fileDescriptor(name)
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_uid == owner,
          status.st_mode & S_IFMT == S_IFREG, status.st_size >= 0, status.st_size <= 8 << 20
        else { throw NativeStubFileError.unsafeFile }
        retained += Int(status.st_size)
      }
      guard retained <= Self.maximumRetainedBytes else {
        throw NativeStubFileError.cacheFull
      }
    }

    static func identity(url: URL, bytes: Int) throws -> Data {
      try JSONSerialization.data(
        withJSONObject: ["url": url.absoluteString, "bytes": bytes] as [String: Any],
        options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func root(in directory: URL, identity: Data) -> URL {
      directory.appendingPathComponent(prefix + SHA256Digest(hashing: identity).hexadecimal)
    }

    /// The restore images this installer can select at all.
    static func selectableSources() -> Set<String>? {
      guard let policy = try? NativeInspectionPolicy.sealed() else { return nil }
      return Set(policy.firmware.compactMap { URL(string: $0.sourceURL)?.absoluteString })
    }

    /// Adopts plan-keyed caches, then removes a cache whose identity doesn't
    /// match its name, one whose image is not in `selectable`, and, least
    /// recently used first, others while all caches together exceed
    /// `capacity`. The cache at `current` is never removed for size.
    static func prune(
      in directory: URL, current: URL? = nil, selectable: Set<String>?, owner: uid_t = 0,
      capacity: Int = NativeStubRestoreCache.maximumRetainedBytes
    ) {
      adoptPlanCaches(in: directory, owner: owner)
      guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
      else { return }
      var kept = [(url: URL, used: Int, bytes: Int)]()
      for name in names where name.hasPrefix(prefix) {
        let url = directory.appendingPathComponent(name, isDirectory: true)
        guard let used = ownedDirectory(url, owner: owner) else { continue }
        guard let identity = readIdentity(url, owner: owner),
          root(in: directory, identity: identity).lastPathComponent == name,
          let source = (try? JSONSerialization.jsonObject(with: identity) as? [String: Any])?[
            "url"] as? String,
          selectable?.contains(source) ?? true
        else {
          try? FileManager.default.removeItem(at: url)
          continue
        }
        kept.append((url, used, rangeBytes(in: url)))
      }
      var total = kept.reduce(0) { $0 + $1.bytes }
      for cache in kept.sorted(by: { $0.used < $1.used })
      where total > capacity && cache.url.lastPathComponent != current?.lastPathComponent {
        try? FileManager.default.removeItem(at: cache.url)
        total -= cache.bytes
      }
    }

    /// A plan-keyed cache moves under its image's name, or gives the image's
    /// cache the ranges it lacks. Its plan never bound any range.
    private static func adoptPlanCaches(in directory: URL, owner: uid_t) {
      let fileManager = FileManager.default
      for name in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
      where name.hasPrefix(planPrefix) {
        let legacy = directory.appendingPathComponent(name, isDirectory: true)
        guard ownedDirectory(legacy, owner: owner) != nil else { continue }
        defer { try? fileManager.removeItem(at: legacy) }
        guard let saved = readIdentity(legacy, owner: owner),
          let object = try? JSONSerialization.jsonObject(with: saved) as? [String: Any],
          let source = (object["url"] as? String).flatMap(URL.init(string:)),
          let bytes = object["bytes"] as? Int,
          let identity = try? self.identity(url: source, bytes: bytes)
        else { continue }
        let target = root(in: directory, identity: identity)
        if !fileManager.fileExists(atPath: target.path) {
          let marker = legacy.appendingPathComponent("identity.json")
          guard (try? identity.write(to: marker, options: .atomic)) != nil,
            chmod(marker.path, 0o600) == 0
          else { continue }
          rename(legacy.path, target.path)
          continue
        }
        for record in (try? fileManager.contentsOfDirectory(atPath: legacy.path)) ?? []
        where record.hasSuffix(".json") && record != "identity.json" {
          let range = String(record.dropLast(".json".count))
          guard !fileManager.fileExists(atPath: target.appendingPathComponent(range + ".bin").path),
            !fileManager.fileExists(atPath: target.appendingPathComponent(record).path),
            rename(
              legacy.appendingPathComponent(range + ".bin").path,
              target.appendingPathComponent(range + ".bin").path) == 0
          else { continue }
          rename(
            legacy.appendingPathComponent(record).path,
            target.appendingPathComponent(record).path)
        }
      }
    }

    /// The directory's modification time, the cache's last use, when it is a
    /// private directory of `owner`.
    private static func ownedDirectory(_ url: URL, owner: uid_t) -> Int? {
      var info = stat()
      guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
        info.st_uid == owner, info.st_mode & 0o077 == 0
      else { return nil }
      return Int(info.st_mtimespec.tv_sec)
    }

    private static func readIdentity(_ url: URL, owner: uid_t) -> Data? {
      try? NativeHandoffFileTree(url, protected: true, owner: owner)
        .read("identity.json", maximum: 65536)
    }

    private static func rangeBytes(in url: URL) -> Int {
      let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
      return names.filter { $0.hasSuffix(".bin") }.reduce(0) { total, name in
        var info = stat()
        guard lstat(url.appendingPathComponent(name).path, &info) == 0 else { return total }
        return total + Int(info.st_size)
      }
    }

    static func freeBytes(_ directory: URL) -> UInt64? {
      var status = statfs()
      guard statfs(directory.path, &status) == 0 else { return nil }
      return UInt64(status.f_bavail) * UInt64(status.f_bsize)
    }

    func read(offset: Int, count: Int) async throws -> Data {
      try Task.checkCancellation()
      guard offset >= 0, count > 0, count <= 8 << 20, offset <= sizeBytes - count else {
        throw NativeStubFileError.invalidPlan
      }
      if count >= 65536 {
        if count <= 2 * Self.windowBytes,
          let hit = try await sliceCachedWindows(offset: offset, count: count)
        {
          return hit
        }
        return try await cached(offset: offset, count: count)
      }
      var bytes = Data()
      var cursor = offset
      while cursor < offset + count {
        let start = cursor / Self.windowBytes * Self.windowBytes
        let window = try await cached(
          offset: start, count: min(Self.windowBytes, sizeBytes - start))
        let end = min(start + window.count, offset + count)
        bytes.append(window.subdata(in: (cursor - start)..<(end - start)))
        cursor = end
      }
      return bytes
    }

    private func sliceCachedWindows(offset: Int, count: Int) async throws -> Data? {
      var spans = [(start: Int, windowCount: Int, name: String)]()
      var cursor = offset
      while cursor < offset + count {
        let start = cursor / Self.windowBytes * Self.windowBytes
        let windowCount = min(Self.windowBytes, sizeBytes - start)
        let name = "\(start)-\(windowCount)"
        if memory[name] == nil, pending[name] == nil,
          (try? tree.isAbsent(name + ".json")) != false
        {
          return nil
        }
        spans.append((start, windowCount, name))
        cursor = start + windowCount
      }
      var bytes = Data()
      bytes.reserveCapacity(count)
      cursor = offset
      for span in spans {
        let window = try await cached(offset: span.start, count: span.windowCount)
        let end = min(span.start + window.count, offset + count)
        bytes.append(window.subdata(in: (cursor - span.start)..<(end - span.start)))
        cursor = end
      }
      return bytes
    }

    private func remembered(_ name: String) -> Data? {
      guard let bytes = memory[name] else { return nil }
      if memoryOrder.last != name, let index = memoryOrder.firstIndex(of: name) {
        memoryOrder.remove(at: index)
        memoryOrder.append(name)
      }
      return bytes
    }

    private func remember(_ name: String, bytes: Data) {
      guard bytes.count <= Self.windowBytes else { return }
      if memory[name] == nil {
        while memoryOrder.count >= Self.maximumMemoryWindows {
          let evicted = memoryOrder.removeFirst()
          memory.removeValue(forKey: evicted)
        }
        memoryOrder.append(name)
      } else if memoryOrder.last != name, let index = memoryOrder.firstIndex(of: name) {
        memoryOrder.remove(at: index)
        memoryOrder.append(name)
      }
      memory[name] = bytes
    }

    private func cached(offset: Int, count: Int) async throws -> Data {
      let name = "\(offset)-\(count)"
      while true {
        try Task.checkCancellation()
        if let hit = remembered(name) { return hit }
        let shared: SharedFetch
        let release: @Sendable (Bool) -> Void
        if let existing = pending[name] {
          if let token = existing.tryAcquire() {
            shared = existing
            release = token
          } else {
            _ = try? await existing.task.value
            if pending[name] === existing {
              pending.removeValue(forKey: name)
            }
            continue
          }
        } else {
          let task = Task { try await self.fetch(offset: offset, count: count, name: name) }
          shared = SharedFetch(task: task)
          guard let token = shared.tryAcquire() else {
            task.cancel()
            continue
          }
          pending[name] = shared
          release = token
        }
        defer {
          release(false)
          if pending[name] === shared {
            pending.removeValue(forKey: name)
          }
        }
        let bytes = try await withTaskCancellationHandler {
          try await shared.task.value
        } onCancel: {
          release(true)
        }
        remember(name, bytes: bytes)
        return bytes
      }
    }

    private func fetch(offset: Int, count: Int, name: String) async throws -> Data {
      let cached = try await Self.readVerified(tree: tree, name: name, count: count)
      if let bytes = cached.hit { return bytes }
      if cached.corrupt {
        // A kept range that fails its record is never used: it is dropped
        // and read again, since the cache outlives this attempt.
        for suffix in [".json", ".bin"] {
          if unlink(root.appendingPathComponent(name + suffix).path) != 0 && errno != ENOENT {
            throw NativeStubFileError.changedFile
          }
        }
        retained -= min(retained, cached.droppedBytes)
      }
      guard retained + reserved <= Self.maximumRetainedBytes - count else {
        throw NativeStubFileError.cacheFull
      }
      guard let free = Self.freeBytes(root) else { throw NativeStubFileError.freeSpaceUnavailable }
      // The floor keeps macOS usable; the range and its private copy in
      // flight must fit above it.
      guard free >= Self.reserveBytes + UInt64(count * 2) else {
        throw MacOSFreeSpaceShortfall(
          requiredBytes: Self.reserveBytes + UInt64(count * 2), availableBytes: free)
      }
      reserved += count
      defer { reserved -= count }
      let bytes = try await source.read(offset: offset, count: count)
      guard bytes.count == count else { throw NativeStubFileError.changedFile }
      try await Self.writeCached(tree: tree, owner: owner, name: name, bytes: bytes)
      retained += count
      return bytes
    }

    /// Reads and SHA-256-verifies a cached range off the actor executor so
    /// concurrent `RangesAhead` hits do not serialize on the cache actor.
    nonisolated private static func readVerified(
      tree: NativeHandoffFileTree, name: String, count: Int
    ) async throws -> (hit: Data?, corrupt: Bool, droppedBytes: Int) {
      if try tree.isAbsent(name + ".json") {
        // An interrupted write or power loss can leave an orphan `.bin` with
        // no companion `.json`. Flag it as corrupt so the caller unlinks it
        // cleanly before redownloading instead of hitting `EEXIST` on publish.
        if try !tree.isAbsent(name + ".bin") {
          let orphanSize = (try? tree.read(name + ".bin", maximum: 8 << 20).count) ?? 0
          return (nil, true, orphanSize)
        }
        return (nil, false, 0)
      }
      let record = try? JSONDecoder().decode(
        NativeStubFileIdentity.self,
        from: tree.read(name + ".json", maximum: 4096))
      let bytes = try? tree.read(name + ".bin", maximum: 8 << 20)
      if let record, let bytes, record.bytes == count, bytes.count == count,
        NativeStubFileStore.hash(bytes) == record.sha256
      {
        return (bytes, false, 0)
      }
      return (nil, true, bytes?.count ?? 0)
    }

    /// Atomically publishes `.bin` then `.json` for a regenerable cache entry
    /// off the actor executor. Every subsequent cache hit re-verifies `.bin`
    /// against `.json`'s SHA-256 and drops any partial/corrupt entry, so
    /// per-chunk fsync and readback are unnecessary here.
    nonisolated private static func writeCached(
      tree: NativeHandoffFileTree, owner: uid_t, name: String, bytes: Data
    ) async throws {
      let identity = NativeStubFileIdentity(
        bytes: bytes.count, sha256: NativeStubFileStore.hash(bytes))
      let metadata = try JSONEncoder().encode(identity)
      try publishCacheFile(bytes, at: name + ".bin", expected: identity, tree: tree, owner: owner)
      try publishCacheFile(
        metadata, at: name + ".json",
        expected: NativeStubFileIdentity(
          bytes: metadata.count, sha256: NativeStubFileStore.hash(metadata)),
        tree: tree, owner: owner)
    }

    nonisolated private static func publishCacheFile(
      _ data: Data, at path: String, expected: NativeStubFileIdentity,
      tree: NativeHandoffFileTree, owner: uid_t
    ) throws {
      let (parent, leaf) = try tree.writableParent(path)
      defer { close(parent) }
      let temporary = ".aurora-cache-" + NativeStubFileStore.hash(Data(path.utf8))
      var stale = stat()
      if fstatat(parent, temporary, &stale, AT_SYMLINK_NOFOLLOW) == 0 {
        guard stale.st_mode & S_IFMT == S_IFREG, stale.st_uid == owner, stale.st_mode & 0o022 == 0,
          stale.st_nlink == 1, unlinkat(parent, temporary, 0) == 0
        else { throw NativeStubFileError.unsafeFile }
      } else if errno != ENOENT {
        throw NativeStubFileError.unsafeFile
      }
      let descriptor = openat(
        parent, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard descriptor >= 0 else { throw NativeStubFileError.writeFailed }
      defer {
        close(descriptor)
        unlinkat(parent, temporary, 0)
      }
      try data.withUnsafeBytes { buffer in
        guard let base = buffer.baseAddress else { return }
        var cursor = 0
        while cursor < data.count {
          let written = pwrite(
            descriptor, base.advanced(by: cursor), data.count - cursor, off_t(cursor))
          if written < 0 && errno == EINTR { continue }
          guard written > 0 else { throw NativeStubFileError.writeFailed }
          cursor += written
        }
      }
      try Task.checkCancellation()
      if renameatx_np(parent, temporary, parent, leaf, UInt32(RENAME_EXCL)) != 0 {
        guard errno == EEXIST else { throw NativeStubFileError.writeFailed }
        let existing = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard existing >= 0 else { throw NativeStubFileError.unsafeFile }
        defer { close(existing) }
        guard
          try NativeStubFileStore.identity(existing, owner: owner, maximum: data.count)
            == expected
        else { throw NativeStubFileError.changedFile }
      }
    }

    /// Bytes of the ranges kept on disk that overlap any of `spans`.
    func cachedBytes(overlapping spans: [Range<Int>]) throws -> UInt64 {
      var total: UInt64 = 0
      for name in try FileManager.default.contentsOfDirectory(atPath: root.path)
      where name.hasSuffix(".bin") {
        let parts = name.dropLast(4).split(separator: "-")
        guard parts.count == 2, let offset = Int(parts[0]), let count = Int(parts[1]), count > 0
        else { continue }
        let range = offset..<(offset + count)
        if spans.contains(where: { $0.overlaps(range) }) { total += UInt64(count) }
      }
      return total
    }

    func retire() throws {
      try FileManager.default.removeItem(at: root)
    }
  }

  /// Restore-image cache pruning the helper does when it starts, before it
  /// answers any request.
  public enum RestoreImageCacheHousekeeping {
    /// Plan-keyed caches are adopted, caches of images the installer can no
    /// longer select are removed, and all caches together stay under the cap.
    public static func run(in workingDirectory: URL) {
      NativeStubRestoreCache.prune(
        in: workingDirectory, selectable: NativeStubRestoreCache.selectableSources(),
        owner: geteuid())
    }
  }
#endif
