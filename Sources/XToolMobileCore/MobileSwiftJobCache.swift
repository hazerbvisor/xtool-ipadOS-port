import Foundation

/// Opt-in via the normal reuse mode, and deliberately limited to ordinary
/// Swift jobs in the app-managed runtime. Arbitrary flags/module maps and
/// externally mutable toolchains cannot supply a safe dependency fingerprint.
struct MobileSwiftJobCache {
    private static let policy = "swift-jobs-v1"
    private static let maxObjectSize: UInt64 = 67_108_864
    private static let maxSources = 256
    private let directory: URL
    let toolchainIdentity: String

    static func prepare(
        project: MobileProject,
        manifest: MobileAppManifest,
        targets: [MobileAppManifest.Target],
        toolchain: PreparedToolchain,
        sdk: MobileSwiftSDKConfiguration,
        engine: any MobileProjectCompiler,
        outputDirectory: URL
    ) -> Self? {
        guard toolchain.isXToolBundledRuntimeRoot,
              toolchain.runtimeRevision() == PreparedToolchain.expectedBundledRuntimeRevision,
              manifest.extensions?.isEmpty != false, manifest.binaryFrameworks?.isEmpty != false,
              manifest.moduleSearchPaths?.isEmpty != false, targets.count <= 64,
              targets.allSatisfy({
                  $0.moduleMap == nil && $0.headerSearchPaths?.isEmpty != false &&
                    $0.cFlags?.isEmpty != false && supported($0.swiftFlags ?? [])
              }),
              let identity = try? identity(toolchain: toolchain, sdk: sdk, engine: engine) else { return nil }
        let scope = digest([policy, project.root.resolvingSymlinksInPath().path, identity])
        return .init(directory: outputDirectory.appendingPathComponent("SwiftJobCaches/\(scope)"),
                     toolchainIdentity: identity)
    }

    func job(
        target: MobileAppManifest.Target,
        sources: [URL],
        earlierModules: [String],
        triple: String,
        asLibrary: Bool
    ) -> Job? {
        guard !sources.isEmpty, sources.count <= Self.maxSources,
              let sourceDigests = try? Job.fingerprint(sources) else { return nil }
        let key = Self.digest([Self.policy, target.name, triple, asLibrary ? "library" : "program"]
            + (target.swiftFlags ?? []) + ["previous-modules"] + earlierModules + ["sources"] + sourceDigests)
        return .init(key: key, parent: directory.appendingPathComponent(target.name),
                     sources: sources, sourceDigests: sourceDigests)
    }

    private static func supported(_ flags: [String]) -> Bool {
        guard flags.count.isMultiple(of: 2) else { return false }
        for i in stride(from: 0, to: flags.count, by: 2) {
            if flags[i] == "-swift-version", ["4", "4.2", "5", "6"].contains(flags[i + 1]) { continue }
            if flags[i] == "-D", (try? MobileAppManifest.validateName(flags[i + 1])) != nil { continue }
            return false
        }
        return true
    }

    static func identity(
        toolchain: PreparedToolchain, sdk: MobileSwiftSDKConfiguration, engine: any MobileProjectCompiler
    ) throws -> String {
        let fm = FileManager.default
        let root = toolchain.root.resolvingSymlinksInPath().standardizedFileURL
        var pieces = [root.path, toolchain.runtimeRevision() ?? "", engine.location.path,
                      try MobileSHA256.fileDigest(engine.location, maxSize: 2_147_483_648)]
        // A managed runtime is versioned and installed by moving whole
        // directories. Track those installed instances and any mutable
        // selection/shim inputs, not just the visible SDK version string.
        let anchors = [root, sdk.sdkURL, sdk.swiftResourceDirectory, sdk.iPhoneOSSwiftResourceDirectory]
            + sdk.includeSearchPaths + (sdk.xtoolPrebuiltModuleCacheDirectory.map { [$0] } ?? [])
        for item in anchors {
            let url = item.resolvingSymlinksInPath().standardizedFileURL
            guard url.path == root.path || url.path.hasPrefix(root.path + "/") else {
                throw MobileProjectBuildError.invalid("Swift cache cannot track an SDK search path outside its managed runtime")
            }
            pieces.append(url.path)
            if fm.fileExists(atPath: url.path) {
                let values = try fm.attributesOfItem(atPath: url.path)
                guard let inode = values[.systemFileNumber] as? NSNumber else {
                    throw MobileProjectBuildError.invalid("Could not identify SDK directory")
                }
                pieces += [inode.stringValue, String(describing: values[.systemNumber]),
                           String(describing: values[.creationDate]), String(describing: values[.modificationDate])]
            } else { pieces.append("missing") }
        }
        var files = [sdk.sdkURL.appendingPathComponent("SDKSettings.json"), toolchain.swiftSDKMetadataURL]
        let shims = sdk.sdkURL.appendingPathComponent("usr/lib/swift/shims")
        if fm.fileExists(atPath: shims.path) {
            let entries = try fm.contentsOfDirectory(at: shims, includingPropertiesForKeys: nil)
            guard entries.count <= 128 else { throw MobileProjectBuildError.invalid("Too many mutable SDK shims to track") }
            files += entries.filter { $0.pathExtension == "h" || $0.lastPathComponent == "module.modulemap" }
        }
        for file in files.sorted(by: { $0.path < $1.path }) {
            if fm.fileExists(atPath: file.path) {
                let url = file.resolvingSymlinksInPath().standardizedFileURL
                guard url.path.hasPrefix(root.path + "/") else { throw MobileProjectBuildError.invalid("SDK file is outside managed runtime") }
                pieces += [file.path, try MobileSHA256.fileDigest(url, maxSize: 4_194_304)]
            }
        }
        return digest(pieces)
    }

