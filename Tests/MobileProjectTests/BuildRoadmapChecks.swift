import Foundation

enum BuildRoadmapChecks {
    private static func verify(_ condition: @autoclosure () -> Bool, _ description: String) throws {
        guard condition() else { throw MobileProjectBuildError.invalid("Build roadmap test: " + description) }
    }

    static func run(in root: URL) throws {
        let fm = FileManager.default
        let project = try MobileAppStarter.create(in: root)
        let toolchain = PreparedToolchain(root: root.appendingPathComponent(PreparedToolchain.bundledRuntimeDirectoryName))
        let sdk = toolchain.iPhoneOSPlatform.appendingPathComponent("Developer/SDKs/iPhoneOS27.1.sdk")
        let resources = toolchain.toolchainDirectory.appendingPathComponent("usr/lib/swift")
        func write(_ bytes: String, to url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(bytes.utf8).write(to: url, options: .atomic)
        }
        try fm.createDirectory(at: sdk.appendingPathComponent("System/Library/Frameworks"), withIntermediateDirectories: true)
        try fm.createDirectory(at: sdk.appendingPathComponent("usr/lib"), withIntermediateDirectories: true)
        try write(#"{"Version":"27.1"}"#, to: sdk.appendingPathComponent("SDKSettings.json"))
        try write("fixture module", to: resources.appendingPathComponent("iphoneos/xtool-prebuilt-modules/27.1/Swift.swiftmodule/arm64-apple-ios.swiftmodule"))
        try write("fixture runtime", to: resources.appendingPathComponent("clang/lib/darwin/libclang_rt.ios.a"))
        try write(PreparedToolchain.expectedBundledRuntimeRevision, to: toolchain.runtimeRevisionURL)
        let compilerURL = root.appendingPathComponent("Engine.dylib")
        try write("fixture compiler", to: compilerURL)
        let compiler = Engine(location: compilerURL)
        let builds = root.appendingPathComponent("Builds")
        let entry = MobileBuildCheck.inspect(in: project.root)

        let doctor = MobileBuildDoctor.check(entry: entry, toolchain: toolchain, engine: compiler)
        try verify(doctor.permitsBuild && doctor.sdk == "iPhoneOS27.1.sdk", "Doctor distinguishes ready preflight from a built app")
        let missing = MobileBuildDoctor.check(entry: entry, toolchain: nil, engine: nil)
        try verify(missing.status == .needsSetup && missing.findings.contains { $0.action == .importSDK }
                   && missing.findings.contains { $0.action == .installEngine }, "SDK and engine blockers have specific actions")
        var broken = try MobileAppManifest.load(from: project.root)
        broken.targets[0].sources = ["Missing.swift"]
        let missingProject = root.appendingPathComponent("MissingProject")
        try fm.createDirectory(at: missingProject, withIntermediateDirectories: true)
        try JSONEncoder().encode(broken).write(to: missingProject.appendingPathComponent(MobileAppManifest.filename))
        let missingSources = MobileBuildDoctor.check(entry: MobileBuildCheck.inspect(in: missingProject), toolchain: toolchain, engine: compiler)
        try verify(missingSources.status == .needsSetup && missingSources.findings.contains { $0.detail.contains("Missing.swift") },
                   "missing input path diagnosed before compiler jobs")

        // Doctor must use the same selected SDK as the builder, not report
        // the healthy default when this target's specific SDK is missing.
        let pinnedSDK = sdk.deletingLastPathComponent().appendingPathComponent("iPhoneOS27.2.sdk")
        try fm.createDirectory(at: pinnedSDK.appendingPathComponent("System/Library/Frameworks"), withIntermediateDirectories: true)
        try fm.createDirectory(at: pinnedSDK.appendingPathComponent("usr/lib"), withIntermediateDirectories: true)
        try write(#"{"Version":"27.2"}"#, to: pinnedSDK.appendingPathComponent("SDKSettings.json"))
        try write("fixture module", to: resources.appendingPathComponent("iphoneos/xtool-prebuilt-modules/27.2/Swift.swiftmodule/arm64-apple-ios.swiftmodule"))
        try toolchain.activateInstalledSDK(named: "iPhoneOS27.1.sdk")
        try MobileProjectSDKSelection.pin("iPhoneOS27.2.sdk", in: project.root, using: toolchain)
        let pinned = MobileBuildDoctor.check(entry: entry, toolchain: toolchain, engine: compiler)
        try verify(pinned.permitsBuild && pinned.sdk == "iPhoneOS27.2.sdk"
                   && toolchain.preferrediPhoneOSSDKName() == "iPhoneOS27.1.sdk", "Doctor inspects the pin without changing the default")
        try fm.removeItem(at: pinnedSDK)
        let stale = MobileBuildDoctor.check(entry: entry, toolchain: toolchain, engine: compiler)
        let pinIssue = stale.findings.first { $0.action == .importSDK }
        try verify(stale.status == .needsSetup && pinIssue?.detail.contains("Pinned SDK iPhoneOS27.2.sdk") == true,
                   "a missing pin is a blocker, not a silent fallback")
        do {
            _ = try MobileProjectBuilder.build(project: project, toolchain: toolchain, engine: compiler, outputDirectory: builds)
            try verify(false, "builder fell back to the default despite the missing pin")
        } catch MobileBuildBackendError.toolchainInvalid(let detail) {
            try verify(detail.contains("Pinned SDK iPhoneOS27.2.sdk"), "Doctor and builder diagnose the same pin")
        }
        try MobileProjectSDKSelection.pin(nil, in: project.root, using: toolchain)

        let mailbox = MobileBuildProgress()
        let first = try MobileProjectBuilder.build(project: project, toolchain: toolchain, engine: compiler,
                                                   outputDirectory: builds, event: { mailbox.record($0) })
        try verify(compiler.modules == ["Greeting", "HelloApp"], "first build compiles both targets")
        let expectedSize = try first.ipaURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
        try verify(first.receipt.bundleIdentifier == "com.example.helloapp"
                   && first.receipt.entryCount == 2 && first.receipt.size == UInt64(expectedSize ?? 0), "validated artifact reports actual size and bundle")
        try verify(mailbox.events.contains { $0.kind == .verification } && mailbox.events.last?.kind == .success, "live timeline includes validation and result")
        let saved = try MobileBuildLogRecovery.latest(in: builds)
        try verify(saved?.events == mailbox.events, "timeline survives build via saved log")

        let config = MobileIPAConfiguration(productName: "HelloApp", executableName: "HelloApp",
            bundleIdentifier: first.receipt.bundleIdentifier, displayName: "HelloApp", minimumOSVersion: "16.0")
        let incomplete = root.appendingPathComponent("Incomplete.ipa")
        let data = try Data(contentsOf: first.ipaURL)
        try data.dropLast(10).write(to: incomplete)
        do {
            _ = try MobileIPAPackager.validate(archiveURL: incomplete, configuration: config, additionalPaths: [])
            try verify(false, "truncated archive was accepted")
        } catch MobileIPAPackager.PackagerError.invalidArchive { }

        compiler.modules = []
        let second = try MobileProjectBuilder.build(project: project, toolchain: toolchain, engine: compiler, outputDirectory: builds)
        try verify(compiler.modules.isEmpty && second.ipaURL != first.ipaURL && compiler.linkCount == 2,
                   "unchanged build skips frontend jobs but relinks and verifies a new IPA")

        let view = project.root.appendingPathComponent("Sources/App/ContentView.swift")
        try write("import SwiftUI\n// source changed", to: view)
        _ = try MobileProjectBuilder.build(project: project, toolchain: toolchain, engine: compiler, outputDirectory: builds)
        try verify(compiler.modules == ["HelloApp"], "only changed Swift target recompiles when earlier module is unchanged")
        compiler.modules = []
        let greeting = project.root.appendingPathComponent("Sources/Greeting/Greeting.swift")
        try write("public func greeting() -> String { \"New value\" }", to: greeting)
        _ = try MobileProjectBuilder.build(project: project, toolchain: toolchain, engine: compiler, outputDirectory: builds)
        try verify(compiler.modules == ["Greeting", "HelloApp"], "dependency source edit invalidates later module outputs")

        compiler.modules = []
        _ = try MobileProjectBuilder.build(project: project, toolchain: toolchain, engine: compiler, outputDirectory: builds, cacheMode: .fresh)
        try verify(compiler.modules == ["Greeting", "HelloApp"], "fresh build doesn't restore target outputs")
        compiler.modules = []
        try write("new compiler bytes", to: compilerURL)
        _ = try MobileProjectBuilder.build(project: project, toolchain: toolchain, engine: compiler, outputDirectory: builds)
        try verify(compiler.modules == ["Greeting", "HelloApp"], "compiler binary identity invalidates reused outputs")
        compiler.modules = []
        try write(#"{"Version":"27.1","FixtureSDKGeneration":"second"}"#, to: sdk.appendingPathComponent("SDKSettings.json"))
        _ = try MobileProjectBuilder.build(project: project, toolchain: toolchain, engine: compiler, outputDirectory: builds)
        try verify(compiler.modules == ["Greeting", "HelloApp"], "SDK settings changes invalidate reused outputs")

        let diagnostic = MobileSourceDiagnostic.parse("Sources/App/ContentView.swift:2:4: fatal error: missing import").first
        try verify(diagnostic?.severity == "error" && diagnostic?.sourceURL(in: project.root)?.path == view.resolvingSymlinksInPath().path,
                   "fatal compiler diagnostic resolves to the selected project's source line")
        let foreign = MobileSourceDiagnostic.parse("\(compilerURL.path):1:1: error: other file").first
        try verify(foreign?.sourceURL(in: project.root) == nil, "diagnostics cannot open unrelated files")
        print("PASS: read-only Build Doctor, typed stage recovery, validated IPA, and source/SDK/compiler cache invalidation")
    }

    private final class Engine: MobileProjectCompiler, @unchecked Sendable {
        let location: URL
        let supportsClangFrontend = false
        let supportsMachOLLD = true
        var modules: [String] = []
        var linkCount = 0
        init(location: URL) { self.location = location }

        func runSwiftFrontend(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult {
            let module = arguments[arguments.firstIndex(of: "-module-name")! + 1]
            modules.append(module)
            for flag in ["-o", "-emit-module-path"] {
                let url = URL(fileURLWithPath: arguments[arguments.firstIndex(of: flag)! + 1])
                try Data("fixture \(module) \(flag)".utf8).write(to: url)
            }
            return .init()
        }
        func runClangFrontend(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult {
            throw MobileProjectBuildError.invalid("No native jobs expected")
        }
        func runMachOLLD(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult {
            linkCount += 1
            let url = URL(fileURLWithPath: arguments[arguments.firstIndex(of: "-o")! + 1])
            try Data([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1, 0, 0, 0, 0, 2, 0, 0, 0]).write(to: url)
            return .init()
        }
    }
}
