import Foundation

public struct MobileProjectBuildOutput: Sendable {
    public let ipaURL: URL
    public let logURL: URL
    public let receipt: MobileIPAReceipt
}

public protocol MobileProjectCompiler: Sendable {
    var supportsClangFrontend: Bool { get }
    var supportsMachOLLD: Bool { get }
    var location: URL { get }
    func runSwiftFrontend(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult
    func runClangFrontend(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult
    func runMachOLLD(arguments: [String], diagnosticsURL: URL?) throws -> MobileBuildResult
}

public extension MobileProjectCompiler {
    func runSwiftFrontend(arguments: [String]) throws -> MobileBuildResult {
        try runSwiftFrontend(arguments: arguments, diagnosticsURL: nil)
    }
    func runClangFrontend(arguments: [String]) throws -> MobileBuildResult {
        try runClangFrontend(arguments: arguments, diagnosticsURL: nil)
    }
    func runMachOLLD(arguments: [String]) throws -> MobileBuildResult {
        try runMachOLLD(arguments: arguments, diagnosticsURL: nil)
    }
}

/// Runs one native job at a time, then packages the linked executable without signing.
public enum MobileProjectBuilder {
    public static func build(
        project: MobileProject,
        toolchain: PreparedToolchain,
        engine: any MobileProjectCompiler,
        outputDirectory: URL,
        cacheMode: MobileBuildCacheMode = .reuse,
        event: @escaping @Sendable (MobileBuildEvent) -> Void = { _ in },
        log: @escaping @Sendable (String) -> Void = { _ in },
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) throws -> MobileProjectBuildOutput {
        let fm = FileManager.default
        if isCancelled() { throw CancellationError() }
        let swiftPM = try MobileSwiftPMPreparation.validateReceipt(in: project.root)
        let manifest = try MobileAppManifest.load(from: project.root)
        if isCancelled() { throw CancellationError() }
        let targets = try manifest.orderedTargets()
        let appExtensions = manifest.extensions ?? []
        let totalProgress = targets.count + appExtensions.count + 2
        let toolchain = try MobileProjectSDKSelection.applying(to: toolchain, in: project.root)
        let sdk = try toolchain.mobileSwiftSDKConfiguration()
        guard engine.supportsMachOLLD else {
            throw MobileProjectBuildError.invalid("Mach-O linker is unavailable")
        }

        // Each attempt owns its outputs. A failed job cannot reuse yesterday's object or IPA.
        let work = outputDirectory.appendingPathComponent("\(manifest.name)-\(UUID().uuidString)", isDirectory: true)
        let modules = work.appendingPathComponent("Modules", isDirectory: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let manifestIdentity = String(decoding: try encoder.encode(manifest), as: UTF8.self)
        let engineAttributes = try? fm.attributesOfItem(atPath: engine.location.path)
        let sdkAttributes = try? fm.attributesOfItem(atPath: sdk.sdkURL.path)
        let cacheIdentity = [
            "module-cache-v2-validated-shims",
            project.root.path,
            toolchain.root.path,
            sdk.sdkURL.path,
            PreparedToolchain.expectedBundledRuntimeRevision,
            engine.location.path,
            String(describing: engineAttributes?[.modificationDate]),
            String(describing: engineAttributes?[.size]),
            String(describing: sdkAttributes?[.modificationDate]),
            swiftPM?.pinsSHA256 ?? "",
            manifestIdentity,
        ].joined(separator: "\n")
        let cache = switch cacheMode {
        case .reuse: try MobileModuleCache.directory(in: outputDirectory, identity: cacheIdentity)
        case .fresh: work.appendingPathComponent("ModuleCache", isDirectory: true)
        }

        // Product and target names commonly match. Keep their filesystem namespaces
        // separate so LLD never receives a target directory as -o.
        let targetRoot = work.appendingPathComponent("Targets", isDirectory: true)
        let products = work.appendingPathComponent("Products", isDirectory: true)
        try fm.createDirectory(at: modules, withIntermediateDirectories: true)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        try fm.createDirectory(at: products, withIntermediateDirectories: true)

        let logURL = work.appendingPathComponent("build.log")
        guard fm.createFile(atPath: logURL.path, contents: nil) else {
            throw MobileProjectBuildError.invalid("Could not create build.log")
        }
        let logFile = try FileHandle(forWritingTo: logURL)
        defer { try? logFile.close() }

        let eventURL = work.appendingPathComponent("build-events.jsonl")
        let eventFile = fm.createFile(atPath: eventURL.path, contents: nil)
            ? (try? FileHandle(forWritingTo: eventURL)) : nil
        defer { try? eventFile?.close() }
        let emit: @Sendable (MobileBuildEvent.Kind, String) -> Void = { kind, title in
            let value = MobileBuildEvent(kind: kind, title: title)
            if let eventFile, var data = try? JSONEncoder().encode(value) {
                data.append(10)
                try? eventFile.write(contentsOf: data)
                try? eventFile.synchronize()
            }
            event(value)
        }
        let report: @Sendable (String) -> Void = { line in
            try? logFile.write(contentsOf: Data((line + "\n").utf8))
            try? logFile.synchronize()
            if line.hasPrefix("Downloading binary framework:") || line.hasPrefix("Binary framework cache hit:") {
                emit(.dependency, line)
            }
            log(line)
        }
        if let swiftPM {
            report("SwiftPM frozen graph: \(swiftPM.product), \(swiftPM.pinCount) pinned dependencies")
        }
        var currentStage = "Preparing build"
        func stage(_ name: String) throws {
            currentStage = name
            try MobileBuildLogRecovery.checkpoint(in: work, stage: name)
            emit(.phase(for: name), name)
            report(name)
        }
        func checkCancellation() throws {
            if isCancelled() { throw CancellationError() }
        }
        func checked(_ result: MobileBuildResult, job: String, output: URL) throws {
            if !result.standardOutput.isEmpty {
                report(String(decoding: result.standardOutput, as: UTF8.self))
            }
            if !result.standardError.isEmpty {
                report(String(decoding: result.standardError, as: UTF8.self))
            }
            guard result.succeeded else {
                throw MobileProjectBuildError.failed(job, result.exitCode)
            }
            let size = (try? fm.attributesOfItem(atPath: output.path)[.size] as? NSNumber)?.intValue ?? 0
            guard size > 0 else {
                throw MobileProjectBuildError.invalid("\(job) produced no output: \(output.lastPathComponent)")
            }
        }
        func expand(_ value: String) -> String {
            value.replacingOccurrences(of: "${PROJECT}", with: project.root.path)
                .replacingOccurrences(of: "${BUILD}", with: work.path)
                .replacingOccurrences(of: "${SDK}", with: sdk.sdkURL.path)
                .replacingOccurrences(of: "${SWIFT_RESOURCES}", with: sdk.swiftResourceDirectory.path)
        }
        func input(_ path: String) throws -> URL {
            try MobileProjectPaths.input(path, root: project.root)
        }

        report("Building \(manifest.name) for arm64 iOS \(manifest.deploymentTarget)")
        if !appExtensions.isEmpty {
            report("Embedded app extensions: " + appExtensions.map(\.name).joined(separator: ", "))
        }
        report("Build log: \(logURL.path)")
        if cacheMode == .fresh {
            report("Fresh compiler cache for this build. Existing caches are unchanged.")
            emit(.cache, "Using an isolated compiler cache")
        } else {
            report("Reusable module cache: \(cache.path)")
            emit(.cache, fm.enumerator(atPath: cache.path)?.nextObject() != nil
                 ? "Cached SDK and header modules available" : "Preparing reusable compiler cache")
        }
        report("Build progress: 0/\(totalProgress)")

        do {
            try stage("Preparing build")

            let binaryFrameworks: [ResolvedMobileBinaryFramework]
            if let specifications = manifest.binaryFrameworks, !specifications.isEmpty {
                try stage("Resolving binary frameworks")
                // Use an app-owned build cache, not files supplied by a project snapshot.
                binaryFrameworks = try MobileBinaryFrameworkResolver.resolve(
                    specifications,
                    cacheDirectory: outputDirectory,
                    log: report,
                    isCancelled: isCancelled
                )
            } else {
                binaryFrameworks = []
            }
            try checkCancellation()
            let frameworkSearchArguments = binaryFrameworks.flatMap { ["-F", $0.searchPath.path] }
            let embeddedFrameworks = try binaryFrameworks.flatMap { try $0.embeddedFiles() }

            let nativeArtifacts = try MobileNativeArtifacts.resolve(
                manifest.nativeArtifacts, root: project.root, deploymentTarget: manifest.deploymentTarget
            )

            // Direct LLD invocation bypasses the Clang driver's automatic compiler-rt
            // linkage, including __isPlatformVersionAtLeast. Resolve it before compiling
            // so an incomplete runtime fails early.
            let compilerRuntime = try iOSCompilerRuntime(
                toolchain: toolchain,
                sdk: sdk,
                fileManager: fm
            )
            report("iOS compiler runtime: \(compilerRuntime.path)")

            var pendingSwiftJobs: [(MobileSwiftJobCache.Job, URL, URL)] = []
            var earlierModules: [String] = []
            var trackedSwiftJobs: [MobileSwiftJobCache.Job] = []
            var reusedSwiftJob = false
            let allSources = try targets.map { target in
                try checkCancellation()
                var seen: Set<URL> = []
                return try target.sources
                    .flatMap { try MobileProjectPaths.files($0, root: project.root) }
                    .filter { seen.insert($0).inserted }
            }
            let hasNativeSources = allSources.contains { $0.contains { MobileClangProjectSource($0) != nil } }
            let eligibleCache = cacheMode == .reuse && !hasNativeSources ? MobileSwiftJobCache.prepare(
                project: project, manifest: manifest, targets: targets,
                toolchain: toolchain, sdk: sdk, engine: engine, outputDirectory: outputDirectory
            ) : nil
            var jobCache = eligibleCache
            var objects: [URL] = []
            var moduleMaps: [URL] = []
            for target in targets {
                if let map = target.moduleMap { moduleMaps.append(try input(map)) }
            }
            let targetTriple = "arm64-apple-ios\(manifest.deploymentTarget)"

            for (targetIndex, target) in targets.enumerated() {
                try checkCancellation()
                try stage("Compiling \(target.name)")
                let targetWork = targetRoot.appendingPathComponent(target.name, isDirectory: true)
                try fm.createDirectory(at: targetWork, withIntermediateDirectories: true)

                let sources = allSources[targetIndex]
                let swiftSources = sources.filter { $0.pathExtension == "swift" }
                let nativeSources = sources.compactMap(MobileClangProjectSource.init)
                guard !swiftSources.isEmpty || !nativeSources.isEmpty || target.moduleMap != nil else {
                    throw MobileProjectBuildError.invalid("Target \(target.name) has no compilable sources")
                }

                let headers = try (target.headerSearchPaths ?? []).map(input)
                for (index, nativeSource) in nativeSources.enumerated() {
                    try checkCancellation()
                    guard engine.supportsClangFrontend else {
                        throw MobileProjectBuildError.invalid("Clang frontend is unavailable")
                    }
                    let object = targetWork.appendingPathComponent("native-\(index).o")
                    let source = nativeSource.url
                    var args = nativeSource.frontendArguments(
                        triple: targetTriple, deploymentTarget: manifest.deploymentTarget, sdk: sdk,
                        moduleCache: cache, moduleMaps: moduleMaps
                    )
                    args += frameworkSearchArguments
                    for header in headers { args += ["-I", header.path] }
                    args += (target.cFlags ?? []).map(expand)
                    args += [source.path, "-o", object.path]
                    try stage("Compiling \(target.name): \(source.lastPathComponent)")
                    try checked(
                        engine.runClangFrontend(
                            arguments: args,
                            diagnosticsURL: targetWork.appendingPathComponent("native-\(index).stderr")
                        ),
                        job: target.name,
                        output: object
                    )
                    objects.append(object)
                }

                if !swiftSources.isEmpty {
                    let object = targetWork.appendingPathComponent("\(target.name).o")
                    let module = modules.appendingPathComponent("\(target.name).swiftmodule")
                    var args = ["-c"] + swiftSources.map(\.path)
                    args += [
                        "-target", targetTriple,
                        "-enable-objc-interop",
                        "-enable-cross-import-overlays",
                        "-Xllvm", "-aarch64-use-tbi",
                        "-sdk", sdk.sdkURL.path,
                        "-resource-dir", sdk.swiftResourceDirectory.path,
                        "-module-cache-path", cache.path,
                        "-module-load-mode", "prefer-serialized",
                        "-disable-modules-validate-system-headers",
                        "-Rmodule-interface-rebuild",
                        "-I", sdk.iPhoneOSSwiftResourceDirectory.path,
                        "-I", modules.path,
                        "-Onone",
                        "-no-color-diagnostics",
                    ]
                    if let prebuilt = sdk.xtoolPrebuiltModuleCacheDirectory {
                        args += ["-prebuilt-module-cache-path", prebuilt.path]
                    }
                    if let version = sdk.targetSDKVersion { args += ["-target-sdk-version", version] }
                    if let name = sdk.targetSDKName { args += ["-target-sdk-name", name] }
                    args += frameworkSearchArguments
                    for path in sdk.includeSearchPaths { args += ["-I", path.path] }
                    for path in manifest.moduleSearchPaths ?? [] { args += ["-I", try input(path).path] }
                    for header in headers { args += ["-Xcc", "-I", "-Xcc", header.path] }
                    for map in moduleMaps { args += ["-Xcc", "-fmodule-map-file=\(map.path)"] }
                    args += [
                        "-Xcc", "-isysroot",
                        "-Xcc", sdk.sdkURL.path,
                        "-Xcc", "-fmodules-cache-path=\(cache.path)",
                    ]

                    // Let ClangImporter place libc++ ahead of its builtin wrapper headers.
                    let hasMainFile = swiftSources.contains { $0.lastPathComponent == "main.swift" }
                    let asLibrary = target.parseAsLibrary ?? (target.name != manifest.executableTarget || !hasMainFile)
                    if asLibrary { args += ["-parse-as-library"] }
                    args += (target.swiftFlags ?? []).map(expand)
                    args += [
                        "-module-name", target.name,
                        "-emit-module-path", module.path,
                        "-o", object.path,
                    ]
                    let reusable = jobCache?.job(target: target, sources: swiftSources,
                                                  earlierModules: earlierModules, triple: targetTriple,
                                                  asLibrary: asLibrary)
                    if reusable == nil { jobCache = nil }
                    if let reusable {
                        earlierModules.append(reusable.key)
                        trackedSwiftJobs.append(reusable)
                    }
                    if reusable?.restore(object: object, module: module) == true {
                        reusedSwiftJob = true
                        emit(.cache, "Reused unchanged Swift target \(target.name)")
                        report("Reused unchanged Swift target \(target.name)")
                    } else {
                        let sourceLabel = swiftSources.count == 1
                            ? swiftSources[0].lastPathComponent : "\(swiftSources.count) Swift files"
                        try stage("Compiling \(target.name) · \(sourceLabel)")
                        try checked(
                            engine.runSwiftFrontend(
                                arguments: args,
                                diagnosticsURL: targetWork.appendingPathComponent("swift.stderr")
                            ),
                            job: target.name,
                            output: object
                        )
                        guard fm.fileExists(atPath: module.path) else {
                            throw MobileProjectBuildError.invalid("Missing Swift module: \(target.name)")
                        }
                        if let reusable { pendingSwiftJobs.append((reusable, object, module)) }
                    }
                    objects.append(object)
                }
                report("Build progress: \(targetIndex + 1)/\(totalProgress)")
            }

            try checkCancellation()
            let executable = products.appendingPathComponent(manifest.name)
            guard !fm.fileExists(atPath: executable.path) else {
                throw MobileProjectBuildError.invalid(
                    "Link output path is already occupied: \(executable.path)"
                )
            }

            var link = [
                "-arch", "arm64",
                "-platform_version", "ios", manifest.deploymentTarget,
                sdk.targetSDKVersion ?? manifest.deploymentTarget,
                "-syslibroot", sdk.sdkURL.path,
                "-e", "_main",
                "-no_adhoc_codesign",
                "-rpath", "@executable_path/Frameworks",
                "-rpath", "/usr/lib/swift",
            ]
            link += (manifest.linkerFlags ?? []).map(expand)
            let libraryPaths = [
                sdk.sdkURL.appendingPathComponent("usr/lib"),
                sdk.sdkURL.appendingPathComponent("usr/lib/system"),
                sdk.sdkURL.appendingPathComponent("usr/lib/swift"),
                sdk.iPhoneOSSwiftResourceDirectory,
            ] + sdk.librarySearchPaths
            var seenLibraries: Set<String> = []
            for path in libraryPaths {
                var directory: ObjCBool = false
                if fm.fileExists(atPath: path.path, isDirectory: &directory),
                   directory.boolValue,
                   seenLibraries.insert(path.path).inserted {
                    link += ["-L", path.path]
                }
            }
            link += frameworkSearchArguments
            link += ["-F", sdk.sdkURL.appendingPathComponent("System/Library/Frameworks").path]
            for path in manifest.librarySearchPaths ?? [] { link += ["-L", try input(path).path] }
            link += objects.map(\.path)
            link += nativeArtifacts.map(\.path)
            for path in manifest.linkFiles ?? [] { link.append(try input(path).path) }
            link.append(compilerRuntime.path)
            link += ["-lSystem", "-lobjc", "-lc++"]
            var linkedFrameworks: Set<String> = []
            for framework in (manifest.frameworks ?? []) + binaryFrameworks.map(\.name)
                where linkedFrameworks.insert(framework).inserted {
                link += ["-framework", framework]
            }
            for library in manifest.libraries ?? [] { link += ["-l" + library] }
            // Mach-O object LC_LINKER_OPTION records carry Swift/framework autolinks.
            link += ["-o", executable.path]

            try stage("Linking \(manifest.name)")
            report("Linker arguments:\n" + link.map { "  " + $0 }.joined(separator: "\n"))
            try checked(
                engine.runMachOLLD(
                    arguments: link,
                    diagnosticsURL: work.appendingPathComponent("link.stderr")
                ),
                job: "Link",
                output: executable
            )
            report("Build progress: \(targets.count + 1)/\(totalProgress)")

            let binary = try FileHandle(forReadingFrom: executable)
            let header = try binary.read(upToCount: 16) ?? Data()
            try binary.close()
            guard header.count == 16,
                  Array(header.prefix(8)) == [0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0x00, 0x00, 0x01],
                  Array(header.suffix(4)) == [2, 0, 0, 0] else {
                throw MobileProjectBuildError.invalid(
                    "Linker output is not an arm64 Mach-O executable"
                )
            }
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            try checkCancellation()

            var files = embeddedFrameworks

            // Build each extension as a separate Mach-O executable. Keeping this out
            // of the host link prevents extension-only objects from leaking into the
            // application binary and preserves the pre-extension build path exactly.
            for (extensionIndex, appExtension) in appExtensions.enumerated() {
                try checkCancellation()
                try stage("Building app extension \(appExtension.name)")
                let extensionFiles = try MobileAppExtensionBuilder.build(
                    appExtension: appExtension,
                    manifest: manifest,
                    project: project,
                    sdk: sdk,
                    engine: engine,
                    compilerRuntime: compilerRuntime,
                    work: work,
                    cache: cache,
                    frameworkSearchArguments: frameworkSearchArguments,
                    log: report,
                    stage: stage,
                    isCancelled: isCancelled
                )
                files.append(contentsOf: extensionFiles)
                report(
                    "Embedded \(appExtension.name).appex under PlugIns/"
                )
                report(
                    "Build progress: \(targets.count + 2 + extensionIndex)/\(totalProgress)"
                )
            }

            for resource in manifest.resources ?? [] {
                let origin = try input(resource.path)
                let directory = (try origin.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true
                let canonicalOrigin = origin.resolvingSymlinksInPath().standardizedFileURL

                for file in try MobileProjectPaths.files(resource.path, root: project.root) {
                    let canonicalFile = file.resolvingSymlinksInPath().standardizedFileURL
                    if ["xcassets", "storyboard", "xib", "metal"].contains(canonicalFile.pathExtension.lowercased())
                        || canonicalFile.path.contains(".xcassets/") {
                        throw MobileProjectBuildError.invalid(
                            "Compile asset catalogs, storyboards, or Metal files on the host before importing: \(canonicalFile.lastPathComponent)"
                        )
                    }

                    let suffix: String
                    if directory {
                        guard canonicalFile.path.hasPrefix(canonicalOrigin.path + "/") else {
                            throw MobileProjectBuildError.invalid(
                                "Resource escaped its declared directory: \(resource.path)"
                            )
                        }
                        suffix = String(
                            canonicalFile.path.dropFirst(canonicalOrigin.path.count + 1)
                        )
                    } else {
                        suffix = ""
                    }

                    let destination = suffix.isEmpty
                        ? resource.destination
                        : resource.destination + "/" + suffix
                    files.append(
                        MobileIPAFile(
                            sourceURL: canonicalFile,
                            relativePath: destination,
                            isExecutable: canonicalFile.pathExtension == "dylib"
                                || fm.isExecutableFile(atPath: canonicalFile.path)
                        )
                    )
                }
            }

            if manifest.reuseCompilerEngine == true {
                files.append(
                    MobileIPAFile(
                        sourceURL: engine.location,
                        relativePath: "Frameworks/libXToolCompilerEngine.dylib",
                        isExecutable: true
                    )
                )
            }
            if manifest.reuseBundledRuntime == true {
                guard let archive = Bundle.main.url(forResource: "MobileRuntime", withExtension: "tar") else {
                    throw MobileProjectBuildError.invalid(
                        "The installed app has no runtime archive to reuse"
                    )
                }
                files.append(
                    MobileIPAFile(sourceURL: archive, relativePath: "MobileRuntime.tar")
                )
            }

            let ipa = work.appendingPathComponent("\(manifest.name)-unsigned.ipa")
            var extraPlist = manifest.xcodeInfoPlist?.values ?? [:]
            if let path = manifest.infoPlist {
                guard let dict = try PropertyListSerialization.propertyList(
                    from: Data(contentsOf: input(path)),
                    format: nil
                ) as? [String: Any] else {
                    throw MobileProjectBuildError.invalid(
                        "Info.plist must contain a dictionary"
                    )
                }
                extraPlist.merge(dict) { _, custom in custom }
            }

            if let settings = manifest.projectSettings {
                try settings.apply(to: &extraPlist, manifest: manifest)
                if let directory = settings.iconDirectory {
                    files += try MobileProjectIcon.files(in: directory, root: project.root)
                }
            }

            try stage("Packaging unsigned IPA")
            try checkCancellation()
            // Do not publish a build that was cancelled during packaging.
            let stagedIPA = work.appendingPathComponent(".\(manifest.name)-pending.ipa")
            defer { try? fm.removeItem(at: stagedIPA) }
            let configuration = MobileIPAConfiguration(
                productName: manifest.name,
                executableName: manifest.name,
                bundleIdentifier: manifest.bundleIdentifier,
                displayName: manifest.name,
                shortVersion: manifest.shortVersion ?? "1.0",
                buildVersion: manifest.buildVersion ?? "1",
                minimumOSVersion: manifest.deploymentTarget,
                generatesLaunchScreen: manifest.xcodeInfoPlist?.generateLaunchScreen ?? true
            )
            try MobileIPAPackager.packageUnsignedIPA(
                executableURL: executable,
                configuration: configuration,
                additionalFiles: files,
                additionalInfoPlist: extraPlist,
                outputURL: stagedIPA,
                isCancelled: isCancelled
            )
            try stage("Validating IPA")
            let receipt = try MobileIPAPackager.validate(
                archiveURL: stagedIPA, configuration: configuration,
                additionalPaths: files.map(\.relativePath), isCancelled: isCancelled
            )
            try checkCancellation()
            let cacheInputsStillMatch = trackedSwiftJobs.allSatisfy { $0.inputsStillMatch() }
            let toolchainStillMatches: Bool
            if reusedSwiftJob || !pendingSwiftJobs.isEmpty, let eligibleCache {
                toolchainStillMatches = eligibleCache.toolchainIdentity ==
                    (try? MobileSwiftJobCache.identity(toolchain: toolchain, sdk: sdk, engine: engine))
            } else { toolchainStillMatches = false }
            if reusedSwiftJob, !cacheInputsStillMatch || !toolchainStillMatches {
                throw MobileProjectBuildError.invalid("Swift inputs changed during the build. Retry to build the updated sources.")
            }
            try checkCancellation()
            try fm.moveItem(at: stagedIPA, to: ipa)
            do {
                try checkCancellation()
                try MobileBuildLogRecovery.checkpoint(in: work, stage: currentStage, status: .succeeded)
            } catch {
                try? fm.removeItem(at: ipa)
                throw error
            }
            // Commit no incremental outputs for failed/cancelled builds or
            // when the managed toolchain changed during this attempt.
            if jobCache != nil, cacheInputsStillMatch, toolchainStillMatches, !isCancelled() {
                for (job, object, module) in pendingSwiftJobs where !isCancelled() {
                    try? job.publish(object: object, module: module)
                }
            }
            report("SUCCESS: \(ipa.lastPathComponent)")
            report("Build progress: \(totalProgress)/\(totalProgress)")
            emit(.success, "Validated unsigned IPA")
            return MobileProjectBuildOutput(ipaURL: ipa, logURL: logURL, receipt: receipt)
        } catch {
            emit(error is CancellationError ? .cancelled : .failure,
                 error is CancellationError ? "Build cancelled" : "Build failed")
            report(error is CancellationError ? "BUILD CANCELLED" : "BUILD FAILED: \(error)")
            try? MobileBuildLogRecovery.checkpoint(
                in: work,
                stage: currentStage,
                status: error is CancellationError ? .cancelled : .failed
            )
            throw error
        }
    }

    /// Only use the device iOS builtins archive from the imported Darwin tree.
    /// Host Linux, macOS and iOS simulator runtimes are not substitutes.
    static func iOSCompilerRuntime(
        toolchain: PreparedToolchain,
        sdk: MobileSwiftSDKConfiguration,
        fileManager: FileManager
    ) throws -> URL {
        var resourceDirectories = [
            sdk.swiftResourceDirectory.appendingPathComponent("clang"),
            toolchain.toolchainDirectory.appendingPathComponent("usr/lib/swift/clang"),
        ]
        // Some SDKBuilder exports retain only the versioned Clang resource
        // directory instead of the usual usr/lib/swift/clang symlink.
        let versionRoots = [
            sdk.swiftResourceDirectory.deletingLastPathComponent().appendingPathComponent("clang"),
            toolchain.toolchainDirectory.appendingPathComponent("usr/lib/clang"),
        ]
        for root in versionRoots {
            let versions = (try? fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            resourceDirectories += versions.sorted {
                $0.lastPathComponent.compare(
                    $1.lastPathComponent,
                    options: .numeric
                ) == .orderedDescending
            }
        }

        var searched: [String] = []
        for directory in resourceDirectories {
            let archive = directory
                .appendingPathComponent("lib/darwin/libclang_rt.ios.a")
                .resolvingSymlinksInPath()
            guard !searched.contains(archive.path) else { continue }
            searched.append(archive.path)
            if let values = try? archive.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true,
               (values.fileSize ?? 0) > 0,
               fileManager.isReadableFile(atPath: archive.path) {
                return archive
            }
        }
        throw MobileProjectBuildError.invalid(
            "Missing iOS compiler runtime libclang_rt.ios.a. Re-prepare/import the Darwin runtime with Clang's device libraries. Searched:\n"
                + searched.joined(separator: "\n")
        )
    }
}
