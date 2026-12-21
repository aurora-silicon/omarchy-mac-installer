// SPDX-License-Identifier: MIT
import Foundation

/// Per-model display calibration tables (`System/Library/Display/<Model>/`)
/// from the System volume of the restore image of the stub the installer
/// installs.
///
/// `Resources/display-calibration/index.json` lists, for each covered stub
/// restore image of the sealed inspection policy, the boards whose System
/// volume carries `System/Library/Display/<Model>/` (following an in-directory
/// symlink such as `J716c -> J716s`), and one sealed range recipe per canonical
/// target directory (`macOS/scripts/display_calibration_recipes.py` writes both
/// from the images). Nothing is read from the running macOS.
public struct DisplayCalibrationSource: Sendable {
  public static let displayPath = "System/Library/Display"
  public let build: String
  public let machine: String
  public let target: String
  public let plan: FirmwareExtractionPlan

  public func packageName(for fileName: String) -> String {
    "apple/display/\(machine)/\(fileName)"
  }

  public func fallbackName(for fileName: String) -> String {
    "display/\(machine)/\(fileName)"
  }
}

public enum DisplayCalibrationRestoreImages {
  struct Image: Codable, Equatable {
    enum CodingKeys: String, CodingKey {
      case build, url, boards, recipes, sha256
      case sizeBytes = "size_bytes"
    }
    let build: String
    let url: String
    let sizeBytes: Int
    let sha256: String
    /// BuildManifest DeviceClass (`j716cap`) to its canonical lowercase
    /// `System/Library/Display/` target directory (`j716s`).
    let boards: [String: String]
    /// Canonical target directory (`j716s`) to the SHA-256 of its recipe.
    let recipes: [String: String]
  }

  struct Index: Codable, Equatable {
    let schema: Int
    let kind: String
    let images: [Image]
  }

  static func index(_ bytes: Data) throws -> Index {
    let index = try JSONDecoder().decode(Index.self, from: bytes)
    try require(
      index.schema == 1 && index.kind == "aurora-display-calibration-restore-images"
        && index.images.count <= 64, "Invalid display calibration restore image list.")
    var urls = Set<String>()
    for image in index.images {
      try require(
        image.build.range(of: #"\A[0-9A-Za-z]{1,16}\z"#, options: .regularExpression) != nil
          && !urls.contains(image.url) && appleRangeURL(image.url) && image.sizeBytes > 0
          && validHash(image.sha256) && image.recipes.values.allSatisfy(validHash)
          && Set(image.boards.values) == Set(image.recipes.keys),
        "Invalid display calibration restore image entry.")
      urls.insert(image.url)
    }
    return index
  }

  static func embeddedIndex() throws -> Data {
    let bytes = EmbeddedDisplayCalibrationRecipes.index
    try require(
      bytes.sha256 == EmbeddedDisplayCalibrationRecipes.indexSHA256,
      "Display calibration restore image list SHA-256 mismatch.")
    return bytes
  }

  /// Whether the sealed display calibration recipe list names a target
  /// directory for `machine` (`j716c`) in this stub restore image. Headless
  /// desktops without a built-in display and uncovered legacy stubs return
  /// `false`.
  public static func covers(stubSource: URL, machine: String) throws -> Bool {
    try covers(stubSource: stubSource, machine: machine, index: embeddedIndex())
  }

  static func covers(stubSource: URL, machine: String, index bytes: Data) throws -> Bool {
    guard let image = try index(bytes).images.first(where: { $0.url == stubSource.absoluteString })
    else { return false }
    return image.boards[machine + "ap"] != nil
  }

  /// The source of the per-model display calibration tables for `machine`
  /// (`j716c`) from the stub's restore image.
  public static func source(stubSource: URL, machine: String) throws -> DisplayCalibrationSource {
    try source(
      stubSource: stubSource, machine: machine, index: embeddedIndex(),
      recipes: EmbeddedDisplayCalibrationRecipes.recipes)
  }

  static func source(
    stubSource: URL, machine: String, index bytes: Data, recipes: [String: Data]
  ) throws -> DisplayCalibrationSource {
    let pin = try Self.index(bytes)
    guard let image = pin.images.first(where: { $0.url == stubSource.absoluteString }) else {
      throw RestoreFailure("No display calibration recipe for this stub's restore image.")
    }
    guard let target = image.boards[machine + "ap"] else {
      throw RestoreFailure(
        "The restore image \(image.build) carries no display calibration tables for this Mac (\(machine))."
      )
    }
    try require(
      machine.range(of: #"\A[a-z][a-z0-9]{0,31}\z"#, options: .regularExpression) != nil
        && target.range(of: #"\A[a-z][a-z0-9]{0,31}\z"#, options: .regularExpression) != nil,
      "Invalid display calibration board name.")
    guard let digest = image.recipes[target],
      let recipeBytes = recipes["\(image.build)-\(target).json"]
    else { throw RestoreFailure("No display calibration recipe for \(target) in \(image.build).") }
    try require(recipeBytes.sha256 == digest, "Display calibration recipe SHA-256 mismatch.")
    let recipe = try strictRecipe(recipeBytes)
    let prefix = DisplayCalibrationSource.displayPath + "/"
    try require(
      recipe.source.url == image.url && recipe.source.sizeBytes == image.sizeBytes
        && recipe.source.sha256 == image.sha256 && !recipe.files.isEmpty
        && recipe.files.allSatisfy { file in
          guard file.name == file.source, file.transform == "identity", file.size > 0,
            file.name.hasPrefix(prefix)
          else { return false }
          let parts = file.name.dropFirst(prefix.count).split(
            separator: "/", omittingEmptySubsequences: false)
          return parts.count == 2 && parts[0].lowercased() == target
            && parts[1] != "dven.bin" && !parts[1].hasSuffix(".im4p")
            && parts[1].range(
              of: #"\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z"#, options: .regularExpression) != nil
        },
      "Display calibration recipe does not match its image.")
    return DisplayCalibrationSource(
      build: image.build, machine: machine, target: target,
      plan: FirmwareExtractionPlan(
        deviceIdentifier: "apple," + machine, recipeSHA256: digest, recipe: recipe))
  }
}
