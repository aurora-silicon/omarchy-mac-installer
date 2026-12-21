// Based on aurora-audio-dsp by saku (MIT): the collection of the machine's
// own AID<n> tuning folder through the device tree's `acoustic-id`, and of
// the per-unit `speaker-thiele-small` calibration, follows saku's
// tools/macos-collector/collect-audio-tuning.sh.
//
// Copyright (c) 2026 saku
// Copyright (c) 2026 The Aurora Silicon Contributors
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

#if os(macOS)
  import AuroraFirmware
  import Darwin
  import Foundation

  /// This Mac's speaker tuning: the model's tuning from Apple's pinned
  /// restore image, with this unit's own calibration.
  ///
  /// The device tree's audio node names the tuning folder (`acoustic-id`
  /// 35 selects `AID35`) and, on Macs with speaker calibration, carries the
  /// per-unit `speaker-thiele-small` record (`NativeMachineUnitInputs`). The
  /// folder, the selection files and the AudioDSP component are read only
  /// from the restore image of the speaker safety stack's pinned macOS
  /// release that carries this Mac's board (`SpeakerTuningRestoreImages`),
  /// by authenticated ranges, whatever macOS the Mac runs: never from the
  /// running macOS. Without that image's data there is no bundle, and Linux
  /// keeps the speakers muted. Everything goes into the per-machine vendor
  /// firmware, beside Wi-Fi, Bluetooth and camera firmware, for the Linux
  /// speaker protection to read. Nothing here is shipped by the installer:
  /// the files are fetched on the user's Mac and stay on the user's ESP.
  enum NativeAudioTuningInputs {
    /// Where the tuning folders live in the image's System volume, and so
    /// in the extracted tree.
    static let tuningsPrefix = SpeakerTuningSource.tuningsPath
    /// Names in the firmware package (`/lib/firmware/vendor/` on Linux).
    static let packagePrefix = "apple/audio-tuning/"
    /// Names in the raw fallback archive (`asahi/all_firmware.tar.gz`).
    static let fallbackPrefix = "audio-tuning/"
    static let manifestName = "manifest.json"
    static let thieleSmallName = "speaker-thiele-small.bin"
    /// AID35 is 34 files and 2.4 MB; these bounds leave ample room.
    static let maximumFiles = 1024
    static let maximumBytes = 64 << 20
    /// The manifest schema. 2 adds `source_file_count` and `complete`.
    static let schema = 2

    struct Snapshot: Sendable, Equatable {
      /// The `acoustic-id` value, e.g. 35.
      var acousticID: UInt32
      /// Raw `speaker-thiele-small`. Absent on Macs without speaker
      /// calibration (Mac mini, iMac, Mac Studio), which still get tuning.
      var thieleSmall: Data?
      /// Files of the `AID<n>` folder, by path relative to it.
      var files: [String: Data]
      /// The restore image build the files came from, e.g. 26B123.
      var build: String
      /// The machine's selection data from the Tunings root, by bundle path:
      /// `DeviceDSPDatabase.plist` holding only this Mac's `AID<n>` entry
      /// (the speaker configurations and the graph, strip and property
      /// strip each uses), and `Config/AID<n>.plist` unchanged (output
      /// volume ranges and scalars).
      var selection: [String: Data] = [:]
      /// Admitted entries of the source folder (regular files and links to
      /// them). Nil means `files.count`; anything else must equal it.
      var sourceFileCount: Int? = nil
      /// The HAL's `spid`: IORegistry `speakerID` of the built-in speaker
      /// device, which selects among speaker vendor variants. Nil when
      /// unknown; 65535 (an invalid strap) is kept as reported.
      var speakerID: UInt32? = nil
      /// Where the database entry was read, relative to the Tunings root:
      /// the shared `DeviceDSPDatabase.plist` (up to macOS 26) or
      /// `AID<n>/DSP/DSPDatabase.plist` (macOS 27).
      var databaseSource: String = NativeAudioTuningInputs.databaseName
      /// Files outside `AID<n>/` that the speaker modes reference
      /// (`Common/...`), by path relative to the Tunings root.
      var sharedFiles: [String: Data] = [:]
      /// `DRC/loudness-manager.plist`, only when it lists this AID.
      var loudnessManager: Data? = nil
      /// The lsm2 masker's bucket lattice from the restore image's AudioDSP
      /// component (`NativeLSM2Lattice`). Required: without it there is no
      /// bundle.
      var maskLattice: Data? = nil
      /// The board this Mac is (`j616s`, from the device tree root's
      /// `target-type`). Nil when unknown.
      var board: String? = nil
      /// `unitID(_:)` of the device tree root's `serial-number`: the unit
      /// whose speaker calibration this is. Never the serial itself. Nil
      /// when unknown; Linux then does not use the calibration.
      var unitID: String? = nil
    }

    /// This unit (`NativeMachineUnitInputs`) and the restore image build
    /// its tuning is read from.
    struct Device: Sendable, Equatable {
      var acousticID: UInt32
      var thieleSmall: Data?
      var build: String
      var speakerID: UInt32?
      var board: String?
      var unitID: String?
    }

    /// The selection data read from the Tunings root for one Mac.
    struct Selection: Equatable {
      var selection: [String: Data] = [:]
      var databaseSource: String = NativeAudioTuningInputs.databaseName
      var sharedFiles: [String: Data] = [:]
      var loudnessManager: Data? = nil
    }

    struct Manifest: Codable, Equatable {
      struct File: Codable, Equatable {
        let path: String
        let bytes: Int
        let sha256: String
      }
      /// The lsm2 masker lattice record: a file record plus its layout.
      struct Lattice: Codable, Equatable {
        let path: String
        let bytes: Int
        let sha256: String
        let version: Int
        let format: String
        let entries: Int
      }
      let schema: Int
      let kind: String
      /// Entries of the source `AID<n>` folder; equals the `AID<n>/`
      /// records in `files`.
      let sourceFileCount: Int
      /// True only for a full set: every folder entry and both selection
      /// files. Readers refuse anything else.
      let complete: Bool
      let acousticID: UInt32
      let aid: String
      let macOSBuild: String
      let speakerThieleSmall: File?
      /// Bundle path of the filtered DSP database, when the Mac has an entry.
      let deviceDSPDatabase: String?
      /// Bundle path of `Config/AID<n>.plist`, when present.
      let config: String?
      /// The speaker ID (`spid`); null when unknown.
      let speakerID: UInt32?
      /// Where the entry was read (see `Snapshot.databaseSource`).
      /// Optional for readers; missing means the shared database.
      let deviceDSPDatabaseSource: String?
      /// Files outside `AID<n>/` the speaker modes reference. Kept apart
      /// from `files` so schema 2 readers still accept the bundle.
      let sharedFiles: [File]?
      /// The loudness manager, only when it lists this AID; null otherwise.
      let loudnessManager: File?
      /// The lsm2 masker's bucket lattice: 100 little-endian u64 exclusive
      /// bucket ends (version 1). Optional for readers: bundles collected
      /// before it have none.
      let lsm2MaskLattice: Lattice?
      /// The Mac the bundle was collected on: its board and unit ID.
      /// Null when unknown.
      let board: String?
      let unitID: String?
      let files: [File]
      let basedOn: String

      enum CodingKeys: String, CodingKey {
        case schema, kind, aid, files, config, complete
        case sourceFileCount = "source_file_count"
        case acousticID = "acoustic_id"
        case macOSBuild = "macos_build"
        case speakerThieleSmall = "speaker_thiele_small"
        case deviceDSPDatabase = "device_dsp_database"
        case speakerID = "speaker_id"
        case deviceDSPDatabaseSource = "device_dsp_database_source"
        case sharedFiles = "shared_files"
        case loudnessManager = "loudness_manager"
        case lsm2MaskLattice = "lsm2_mask_lattice"
        case board
        case unitID = "unit_id"
        case basedOn = "based_on"
      }
    }

    static let databaseName = "DeviceDSPDatabase.plist"
    static func configName(_ acousticID: UInt32) -> String {
      "Config/" + folder(acousticID) + ".plist"
    }

    /// This Mac's entry of the DSP database, as an XML property list with
    /// that one key, encoded as the Python collector's `plistlib` encodes it
    /// (so both write the same bytes). Nil when the database has no entry
    /// for it.
    static func databaseEntry(_ database: Data, acousticID: UInt32) throws -> Data? {
      guard
        let root = try PropertyListSerialization.propertyList(from: database, format: nil)
          as? NSDictionary
      else { throw NativePeripheralInputError.localInput }
      let key = folder(acousticID)
      guard let entry = root[key] else { return nil }
      return try NativePythonEncoding.xml(
        .dictionary([
          NativePythonEncoding.PlistMember(key: key, value: try NativePythonEncoding.plist(entry))
        ]))
    }

    /// macOS 27 keeps each Mac's entry in its own folder, with the same
    /// shape as the shared database: one top-level key, `AID<n>`.
    static let folderDatabaseName = "DSP/DSPDatabase.plist"
    static func folderDatabase(_ acousticID: UInt32) -> String {
      folder(acousticID) + "/" + folderDatabaseName
    }
    /// Roots the speaker graph may reference outside `AID<n>/`.
    static let sharedRoots: Set<String> = ["Common"]
    static let speakerDevice = "Built-in Speaker"
    /// The loudness manager's DRC applies to the AIDs it lists.
    static let loudnessName = "DRC/loudness-manager.plist"
    static let maximumConfigBytes = 1 << 20

    /// Whether a database holds exactly one key, `AID<n>`, with a
    /// dictionary. Such a per-folder entry is kept byte for byte.
    static func onlyEntry(_ database: Data, acousticID: UInt32) throws -> Bool {
      guard
        let root = try PropertyListSerialization.propertyList(from: database, format: nil)
          as? [String: Any]
      else { throw NativePeripheralInputError.localInput }
      return root.count == 1 && root[folder(acousticID)] is [String: Any]
    }

    private static func paths(_ node: Any, into out: inout [String]) {
      if let dictionary = node as? [String: Any] {
        for (key, value) in dictionary {
          if key == "Path", let path = value as? String {
            out.append(path)
          } else {
            paths(value, into: &out)
          }
        }
      } else if let array = node as? [Any] {
        for value in array { paths(value, into: &out) }
      }
    }

    private static func isShared(_ path: String) -> Bool {
      guard let first = path.split(separator: "/", omittingEmptySubsequences: false).first,
        sharedRoots.contains(String(first))
      else { return false }
      return path.utf8.contains(UInt8(ascii: "/"))
    }

    /// The paths below `AID<n>/` (relative to it) and the shared paths
    /// (relative to the Tunings root) that the entry's built-in speaker
    /// modes reference. Anything outside `AID<n>/` and `Common/` fails.
    static func speakerReferences(_ entry: Data, acousticID: UInt32) throws
      -> (own: Set<String>, shared: Set<String>)
    {
      let root = try PropertyListSerialization.propertyList(from: entry, format: nil)
      let aid = folder(acousticID)
      var found = [String]()
      if let entries = root as? [String: Any], let machine = entries[aid] as? [String: Any],
        let speaker = machine[speakerDevice]
      {
        paths(speaker, into: &found)
      }
      var own = Set<String>()
      var shared = Set<String>()
      for path in found {
        guard admitted(path) else { throw NativePeripheralInputError.localInput }
        if path.hasPrefix(aid + "/") {
          own.insert(String(path.dropFirst(aid.count + 1)))
        } else if isShared(path) {
          shared.insert(path)
        } else {
          throw NativePeripheralInputError.localInput
        }
      }
      return (own, shared)
    }

    /// Whether the loudness manager lists `AID<n>`.
    static func loudnessLists(_ data: Data, acousticID: UInt32) throws -> Bool {
      guard
        let root = try PropertyListSerialization.propertyList(from: data, format: nil)
          as? [String: Any],
        let listed = root["Supported_Hardware"] as? [Any]
      else { throw NativePeripheralInputError.localInput }
      let names = listed.compactMap { $0 as? String }
      guard names.count == listed.count else { throw NativePeripheralInputError.localInput }
      return names.contains(folder(acousticID))
    }

    /// The selection data from the Tunings root, read through `tree` below
    /// `prefix` (`System/Library/Audio/Tunings` in the image's tree), as
    /// the Python collector reads it: the folder's own
    /// `AID<n>/DSP/DSPDatabase.plist` when it exists (macOS 27), else the
    /// shared `DeviceDSPDatabase.plist`. A per-folder database that already
    /// holds only this Mac's entry is kept byte for byte; anything else is
    /// reduced to that entry. Every file the speaker modes reference must
    /// be in the folder or under `Common/`.
    static func selection(
      _ tree: NativeHandoffFileTree, prefix: String, acousticID: UInt32,
      files: [String: Data], owner: uid_t
    ) throws -> Selection {
      var result = Selection()
      var database = prefix + "/" + databaseName
      if try !tree.isAbsent(prefix + "/" + folderDatabase(acousticID)) {
        result.databaseSource = folderDatabase(acousticID)
        database = prefix + "/" + result.databaseSource
      }
      if try !tree.isAbsent(database) {
        let data = try NativeFirmwareInputFiles.read(
          tree, path: database, maximum: maximumBytes, owner: owner)
        if result.databaseSource != databaseName, try onlyEntry(data, acousticID: acousticID) {
          result.selection[databaseName] = data
        } else if let entry = try databaseEntry(data, acousticID: acousticID) {
          result.selection[databaseName] = entry
        }
      }
      let config = prefix + "/" + configName(acousticID)
      if try !tree.isAbsent(config) {
        result.selection[configName(acousticID)] = try NativeFirmwareInputFiles.read(
          tree, path: config, maximum: maximumConfigBytes, owner: owner)
      }
      if let entry = result.selection[databaseName] {
        let (own, shared) = try speakerReferences(entry, acousticID: acousticID)
        guard own.allSatisfy({ files[$0] != nil }) else {
          throw NativePeripheralInputError.localInput
        }
        for path in shared.sorted(by: NativePythonEncoding.precedes) {
          // An empty shared file is kept, as in the folder.
          result.sharedFiles[path] = try NativeFirmwareInputFiles.read(
            tree, path: prefix + "/" + path, maximum: maximumBytes, owner: owner,
            allowsEmpty: true)
        }
      }
      let loudness = prefix + "/" + loudnessName
      if try !tree.isAbsent(loudness) {
        let data = try NativeFirmwareInputFiles.read(
          tree, path: loudness, maximum: maximumConfigBytes, owner: owner)
        if try loudnessLists(data, acousticID: acousticID) { result.loudnessManager = data }
      }
      return result
    }

    /// `AID<n>`, the folder name for an acoustic ID.
    static func folder(_ acousticID: UInt32) -> String { "AID\(acousticID)" }

    /// The unit ID: SHA-256, as lowercase hex, over this tag and the
    /// `serial-number` without its NUL padding. The same rule as the Python
    /// collector and aurora-speaker-tuning's `machine::unit_id` on Linux,
    /// which reads the same property from the device tree aura passes.
    static let unitIDDomain = Data("aurora-speaker-unit-v1".utf8) + Data([0])

    /// The unit ID of a raw `serial-number`, or nil unless it is 1 to 64
    /// printable, non-space ASCII bytes after its NUL padding.
    static func unitID(_ raw: Data) -> String? {
      var serial = raw
      while serial.last == 0 { serial.removeLast() }
      guard !serial.isEmpty, serial.count <= 64, serial.allSatisfy({ (0x21...0x7e).contains($0) })
      else { return nil }
      return NativeStubFileStore.hash(unitIDDomain + serial)
    }

    /// The board of a `target-type` (`J616s`, or `J616sAP`): `j616s`.
    static func board(_ raw: Data) -> String? {
      var bytes = raw
      while bytes.last == 0 { bytes.removeLast() }
      guard var name = String(data: bytes, encoding: .ascii) else { return nil }
      if name.hasSuffix("AP") { name.removeLast(2) }
      let board = name.lowercased()
      return board.range(of: #"\A[a-z0-9]{1,8}\z"#, options: .regularExpression) == nil
        ? nil : board
    }

    static func validUnitID(_ value: String) -> Bool {
      value.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil
    }

    /// The device tree stores `acoustic-id` as one little-endian 32-bit word.
    static func acousticID(_ bytes: Data) -> UInt32? {
      guard bytes.count == 4 else { return nil }
      let value = bytes.enumerated().reduce(UInt32(0)) {
        $0 | UInt32($1.element) << (8 * $1.offset)
      }
      guard value > 0, value < 100_000 else { return nil }
      return value
    }

    /// A tuning file name is a plain relative path; macOS AppleDouble and
    /// Finder sidecars are not tuning data.
    static func admitted(_ relative: String) -> Bool {
      guard NativeHandoffEvidence.safeRelative(relative), !relative.hasPrefix("/") else {
        return false
      }
      return !relative.split(separator: "/").contains {
        $0.hasPrefix("._") || $0 == ".DS_Store"
      }
    }

    /// The outcome of `collect(_:owner:)`. Whenever `package` is empty,
    /// `skippedReason` explains why so no skip is ever silent.
    struct CollectionResult: Equatable, Sendable {
      let package: [String: Data]
      let fallback: [String: Data]
      let skippedReason: String?
    }

    enum SkipFailure: Error, Equatable, Sendable {
      case noAudioNode
      case missingTuningFolder(String)

      var reason: String {
        switch self {
        case .noAudioNode:
          "this Mac's device tree reported no audio acoustic-id"
        case .missingTuningFolder(let aid):
          "the restore image did not contain \(aid)"
        }
      }
    }

    static func failureReason(_ error: any Error) -> String {
      if let skip = error as? SkipFailure { return skip.reason }
      if let restore = error as? RestoreFailure { return restore.message }
      if let lattice = error as? NativeLSM2Lattice.Failure {
        return "the lsm2 masker lattice: \(lattice)"
      }
      if let posix = error as? POSIXError {
        let message = strerror(posix.code.rawValue).map { String(cString: $0) } ?? "POSIX error"
        return "\(message) (errno \(posix.code.rawValue))"
      }
      return String(describing: error)
    }

    /// User-visible warning surfaced in the installer summary whenever
    /// speaker tuning was not packaged into the vendor firmware archive.
    static func summaryWarning(reason: String) -> String {
      "Speaker tuning was not collected (\(reason)). Linux will keep the built-in speakers "
        + "muted until speaker tuning is installed. Check the Installer Log for details, or "
        + "run `sudo aurora-speaker-upgrade` after booting Linux to populate "
        + "/lib/firmware/vendor/apple/audio-tuning/."
    }

    /// The snapshot for this Mac. The model's files are extracted from the
    /// pinned restore image that carries this Mac's board into
    /// `workingDirectory` (authenticated ranges, kept for a retry like other
    /// sealed recipes); only this unit's values come from the machine. Every
    /// missing input or failure throws so callers never skip silently.
    static func live(owner: uid_t, workingDirectory: URL) async throws -> Snapshot? {
      guard var device = try NativeMachineUnitInputs.audio() else {
        throw SkipFailure.noAudioNode
      }
      guard let board = device.board else {
        throw NativeFirmwareInputFailure.invalidSource
      }
      let source = try SpeakerTuningRestoreImages.source(
        board: board, acousticID: device.acousticID)
      device.build = source.build
      let root = try await NativeFirmwarePreparer(expectedOwnerID: owner).extract(
        source.plan, in: workingDirectory)
      let tree = try NativeHandoffFileTree(root, protected: true, owner: owner)
      return try snapshot(root: root, tree: tree, owner: owner, device: device)
    }

    /// The snapshot for `device` from the restore image's files at `root`
    /// (the System volume layout), read through `tree`: the `AID<n>` folder
    /// under `tuningsPrefix`, the selection data and the lsm2 masker lattice
    /// from the AudioDSP component. Throws `SkipFailure.missingTuningFolder`
    /// when the folder is absent so callers never skip silently. The same
    /// steps, in the same order, as the Python collector's
    /// `AudioTuningFWCollection.load`.
    ///
    /// The installer never reads lsm2 parameters on macOS: a short lsm2
    /// preset is completed on Linux, from the same pinned restore image, by
    /// the speaker upgrader, so the bundle never carries a parameter fill.
    static func snapshot(
      root: URL, tree: NativeHandoffFileTree, owner: uid_t, device: Device
    ) throws -> Snapshot? {
      let acousticID = device.acousticID
      let aid = folder(acousticID)
      let prefix = tuningsPrefix + "/" + aid
      guard try !tree.isAbsent(prefix) else {
        throw SkipFailure.missingTuningFolder(aid)
      }
      let snapshot = try NativeFirmwareInputFiles.snapshot(
        root: root, prefix: prefix, tree: tree, owner: owner, admit: admitted)
      let (files, count) = try admittedFiles(snapshot)
      let selected = try selection(
        tree, prefix: tuningsPrefix, acousticID: acousticID, files: files, owner: owner)
      if device.unitID == nil, device.thieleSmall != nil {
        InstallerLog.record(
          .progress,
          "This Mac's serial-number is unreadable: the speaker tuning is collected without its "
            + "unit, and Linux will not use its speaker calibration")
      }
      // Exactly one valid lattice, or no bundle: never a guessed table.
      let component: Data
      do {
        component = try NativeFirmwareInputFiles.read(
          tree, path: NativeLSM2Lattice.componentPath,
          maximum: NativeLSM2Lattice.maximumComponentBytes, owner: owner)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw NativeLSM2Lattice.Failure.malformed("cannot read it: \(error)")
      }
      let lattice = try NativeLSM2Lattice.extract(component)
      return Snapshot(
        acousticID: acousticID, thieleSmall: device.thieleSmall, files: files,
        build: device.build, selection: selected.selection, sourceFileCount: count,
        speakerID: device.speakerID, databaseSource: selected.databaseSource,
        sharedFiles: selected.sharedFiles, loudnessManager: selected.loudnessManager,
        maskLattice: lattice, board: device.board, unitID: device.unitID)
    }

    static let speakerServiceClass = "AppleEmbeddedAudioDevice"

    /// The speaker ID from registry entries' `device UID` and `speakerID`:
    /// among the entries that carry a `speakerID` (as `ioreg -k speakerID`
    /// lists them for the Python collector), exactly one must be the
    /// `Speaker` device, and its value an integral CFNumber that fits a
    /// UInt32. Anything else is unknown.
    static func speakerID(_ services: [[String: Any]]) -> UInt32? {
      let speakers = services.filter {
        $0["speakerID"] != nil && ($0["device UID"] as? String) == "Speaker"
      }
      guard speakers.count == 1, let value = speakers[0]["speakerID"] else { return nil }
      let object = value as AnyObject
      guard CFGetTypeID(object) == CFNumberGetTypeID() else { return nil }
      let number = unsafeBitCast(object, to: CFNumber.self)
      var wide: Int64 = 0
      guard !CFNumberIsFloatType(number), CFNumberGetValue(number, .sInt64Type, &wide),
        wide >= 0, wide <= Int64(UInt32.max)
      else { return nil }
      return UInt32(wide)
    }

    /// The live speaker ID. `read` returns the registry entries; it is a
    /// parameter so tests need no IOKit. Absence never fails collection.
    static func liveSpeakerID(
      _ read: () -> [[String: Any]] = NativeMachineUnitInputs.speakerServices
    ) -> UInt32? {
      speakerID(read())
    }

    /// The folder's admitted files, with each admitted link kept as a copy
    /// of its target, and the number of admitted entries. A link that does
    /// not end at a regular file of the folder fails the whole set, so a
    /// short read never becomes a bundle.
    static func admittedFiles(
      _ snapshot: NativeFirmwareInputFiles.Snapshot
    ) throws -> (files: [String: Data], count: Int) {
      var files = [String: Data]()
      var count = 0
      for (name, data) in snapshot.files where admitted(name) {
        files[name] = data
        count += 1
      }
      guard !snapshot.unresolved.contains(where: admitted) else {
        throw NativeFirmwareInputFailure.invalidSource
      }
      for (alias, target) in snapshot.links where admitted(alias) {
        guard let data = snapshot.files[target] else {
          throw NativeFirmwareInputFailure.invalidSource
        }
        files[alias] = data
        count += 1
      }
      return (files, count)
    }

    /// The package files for a snapshot, under `prefix`: the folder's files
    /// below `AID<n>/`, the calibration record and a manifest with every
    /// file's size and SHA-256. Empty for no snapshot.
    static func files(_ snapshot: Snapshot?, prefix: String) throws -> [String: Data] {
      guard let snapshot else { return [:] }
      guard !snapshot.files.isEmpty,
        snapshot.files.count + snapshot.sharedFiles.count <= maximumFiles,
        (snapshot.sourceFileCount ?? snapshot.files.count) == snapshot.files.count
      else {
        throw NativePeripheralInputError.localInput
      }
      // Only a complete set is a bundle: both selection files are required.
      guard snapshot.selection[databaseName] != nil,
        snapshot.selection[configName(snapshot.acousticID)] != nil
      else { throw NativePeripheralInputError.localInput }
      let aid = folder(snapshot.acousticID)
      typealias JSON = NativePythonEncoding.JSON
      func record(_ path: String, _ data: Data) -> JSON {
        .object([
          "path": .string(path), "bytes": .int(data.count),
          "sha256": .string(NativeStubFileStore.hash(data)),
        ])
      }
      var result = [String: Data]()
      var records = [JSON]()
      var total = 0
      for name in snapshot.files.keys.sorted(by: NativePythonEncoding.precedes) {
        let data = snapshot.files[name]!
        guard admitted(name), data.count <= maximumBytes - total else {
          throw NativePeripheralInputError.localInput
        }
        total += data.count
        result[prefix + aid + "/" + name] = data
        records.append(record(aid + "/" + name, data))
      }
      for name in snapshot.selection.keys.sorted(by: NativePythonEncoding.precedes) {
        let data = snapshot.selection[name]!
        guard name == databaseName || name == configName(snapshot.acousticID),
          !data.isEmpty, data.count <= maximumBytes - total
        else { throw NativePeripheralInputError.localInput }
        total += data.count
        result[prefix + name] = data
        records.append(record(name, data))
      }
      guard
        snapshot.databaseSource == databaseName
          || snapshot.databaseSource == folderDatabase(snapshot.acousticID)
      else { throw NativePeripheralInputError.localInput }
      var shared = [JSON]()
      for name in snapshot.sharedFiles.keys.sorted(by: NativePythonEncoding.precedes) {
        let data = snapshot.sharedFiles[name]!
        guard admitted(name), isShared(name), data.count <= maximumBytes - total else {
          throw NativePeripheralInputError.localInput
        }
        total += data.count
        result[prefix + name] = data
        shared.append(record(name, data))
      }
      var loudness = JSON.null
      if let data = snapshot.loudnessManager {
        guard !data.isEmpty, data.count <= maximumConfigBytes, data.count <= maximumBytes - total
        else { throw NativePeripheralInputError.localInput }
        total += data.count
        result[prefix + loudnessName] = data
        loudness = record(loudnessName, data)
      }
      guard let lattice = snapshot.maskLattice, NativeLSM2Lattice.valid(lattice) else {
        throw NativeLSM2Lattice.Failure.malformed("no valid lsm2 masker lattice")
      }
      result[prefix + NativeLSM2Lattice.bundleName] = lattice
      guard case .object(var latticeRecord) = record(NativeLSM2Lattice.bundleName, lattice) else {
        throw NativePeripheralInputError.localInput
      }
      latticeRecord["version"] = .int(NativeLSM2Lattice.version)
      latticeRecord["format"] = .string(NativeLSM2Lattice.format)
      latticeRecord["entries"] = .int(NativeLSM2Lattice.entries)
      if let board = snapshot.board, Self.board(Data(board.utf8)) != board {
        throw NativePeripheralInputError.localInput
      }
      if let unit = snapshot.unitID, !validUnitID(unit) {
        throw NativePeripheralInputError.localInput
      }
      var thieleSmall = JSON.null
      if let spts = snapshot.thieleSmall {
        guard !spts.isEmpty, spts.count <= 4096 else {
          throw NativePeripheralInputError.localInput
        }
        result[prefix + thieleSmallName] = spts
        thieleSmall = record(thieleSmallName, spts)
      }
      // The same document, key for key, as the Python collector's
      // `audio_tuning.manifest`, encoded as its `json.dumps(indent=2,
      // sort_keys=True)`: unknown values are null.
      let manifest: [String: JSON] = [
        "board": .optional(snapshot.board),
        "unit_id": .optional(snapshot.unitID),
        "speaker_id": snapshot.speakerID.map { JSON.int($0) } ?? .null,
        "schema": .int(schema),
        "kind": .string("aurora-audio-tuning"),
        "source_file_count": .int(snapshot.files.count),
        "complete": .bool(true),
        "acoustic_id": .int(snapshot.acousticID),
        "aid": .string(aid),
        "macos_build": .string(snapshot.build),
        "speaker_thiele_small": thieleSmall,
        "device_dsp_database": .string(databaseName),
        "device_dsp_database_source": .string(snapshot.databaseSource),
        "shared_files": .array(shared),
        "loudness_manager": loudness,
        "lsm2_mask_lattice": .object(latticeRecord),
        "config": .string(configName(snapshot.acousticID)),
        "files": .array(records),
        "based_on": .string("aurora-audio-dsp by saku (MIT)"),
      ]
      result[prefix + manifestName] = NativePythonEncoding.json(.object(manifest), pretty: true)
      return result
    }

    /// Collection never stops an installation: without a bundle Linux keeps
    /// the speakers muted. A cancellation still ends the step. Every skip or
    /// failure is recorded in the Installer Log at error level and returned in
    /// `skippedReason` so the installer summary surfaces a visible warning.
    static func collect(
      _ source: @Sendable (uid_t) throws -> Snapshot?, owner: uid_t
    ) throws -> CollectionResult {
      do {
        guard let snapshot = try source(owner) else {
          let reason = "no speaker tuning found for this Mac"
          InstallerLog.record(.error, "Speaker tuning not collected: \(reason).")
          return CollectionResult(package: [:], fallback: [:], skippedReason: reason)
        }
        let package = try files(snapshot, prefix: packagePrefix)
        let fallback = try files(snapshot, prefix: fallbackPrefix)
        guard !package.isEmpty else {
          let reason = "no speaker tuning files were packaged"
          InstallerLog.record(.error, "Speaker tuning not collected: \(reason).")
          return CollectionResult(package: [:], fallback: [:], skippedReason: reason)
        }
        return CollectionResult(package: package, fallback: fallback, skippedReason: nil)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        let reason = failureReason(error)
        InstallerLog.record(.error, "Speaker tuning not collected: \(reason)")
        return CollectionResult(package: [:], fallback: [:], skippedReason: reason)
      }
    }
  }
#endif
