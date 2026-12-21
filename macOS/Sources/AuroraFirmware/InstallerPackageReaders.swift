// SPDX-License-Identifier: MIT
import Foundation

#if canImport(FoundationXML)
  import FoundationXML
#endif

// Read-only views into Apple's full macOS installer package, all over
// `FirmwareRangeReading`, so nothing is extracted or downloaded whole:
//
//   InstallAssistant.pkg (xar) -> SharedSupport.dmg (UDIF) -> GPT
//     -> HFS+ volume -> the one MobileAsset update archive (zip)
//
// Every structure is parsed with explicit size caps and refuses anything
// it does not understand. The update archive at the end is opened with
// `IPSWArchive`, as for any other restore image source.

/// A window of another source.
public struct FirmwareRangeSlice: FirmwareRangeReading {
  public let sizeBytes: Int
  private let base: any FirmwareRangeReading
  private let offset: Int

  public init(_ base: any FirmwareRangeReading, offset: Int, count: Int) throws {
    try require(
      offset >= 0 && count >= 0 && offset <= base.sizeBytes && count <= base.sizeBytes - offset,
      "Range slice is outside its source.")
    self.base = base
    self.offset = offset
    self.sizeBytes = count
  }

  public func read(offset: Int, count: Int) async throws -> Data {
    try require(
      offset >= 0 && count >= 0 && offset <= sizeBytes && count <= sizeBytes - offset,
      "Read past the end of a range slice.")
    return try await readExactly(base, self.offset + offset, count)
  }
}

/// The largest single read these readers ask of their source: the HTTP
/// range reader refuses more than 8 MiB at once.
let installerPackageReadBytes = 4 << 20

/// `count` bytes at `offset`, asked of the source in reads of at most
/// `installerPackageReadBytes`.
private func readExactly(_ source: any FirmwareRangeReading, _ offset: Int, _ count: Int)
  async throws -> Data
{
  var data = Data()
  data.reserveCapacity(count)
  while data.count < count {
    let piece = min(installerPackageReadBytes, count - data.count)
    let bytes = try await source.read(offset: offset + data.count, count: piece)
    try require(bytes.count == piece, "Short read from an installer package source.")
    data.append(bytes)
  }
  return data
}

extension Data {
  fileprivate func bigEndian(_ offset: Int, _ count: Int) throws -> Int {
    try require(
      count > 0 && count <= 8 && offset >= 0 && offset + count <= self.count, "Truncated record.")
    var value: UInt64 = 0
    for index in 0..<count { value = value << 8 | UInt64(self[startIndex + offset + index]) }
    try require(value <= UInt64(Int.max), "Value out of range.")
    return Int(value)
  }

  fileprivate func littleEndian(_ offset: Int, _ count: Int) throws -> Int {
    try require(
      count > 0 && count <= 8 && offset >= 0 && offset + count <= self.count, "Truncated record.")
    var value: UInt64 = 0
    for index in (0..<count).reversed() {
      value = value << 8 | UInt64(self[startIndex + offset + index])
    }
    try require(value <= UInt64(Int.max), "Value out of range.")
    return Int(value)
  }

  fileprivate func slice(_ offset: Int, _ count: Int) throws -> Data {
    try require(offset >= 0 && count >= 0 && offset + count <= self.count, "Truncated record.")
    return Data(self[(startIndex + offset)..<(startIndex + offset + count)])
  }
}

/// An XML property list from untrusted bytes. Apple's Software Update
/// catalog and a UDIF resource fork are always XML; refusing anything else
/// keeps Foundation's binary and old-style (OpenStep) parsers away from
/// arbitrary input.
func xmlPropertyList(_ data: Data) throws -> Any {
  let head = data.prefix(256).drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D })
  let bom = Data([0xEF, 0xBB, 0xBF])
  let text = head.starts(with: bom) ? head.dropFirst(3) : head
  try require(
    text.starts(with: Data("<?xml".utf8)) || text.starts(with: Data("<plist".utf8)),
    "Not an XML property list.")
  var format = PropertyListSerialization.PropertyListFormat.xml
  let object = try PropertyListSerialization.propertyList(from: data, format: &format)
  try require(format == .xml, "Not an XML property list.")
  return object
}

