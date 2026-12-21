import AuroraAppleInstallerTrustCore
import Darwin
import Foundation

@main struct AuroraInstallerCLI {
  static func main() async {
    do {
      let output = try await NativeInstallerCLI.run(
        arguments: Array(CommandLine.arguments.dropFirst()))
      FileHandle.standardOutput.write(output)
    } catch let error as NativeInstallerCLI.UsageError {
      FileHandle.standardError.write(Data("\(error)\n".utf8))
      exit(EX_USAGE)
    } catch {
      FileHandle.standardError.write(Data("AuroraInstallerCLI: \(error)\n".utf8))
      exit(1)
    }
  }
}
