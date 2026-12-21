// SPDX-License-Identifier: MIT
// A full macOS installer's untrusted layers: xar (InstallAssistant.pkg), UDIF
// (SharedSupport.dmg), GPT, HFS+ and the chain to the update archive, plus a
// Software Update distribution file's facts.
import Foundation

@testable import AuroraFirmware

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzInstallerPackage(_ bytes: UnsafePointer<UInt8>, _ count: Int) -> Int32 {
  let data = fuzzData(bytes, count)
  let source = FuzzMemorySource(bytes: data)
  _ = AppleFullInstallerCatalog.facts(data)
  _ = try? AppleFullInstallerCatalog.products(data)
  _ = fuzzBlocking {
    if let xar = try? await XARArchive.open(source) {
      for name in xar.members.keys { _ = try? xar.member(name) }
    }
    if let disk = try? await UDIFDiskImage.open(source) {
      _ = try? await disk.read(offset: 0, count: min(disk.sizeBytes, 1 << 16))
      _ = try? await disk.read(
        offset: max(0, disk.sizeBytes - 4096), count: min(disk.sizeBytes, 4096))
    }
    _ = try? await GPTPartition.list(source)
    if let volume = try? await HFSPlusVolume.open(source) {
      for folder in ["/", FullInstallerArchive.assetFolder] {
        for entry in (try? await volume.list(folder)) ?? [] where !entry.isFolder {
          let path = (folder == "/" ? "" : folder) + "/" + entry.name
          if let file = try? await volume.file(path) {
            _ = try? await file.read(offset: 0, count: min(file.sizeBytes, 1 << 16))
          }
        }
      }
    }
    do {
      let archive = try await FullInstallerArchive.updateArchive(source)
      _ = try await IPSWArchive.open(archive)
      if fuzzDebug {
        FileHandle.standardError.write(Data("chain: reached the update archive\n".utf8))
      }
    } catch { fuzzNote("chain", error) }
    do { _ = try await HFSPlusVolume.open(source).list(FullInstallerArchive.assetFolder) } catch {
      fuzzNote("hfs", error)
    }
    do { _ = try await GPTPartition.list(source) } catch { fuzzNote("gpt", error) }
    do { _ = try await UDIFDiskImage.open(source) } catch { fuzzNote("udif", error) }
    return true
  }
  return 0
}