// MARK: - xar (.pkg)

/// The top-level files of a xar archive (an installer package).
public struct XARArchive: Sendable {
  public struct Member: Equatable, Sendable {
    public let name: String
    public let offset: Int
    public let length: Int
    /// Only stored ("application/octet-stream") members can be read in ranges.
    public let isStored: Bool
  }

  static let tocCap = 8 << 20
  public let members: [String: Member]
  private let source: any FirmwareRangeReading

  public static func open(_ source: any FirmwareRangeReading) async throws -> Self {
    let head = try await readExactly(source, 0, 28)
    try require(head.prefix(4) == Data("xar!".utf8), "Not a xar archive.")
    let headerSize = try head.bigEndian(4, 2)
    let compressed = try head.bigEndian(8, 8)
    let uncompressed = try head.bigEndian(16, 8)
    try require(
      headerSize >= 28 && headerSize <= 4096 && compressed > 0 && compressed <= tocCap
        && uncompressed > 0 && uncompressed <= tocCap
        && headerSize + compressed <= source.sizeBytes,
      "Invalid xar table of contents bounds.")
    let toc = try inflateZlib(
      await readExactly(source, headerSize, compressed), expected: uncompressed)
    let heap = headerSize + compressed
    let parsed = try XARTableOfContents.parse(toc)
    var members = [String: Member]()
    for file in parsed {
      try require(
        file.offset >= 0 && file.length >= 0 && file.offset <= source.sizeBytes
          && file.length <= source.sizeBytes && heap + file.offset <= source.sizeBytes
          && file.length <= source.sizeBytes - heap - file.offset,
        "xar member is outside the archive.")
      try require(members[file.name] == nil, "Duplicate xar member.")
      members[file.name] = Member(
        name: file.name, offset: heap + file.offset, length: file.length,
        isStored: file.encoding == "application/octet-stream")
    }
    return Self(members: members, source: source)
  }

  /// A stored member as its own range source.
  public func member(_ name: String) throws -> FirmwareRangeSlice {
    guard let member = members[name] else {
      throw RestoreFailure("The installer package has no \(name).")
    }
    try require(member.isStored, "\(name) is compressed inside the installer package.")
    return try FirmwareRangeSlice(source, offset: member.offset, count: member.length)
  }
}

/// Top-level `<file>` entries of a xar TOC (`name`, `data/offset`,
/// `data/length`, `data/encoding@style`). Nested files are ignored.
final class XARTableOfContents: NSObject, XMLParserDelegate {
  struct File {
    var name = ""
    var offset = -1
    var length = -1
    var encoding = ""
  }

  private var stack = [String]()
  private var current: File?
  private var text = ""
  private(set) var files = [File]()
  private var failed = false

  static func parse(_ xml: Data) throws -> [File] {
    let parser = XMLParser(data: xml)
    let delegate = XARTableOfContents()
    parser.delegate = delegate
    parser.shouldResolveExternalEntities = false
    try require(parser.parse() && !delegate.failed, "Invalid xar table of contents.")
    try require(delegate.files.count <= 4096, "Too many xar members.")
    return delegate.files
  }

