import Foundation

/// Static preflight for one selected project. It never runs a compiler, evaluates
/// Package.swift, fetches a dependency, installs an SDK, or writes into the project.
public enum MobileBuildDoctor {
    public enum Status: String, Hashable, Sendable {
        case ready = "Ready to try"
        case needsSetup = "Needs setup"
        case needsHost = "Needs host"
        case unsupported = "No local build"
    }

    public enum Action: Hashable, Sendable {
        case reviewProject
        case importSDK
        case installEngine
        case prepareOnHost
    }

    public struct Finding: Identifiable, Hashable, Sendable {
        public var id: String { title + "|" + detail }
        public let title: String
        public let detail: String
        public let action: Action?
    }

    public struct Report: Hashable, Sendable {
        public let status: Status
        public let target: String?
        public let sdk: String?
        public let findings: [Finding]
        public var permitsBuild: Bool { status == .ready }
    }

    public static func check(
        entry: MobileBuildCheck.Entry,
        toolchain: PreparedToolchain?,
        engine: (any MobileProjectCompiler)?
    ) -> Report {
        let route = MobileBuildCheck.inspect(in: entry.root)
        if route.route != .local {
            let status: Status
            let action: Action
            switch route.route {
            case .host:
                status = .needsHost; action = .prepareOnHost
            case .setup:
                if route.setupRequirement == .hostPreparation {
                    status = .needsHost; action = .prepareOnHost
                } else {
                    status = .needsSetup; action = .reviewProject
                }
            default:
                status = .unsupported; action = .reviewProject
            }
            return .init(status: status, target: nil, sdk: nil,
                         findings: [.init(title: "Project format", detail: route.detail, action: action)])
        }

        let manifest: MobileAppManifest
        do { manifest = try MobileAppManifest.load(from: route.root) }
        catch {
            return .init(status: .needsSetup, target: nil, sdk: nil, findings: [
                .init(title: "Build configuration", detail: String(describing: error), action: .reviewProject)
            ])
        }

        var blockers: [Finding] = []
        var notes: [Finding] = []
        var requiresHost = false
        var requiresClang = false
        var sdkName: String?
        func block(_ title: String, _ detail: String, action: Action = .reviewProject) {
            guard blockers.count < 12 else { return }
            let finding = Finding(title: title, detail: detail, action: action)
            if !blockers.contains(finding) { blockers.append(finding) }
        }
        func readInput(_ path: String) throws -> URL {
            try MobileProjectPaths.input(path, root: route.root)
        }
        func checkPath(_ path: String, title: String) {
            do { _ = try readInput(path) }
            catch { block(title, String(describing: error)) }
        }
        func checkPlist(_ path: String, isExtension: Bool) {
            do {
                let url = try readInput(path)
                guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size <= 1_048_576,
                      let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any] else {
                    block("Invalid Info.plist", "\(path) must be a plist dictionary no larger than 1 MiB."); return
                }
                if isExtension, !(plist["NSExtension"] is [String: Any]) {
                    block("Extension Info.plist", "\(path) is missing an NSExtension dictionary.")
                }
            } catch { block("Info.plist", "\(path): \(error)") }
        }
        func checkResources(_ resources: [MobileAppManifest.Resource]) {
            for resource in resources {
                do {
                    let url = try readInput(resource.path)
                    let files = try MobileProjectPaths.files(resource.path, root: route.root)
                    let needsCompiler = ([url] + files).contains { file in
                        ["xcassets", "storyboard", "xib", "metal"].contains(file.pathExtension.lowercased()) ||
                            file.path.lowercased().contains(".xcassets/")
                    }
                    if needsCompiler {
                        requiresHost = true
                        block("Resource needs a host", "Compile \(resource.path) on a Mac and include its compiled output.", action: .prepareOnHost)
                    }
                } catch { block("Missing resource", String(describing: error)) }
            }
        }
        func checkNative(_ inputs: [MobileAppManifest.NativeArtifact]?) {
            do { _ = try MobileNativeArtifacts.resolve(inputs, root: route.root, deploymentTarget: manifest.deploymentTarget) }
            catch { block("Prebuilt library", String(describing: error)) }
        }

