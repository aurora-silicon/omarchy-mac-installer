#if os(macOS)
  import AuroraFirmware
  import Darwin
  import Foundation

  /// Camera ANE networks (`ispane.afpp`) from the System volume of the stub's
  /// restore image, never from the running macOS.
  enum NativeISPANEInputs {
    struct Extracted: Sendable, Equatable {
      let build: String
      let board: String
      let data: Data

      var packageName: String { "apple/ispane-\(board).afpp" }
      var fallbackName: String { "isp/afpp/\(board)/\(ISPANESource.fileName)" }
    }

    /// This Mac's `ispane.afpp` from the stub restore image's System volume,
    /// extracted by its sealed range recipe under `workingDirectory`. Returns
    /// `nil` when the stub image or Mac has no camera ANE recipe (such as
    /// desktops without a built-in camera or uncovered legacy stubs).
    static func stub(
      source: URL, machine: String, owner: uid_t, workingDirectory: URL
    ) async throws -> Extracted? {
      guard try ISPANERestoreImages.covers(stubSource: source, machine: machine) else {
        return nil
      }
      let ispANE = try ISPANERestoreImages.source(stubSource: source, machine: machine)
      let root = try await NativeFirmwarePreparer(expectedOwnerID: owner).extract(
        ispANE.plan, in: workingDirectory)
      let tree = try NativeHandoffFileTree(root, protected: true, owner: owner)
      let data = try tree.read(ispANE.sourcePath, maximum: 64 << 20)
      guard !data.isEmpty else {
        throw NativeFirmwareInputFailure.invalidSource
      }
      return Extracted(build: ispANE.build, board: ispANE.board, data: data)
    }
  }
#endif