  func parser(
    _ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
    qualifiedName: String?, attributes: [String: String] = [:]
  ) {
    stack.append(name)
    text = ""
    guard stack.count <= 64 else {
      failed = true
      parser.abortParsing()
      return
    }
    // xar > toc > file is a top-level member.
    if name == "file", stack.count == 3 { current = File() }
    if name == "encoding", stack.count == 5, stack[3] == "data" {
      current?.encoding = attributes["style"] ?? ""
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    if text.utf8.count < 4096 { text += string }
  }

  func parser(
    _ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
    qualifiedName: String?
  ) {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if stack.count == 4, name == "name", stack[2] == "file" { current?.name = value }
    if stack.count == 5, stack[3] == "data" {
      if name == "offset" { current?.offset = Int(value) ?? -1 }
      if name == "length" { current?.length = Int(value) ?? -1 }
    }
    if name == "file", stack.count == 3, let file = current {
      if file.offset >= 0, file.length >= 0, !file.name.isEmpty { files.append(file) }
      current = nil
    }
    stack.removeLast()
    text = ""
  }
}

// MARK: - UDIF (.dmg)

/// The whole disk of a UDIF image whose chunks are raw, zero or zlib.
public final class UDIFDiskImage: FirmwareRangeReading, @unchecked Sendable {
  struct Chunk {
    let firstSector: Int
    let sectors: Int
    let kind: UInt32
    let fileOffset: Int
    let fileLength: Int
  }

  static let raw: UInt32 = 0x1
  static let zero: UInt32 = 0x0
  static let ignore: UInt32 = 0x2
  static let zlib: UInt32 = 0x8000_0005
  static let comment: UInt32 = 0x7FFF_FFFE
  static let end: UInt32 = 0xFFFF_FFFF
  static let chunkCap = 64 << 20
  /// 64 TiB: far beyond any installer image, far below Int.max.
  static let limit = 1 << 46

  public let sizeBytes: Int
  let chunks: [Chunk]
  private let source: any FirmwareRangeReading
  private let lock = NSLock()
  private var cache = [Int: Data]()
  private var cacheOrder = [Int]()

  public static func open(_ source: any FirmwareRangeReading) async throws -> UDIFDiskImage {
    try require(source.sizeBytes >= 512, "Disk image is too small.")
    let koly = try await readExactly(source, source.sizeBytes - 512, 512)
    try require(koly.prefix(4) == Data("koly".utf8), "No UDIF trailer: not a disk image.")
    let dataForkOffset = try koly.bigEndian(0x18, 8)
    try require(dataForkOffset <= source.sizeBytes, "Invalid UDIF data fork offset.")
    let xmlOffset = try koly.bigEndian(0xD8, 8)
    let xmlLength = try koly.bigEndian(0xE0, 8)
    try require(
      xmlLength > 0 && xmlLength <= 32 << 20 && xmlOffset <= source.sizeBytes - xmlLength,
      "Invalid UDIF resource bounds.")
    let xml = try await readExactly(source, xmlOffset, xmlLength)
    guard
      let plist = try xmlPropertyList(xml) as? [String: Any],
      let fork = plist["resource-fork"] as? [String: Any],
      let blkx = fork["blkx"] as? [[String: Any]]
    else { throw RestoreFailure("Disk image has no block map.") }
    var chunks = [Chunk]()
    for entry in blkx {
      guard let mish = entry["Data"] as? Data, mish.count >= 204,
        mish.prefix(4) == Data("mish".utf8)
      else { throw RestoreFailure("Invalid disk image block map.") }
      let first = try mish.bigEndian(8, 8)
      let base = try mish.bigEndian(24, 8)
      let count = try mish.bigEndian(200, 4)
      // Every parsed position stays far below Int.max, so no sum overflows.
      try require(first <= limit && base <= limit, "Invalid disk image block map.")
      try require(count <= 1 << 20 && mish.count >= 204 + 40 * count, "Invalid block map size.")
      for index in 0..<count {
        let at = 204 + 40 * index
        let kind = UInt32(try mish.bigEndian(at, 4))
        if kind == end || kind == comment { continue }
        try require(
          [raw, zero, ignore, zlib].contains(kind),
          String(format: "Unsupported disk image chunk type 0x%08x.", kind))
        let start = try mish.bigEndian(at + 8, 8)
        let sectors = try mish.bigEndian(at + 16, 8)
        let offset = try mish.bigEndian(at + 24, 8)
        let length = try mish.bigEndian(at + 32, 8)
        try require(
          start <= limit && sectors <= limit / 512 && offset <= limit && length <= limit,
          "Invalid disk image chunk.")
        // An empty chunk carries no data. Only a compressed chunk is held in
        // memory, so only it is capped.
        if sectors == 0 { continue }
        try require(
          sectors > 0 && (kind != zlib || sectors <= chunkCap / 512),
          "Invalid disk image chunk size.")
        let fileOffset = dataForkOffset + base + offset
        if kind == raw || kind == zlib {
          try require(
            length > 0 && (kind == raw || length <= chunkCap)
              && fileOffset <= source.sizeBytes - length,
            "Disk image chunk is outside the file.")
        }
        if kind == raw { try require(length == sectors * 512, "Raw chunk length mismatch.") }
        chunks.append(
          Chunk(
            firstSector: first + start, sectors: sectors, kind: kind, fileOffset: fileOffset,
            fileLength: length))
      }
    }
    chunks.sort { $0.firstSector < $1.firstSector }
    try require(!chunks.isEmpty, "Disk image has no data.")
    for (previous, next) in zip(chunks, chunks.dropFirst()) {
      try require(
        previous.firstSector + previous.sectors <= next.firstSector,
        "Overlapping disk image chunks.")
    }
    let last = chunks[chunks.count - 1]
    return UDIFDiskImage(
      source: source, chunks: chunks, sizeBytes: (last.firstSector + last.sectors) * 512)
  }

