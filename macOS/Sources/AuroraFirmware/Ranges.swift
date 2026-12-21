// SPDX-License-Identifier: MIT
import Darwin
import Foundation

struct DecodedSegment: Sendable {
  let offset: Int
  let size: Int
  let plainSize: Int
  let hash: String
  let mac: Data
  let cluster: Int
  let index: Int
}

private struct SegmentDecodeItem: Sendable {
  let id: Int
  let data: Data
  let description: DecodedSegment
  let clusterKey: Data
}

private func decodeSegment(_ item: SegmentDecodeItem) throws -> Data {
  let material = derive(
    item.clusterKey, info: indexedInfo("AEA_SK", item.description.index), size: 80)
  try authenticate(material, data: item.data, expected: item.description.mac)
  var plain = try ctr(material, data: item.data)
  if item.description.size != item.description.plainSize {
    plain = try boundedLZFSE(plain, maximum: item.description.plainSize)
  }
  try require(
    plain.count == item.description.plainSize && plain.sha256 == item.description.hash,
    "AEA plaintext segment SHA-256 mismatch.")
  return plain
}
func decodeRanges(_ recipe: RangeRecipe, fetched: [RangeRecord: Data]) async throws -> [Int: Data] {
  guard let prefix = fetched[recipe.prefix] else { throw RestoreFailure("Missing AEA prefix.") }
  try require(
    try prefix.count >= 156 && prefix.part(0, 4) == Data("AEA1".utf8) && prefix.little(4, 4) == 1,
    "Unsupported AEA range profile.")
  let length = try prefix.little(8, 4)
  try require(
    length <= 1024 * 1024 && prefix.count == 12 + length + 32 + 112, "Invalid AEA prefix length.")
  let md = try metadata(prefix)
  guard let raw = md["com.apple.wkms.fcs-key-url"], let url = String(data: raw, encoding: .utf8)
  else {
    throw RestoreFailure("Missing FCS key URL.")
  }
  let key = try await unwrap(md, releaseKey: fetchKey(url))
  return try decodeRanges(recipe, fetched: fetched, archiveKey: key)
}
func decodeRanges(_ recipe: RangeRecipe, fetched: [RangeRecord: Data], archiveKey: Data) throws
  -> [Int: Data]
{
  guard let prefix = fetched[recipe.prefix] else { throw RestoreFailure("Missing AEA prefix.") }
  let length = try prefix.little(8, 4)
  let auth = try prefix.part(12, length)
  let salt = try prefix.part(12 + length, 32)
  let main = derive(
    archiveKey, salt: salt, info: try Data("AEA_AMK".utf8) + prefix.part(4, 4), size: 32)
  let root = try prefix.part(44 + length, 112)
  let rootMaterial = derive(main, info: Data("AEA_RHEK".utf8), size: 80)
  try authenticate(
    rootMaterial, data: root.part(32, 48), salt: root.part(80, 32) + auth,
    expected: root.part(0, 32))
  let rootPlain = try ctr(rootMaterial, data: root.part(32, 48))
  try require(
    try rootPlain.little(0, 8) == recipe.systemImage.decoded.sizeBytes
      && rootPlain.little(8, 8) == recipe.systemImage.sizeBytes
      && rootPlain.little(16, 4) == segmentBytes && rootPlain.little(20, 4) == clusterWidth
      && rootPlain[24] == UInt8(ascii: "e") && rootPlain[25] == 2,
    "AEA image parameters differ from recipe.")
  var descriptions: [Int: DecodedSegment] = [:]
  var clusterKeys: [Int: Data] = [:]
  clusterKeys.reserveCapacity(recipe.headers.count)
  for header in recipe.headers {
    guard let data = fetched[header.record] else { throw RestoreFailure("Missing AEA cluster.") }
    let clusterKey = derive(main, info: indexedInfo("AEA_CK", header.cluster), size: 32)
    clusterKeys[header.cluster] = clusterKey
    let material = derive(clusterKey, info: Data("AEA_CHEK".utf8), size: 80)
    let expected = try unhex(header.expectedMAC)
    if header.cluster == 0 {
      try require(
        try expected == root.part(80, 32) && header.offset == recipe.prefix.size,
        "AEA first cluster differs from root.")
    }
    let split = clusterWidth * 40
    try authenticate(
      material, data: data.part(0, split), salt: data.part(split, data.count - split),
      expected: expected)
    let plain = try ctr(material, data: data.part(0, split))
    var offset = header.offset + header.size
    for index in 0..<clusterWidth {
      let id = header.cluster * clusterWidth + index
      let entry = try plain.part(index * 40, 40)
      let plainSize = try entry.little(0, 4)
      let size = try entry.little(4, 4)
      let expectedSize = min(
        segmentBytes, max(0, recipe.systemImage.decoded.sizeBytes - id * segmentBytes))
      try require(
        plainSize == expectedSize && size <= plainSize && (plainSize == 0 || size > 0)
          && offset <= recipe.systemImage.sizeBytes - size, "Invalid AEA segment bounds.")
      if recipe.segments[String(id)] != nil {
        descriptions[id] = DecodedSegment(
          offset: offset, size: size, plainSize: plainSize,
          hash: try entry.part(8, 32).map { String(format: "%02x", $0) }.joined(),
          mac: try data.part(split + 32 + index * 32, 32), cluster: header.cluster, index: index)
      }
      offset += size
    }
  }
  var workItems: [SegmentDecodeItem] = []
  workItems.reserveCapacity(recipe.segments.count)
  for (key, record) in recipe.segments {
    try Task.checkCancellation()
    guard let id = Int(key), let description = descriptions[id],
      let clusterKey = clusterKeys[description.cluster],
      description.offset == record.offset, description.size == record.size,
      let data = fetched[record]
    else { throw RestoreFailure("AEA segment differs from recipe.") }
    workItems.append(
      SegmentDecodeItem(id: id, data: data, description: description, clusterKey: clusterKey))
  }
  workItems.sort { $0.id < $1.id }
  var decoded: [Int: Data] = [:]
  decoded.reserveCapacity(workItems.count)
  if workItems.count <= 1 {
    for item in workItems {
      try Task.checkCancellation()
      decoded[item.id] = try decodeSegment(item)
    }
  } else {
    let items = workItems
    let workers = min(items.count, max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8)))
    let slots = ConcurrentSlotBuffer<Result<Data, any Error>>(count: items.count)
    defer { slots.deallocate() }
    DispatchQueue.concurrentPerform(iterations: workers) { worker in
      let start = worker * items.count / workers
      let end = (worker + 1) * items.count / workers
      for index in start..<end {
        if Task.isCancelled {
          slots.store(.failure(CancellationError()), at: index)
          return
        }
        do {
          slots.store(.success(try decodeSegment(items[index])), at: index)
        } catch {
          slots.store(.failure(error), at: index)
        }
      }
    }
    for index in 0..<items.count {
      try Task.checkCancellation()
      guard let outcome = slots.load(at: index) else { throw CancellationError() }
      decoded[items[index].id] = try outcome.get()
    }
  }
  return decoded
}