        do {
            for target in try manifest.allOrderedTargets() {
                var hasSource = target.moduleMap != nil
                for path in target.sources {
                    do {
                        for item in try MobileProjectPaths.files(path, root: route.root) {
                            if item.pathExtension == "swift" { hasSource = true }
                            if MobileClangProjectSource(item) != nil { hasSource = true; requiresClang = true }
                        }
                    } catch { block("Source in \(target.name)", String(describing: error)) }
                }
                if !hasSource { block("No compilable sources", "Add Swift or supported C-family sources to \(target.name).") }
                if let moduleMap = target.moduleMap { checkPath(moduleMap, title: "Module map in \(target.name)") }
                for path in target.headerSearchPaths ?? [] { checkPath(path, title: "Headers in \(target.name)") }
            }
        } catch { block("Target graph", String(describing: error)) }
        for path in (manifest.linkFiles ?? []) + (manifest.librarySearchPaths ?? []) + (manifest.moduleSearchPaths ?? []) {
            checkPath(path, title: "App link or search input")
        }
        checkNative(manifest.nativeArtifacts)
        checkResources(manifest.resources ?? [])
        if let info = manifest.infoPlist { checkPlist(info, isExtension: false) }
        for appExtension in manifest.extensions ?? [] {
            for path in (appExtension.linkFiles ?? []) + (appExtension.librarySearchPaths ?? []) + (appExtension.moduleSearchPaths ?? []) {
                checkPath(path, title: "Link or search input in \(appExtension.name)")
            }
            checkNative(appExtension.nativeArtifacts)
            checkResources(appExtension.resources ?? [])
            checkPlist(appExtension.infoPlist, isExtension: true)
        }

        if engine?.supportsMachOLLD != true {
            block("Compiler engine missing", "Install an XTool Mobile build that includes the embedded Swift compiler and Mach-O linker.", action: .installEngine)
        } else if requiresClang, engine?.supportsClangFrontend != true {
            block("C-family compiler missing", "Install an XTool Mobile build whose embedded engine includes Clang.", action: .installEngine)
        }
        if let toolchain {
            do {
                let selected = try MobileProjectSDKSelection.applying(to: toolchain, in: route.root)
                let config = try selected.mobileSwiftSDKConfiguration(repairShims: false)
                sdkName = config.sdkURL.lastPathComponent
                if let sdk = config.targetSDKVersion, version(sdk, isBefore: manifest.deploymentTarget) {
                    block("SDK too old", "The project targets iOS \(manifest.deploymentTarget), but the selected SDK is \(sdk). Import or select a compatible newer SDK.", action: .importSDK)
                }
                do { _ = try MobileProjectBuilder.iOSCompilerRuntime(toolchain: selected, sdk: config, fileManager: .default) }
                catch { block("Incomplete SDK runtime", String(describing: error), action: .importSDK) }
            } catch { block("SDK not ready", "\(error). Import a prepared Darwin SDK compatible with the installed engine.", action: .importSDK) }
        } else {
            block("No active SDK", "Import a prepared Darwin SDK compatible with the installed engine.", action: .importSDK)
        }
        if manifest.resources?.contains(where: { $0.path == MobileXcodeProject.preparedCatalog }) == true {
            notes.append(.init(title: "Prepared asset catalog", detail: "Uses the compiled Assets.car and any prepared Swift asset symbols. Refresh them on a Mac after changing any asset catalog.", action: nil))
        }
        if manifest.binaryFrameworks?.isEmpty == false {
            notes.append(.init(title: "Binary dependencies", detail: "Build may fetch and verify the project’s pinned XCFramework archives.", action: nil))
        }
        for config in route.hostConfigs {
            notes.append(.init(title: "Host configuration", detail: config, action: nil))
        }
        return .init(status: requiresHost ? .needsHost : (blockers.isEmpty ? .ready : .needsSetup),
                     target: "\(manifest.name) · iOS \(manifest.deploymentTarget)",
                     sdk: sdkName, findings: blockers + notes)
    }

    private static func version(_ candidate: String, isBefore minimum: String) -> Bool {
        let a = candidate.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt($0) }
        let b = minimum.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt($0) }
        guard (1...3).contains(a.count), (1...3).contains(b.count) else { return false }
        for i in 0..<3 {
            let left = i < a.count ? a[i] : 0
            let right = i < b.count ? b[i] : 0
            if left != right { return left < right }
        }
        return false
    }
}