  private init(source: any FirmwareRangeReading, chunks: [Chunk], sizeBytes: Int) {
    self.source = source
    self.chunks = chunks
    self.sizeBytes = sizeBytes
  }

  private func chunkIndex(containing sector: Int) -> Int? {
    var low = 0
    var high = chunks.count - 1
    var found: Int?
    while low <= high {
      let mid = (low + high) / 2
      if chunks[mid].firstSector <= sector {
        found = mid
        low = mid + 1
      } else {
        high = mid - 1
      }
    }
    guard let found, sector < chunks[found].firstSector + chunks[found].sectors else { return nil }
    return found
  }

  private func inflated(_ index: Int) async throws -> Data {
    if let hit = lock.withLock({ cache[index] }) { return hit }
    let chunk = chunks[index]
    let data = try inflateZlib(
      await readExactly(source, chunk.fileOffset, chunk.fileLength), expected: chunk.sectors * 512)
    lock.withLock {
      cache[index] = data
      cacheOrder.append(index)
      while cacheOrder.count > 8 { cache[cacheOrder.removeFirst()] = nil }
    }
    return data
  }

  public func read(offset: Int, count: Int) async throws -> Data {
    try require(
      offset >= 0 && count >= 0 && offset <= sizeBytes && count <= sizeBytes - offset,
      "Read past the end of a disk image.")
    var output = Data()
    output.reserveCapacity(count)
    var position = offset
    var remaining = count
    while remaining > 0 {
      guard let index = chunkIndex(containing: position / 512) else {
        throw RestoreFailure("Read in a hole of the disk image.")
      }
      let chunk = chunks[index]
      let start = chunk.firstSector * 512
      let inner = position - start
      let take = min(remaining, chunk.sectors * 512 - inner)
      switch chunk.kind {
      case Self.raw:
        output += try await readExactly(source, chunk.fileOffset + inner, take)
      case Self.zlib:
        output += try await inflated(index).slice(inner, take)
      default:
        output += Data(count: take)
      }
      position += take
      remaining -= take
    }
    return output
  }
}

// MARK: - GPT

public struct GPTPartition: Equatable, Sendable {
  public let typeGUID: String
  public let offset: Int
  public let sizeBytes: Int
  public let name: String

  public static let hfsPlus = "48465300-0000-11AA-AA11-00306543ECAC"

