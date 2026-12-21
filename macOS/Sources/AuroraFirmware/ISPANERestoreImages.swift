// SPDX-License-Identifier: MIT
import Foundation

/// Camera ANE networks (`ispane.afpp`) from the System volume of the restore
/// image of the stub the installer installs.
///
/// The ISP driver reads `apple/ispane-<board>.afpp` once for MLVNR noise
/// reduction on the Neural Engine. `Resources/isp-ane/index.json` lists, for
/// each covered stub restore image of the sealed inspection policy, the boards
/// whose System volume carries `System/Library/Isp/afpp/<board>/ispane.afpp`,
/// and one sealed range recipe per board (`macOS/scripts/isp_ane_recipes.py`
/// writes both from the images). Nothing is read from the running macOS.
public struct ISPANESource: Sendable {
  public static let afppPath = "System/Library/Isp/afpp"
  public static let fileName = "ispane.afpp"
  public let build: String
  public let board: String
  public let plan: FirmwareExtractionPlan

  public var sourcePath: String { "\(Self.afppPath)/\(board)/\(Self.fileName)" }
  public var packageName: String { "apple/ispane-\(board).afpp" }
  public var fallbackName: String { "isp/afpp/\(board)/\(Self.fileName)" }
}

public enum ISPANERestoreImages {
  struct Image: Codable, Equatable {
    enum CodingKeys: String, CodingKey {
      case build, url, boards, recipes, sha256
      case sizeBytes = "size_bytes"
    }
    let build: String
    let url: String
    let sizeBytes: Int
    let sha256: String
    /// BuildManifest DeviceClass (`j616sap`) to its board directory (`j616s`).
    let boards: [String: String]
    /// Board directory (`j616s`) to the SHA-256 of its recipe.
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
      index.schema == 1 && index.kind == "aurora-isp-ane-restore-images"
        && index.images.count <= 64, "Invalid camera ANE restore image list.")
    var urls = Set<String>()
    for image in index.images {
      try require(
        image.build.range(of: #"\A[0-9A-Za-z]{1,16}\z"#, options: .regularExpression) != nil
          && !urls.contains(image.url) && appleRangeURL(image.url) && image.sizeBytes > 0
          && validHash(image.sha256) && image.recipes.values.allSatisfy(validHash)
          && Set(image.boards.values) == Set(image.recipes.keys),
        "Invalid camera ANE restore image entry.")
      urls.insert(image.url)
    }
    return index
  }

  static func embeddedIndex() throws -> Data {
    let bytes = EmbeddedISPANERecipes.index
    try require(
      bytes.sha256 == EmbeddedISPANERecipes.indexSHA256,
      "Camera ANE restore image list SHA-256 mismatch.")
    return bytes
  }

  /// Whether the sealed camera ANE recipe list names a board for `machine`
  /// (`j616s`) in this stub restore image. Desktops without a built-in camera
  /// and uncovered legacy stubs return `false`.
  public static func covers(stubSource: URL, machine: String) throws -> Bool {
    try covers(stubSource: stubSource, machine: machine, index: embeddedIndex())
  }

  static func covers(stubSource: URL, machine: String, index bytes: Data) throws -> Bool {
    guard let image = try index(bytes).images.first(where: { $0.url == stubSource.absoluteString })
    else { return false }
    return image.boards[machine + "ap"] != nil
  }

  /// The source of the camera ANE networks file for `machine` (`j616s`) from
  /// the stub's restore image.
  public static func source(stubSource: URL, machine: String) throws -> ISPANESource {
    try source(
      stubSource: stubSource, machine: machine, index: embeddedIndex(),
      recipes: EmbeddedISPANERecipes.recipes)
  }

  static func source(
    stubSource: URL, machine: String, index bytes: Data, recipes: [String: Data]
  ) throws -> ISPANESource {
    let pin = try Self.index(bytes)
    guard let image = pin.images.first(where: { $0.url == stubSource.absoluteString }) else {
      throw RestoreFailure("No camera ANE recipe for this stub's restore image.")
    }
    guard let board = image.boards[machine + "ap"] else {
      throw RestoreFailure(
        "The restore image \(image.build) carries no camera ANE networks for this Mac (\(machine))."
      )
    }
    try require(
      board == machine
        && board.range(of: #"\A[a-z][a-z0-9]{0,31}\z"#, options: .regularExpression) != nil,
      "Invalid camera ANE board name.")
    guard let digest = image.recipes[board],
      let recipeBytes = recipes["\(image.build)-\(board).json"]
    else { throw RestoreFailure("No camera ANE recipe for \(board) in \(image.build).") }
    try require(recipeBytes.sha256 == digest, "Camera ANE recipe SHA-256 mismatch.")
    let recipe = try strictRecipe(recipeBytes)
    let expectedPath = "\(ISPANESource.afppPath)/\(board)/\(ISPANESource.fileName)"
    try require(
      recipe.source.url == image.url && recipe.source.sizeBytes == image.sizeBytes
        && recipe.source.sha256 == image.sha256
        && recipe.files.count == 1
        && recipe.files.allSatisfy {
          $0.name == expectedPath && $0.source == expectedPath && $0.transform == "identity"
            && $0.size > 0
        },
      "Camera ANE recipe does not match its image.")
    return ISPANESource(
      build: image.build, board: board,
      plan: FirmwareExtractionPlan(
        deviceIdentifier: "apple," + machine, recipeSHA256: digest, recipe: recipe))
  }
}
