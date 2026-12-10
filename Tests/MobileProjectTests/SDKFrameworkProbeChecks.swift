import Foundation

enum SDKFrameworkProbeChecks {
    static func run(in base: URL) throws {
        let fm = FileManager.default
        let tc = PreparedToolchain(root: base.appendingPathComponent("ProbeFixture"))
        let sdk = tc.iPhoneOSPlatform.appendingPathComponent("Developer/SDKs/iPhoneOS26.5.sdk")
        for directory in [
            sdk.appendingPathComponent("System/Library/Frameworks/SwiftUI.framework"),
            sdk.appendingPathComponent("System/Library/PrivateFrameworks/Hidden.framework"),
            sdk.appendingPathComponent("usr/lib"),
            tc.toolchainDirectory.appendingPathComponent("usr/lib/swift/iphoneos"),
        ] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data(#"{"Version":"26.5"}"#.utf8).write(to: sdk.appendingPathComponent("SDKSettings.json"))
        let scratch = base.appendingPathComponent("ProbeScratch")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)

        func test(_ engine: Compiler) throws -> MobileSDKFrameworkProbeReport {
            try MobileSDKFrameworkProbe.run(framework: "SwiftUI", toolchain: tc,
                                            engine: engine, workspaceParent: scratch)
        }
        let both = try test(Compiler())
        try require(both.swiftImport == .passed && both.machOLink == .passed, "successful independent probes")
        try require(both.deploymentTarget == "26.5" && both.sdkName == "iPhoneOS26.5.sdk", "targets SDK version")
        let failedSwift = try test(Compiler(swiftError: true))
        try require(failedSwift.swiftImport == .failed("Cannot load module") && failedSwift.machOLink == .passed,
                    "Swift failure does not stop link probe")
        let failedLink = try test(Compiler(linkOutput: .wrongArchitecture))
        try require(failedLink.swiftImport == .passed &&
                    failedLink.machOLink == .failed("The output is not the expected arm64 Mach-O file."),
                    "wrong target fails the linker check")
        let missing = try test(Compiler(linkOutput: .missing))
        try require(missing.machOLink == .failed("The compiler did not create an output file."),
                    "plain exit zero is not enough")
        let unavailable = try test(Compiler(supportsMachOLLD: false))
        try require(unavailable.swiftImport == .passed &&
                    unavailable.machOLink == .unavailable("The installed compiler engine has no Mach-O linker."),
                    "missing linker is not mislabeled as a framework failure")
        for name in ["Hidden", "SwiftUI\nimport Darwin"] {
            do {
                _ = try MobileSDKFrameworkProbe.run(framework: name, toolchain: tc,
                                                    engine: Compiler(), workspaceParent: scratch)
                try require(false, "invalid framework accepted")
            } catch let error as MobileProjectBuildError {
                try require(String(describing: error).contains("public framework"), "unexpected validation error: \(error)")
            }
        }
        do {
            _ = try MobileSDKFrameworkProbe.run(framework: "SwiftUI", toolchain: tc,
                                                engine: Compiler(), workspaceParent: scratch,
                                                isCancelled: { true })
            try require(false, "cancelled work ran")
        } catch is CancellationError {}
        let remaining = try fm.contentsOfDirectory(atPath: scratch.path)
        try require(remaining.isEmpty, "temporary output is always cleaned")
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw MobileProjectBuildError.invalid("Framework probe test: " + message) }
    }

    private struct Compiler: MobileProjectCompiler {
        enum Output { case valid, missing, wrongArchitecture }
        var supportsClangFrontend: Bool { false }
        var supportsMachOLLD = true
        let location = URL(fileURLWithPath: "/unused")
        var swiftError = false
        var linkOutput: Output = .valid

        private func value(_ flag: String, in arguments: [String]) throws -> String {
            guard let idx = arguments.firstIndex(of: flag), arguments.indices.contains(idx + 1) else {
                throw MobileProjectBuildError.invalid("Expected \(flag)")
            }
            return arguments[idx + 1]
        }

        private func header(type: UInt8, architecture: UInt8 = 0x0c) -> Data {
            Data([0xcf, 0xfa, 0xed, 0xfe, architecture, 0, 0, 1, 0, 0, 0, 0, type, 0, 0, 0] +
                 Array(repeating: 0, count: 16))
        }

        func runSwiftFrontend(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult {
            let source = try String(contentsOfFile: value("-primary-file", in: arguments), encoding: .utf8)
            try require(source == "import `SwiftUI`\n", "only imports the selected public module")
            let target = try value("-target", in: arguments)
            try require(target == "arm64-apple-ios26.5", "uses SDK deployment version")
            if swiftError {
                return .init(standardError: Data("Cannot load module".utf8), exitCode: 1)
            }
            try header(type: 1).write(to: URL(fileURLWithPath: value("-o", in: arguments)))
            return .init()
        }

        func runClangFrontend(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult {
            throw MobileProjectBuildError.invalid("This probe must not need Clang")
        }

        func runMachOLLD(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult {
            let framework = try value("-needed_framework", in: arguments)
            try require(arguments.contains("-dylib") && framework == "SwiftUI", "links the selected SDK stub independently")
            if linkOutput != .missing {
                try header(type: 6, architecture: linkOutput == .valid ? 0x0c : 0x07)
                    .write(to: URL(fileURLWithPath: value("-o", in: arguments)))
            }
            return .init()
        }
    }
}