  public static func list(_ disk: any FirmwareRangeReading) async throws -> [GPTPartition] {
    let header = try await readExactly(disk, 512, 92)
    try require(header.prefix(8) == Data("EFI PART".utf8), "No GPT header.")
    let tableLBA = try header.littleEndian(72, 8)
    let count = try header.littleEndian(80, 4)
    let entrySize = try header.littleEndian(84, 4)
    try require(
      count > 0 && count <= 256 && entrySize >= 128 && entrySize <= 1024
        && tableLBA <= disk.sizeBytes / 512 && count * entrySize <= disk.sizeBytes - tableLBA * 512,
      "Invalid GPT table bounds.")
    let table = try await readExactly(disk, tableLBA * 512, count * entrySize)
    var partitions = [GPTPartition]()
    for index in 0..<count {
      let entry = try table.slice(index * entrySize, entrySize)
      if entry.prefix(16).allSatisfy({ $0 == 0 }) { continue }
      let first = try entry.littleEndian(32, 8)
      let last = try entry.littleEndian(40, 8)
      try require(
        last >= first && last < disk.sizeBytes / 512, "GPT partition is outside the disk.")
      let nameBytes = try entry.slice(56, 72)
      let name =
        String(data: nameBytes, encoding: .utf16LittleEndian)?
        .trimmingCharacters(in: CharacterSet(charactersIn: "\0")) ?? ""
      partitions.append(
        GPTPartition(
          typeGUID: guidString(try entry.slice(0, 16)), offset: first * 512,
          sizeBytes: (last - first + 1) * 512, name: name))
    }
    return partitions
  }

  static func guidString(_ bytes: Data) -> String {
    let b = [UInt8](bytes)
    let order = [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15]
    let hex = order.map { String(format: "%02X", b[$0]) }
    return hex[0..<4].joined() + "-" + hex[4..<6].joined() + "-" + hex[6..<8].joined() + "-"
      + hex[8..<10].joined() + "-" + hex[10..<16].joined()
  }
}

// MARK: - HFS+

/// Read-only HFS+/HFSX: path lookup through the catalog B-tree and data
/// forks, including extents from the overflow B-tree.
public struct HFSPlusVolume: Sendable {
  struct Extent {
    let startBlock: Int
    let blockCount: Int
  }

  struct Fork {
    let logicalSize: Int
    let extents: [Extent]
  }

  public struct Entry: Equatable, Sendable {
    public let name: String
    public let isFolder: Bool
    public let id: Int
    public let sizeBytes: Int
  }

  static let rootFolder = 2
  let blockSize: Int
  private let source: any FirmwareRangeReading
  private let catalog: BTree
  private let extentsTree: BTree

  public static func open(_ source: any FirmwareRangeReading) async throws -> Self {
    let header = try await readExactly(source, 1024, 512)
    let signature = header.prefix(2)
    try require(
      signature == Data("H+".utf8) || signature == Data("HX".utf8), "Not an HFS+ volume.")
    let blockSize = try header.bigEndian(40, 4)
    try require(
      blockSize >= 512 && blockSize <= 1 << 20 && blockSize & (blockSize - 1) == 0,
      "Invalid HFS+ block size.")
    let extentsFork = try fork(header.slice(192, 80))
    let catalogFork = try fork(header.slice(272, 80))
    // The extents tree itself must fit in its first eight extents.
    let extentsFile = try ExtentFile(
      source: source, blockSize: blockSize, fork: extentsFork, overflow: [])
    let extentsTree = try await BTree.open(extentsFile)
    let catalogOverflow = try await overflow(
      extentsTree, fileID: 4, have: catalogFork.extents.reduce(0) { $0 + $1.blockCount })
    let catalogFile = try ExtentFile(
      source: source, blockSize: blockSize, fork: catalogFork, overflow: catalogOverflow)
    return Self(
      blockSize: blockSize, source: source, catalog: try await BTree.open(catalogFile),
      extentsTree: extentsTree)
  }

