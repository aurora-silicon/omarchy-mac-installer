// SPDX-License-Identifier: MIT
import Foundation
import Testing

@testable import AuroraFirmware

struct ISPANERestoreImagesTests {
  /// A structurally valid recipe for a made-up board: the J700 fixture's
  /// first file renamed to System/Library/Isp/afpp/<board>/ispane.afpp, with
  /// headers/segments trimmed to its exact dependencies. No Apple data.
  private func recipe(board: String, rename: Bool = true) throws -> Data {
    let url = try #require(
      Bundle.module.url(
        forResource: "j700-25G83-ranges", withExtension: "json", subdirectory: "Fixtures"))
    var document = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let files = try #require(document["files"] as? [[String: Any]])
    var first = try #require(files.first)
    if rename {
      let name = "\(ISPANESource.afppPath)/\(board)/\(ISPANESource.fileName)"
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
        "schema": 1, "kind": "aurora-isp-ane-restore-images", "images": [image],
      ] as [String: Any], options: [.sortedKeys])
    return (index, try #require(URL(string: url)))
  }

  @Test func theStubImageNamesTheBoardAndItsRecipe() throws {
    let good = try recipe(board: "j999")
    let (pin, url) = try index(
      good, boards: ["j999ap": "j999"], recipes: ["j999": good.sha256])
    let recipes = ["00A001-j999.json": good]
    let source = try ISPANERestoreImages.source(
      stubSource: url, machine: "j999", index: pin, recipes: recipes)
    #expect(source.build == "00A001" && source.board == "j999")
    #expect(source.sourcePath == "System/Library/Isp/afpp/j999/ispane.afpp")
    #expect(source.packageName == "apple/ispane-j999.afpp")
    #expect(source.fallbackName == "isp/afpp/j999/ispane.afpp")
    #expect(source.plan.recipeSHA256 == good.sha256)

    // Another model, another image, a changed recipe, or a recipe of another file.
    let other = try #require(URL(string: "https://updates.cdn-apple.com/x/Other_Restore.ipsw"))
    let failures: [() throws -> ISPANESource] = [
      {
        try ISPANERestoreImages.source(
          stubSource: url, machine: "j998", index: pin, recipes: recipes)
      },
      {
        try ISPANERestoreImages.source(
          stubSource: other, machine: "j999", index: pin, recipes: recipes)
      },
      {
        try ISPANERestoreImages.source(
          stubSource: url, machine: "j999", index: pin,
          recipes: ["00A001-j999.json": good + Data([0x20])])
      },
    ]
    for failure in failures {
      #expect(throws: (any Error).self) { try failure() }
    }
    #expect(try ISPANERestoreImages.covers(stubSource: url, machine: "j999", index: pin))
    #expect(try !ISPANERestoreImages.covers(stubSource: url, machine: "j998", index: pin))
    #expect(try !ISPANERestoreImages.covers(stubSource: other, machine: "j999", index: pin))

    let foreign = try recipe(board: "j999", rename: false)
    let (foreignPin, _) = try index(
      foreign, boards: ["j999ap": "j999"], recipes: ["j999": foreign.sha256])
    #expect(throws: (any Error).self) {
      try ISPANERestoreImages.source(
        stubSource: url, machine: "j999", index: foreignPin,
        recipes: ["00A001-j999.json": foreign])
    }
  }

  /// The compiled-in list: every model it names resolves to a recipe that
  /// passes admission, T604x boards are covered on both 25G83 and 26B123,
  /// and camera-less desktops return covers == false.
  @Test func theCompiledInListResolvesEveryModel() throws {
    let pin = try ISPANERestoreImages.index(ISPANERestoreImages.embeddedIndex())
    var count = 0
    for image in pin.images {
      let url = try #require(URL(string: image.url))
      for (device, board) in image.boards {
        let machine = String(device.dropLast(2))
        #expect(machine == board)
        #expect(try ISPANERestoreImages.covers(stubSource: url, machine: machine))
        let source = try ISPANERestoreImages.source(stubSource: url, machine: machine)
        #expect(source.build == image.build && source.plan.outputs.count == 1)
        #expect(source.plan.outputs[0].name == source.sourcePath)
        count += 1
      }
    }
    for build in ["25G83", "26B123"] {
      let image = try #require(pin.images.first(where: { $0.build == build }))
      let url = try #require(URL(string: image.url))
      for machine in ["j614s", "j616s", "j614c", "j616c"] {
        #expect(try ISPANERestoreImages.covers(stubSource: url, machine: machine))
        let source = try ISPANERestoreImages.source(stubSource: url, machine: machine)
        #expect(source.packageName == "apple/ispane-\(machine).afpp")
      }
      #expect(try !ISPANERestoreImages.covers(stubSource: url, machine: "j473"))
      #expect(try !ISPANERestoreImages.covers(stubSource: url, machine: "j274"))
    }
    print("camera ANE list: \(pin.images.count) images, \(count) models")
  }
}