private func assembleRangeFile(_ file: RangeFile, decoded: [Int: Data]) throws -> Data {
  var storage: [Data] = []
  storage.reserveCapacity(file.storage.count)
  for record in file.storage {
    var data = Data()
    data.reserveCapacity(record.size)
    for span in record.spans {
      var offset = span.offset
      var remaining = span.size
      while remaining > 0 {
        guard let segment = decoded[offset / segmentBytes], offset % segmentBytes < segment.count
        else {
          throw RestoreFailure("Missing plaintext dependency.")
        }
        let count = min(remaining, segment.count - offset % segmentBytes)
        data.append(try segment.part(offset % segmentBytes, count))
        offset += count
        remaining -= count
      }
    }
    try require(
      data.count == record.size && data.sha256 == record.sha256, "APFS storage SHA-256 mismatch.")
    storage.append(data)
  }
  var result = try file.compressed ? decompressStorage(storage) : storage[0]
  try require(result.sha256 == file.rawSHA256, "Source firmware SHA-256 mismatch.")
  if file.transform == "nvram" {
    try require(result.allSatisfy { $0 <= 127 }, "Non-ASCII NVRAM.")
    var normalized = ""
    for line in String(decoding: result, as: UTF8.self).components(separatedBy: "\n")
    where !line.isEmpty {
      guard let equal = line.firstIndex(of: "=") else {
        throw RestoreFailure("Invalid NVRAM record.")
      }
      normalized +=
        line[..<equal].trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\u{b}\u{c}"))
        + "=" + line[line.index(after: equal)...] + "\n"
    }
    result = Data(normalized.utf8)
  }
  try require(
    result.count == file.size && result.sha256 == file.sha256, "Output firmware SHA-256 mismatch.")
  return result
}