  static func fork(_ bytes: Data) throws -> Fork {
    let size = try bytes.bigEndian(0, 8)
    var extents = [Extent]()
    for index in 0..<8 {
      let start = try bytes.bigEndian(16 + 8 * index, 4)
      let count = try bytes.bigEndian(20 + 8 * index, 4)
      if count > 0 { extents.append(Extent(startBlock: start, blockCount: count)) }
    }
    return Fork(logicalSize: size, extents: extents)
  }

  static func overflow(_ tree: BTree, fileID: Int, have: Int) async throws -> [Extent] {
    var groups = [(Int, [Extent])]()
    try await tree.forEachLeafRecord { key, record in
      guard key.count >= 12, try key.bigEndian(2, 1) == 0 else { return true }
      let id = try key.bigEndian(4, 4)
      let start = try key.bigEndian(8, 4)
      if id == fileID, start >= have {
        var group = [Extent]()
        for index in 0..<8 {
          let s = try record.bigEndian(8 * index, 4)
          let c = try record.bigEndian(8 * index + 4, 4)
          if c > 0 { group.append(Extent(startBlock: s, blockCount: c)) }
        }
        groups.append((start, group))
      }
      return true
    }
    return groups.sorted { $0.0 < $1.0 }.flatMap(\.1)
  }

  /// The entries of a folder (`/` is the root).
  public func list(_ path: String) async throws -> [Entry] {
    let folder = try await folderID(path)
    var entries = [Entry]()
    try await catalog.forEachLeafRecord(parent: folder) { key, record in
      if let entry = try Self.entry(key: key, record: record) { entries.append(entry) }
      try require(entries.count <= 100_000, "HFS+ folder is too large.")
      return true
    }
    return entries
  }

  /// A file's data fork as a range source.
  public func file(_ path: String) async throws -> any FirmwareRangeReading {
    let parts = path.split(separator: "/").map(String.init)
    try require(!parts.isEmpty && parts.count <= 32, "Invalid HFS+ path.")
    let parent = try await folderID("/" + parts.dropLast().joined(separator: "/"))
    guard let record = try await catalog.catalogRecord(parent: parent, name: parts.last!) else {
      throw RestoreFailure("\(path) is not in the installer image.")
    }
    try require(try record.bigEndian(0, 2) == 2 && record.count >= 168, "\(path) is not a file.")
    let id = try record.bigEndian(8, 4)
    let dataFork = try Self.fork(record.slice(88, 80))
    let have = dataFork.extents.reduce(0) { $0 + $1.blockCount }
    let more =
      have * blockSize < dataFork.logicalSize
      ? try await Self.overflow(extentsTree, fileID: id, have: have) : []
    return try ExtentFile(source: source, blockSize: blockSize, fork: dataFork, overflow: more)
  }

  private func folderID(_ path: String) async throws -> Int {
    var folder = Self.rootFolder
    let parts = path.split(separator: "/").map(String.init)
    try require(parts.count <= 32, "Invalid HFS+ path.")
    for part in parts {
      guard let record = try await catalog.catalogRecord(parent: folder, name: part),
        try record.bigEndian(0, 2) == 1
      else { throw RestoreFailure("\(path) is not a folder in the installer image.") }
      folder = try record.bigEndian(8, 4)
    }
    return folder
  }

  static func entry(key: Data, record: Data) throws -> Entry? {
    let kind = try record.bigEndian(0, 2)
    guard kind == 1 || kind == 2 else { return nil }
    let length = try key.bigEndian(6, 2)
    let name =
      String(data: try key.slice(8, 2 * length), encoding: .utf16BigEndian) ?? ""
    return Entry(
      name: name, isFolder: kind == 1, id: try record.bigEndian(8, 4),
      sizeBytes: kind == 2 ? try record.bigEndian(88, 8) : 0)
  }

