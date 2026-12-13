// Host QA only: executes the same MobileProjectBuilder graph using real host
// compiler processes. This is not the compiler bridge on a physical iPad.
import Foundation

private struct HostCompiler: MobileProjectCompiler {
    let swiftFrontend: URL
    let clang: URL
    let linker: URL
    var supportsClangFrontend: Bool { true }
    var supportsMachOLLD: Bool { true }
    var location: URL { swiftFrontend }

    func runSwiftFrontend(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult {
        try execute(swiftFrontend, arguments, diagnosticsURL: diagnosticsURL)
    }

    func runClangFrontend(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult {
        try execute(clang, ["-cc1"] + arguments, diagnosticsURL: diagnosticsURL)
    }

    func runMachOLLD(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult {
        try execute(linker, arguments, diagnosticsURL: diagnosticsURL)
    }

    private func execute(_ tool: URL, _ args: [String], diagnosticsURL: URL?) throws -> MobileBuildResult {
        let fm = FileManager.default
        let capture = fm.temporaryDirectory.appendingPathComponent("xtool-workspace-\(UUID().uuidString)")
        try fm.createDirectory(at: capture, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: capture) }
        let stdout = capture.appendingPathComponent("stdout")
        let stderr = diagnosticsURL ?? capture.appendingPathComponent("stderr")
        try Data().write(to: stdout)
        try Data().write(to: stderr)
        let out = try FileHandle(forWritingTo: stdout)
        let err = try FileHandle(forWritingTo: stderr)
        defer { try? out.close(); try? err.close() }
        let process = Process()
        process.executableURL = tool
        process.arguments = args
        process.standardOutput = out
        process.standardError = err
        try process.run()
        process.waitUntilExit()
        return try MobileBuildResult(
            standardOutput: Data(contentsOf: stdout),
            standardError: Data(contentsOf: stderr),
            exitCode: process.terminationStatus
        )
    }
}

@main
private enum WorkspaceAcceptanceHost {
    static func main() throws {
        let arguments = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
        guard arguments.count == 6 else {
            throw MobileProjectBuildError.invalid("Usage: host-build <project> <runtime> <output> <swift-frontend> <clang> <ld64.lld>")
        }
        let project = MobileProject(root: arguments[0])
        try project.validate()
        let compiler = HostCompiler(swiftFrontend: arguments[3], clang: arguments[4], linker: arguments[5])
        let build = try MobileProjectBuilder.build(
            project: project,
            toolchain: PreparedToolchain(root: arguments[1]),
            engine: compiler,
            outputDirectory: arguments[2],
            log: { print($0) }
        )
        print("Workspace acceptance IPA: \(build.ipaURL.path)")
    }
}
