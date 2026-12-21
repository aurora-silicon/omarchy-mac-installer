import CryptoKit
import Foundation

// The recipes are compiled into the library: a launchd-installed helper carries
// its inputs without relying on an app bundle or a SwiftPM build directory.
//
//   AuroraFirmwareRecipeGenerator RECIPE OUTPUT
//     the Neo's sealed recipe (pinned below)
//   AuroraFirmwareRecipeGenerator speaker-tuning|radio-firmware|isp-ane|display-calibration INDEX OUTPUT RECIPE...
//     a restore image list (index pinned below) and every recipe it names,
//     each checked against the index
let arguments = CommandLine.arguments
let digest = "8193e36665cecc69b8e0bab16bc9310586f861dfd034d0b5ffb643c5ddf44d01"
/// SHA-256 of Resources/speaker-tuning/index.json: the pinned macOS release
/// and restore images speaker tuning is read from.
/// SHA-256 of Resources/radio-firmware/index.json: the stub restore images
/// Wi-Fi firmware is read from.
/// SHA-256 of Resources/isp-ane/index.json: the stub restore images camera ANE
/// networks (ispane.afpp) are read from.
/// SHA-256 of Resources/display-calibration/index.json: the stub restore
/// images per-model display calibration tables are read from.
let radioFirmwareIndexDigest = "eb1d2d606a11c3f02494ead0b67d262323ea9c468b97e71ed8b2efcabc4d49a5"
let speakerTuningIndexDigest = "647877c624aaf72ed650b57d389bd6b71c26a81b9e696531c97e6c9d01c5ccff"
let ispANEIndexDigest = "6fa792ad7cb72358ae1457def74a65a28d0cfbf38e9ed07bfa102f5c890087ce"
let displayCalibrationIndexDigest =
  "1b5900ef4f48eb3d07f34fe38837d0b2196999086db6fd7ab2fbd84c36df1273"

func sha256(_ bytes: Data) -> String {
  SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

func read(_ path: String, maximum: Int) throws -> Data {
  let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
  guard bytes.count <= maximum else { throw CocoaError(.fileReadTooLarge) }
  return bytes
}

do {
  let indexes: [String: (digest: String, type: String, key: String)] = [
    "speaker-tuning": (speakerTuningIndexDigest, "EmbeddedSpeakerTuningRecipes", "AID"),
    "radio-firmware": (radioFirmwareIndexDigest, "EmbeddedRadioFirmwareRecipes", ""),
    "isp-ane": (ispANEIndexDigest, "EmbeddedISPANERecipes", ""),
    "display-calibration": (
      displayCalibrationIndexDigest, "EmbeddedDisplayCalibrationRecipes", ""
    ),
  ]
  if arguments.count >= 4, let kind = indexes[arguments[1]] {
    let index = try read(arguments[2], maximum: 1_048_576)
    guard sha256(index) == kind.digest,
      let document = try JSONSerialization.jsonObject(with: index) as? [String: Any],
      let images = document["images"] as? [[String: Any]]
    else { throw CocoaError(.fileReadCorruptFile) }
    var pinned = [String: String]()
    for image in images {
      guard let build = image["build"] as? String,
        let recipes = image["recipes"] as? [String: String]
      else { throw CocoaError(.fileReadCorruptFile) }
      for (key, sha) in recipes { pinned["\(build)-\(kind.key)\(key).json"] = sha }
    }
    var entries = [String]()
    for path in arguments[4...] {
      let name = URL(fileURLWithPath: path).lastPathComponent
      guard name != "index.json" else { continue }
      let bytes = try read(path, maximum: 1_048_576)
      guard pinned.removeValue(forKey: name) == sha256(bytes) else {
        throw CocoaError(.fileReadCorruptFile)
      }
      let compressed = try (bytes as NSData).compressed(using: .zlib) as Data
      entries.append("    \"\(name)\": \"\(compressed.base64EncodedString())\",")
    }
    // Every recipe the index names, and nothing else.
    guard pinned.isEmpty else { throw CocoaError(.fileNoSuchFile) }
    let source = """
      import Foundation
      enum \(kind.type) {
        static let indexSHA256 = "\(kind.digest)"
        static let index = Data(base64Encoded: "\(index.base64EncodedString())")!
        private static let compressedRecipes: [String: String] = [
      \(entries.isEmpty ? ":" : entries.sorted().joined(separator: "\n"))
        ]
        static let recipes: [String: Data] = compressedRecipes.mapValues {
          (try! (Data(base64Encoded: $0)! as NSData).decompressed(using: .zlib)) as Data
        }
      }

      """
    try source.write(to: URL(fileURLWithPath: arguments[3]), atomically: true, encoding: .utf8)
    exit(0)
  }
  guard arguments.count == 3 else { throw CocoaError(.fileReadInvalidFileName) }
  let bytes = try read(arguments[1], maximum: 1_048_576)
  guard sha256(bytes) == digest else { throw CocoaError(.fileReadCorruptFile) }
  let source = """
    import Foundation
    enum EmbeddedFirmwareRecipe {
      static let sha256 = "\(digest)"
      static let bytes = Data(base64Encoded: "\(bytes.base64EncodedString())")!
    }

    """
  try source.write(to: URL(fileURLWithPath: arguments[2]), atomically: true, encoding: .utf8)
} catch {
  FileHandle.standardError.write(Data("Cannot embed the sealed firmware recipes: \(error)\n".utf8))
  exit(1)
}
