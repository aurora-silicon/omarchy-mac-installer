// SPDX-License-Identifier: MIT
// The fuzz build has no sealed recipe; harnesses supply their own inputs.
import Foundation

enum EmbeddedFirmwareRecipe {
  static let sha256 = ""
  static let bytes = Data()
}

// The build plugin's restore-image recipe indexes, empty here as well.
enum EmbeddedRadioFirmwareRecipes {
  static let indexSHA256 = ""
  static let index = Data()
  static let recipes: [String: Data] = [:]
}

enum EmbeddedSpeakerTuningRecipes {
  static let indexSHA256 = ""
  static let index = Data()
  static let recipes: [String: Data] = [:]
}
