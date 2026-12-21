#if os(macOS)
  import CryptoKit
  import Foundation

  /// This installation's own filesystem IDs.
  ///
  /// Every copy of a payload's images carries the IDs they were built with:
  /// the EFI partition's FAT serial, the Boot UUID and the Root Btrfs fsid.
  /// The same profile installed twice on one disk would leave two partitions
  /// per ID, and a first boot could pick the other installation's. A payload
  /// whose first boot can apply new IDs says so in `aurora_install_ids`. The
  /// installer then formats the EFI partition with this installation's serial
  /// and writes `aurora/install-ids` there: the image's IDs, the new serial,
  /// the partition UUIDs it created for Boot and Root, and new Boot and Root
  /// UUIDs. The
  /// first boot (aurora-platform aurora-initrd-root) gives the filesystems
  /// those UUIDs and rewrites its boot configuration to them.
  ///
  /// The IDs come from the APFS stub partition's UUID, which diskutil chose
  /// at random for this installation, and the plan: a resumed installation
  /// gets the same IDs again, and no two installations share them.
  struct NativeInstallIDs: Equatable, Sendable {
    static let kind = "install-ids-v1"
    static let path = "aurora/install-ids"
    static let member = "install-ids"
    static let receiptName = "native-esp-install-ids"

    /// `XXXX-XXXX`, upper case, as Linux shows a FAT serial.
    let espSerial: String
    let bootUUID: String
    let rootUUID: String

    init(stubUUID: String, planDigest: String) {
      func digest(_ purpose: String) -> [UInt8] {
        let text = [
          "aurora-install-ids-v1", purpose, stubUUID.lowercased(), planDigest,
        ].joined(separator: "\u{0}")
        return Array(SHA256.hash(data: Data(text.utf8)))
      }
      func uuid(_ purpose: String) -> String {
        var b = Array(digest(purpose).prefix(16))
        b[6] = (b[6] & 0x0F) | 0x40
        b[8] = (b[8] & 0x3F) | 0x80
        return UUID(
          uuid: (
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
            b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
          )
        ).uuidString.lowercased()
      }
      var serial = Array(digest("esp").prefix(4))
      if serial.allSatisfy({ $0 == 0 }) { serial[3] = 1 }
      let hex = serial.map { String(format: "%02X", $0) }.joined()
      espSerial = String(hex.prefix(4)) + "-" + String(hex.suffix(4))
      bootUUID = uuid("boot")
      rootUUID = uuid("root")
    }

    /// The serial as `newfs_msdos -I` takes it.
    var newfsVolumeID: String { "0x" + espSerial.replacingOccurrences(of: "-", with: "") }

    /// A payload's `volume_id` (`0x1234ABCD` or `1234ABCD`) as `XXXX-XXXX`.
    static func serial(volumeID: String) -> String? {
      var text = volumeID
      if text.hasPrefix("0x") || text.hasPrefix("0X") { text.removeFirst(2) }
      guard (1...8).contains(text.count), let value = UInt32(text, radix: 16) else { return nil }
      let hex = String(format: "%08X", value)
      return String(hex.prefix(4)) + "-" + String(hex.suffix(4))
    }

    /// The `aurora/install-ids` document the first boot reads.
    func document(
      image: NativeOSPartitionPlan.ImageIDs, bootPartitionUUID: String, rootPartitionUUID: String
    ) throws -> Data {
      let boot = bootPartitionUUID.lowercased()
      let root = rootPartitionUUID.lowercased()
      guard bootUUID != image.bootUUID, rootUUID != image.rootUUID,
        espSerial != image.espSerial, boot != root,
        UUID(uuidString: boot) != nil, UUID(uuidString: root) != nil
      else { throw NativeOSPartitionError.invalidMetadata }
      let lines = [
        "format=1",
        "image_esp_serial=" + image.espSerial,
        // The first boot ignores a file that names another serial: one left
        // by an earlier installation on a reused EFI partition.
        "esp_serial=" + espSerial,
        "image_boot_uuid=" + image.bootUUID,
        "image_root_uuid=" + image.rootUUID,
        "boot_partuuid=" + boot,
        "root_partuuid=" + root,
        "boot_uuid=" + bootUUID,
        "root_uuid=" + rootUUID,
      ]
      return Data((lines.joined(separator: "\n") + "\n").utf8)
    }
  }
#endif