  /// A fork's bytes through its extents.
  struct ExtentFile: FirmwareRangeReading {
    let sizeBytes: Int
    private let source: any FirmwareRangeReading
    private let map: [(fileOffset: Int, diskOffset: Int, length: Int)]

    init(source: any FirmwareRangeReading, blockSize: Int, fork: Fork, overflow: [Extent]) throws {
      var map = [(Int, Int, Int)]()
      var position = 0
      for extent in fork.extents + overflow {
        let disk = extent.startBlock * blockSize
        let length = extent.blockCount * blockSize
        try require(
          disk >= 0 && length > 0 && disk <= source.sizeBytes - length,
          "HFS+ extent is outside the volume.")
        map.append((position, disk, length))
        position += length
      }
      try require(
        fork.logicalSize >= 0 && position >= fork.logicalSize, "HFS+ fork extents are short.")
      self.source = source
      self.map = map
      self.sizeBytes = fork.logicalSize
    }

    func read(offset: Int, count: Int) async throws -> Data {
      try require(
        offset >= 0 && count >= 0 && offset <= sizeBytes && count <= sizeBytes - offset,
        "Read past the end of an HFS+ file.")
      var output = Data()
      var position = offset
      var remaining = count
      for piece in map where remaining > 0 {
        guard position < piece.fileOffset + piece.length else { continue }
        let inner = position - piece.fileOffset
        let take = min(remaining, piece.length - inner)
        output += try await readExactly(source, piece.diskOffset + inner, take)
        position += take
        remaining -= take
      }
      try require(remaining == 0, "HFS+ file read fell short.")
      return output
    }
  }

  /// The parts of an HFS+ B-tree a read needs.
  struct BTree: Sendable {
    let file: any FirmwareRangeReading
    let nodeSize: Int
    let root: Int
    let firstLeaf: Int
    let nodeCount: Int

    static func open(_ file: any FirmwareRangeReading) async throws -> Self {
      let header = try await readExactly(file, 0, min(512, file.sizeBytes))
      let nodeSize = try header.bigEndian(14 + 18, 2)
      try require(
        nodeSize >= 512 && nodeSize <= 65536 && nodeSize & (nodeSize - 1) == 0,
        "Invalid HFS+ B-tree node size.")
      return Self(
        file: file, nodeSize: nodeSize, root: try header.bigEndian(14 + 2, 4),
        firstLeaf: try header.bigEndian(14 + 10, 4), nodeCount: file.sizeBytes / nodeSize)
    }

    func node(_ number: Int) async throws -> (next: Int, kind: Int, records: [Data]) {
      try require(number > 0 && number < nodeCount, "HFS+ B-tree node out of range.")
      let bytes = try await readExactly(file, number * nodeSize, nodeSize)
      let next = try bytes.bigEndian(0, 4)
      let kind = Int(Int8(bitPattern: bytes[bytes.startIndex + 8]))
      let count = try bytes.bigEndian(10, 2)
      try require(count <= nodeSize / 2, "Invalid HFS+ record count.")
      var offsets = [Int]()
      for index in 0...count {
        offsets.append(try bytes.bigEndian(nodeSize - 2 * (index + 1), 2))
      }
      var records = [Data]()
      for index in 0..<count {
        try require(
          offsets[index] >= 14 && offsets[index] < offsets[index + 1]
            && offsets[index + 1] <= nodeSize - 2 * (count + 1),
          "Invalid HFS+ record offset.")
        records.append(try bytes.slice(offsets[index], offsets[index + 1] - offsets[index]))
      }
      return (next, kind, records)
    }

    static func split(_ record: Data) throws -> (key: Data, value: Data) {
      let keyLength = try record.bigEndian(0, 2)
      try require(2 + keyLength <= record.count, "Invalid HFS+ key length.")
      // Records start on an even offset after the key.
      let valueStart = (2 + keyLength + 1) & ~1
      try require(valueStart <= record.count, "Invalid HFS+ record.")
      return (
        try record.slice(0, 2 + keyLength), try record.slice(valueStart, record.count - valueStart)
      )
    }

