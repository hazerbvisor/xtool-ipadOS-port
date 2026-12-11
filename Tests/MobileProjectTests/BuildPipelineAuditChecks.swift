import Foundation

enum BuildPipelineAuditChecks {
    private static let checksum = String(repeating: "a", count: 64)

    private static func require(_ condition: @autoclosure () -> Bool, _ description: String) throws {
        guard condition() else { throw MobileProjectBuildError.invalid("Build pipeline test: \(description)") }
    }

    private static func machO(type: UInt32) -> Data {
        [0xfeedfacf as UInt32, 0x0100000c, 0, type, 0, 0, 0, 0].reduce(into: Data()) { result, word in
            var value = word.littleEndian
            withUnsafeBytes(of: &value) { result.append(contentsOf: $0) }
        }
    }

    static func run(in root: URL) throws {
        let fm = FileManager.default
        let project = MobileProject(root: root.appendingPathComponent("Project"))
        let tc = PreparedToolchain(root: root.appendingPathComponent("Toolchain"))
        try fm.createDirectory(at: tc.iPhoneOSPlatform.appendingPathComponent("Developer/SDKs/iPhoneOS26.5.sdk"), withIntermediateDirectories: true)
        try fm.createDirectory(at: tc.toolchainDirectory.appendingPathComponent("usr/lib/swift/iphoneos"), withIntermediateDirectories: true)
        func write(_ data: Data, to url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        try write(Data("runtime".utf8), to: tc.toolchainDirectory.appendingPathComponent("usr/lib/swift/clang/lib/darwin/libclang_rt.ios.a"))
        for (path, text) in [
            ("App.swift", "import DynamicKit\n"),
            ("App.m", "@import Foundation;\n"),
            ("Share.swift", "import DynamicKit\n"),
            ("Share.mm", "@import Foundation;\n"),
            ("Module.modulemap", "module Helper { header \"helper.h\" export * }\n"),
            ("helper.h", "int greeting(void);\n"),
        ] {
            try write(Data(text.utf8), to: project.root.appendingPathComponent(path))
        }
        let info = try PropertyListSerialization.data(fromPropertyList: [
            "NSExtension": ["NSExtensionPointIdentifier": "com.apple.share-services"]
        ], format: .xml, options: 0)
        try write(info, to: project.root.appendingPathComponent("ShareInfo.plist"))

        let manifest = [
            "schemaVersion": 1,
            "name": "Fixture",
            "bundleIdentifier": "com.example.fixture",
            "deploymentTarget": "16.0",
            "executableTarget": "Fixture",
            "targets": [
                ["name": "Fixture", "sources": ["App.swift", "App.m"], "moduleMap": "Module.modulemap"],
                ["name": "Share", "sources": ["Share.swift", "Share.mm"], "moduleMap": "Module.modulemap"],
            ],
            "extensions": [[
                "name": "Share", "bundleIdentifier": "com.example.fixture.share", "executableTarget": "Share",
                "infoPlist": "ShareInfo.plist", "frameworks": ["DynamicKit"],
            ]],
            "binaryFrameworks": ["StaticKit", "DynamicKit"].map { name in
                ["name": name, "url": "https://example.invalid/\(name).zip", "checksum": checksum]
            },
        ] as [String: Any]
        try write(try JSONSerialization.data(withJSONObject: manifest), to: project.root.appendingPathComponent(MobileAppManifest.filename))

        // A checked cache fixture avoids network dependencies; fixtures represent
        // normal framework archives after extraction, both static and dynamic.
        func cachedFramework(in builds: URL, name: String, binary: Data) throws -> URL {
            let artifact = builds.appendingPathComponent("BinaryFrameworks/\(checksum)-\(name)")
            let framework = artifact.appendingPathComponent("ios-arm64/\(name).framework")
            try write(binary, to: framework.appendingPathComponent(name))
            try write(Data("resources".utf8), to: framework.appendingPathComponent("Resources/message.txt"))
            try write(Data("header".utf8), to: framework.appendingPathComponent("Headers/\(name).h"))
            try write(Data("ios-arm64/\(name).framework\n".utf8), to: artifact.appendingPathComponent("resolved-framework.txt"))
            return framework
        }
        func seedCache(in builds: URL) throws -> URL {
            let thin = machO(type: 6)
            // A universal header normally precedes the arm64 iOS slice.
            let fat = [0xcafebabe as UInt32, 1, 0x0100000c, 0, 28, UInt32(thin.count), 2].reduce(into: Data()) { result, word in
                var value = word.bigEndian
                withUnsafeBytes(of: &value) { result.append(contentsOf: $0) }
            }
            _ = try cachedFramework(in: builds, name: "StaticKit", binary: Data("!<arch>\n".utf8))
            return try cachedFramework(in: builds, name: "DynamicKit", binary: fat + thin)
        }
        let builds = root.appendingPathComponent("Success")
        let dynamic = try seedCache(in: builds)
        let compiler = Compiler()
        let result = try MobileProjectBuilder.build(project: project, toolchain: tc, engine: compiler, outputDirectory: builds)
        let ipa = try Data(contentsOf: result.ipaURL)
        func hasEntry(_ relativePath: String) -> Bool {
            ipa.range(of: Data("Payload/Fixture.app/\(relativePath)".utf8)) != nil
        }
        try require(hasEntry("Frameworks/DynamicKit.framework/DynamicKit"), "dynamic framework binary embedded")
        try require(hasEntry("Frameworks/DynamicKit.framework/Resources/message.txt"), "dynamic resources embedded")
        try require(!hasEntry("Frameworks/DynamicKit.framework/Headers"), "build-only headers are not embedded")
        try require(ipa.range(of: Data("Payload/Fixture.app/Frameworks/StaticKit.framework".utf8)) == nil, "static archive remains link-only")
        try require(hasEntry("PlugIns/Share.appex/Share"), "app extension embedded")
        let search = dynamic.deletingLastPathComponent().resolvingSymlinksInPath().path
        try require(compiler.swift.count == 2 && compiler.swift.allSatisfy { $0.contains(search) },
                    "framework search path reaches app and extension Swift compilation")
        try require(compiler.clang.count == 2 && compiler.clang.allSatisfy { arguments in
            arguments.contains(search) && arguments.contains("-fmodules") &&
                arguments.contains("-fimplicit-module-maps") &&
                arguments.contains { $0.hasPrefix("-fmodules-cache-path=") && $0.hasSuffix("/NativeClang") } &&
                arguments.contains { $0.hasPrefix("-fmodule-map-file=") && $0.hasSuffix("/Module.modulemap") }
        }, "Objective-C and Objective-C++ see SDK and project modules")
        try require(compiler.link.count == 2 && compiler.link.allSatisfy { $0.contains(search) && $0.contains("DynamicKit") }
                    && compiler.link[0].contains("StaticKit"), "binary frameworks are linked in appropriate products")
        let success = try MobileBuildLogRecovery.latest(in: builds)
        try require(success?.preview.contains("===== AppExtensions/Share/link.stderr =====") == true,
                    "recovery includes extension linker captures")

        let failedBuilds = root.appendingPathComponent("Failure")
        _ = try seedCache(in: failedBuilds)
        do {
            _ = try MobileProjectBuilder.build(project: project, toolchain: tc, engine: Compiler(failExtension: true),
                                               outputDirectory: failedBuilds)
            try require(false, "failed extension must stop the app export")
        } catch MobileProjectBuildError.failed { }
        let failed = try MobileBuildLogRecovery.latest(in: failedBuilds)
        try require(failed?.preview.contains("===== AppExtensions/Share/Targets/Share/swift.stderr =====") == true,
                    "recovery includes nested extension compiler captures")
        try require(failed?.preview.contains("Share extension compilation error") == true && failed?.wasInterrupted == false,
                    "extension diagnostics and failure state survive into the report")
        let original = try String(contentsOf: failed!.reportURL.deletingLastPathComponent().appendingPathComponent("build.log"), encoding: .utf8)
        try require(original.contains("Share extension compilation error"), "returned extension diagnostics reach the main build log")
        print("PASS: dynamic framework embedding, Objective-C module flags, and persisted extension diagnostics")
    }

    private final class Compiler: MobileProjectCompiler, @unchecked Sendable {
        let supportsClangFrontend = true
        let supportsMachOLLD = true
        let location = URL(fileURLWithPath: "/unused-engine")
        let failExtension: Bool
        var clang: [[String]] = []
        var swift: [[String]] = []
        var link: [[String]] = []

        init(failExtension: Bool = false) { self.failExtension = failExtension }

        func value(_ flag: String, in args: [String]) throws -> String {
            guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else {
                throw MobileProjectBuildError.invalid("Test compiler missing \(flag)")
            }
            return args[i + 1]
        }

        func runSwiftFrontend(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult {
            swift.append(arguments)
            if try failExtension && value("-module-name", in: arguments) == "Share" {
                let error = Data("Share extension compilation error\n".utf8)
                try error.write(to: diagnosticsURL!)
                return .init(standardError: error, exitCode: 1)
            }
            try Data("fixture".utf8).write(to: URL(fileURLWithPath: value("-o", in: arguments)))
            try Data("swiftmodule".utf8).write(to: URL(fileURLWithPath: value("-emit-module-path", in: arguments)))
            return .init()
        }

        func runClangFrontend(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult {
            clang.append(arguments)
            try Data("native fixture".utf8).write(to: URL(fileURLWithPath: value("-o", in: arguments)))
            return .init()
        }

        func runMachOLLD(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult {
            link.append(arguments)
            try Data("Linker capture\n".utf8).write(to: diagnosticsURL!)
            try machO(type: 2).write(to: URL(fileURLWithPath: value("-o", in: arguments)))
            return .init()
        }
    }
}
