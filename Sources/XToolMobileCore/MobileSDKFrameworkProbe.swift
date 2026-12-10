import Foundation

public struct MobileSDKFrameworkProbeReport: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case passed
        case failed(String)
        case unavailable(String)
    }

    public let framework: String
    public let sdkName: String
    public let deploymentTarget: String
    public let swiftImport: Status
    public let machOLink: Status
}

/// Tests SDK-side availability. It does not load or execute a framework on the device.
public enum MobileSDKFrameworkProbe {
    public static func run(
        framework: String,
        toolchain: PreparedToolchain,
        engine: any MobileProjectCompiler,
        workspaceParent: URL = FileManager.default.temporaryDirectory,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> MobileSDKFrameworkProbeReport {
        let fm = FileManager.default
        guard framework.utf8.first.map({ $0 == 95 || (65...90).contains($0) || (97...122).contains($0) }) == true,
              framework.utf8.allSatisfy({ $0 == 95 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) })
        else { throw MobileProjectBuildError.invalid("Invalid public framework name.") }
        if isCancelled() { throw CancellationError() }

        let configuration = try toolchain.mobileSwiftSDKConfiguration()
        let sdkName = configuration.sdkURL.lastPathComponent
        guard try toolchain.publicFrameworks(in: sdkName).contains(framework) else {
            throw MobileProjectBuildError.invalid("\(framework) is not a public framework in \(sdkName).")
        }

        let version = configuration.targetSDKVersion ?? "16.0"
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        let deploymentTarget = (1...3).contains(components.count)
            && components.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
            ? version : "16.0"
        let workspace = workspaceParent.appendingPathComponent("framework-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: workspace) }
        let swift = try MobileSwiftSDKImportProbePlan.make(
            toolchain: toolchain,
            workspace: workspace,
            deploymentTarget: deploymentTarget
        )
        // Keep the same importer flags as the built-in SDK probe. Backticks support
        // the rare case where a public module name is also a Swift keyword.
        try Data("import `\(framework)`\n".utf8).write(to: swift.sourceURL, options: .atomic)
        if isCancelled() { throw CancellationError() }
        let swiftStatus = verify(output: swift.objectURL, fileType: 1) {
            try engine.runSwiftFrontend(arguments: swift.arguments, diagnosticsURL: workspace.appendingPathComponent("swift.stderr"))
        }

        if isCancelled() { throw CancellationError() }
        let linkStatus: MobileSDKFrameworkProbeReport.Status
        if engine.supportsMachOLLD {
            let linked = workspace.appendingPathComponent("Probe.dylib")
            // An empty dylib keeps the linker test independent of Swift or Clang.
            // -needed_framework forces the SDK stub to be found and retained.
            let arguments = [
                "-dylib", "-arch", "arm64",
                "-platform_version", "ios", deploymentTarget, deploymentTarget,
                "-syslibroot", configuration.sdkURL.path, "-no_adhoc_codesign",
                "-F", configuration.sdkURL.appendingPathComponent("System/Library/Frameworks").path,
                "-install_name", "@rpath/XToolFrameworkProbe.dylib",
                "-needed_framework", framework, "-lSystem", "-o", linked.path,
            ]
            linkStatus = verify(output: linked, fileType: 6) {
                try engine.runMachOLLD(arguments: arguments, diagnosticsURL: workspace.appendingPathComponent("link.stderr"))
            }
        } else {
            linkStatus = .unavailable("The installed compiler engine has no Mach-O linker.")
        }
        if isCancelled() { throw CancellationError() }

        return .init(framework: framework, sdkName: sdkName, deploymentTarget: deploymentTarget,
                     swiftImport: swiftStatus, machOLink: linkStatus)
    }

    private static func verify(
        output: URL,
        fileType: UInt32,
        run: () throws -> MobileBuildResult
    ) -> MobileSDKFrameworkProbeReport.Status {
        do {
            let result = try run()
            guard result.succeeded else {
                let diagnostic = result.standardError.isEmpty ? result.standardOutput : result.standardError
                let details = String(decoding: diagnostic.suffix(8_192), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return .failed(details.isEmpty ? "Exited with code \(result.exitCode)." : details)
            }
            guard let handle = try? FileHandle(forReadingFrom: output) else {
                return .failed("The compiler did not create an output file.")
            }
            defer { try? handle.close() }
            let bytes = [UInt8](try handle.read(upToCount: 32) ?? Data())
            func word(at offset: Int) -> UInt32 {
                UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8)
                    | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
            }
            guard bytes.count == 32, word(at: 0) == 0xfeedfacf,
                  word(at: 4) == 0x0100000c, word(at: 12) == fileType else {
                return .failed("The output is not the expected arm64 Mach-O file.")
            }
            return .passed
        } catch {
            return .failed(String(describing: error))
        }
    }
}
