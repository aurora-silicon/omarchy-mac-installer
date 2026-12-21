import Foundation

struct RecoveryFailure: Error { let message: String }

@main struct RecoveryStage2CheckRun {
  static func main() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: root) }
    let file = root.appendingPathComponent("stage2")
    let limit = (1 << 20) + 1
    // Synthetic Aura load header, a dtc-built tree and a gzip member
    // containing a 4 KiB test image with the arm64 Image magic.
    func image(footprint: Int) -> Data {
      var data = Data(repeating: 0, count: footprint)
      data.replaceSubrange(0x808..<0x810, with: "AURALOAD".utf8)
      data[0x810] = 1
      withUnsafeBytes(of: UInt64(footprint).littleEndian) {
        data.replaceSubrange(0x818..<0x820, with: $0)
      }
      data.replaceSubrange((footprint - 8)..<footprint, with: "STACKBOT".utf8)
      data.append(
        Data(
          base64Encoded:
            "0A3+7QAAAGsAAAA4AAAAYAAAACgAAAARAAAAEAAAAAAAAAALAAAAKAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAMAAAALAAAAAHRlc3QsYm9hcmQAAAAAAAIAAAAJY29tcGF0aWJsZQAfiwgAAAAAAAL/7cExEQAwCASwt4aALmjAvwY8dOMuSfKn+k0AAACAExag2dMpABAAAA=="
        )!)
      return data
    }
    let bundled = image(footprint: 0x4000)
    let updated = image(footprint: 0x8000)
    let full = image(footprint: limit - (updated.count - 0x8000))
    func refuse(_ url: URL, _ words: String) throws {
      do {
        _ = try RecoveryStage2Check.update(at: url, bundled: bundled, limit: UInt64(limit))
        preconditionFailure("Stage 2 accepted: \(words)")
      } catch let failure as RecoveryFailure {
        precondition(failure.message.contains(words), failure.message)
      }
    }

    try refuse(file, "missing")
    try refuse(root, "could not be read")
    try Data().write(to: file)
    try refuse(file, "empty")
    for end in [1, 0x81f, 0x7fff, 0x8000, 0x8027, updated.count - 9, updated.count - 1] {
      try updated.prefix(end).write(to: file)
      try refuse(file, "incomplete")
    }
    for offset in [0x808, 0x81f, 0x7fff, 0x8004, updated.count - 8] {
      var damaged = updated
      damaged[offset] ^= 0xff
      try damaged.write(to: file)
      try refuse(file, "incomplete")
    }
    for bytes in [bundled, updated, updated + Data("display=auto\n".utf8), full] {
      try bytes.write(to: file)
      let installed = try RecoveryStage2Check.update(
        at: file, bundled: bundled, limit: UInt64(limit))
      precondition(installed == (bytes == bundled ? nil : bytes))
    }
    // The previous descriptor stays open during an atomic replacement.
    let original = try FileHandle(forReadingFrom: file)
    defer { try? original.close() }
    let expected = full
    let same = try RecoveryStage2Check.matches(expected, on: original)
    precondition(same)
    let writer = try FileHandle(forWritingTo: file)
    try writer.seek(toOffset: UInt64(limit - 1))
    try writer.write(contentsOf: Data([2]))
    try writer.close()
    let changed = try RecoveryStage2Check.matches(expected, on: original)
    precondition(!changed)
    var info = stat()
    precondition(fstat(original.fileDescriptor, &info) == 0)
    precondition(RecoveryStage2Check.stillInstalled(at: file, original: info))
    try Data(repeating: 2, count: limit).write(to: file, options: .atomic)
    precondition(!RecoveryStage2Check.stillInstalled(at: file, original: info))
    precondition(lstat(file.path, &info) == 0)
    try manager.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: file.path)
    precondition(!RecoveryStage2Check.stillInstalled(at: file, original: info))
    let link = root.appendingPathComponent("link")
    try manager.createSymbolicLink(at: link, withDestinationURL: file)
    try refuse(link, "could not be read")
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: UInt64(limit + 1))
    try handle.close()
    try refuse(file, "larger")
    print("PASS bounded Stage 2 reads and restart diagnostics")
  }
}