func assembleRangeFiles(
  _ recipe: RangeRecipe, decoded: [Int: Data], output: URL, workspace: URL? = nil
) throws {
  try require(!exists(output), "Firmware output already exists.")
  let fm = FileManager.default
  let work = try workspace ?? privateDirectory(beside: output, prefix: ".firmware-ranges-")
  defer { try? fm.removeItem(at: work) }
  let assembled: [Data]
  if recipe.files.count <= 1 {
    assembled = try recipe.files.map { file in
      try Task.checkCancellation()
      return try assembleRangeFile(file, decoded: decoded)
    }
  } else {
    let files = recipe.files
    let workers = min(files.count, max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8)))
    let slots = ConcurrentSlotBuffer<Result<Data, any Error>>(count: files.count)
    defer { slots.deallocate() }
    DispatchQueue.concurrentPerform(iterations: workers) { worker in
      let start = worker * files.count / workers
      let end = (worker + 1) * files.count / workers
      for index in start..<end {
        if Task.isCancelled {
          slots.store(.failure(CancellationError()), at: index)
          return
        }
        do {
          slots.store(.success(try assembleRangeFile(files[index], decoded: decoded)), at: index)
        } catch {
          slots.store(.failure(error), at: index)
        }
      }
    }
    var results: [Data] = []
    results.reserveCapacity(files.count)
    for index in 0..<files.count {
      try Task.checkCancellation()
      guard let outcome = slots.load(at: index) else { throw CancellationError() }
      results.append(try outcome.get())
    }
    assembled = results
  }
  for (file, result) in zip(recipe.files, assembled) {
    try Task.checkCancellation()
    let target = work.appendingPathComponent(file.name)
    try fm.createDirectory(
      at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try writePrivate(result, to: target)
  }
  try Task.checkCancellation()
  var directories: Set<URL> = [work]
  for file in recipe.files {
    var directory = work.appendingPathComponent(file.name).deletingLastPathComponent()
    while directory.path != work.path {
      directories.insert(directory)
      directory.deleteLastPathComponent()
    }
  }
  for directory in directories.sorted(by: { $0.path.count > $1.path.count }) {
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    try require(fd >= 0, "Cannot open firmware output directory.")
    defer { close(fd) }
    try require(fsync(fd) == 0, "Cannot sync firmware output directory.")
  }
  // RENAME_EXCL makes the final publication atomic and refuses even an empty racing directory.
  try require(
    renamex_np(work.path, output.path, UInt32(RENAME_EXCL)) == 0,
    "Cannot publish firmware without replacing an existing output.")
  let parent = open(output.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
  try require(parent >= 0, "Cannot open firmware publication directory.")
  defer { close(parent) }
  try require(fsync(parent) == 0, "Cannot sync firmware publication directory.")
}

func extractFirmwareRecipe(
  _ recipe: RangeRecipe, output: URL,
  cache: FirmwareRangeCache? = nil,
  progress: @Sendable (FirmwareExtractionProgress) -> Void
) async throws -> Int {
  // Admission and publication failures never trigger a whole-IPSW fallback.
  try recipe.validate()
  try require(!exists(output), "Firmware output already exists.")
  let decoded: [Int: Data]
  if recipe.files.isEmpty {
    decoded = [:]
  } else {
    do {
      let header: Data
      if let cache {
        header = try await cache.fetch(recipe.source, record: recipe.zipHeader, base: 0)
      } else {
        header = try await fetchRange(recipe.source, record: recipe.zipHeader, base: 0)
      }
      try require(
        try header.part(0, 4) == Data([0x50, 0x4b, 3, 4]) && header.little(8, 2) == 0,
        "System image is not a stored ZIP member.")
      let nameSize = try header.little(26, 2)
      let extraSize = try header.little(28, 2)
      try require(
        try header.count == 30 + nameSize + extraSize
          && header.part(30, nameSize) == Data(recipe.systemImage.member.utf8),
        "ZIP member identity mismatch.")
      let records =
        [recipe.prefix] + recipe.headers.map(\.record)
        + recipe.segments.keys.sorted().compactMap { recipe.segments[$0] }
      let total = recipe.zipHeader.size + records.reduce(0) { $0 + $1.size }
      var completed = header.count
      progress(
        FirmwareExtractionProgress(
          stage: .downloading, completedBytes: completed, totalBytes: total))
      let fetched = try await withThrowingTaskGroup(of: (RangeRecord, Data).self) { group in
        var next = 0
        func submit(_ record: RangeRecord) {
          group.addTask {
            if let cache {
              return (
                record,
                try await cache.fetch(recipe.source, record: record, base: recipe.memberOffset)
              )
            }
            return (
              record, try await fetchRange(recipe.source, record: record, base: recipe.memberOffset)
            )
          }
        }
        while next < min(6, records.count) {
          submit(records[next])
          next += 1
        }
        var fetched: [RangeRecord: Data] = [:]
        while let (record, data) = try await group.next() {
          fetched[record] = data
          completed += data.count
          progress(
            FirmwareExtractionProgress(
              stage: .downloading, completedBytes: completed, totalBytes: total))
          if next < records.count {
            submit(records[next])
            next += 1
          }
        }
        return fetched
      }
      progress(
        FirmwareExtractionProgress(stage: .authenticating, completedBytes: total, totalBytes: total)
      )
      decoded = try await decodeRanges(recipe, fetched: fetched)
    } catch {
      try Task.checkCancellation()
      throw recipeFetchFailure(error)
    }
  }
  let total =
    recipe.files.isEmpty
    ? 0
    : recipe.zipHeader.size + recipe.prefix.size
      + recipe.headers.reduce(0) { $0 + $1.size }
      + recipe.segments.values.reduce(0) { $0 + $1.size }
  progress(FirmwareExtractionProgress(stage: .writing, completedBytes: total, totalBytes: total))
  let workspace = try await cache?.publicationWorkspace(beside: output)
  try assembleRangeFiles(recipe, decoded: decoded, output: output, workspace: workspace)
  progress(FirmwareExtractionProgress(stage: .complete, completedBytes: total, totalBytes: total))
  return total
}

/// What a failed recipe download or decode is thrown as. A cancellation stays
/// a cancellation. A transient transport failure (a lost connection, a
/// timeout, a server error) stays itself, so the installer reports it as an
/// interrupted download it can resume rather than as a firmware failure.
/// Anything else becomes a `RestoreFailure`.
func recipeFetchFailure(_ error: any Error) -> any Error {
  if error is CancellationError || (error as? URLError)?.code == .cancelled {
    return CancellationError()
  }
  if TransientTransport.isTransient(error) { return error }
  return RestoreFailure(error.localizedDescription, fallback: true)
}

// Retained for decoder regression tests; native callers use the admitted plan API.
func extractFirmwareRanges(_ path: URL, digest: String, output: URL) async throws {
  _ = try await extractFirmwareRecipe(
    readRecipe(path, digest: digest), output: output, progress: { _ in })
}
