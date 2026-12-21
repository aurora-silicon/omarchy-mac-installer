// SPDX-License-Identifier: MIT
import Foundation
import Testing

@testable import AuroraFirmware

struct DisplayCalibrationRestoreImagesTests {
  /// A structurally valid recipe for a made-up board: the J700 fixture's
  /// first file renamed to System/Library/Display/<TargetDir>/238-od.bin, with
  /// headers/segments trimmed to its exact dependencies. No Apple data.
  private func recipe(targetDir: String, rename: Bool = true) throws -> Data {
    let url = try #require(
      Bundle.module.url(
        forResource: "j700-25G83-ranges", withExtension: "json", subdirectory: "Fixtures"))
    var document = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let files = try #require(document["files"] as? [[String: Any]])
    var first = try #require(files.first)
    if rename {
      let name = "\(DisplayCalibrationSource.displayPath)/\(targetDir)/238-od.bin"
      first["name"] = name
      first["source"] = name
      first["transform"] = "identity"
    }
    var neededSegments = Set<Int>()
    for storage in try #require(first["storage"] as? [[String: Any]]) {
      for span in try #require(storage["spans"] as? [[String: Any]]) {
        let offset = try #require(span["offset"] as? Int)
        let size = try #require(span["size"] as? Int)
        for id in (offset / segmentBytes)...((offset + size - 1) / segmentBytes) {
          neededSegments.insert(id)
        }
      }
    }
    let neededClusters = Set(neededSegments.map { $0 / clusterWidth })
    let allSegments = try #require(document["segments"] as? [String: Any])
    document["segments"] = allSegments.filter {
      guard let id = Int($0.key) else { return false }
      return neededSegments.contains(id)
    }
    let allHeaders = try #require(document["headers"] as? [[String: Any]])
    document["headers"] = allHeaders.filter {
      guard let cluster = $0["cluster"] as? Int else { return false }
      return neededClusters.contains(cluster)
    }
    document["files"] = [first]
    return try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
  }

  private func index(_ recipe: Data, boards: [String: String], recipes: [String: String]) throws
    -> (Data, URL)
  {
    let document = try #require(try JSONSerialization.jsonObject(with: recipe) as? [String: Any])
    let source = try #require(document["source"] as? [String: Any])
    let url = try #require(source["url"] as? String)
    let image: [String: Any] = [
      "build": "00A001", "url": url, "size_bytes": source["size_bytes"]!,
      "sha256": source["sha256"]!, "boards": boards, "recipes": recipes,
    ]
    let index = try JSONSerialization.data(
      withJSONObject: [
        "schema": 1, "kind": "aurora-display-calibration-restore-images", "images": [image],
      ] as [String: Any], options: [.sortedKeys])
    return (index, try #require(URL(string: url)))
  }

  @Test func theStubImageNamesTheBoardAndItsRecipe() throws {
    let good = try recipe(targetDir: "J999s")
    let (pin, url) = try index(
      good, boards: ["j999cap": "j999s", "j999sap": "j999s"], recipes: ["j999s": good.sha256])
    let recipes = ["00A001-j999s.json": good]
    let source = try DisplayCalibrationRestoreImages.source(
      stubSource: url, machine: "j999c", index: pin, recipes: recipes)
    #expect(source.build == "00A001" && source.machine == "j999c" && source.target == "j999s")
    #expect(source.packageName(for: "238-od.bin") == "apple/display/j999c/238-od.bin")
    #expect(source.fallbackName(for: "238-od.bin") == "display/j999c/238-od.bin")
    #expect(source.plan.recipeSHA256 == good.sha256)

    let other = try #require(URL(string: "https://updates.cdn-apple.com/x/Other_Restore.ipsw"))
    let failures: [() throws -> DisplayCalibrationSource] = [
      {
        try DisplayCalibrationRestoreImages.source(
          stubSource: url, machine: "j998", index: pin, recipes: recipes)
      },
      {
        try DisplayCalibrationRestoreImages.source(
          stubSource: other, machine: "j999c", index: pin, recipes: recipes)
      },
      {
        try DisplayCalibrationRestoreImages.source(
          stubSource: url, machine: "j999c", index: pin,
          recipes: ["00A001-j999s.json": good + Data([0x20])])
      },
    ]
    for failure in failures {
      #expect(throws: (any Error).self) { try failure() }
    }
    #expect(
      try DisplayCalibrationRestoreImages.covers(stubSource: url, machine: "j999c", index: pin))
    #expect(
      try !DisplayCalibrationRestoreImages.covers(stubSource: url, machine: "j998", index: pin))
    #expect(
      try !DisplayCalibrationRestoreImages.covers(stubSource: other, machine: "j999c", index: pin))

    let foreign = try recipe(targetDir: "J999s", rename: false)
    let (foreignPin, _) = try index(
      foreign, boards: ["j999cap": "j999s"], recipes: ["j999s": foreign.sha256])
    #expect(throws: (any Error).self) {
      try DisplayCalibrationRestoreImages.source(
        stubSource: url, machine: "j999c", index: foreignPin,
        recipes: ["00A001-j999s.json": foreign])
    }
  }

  /// The compiled-in list: every model it names resolves to a recipe that
  /// passes admission, laptop boards are covered, and headless desktops return
  /// covers == false.
  @Test func theCompiledInListResolvesEveryModel() throws {
    let pin = try DisplayCalibrationRestoreImages.index(
      DisplayCalibrationRestoreImages.embeddedIndex())
    var count = 0
    for image in pin.images {
      let url = try #require(URL(string: image.url))
      for (device, target) in image.boards {
        let machine = String(device.dropLast(2))
        #expect(try DisplayCalibrationRestoreImages.covers(stubSource: url, machine: machine))
        let source = try DisplayCalibrationRestoreImages.source(stubSource: url, machine: machine)
        #expect(source.build == image.build && source.target == target)
        #expect(!source.plan.outputs.isEmpty)
        count += 1
      }
    }
    for build in ["25G83", "26B123"] {
      let image = try #require(pin.images.first(where: { $0.build == build }))
      let url = try #require(URL(string: image.url))
      for machine in ["j716c", "j716s", "j713", "j700"] {
        #expect(try DisplayCalibrationRestoreImages.covers(stubSource: url, machine: machine))
        let source = try DisplayCalibrationRestoreImages.source(stubSource: url, machine: machine)
        #expect(!source.plan.outputs.isEmpty)
      }
      #expect(try !DisplayCalibrationRestoreImages.covers(stubSource: url, machine: "j473"))
      #expect(try !DisplayCalibrationRestoreImages.covers(stubSource: url, machine: "j274"))
    }
    print("display calibration list: \(pin.images.count) images, \(count) models")
  }
}