    /// Calls `body` for every leaf record in order until it returns false.
    func forEachLeafRecord(_ body: (Data, Data) async throws -> Bool) async throws {
      var number = firstLeaf
      var visited = 0
      while number != 0 {
        visited += 1
        try require(visited <= nodeCount, "HFS+ leaf chain loops.")
        let current = try await node(number)
        for record in current.records {
          let (key, value) = try Self.split(record)
          if try await !body(key, value) { return }
        }
        number = current.next
      }
    }

    /// Calls `body` for the catalog leaf records of one parent folder.
    func forEachLeafRecord(parent: Int, _ body: (Data, Data) async throws -> Bool) async throws {
      var number = root
      var depth = 0
      while true {
        depth += 1
        try require(depth <= 16, "HFS+ catalog is too deep.")
        let current = try await node(number)
        if current.kind == -1 { break }
        try require(current.kind == 0, "Unexpected HFS+ node kind.")
        var child: Int?
        for record in current.records {
          let keyLength = try record.bigEndian(0, 2)
          let id = try record.bigEndian(2, 4)
          if id < parent || child == nil { child = try record.bigEndian(2 + keyLength, 4) }
          if id >= parent { break }
        }
        guard let child else { throw RestoreFailure("Empty HFS+ index node.") }
        number = child
      }
      var visited = 0
      while number != 0 {
        visited += 1
        try require(visited <= nodeCount, "HFS+ leaf chain loops.")
        let current = try await node(number)
        for record in current.records {
          let (key, value) = try Self.split(record)
          let id = try key.bigEndian(2, 4)
          if id > parent { return }
          if id == parent, try await !body(key, value) { return }
        }
        number = current.next
      }
    }

    func catalogRecord(parent: Int, name: String) async throws -> Data? {
      var found: Data?
      try await forEachLeafRecord(parent: parent) { key, value in
        let length = try key.bigEndian(6, 2)
        let entry = String(data: try key.slice(8, 2 * length), encoding: .utf16BigEndian)
        if entry == name {
          found = value
          return false
        }
        return true
      }
      return found
    }
  }
}

// MARK: - Full installer -> update archive

public enum FullInstallerArchive {
  static let assetFolder = "/com_apple_MobileAsset_MacSoftwareUpdate"

  /// The one MobileAsset update archive inside a full installer package
  /// (`InstallAssistant.pkg` -> `SharedSupport.dmg` -> HFS+), as a range
  /// source `IPSWArchive` opens like any update archive.
  public static func updateArchive(_ package: any FirmwareRangeReading) async throws
    -> any FirmwareRangeReading
  {
    let image = try await XARArchive.open(package).member("SharedSupport.dmg")
    let disk = try await UDIFDiskImage.open(image)
    let partitions = try await GPTPartition.list(disk)
    let hfs = partitions.filter { $0.typeGUID == GPTPartition.hfsPlus }
    try require(hfs.count == 1, "The installer image has no single HFS+ volume.")
    let volume = try await HFSPlusVolume.open(
      FirmwareRangeSlice(disk, offset: hfs[0].offset, count: hfs[0].sizeBytes))
    let archives = try await volume.list(assetFolder).filter {
      !$0.isFolder && $0.name.lowercased().hasSuffix(".zip")
    }
    try require(archives.count == 1, "The installer image has no single update archive.")
    return try await volume.file(assetFolder + "/" + archives[0].name)
  }
}

extension FullInstallerArchive {
  /// A stub's source by URL: a restore image or update archive as it is, or
  /// the update archive inside a full installer package.
  public static func stubSource(_ url: URL) async throws -> any FirmwareRangeReading {
    let reader = try await IPSWHTTPRangeReader.discover(url: url)
    guard AppleFullInstallerCatalog.packageURL(url.absoluteString) != nil else { return reader }
    return try await updateArchive(reader)
  }
}