    private static func digest(_ fields: [String]) -> String {
        MobileSHA256.hexDigest(Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8))
    }

    struct Job {
        let key: String
        let parent: URL
        let sources: [URL]
        let sourceDigests: [String]
        private var entry: URL { parent.appendingPathComponent(key, isDirectory: true) }

        fileprivate static func fingerprint(_ files: [URL]) throws -> [String] {
            try files.flatMap { [$0.path, try MobileSHA256.fileDigest($0, maxSize: 4_194_304)] }
        }
        private struct Record: Codable {
            let object: String
            let module: String
        }
        private func record(at directory: URL) throws -> Record {
            try JSONDecoder().decode(Record.self, from: Data(contentsOf: directory.appendingPathComponent("ready.json")))
        }
        private func validatedEntry() throws -> (URL, URL) {
            let desired = try record(at: entry)
            let object = entry.appendingPathComponent("object.o"), module = entry.appendingPathComponent("target.swiftmodule")
            guard desired.object == (try MobileSHA256.fileDigest(object, maxSize: MobileSwiftJobCache.maxObjectSize)),
                  desired.module == (try MobileSHA256.fileDigest(module, maxSize: MobileSwiftJobCache.maxObjectSize)),
                  (try object.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0,
                  (try module.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else {
                throw MobileProjectBuildError.invalid("Cached Swift output did not validate")
            }
            return (object, module)
        }

        func restore(object: URL, module: URL) -> Bool {
            let fm = FileManager.default
            do {
                let (cachedObject, cachedModule) = try validatedEntry()
                try fm.copyItem(at: cachedObject, to: object)
                try fm.copyItem(at: cachedModule, to: module)
                return true
            } catch {
                // Only this attempt's private output URLs were touched.
                try? fm.removeItem(at: object)
                try? fm.removeItem(at: module)
                return false
            }
        }

        func inputsStillMatch() -> Bool { (try? Self.fingerprint(sources)) == sourceDigests }

        func publish(object: URL, module: URL) throws {
            guard inputsStillMatch() else { return }
            let fm = FileManager.default
            if (try? validatedEntry()) != nil { return }
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let stage = parent.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stage, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: stage) }
            let copyObject = stage.appendingPathComponent("object.o")
            let copyModule = stage.appendingPathComponent("target.swiftmodule")
            try fm.copyItem(at: object, to: copyObject)
            try fm.copyItem(at: module, to: copyModule)
            let manifest = Record(
                object: try MobileSHA256.fileDigest(copyObject, maxSize: MobileSwiftJobCache.maxObjectSize),
                module: try MobileSHA256.fileDigest(copyModule, maxSize: MobileSwiftJobCache.maxObjectSize)
            )
            try JSONEncoder().encode(manifest).write(to: stage.appendingPathComponent("ready.json"), options: .atomic)
            if fm.fileExists(atPath: entry.path) { try fm.removeItem(at: entry) }
            try fm.moveItem(at: stage, to: entry)

            // Retain only the latest completed copy for this target/scope.
            // A simultaneous cache miss can always fall back to recompiling.
            for older in (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil,
                                                       options: [.skipsHiddenFiles])) ?? []
                where older.lastPathComponent != key && older.lastPathComponent.utf8.count == 64 {
                try? fm.removeItem(at: older)
            }
        }
    }
}
