import Foundation

enum MobileXcodeProject {
    private typealias Record = [String: Any]
    private static let rawResources: Set<String> = ["txt", "md", "json", "plist", "xml", "csv", "png", "jpg", "jpeg", "pdf", "svg", "ttf", "otf", "wav", "mp3", "m4a"]
    private static let appleFrameworks = ["Foundation", "UIKit", "SwiftUI"]
    static let preparedCatalog = "XToolPrepared/Assets.car"
    private static let preparedAssetInfo = "XToolPrepared/AssetInfo.plist"
    static let preparedAssetSymbols = "XToolPrepared/GeneratedAssetSymbols.swift"

    enum CompatibilityIssue: Error, CustomStringConvertible {
        case needsHost(String)
        case needsPreparation(String)
        var description: String {
            switch self {
            case .needsHost(let message), .needsPreparation(let message): return message
            }
        }
    }

    static func candidates(in root: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.pathExtension.lowercased() == "xcodeproj" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func manifest(in root: URL) throws -> MobileAppManifest {
        let projects = candidates(in: root)
        guard projects.count == 1, let project = projects.first else {
            throw invalid(projects.isEmpty ? "No .xcodeproj at the selected folder root." : "More than one .xcodeproj in this folder; add an explicit xtool-mobile.json to choose a project.")
        }
        let pbx = try MobileProjectPaths.input(project.lastPathComponent + "/project.pbxproj", root: root)
        let limit = 4 * 1024 * 1024
        guard let size = try pbx.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit else {
            throw invalid("project.pbxproj exceeds the 4 MiB import limit.")
        }
        let (top, objects): (Record, [String: Record])
        do {
            guard let parsed = try PropertyListSerialization.propertyList(from: Data(contentsOf: pbx), format: nil) as? Record,
                  let graph = parsed["objects"] as? [String: Record] else { throw invalid("Missing object table.") }
            (top, objects) = (parsed, graph)
        } catch {
            throw invalid("Could not read \(project.lastPathComponent)/project.pbxproj: \(error)")
        }
        func at(_ id: String) throws -> Record {
            guard let row = objects[id] else { throw invalid("Missing Xcode record \(id).") }
            return row
        }
        guard let rootID = top["rootObject"] as? String else { throw invalid("No Xcode project root.") }
        let pbxRoot = try at(rootID)
        guard pbxRoot["isa"] as? String == "PBXProject",
              (pbxRoot["projectDirPath"] as? String ?? "").isEmpty,
              (pbxRoot["projectRoot"] as? String ?? "").isEmpty else {
            throw invalid("Only projects whose source root is the selected folder are supported.")
        }
        let targets = try (pbxRoot["targets"] as? [String] ?? []).map(at)
        let applicationType = "com.apple.product-type.application"
        let testTypes: Set<String> = ["com.apple.product-type.bundle.unit-test", "com.apple.product-type.bundle.ui-testing"]
        let apps = targets.filter { ($0["productType"] as? String) == applicationType }
        guard apps.count == 1, let target = apps.first, target["isa"] as? String == "PBXNativeTarget",
              let targetName = target["name"] as? String else {
            throw CompatibilityIssue.needsHost(
                "Use Xcode for multiple app products, or supply an explicit xtool-mobile.json for the app you want."
            )
        }
        let otherProducts = targets.compactMap { row -> String? in
            let type = row["productType"] as? String ?? "(unknown product)"
            if type == applicationType || testTypes.contains(type) { return nil }
            return row["name"] as? String ?? type
        }
        guard otherProducts.isEmpty, (target["dependencies"] as? [String] ?? []).isEmpty else {
            let names = otherProducts.isEmpty ? "target dependencies" : otherProducts.joined(separator: ", ")
            throw CompatibilityIssue.needsHost(
                "This Xcode app uses \(names). Build the multi-product graph on a Mac, or describe its supported targets in xtool-mobile.json."
            )
        }
        let products = try (target["packageProductDependencies"] as? [String] ?? []).map(at)
        if !products.isEmpty {
            let names = products.compactMap { $0["productName"] as? String }.joined(separator: ", ")
            let references = try (pbxRoot["packageReferences"] as? [String] ?? []).map(at)
            let hasLocal = references.contains { $0["isa"] as? String == "XCLocalSwiftPackageReference" }
            let title = hasLocal ? "Local Swift package" : "Swift package"
            throw CompatibilityIssue.needsHost(
                "\(title) products\(names.isEmpty ? "" : ": \(names)"). Prepare the dependency sources on a host into xtool-mobile.json; XTool does not run Package.swift on iPad."
            )
        }
        if !(target["buildRules"] as? [String] ?? []).isEmpty {
            throw CompatibilityIssue.needsHost("Custom Xcode build rules need a Mac. Use prepared outputs and an explicit mobile manifest.")
        }
        try MobileAppManifest.validateName(targetName)
        let s = try settings(project: pbxRoot, target: target, objects: objects)
        guard let bundle = s["PRODUCT_BUNDLE_IDENTIFIER"], !hasVariable(bundle), !bundle.isEmpty else {
            throw invalid("The target needs a literal PRODUCT_BUNDLE_IDENTIFIER.")
        }
        guard let deployment = s["IPHONEOS_DEPLOYMENT_TARGET"], !hasVariable(deployment) else {
            throw invalid("Set an explicit iOS deployment target of 16.0 or newer.")
        }
        let supportedPlatforms = (s["SUPPORTED_PLATFORMS"] ?? "iphoneos")
            .split(whereSeparator: \.isWhitespace)
        guard (s["SDKROOT"] ?? "iphoneos") == "iphoneos",
              supportedPlatforms.contains("iphoneos"), !supportedPlatforms.contains("macosx") else {
            throw invalid("The target must use the iPhoneOS SDK; mixed macOS projects need an explicit manifest.")
        }
        let defaultInfoSettings: Set<String> = [
            "INFOPLIST_KEY_UIApplicationSceneManifest_Generation", "INFOPLIST_KEY_UILaunchScreen_Generation",
            "INFOPLIST_KEY_UIApplicationSupportsIndirectInputEvents", "INFOPLIST_KEY_UISupportedInterfaceOrientations",
            "INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone", "INFOPLIST_KEY_UISupportedInterfaceOrientations_iPad",
            "INFOPLIST_KEY_UIRequiresFullScreen",
        ]
        for (key, value) in s where !value.isEmpty {
            if (key.hasPrefix("INFOPLIST_KEY_") && !defaultInfoSettings.contains(key)) ||
                key.contains("[") || key.hasPrefix("SWIFT_UPCOMING_FEATURE_") ||
                key.hasPrefix("SWIFT_EXPERIMENTAL_FEATURE_") ||
                ["INFOPLIST_FILE", "CODE_SIGN_ENTITLEMENTS", "OTHER_SWIFT_FLAGS", "OTHER_LDFLAGS",
                 "HEADER_SEARCH_PATHS", "FRAMEWORK_SEARCH_PATHS", "LIBRARY_SEARCH_PATHS",
                 "SWIFT_OBJC_BRIDGING_HEADER", "SWIFT_DEFAULT_ACTOR_ISOLATION",
                 "EXCLUDED_SOURCE_FILE_NAMES", "INCLUDED_SOURCE_FILE_NAMES"].contains(key) {
                throw invalid("Unsupported Xcode build setting: \(key). Use an explicit xtool-mobile.json.")
            }
        }

        if s["GENERATE_INFOPLIST_FILE"] == "NO" {
            throw invalid("A project with generated Info.plist disabled needs an explicit manifest.")
        }

        var parents: [String: String] = [:]
        let groupTypes: Set<String> = ["PBXGroup", "PBXFileSystemSynchronizedRootGroup"]
        for (parent, row) in objects where groupTypes.contains(row["isa"] as? String ?? "") {
            for child in (row["children"] as? [String] ?? []) {
                if let old = parents.updateValue(parent, forKey: child), old != parent {
                    throw invalid("A file or group belongs to multiple Xcode groups.")
                }
            }
        }
        func projectPath(_ id: String) throws -> String {
            var parts: [String] = []
            var seen = Set<String>()
            var next: String? = id
            while let current = next {
                guard seen.insert(current).inserted, seen.count <= 96 else { throw invalid("Cyclic or deeply nested Xcode groups.") }
                let node = try at(current)
                let tree = node["sourceTree"] as? String ?? "<group>"
                guard tree == "<group>" || tree == "SOURCE_ROOT" else { throw invalid("Unsupported Xcode file reference root \(tree).") }
                let path = node["path"] as? String ?? ""
                guard !path.hasPrefix("/"), !path.contains("\\"), !hasVariable(path),
                      !path.split(separator: "/").contains("..") else { throw invalid("Xcode file reference leaves the project: \(path).") }
                if !path.isEmpty && path != "." { parts.append(path) }
                next = tree == "<group>" ? parents[current] : nil
            }
            let path = parts.reversed().joined(separator: "/")
            _ = try MobileProjectPaths.input(path, root: root)
            return path
        }
        var sources = Set<String>()
        var resources: [String: String] = [:]
        var frameworks = Set(appleFrameworks)
        var usesPreparedCatalog = false
        func addCatalog(_ path: String) throws {
            if usesPreparedCatalog { return }
            guard let url = try? MobileProjectPaths.input(preparedCatalog, root: root),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, (values.fileSize ?? 0) > 0 else {
                throw CompatibilityIssue.needsPreparation(
                    "Compile \(path) with Xcode, then place the app’s combined Assets.car at \(preparedCatalog) and check again."
                )
            }
            guard resources["assets.car"] == nil || resources["assets.car"] == preparedCatalog else {
                throw invalid("The project has conflicting Assets.car resources.")
            }
            usesPreparedCatalog = true
            resources["assets.car"] = preparedCatalog
        }
        func addFile(_ path: String, isSource: Bool) throws {
            let url = try MobileProjectPaths.input(path, root: root)
            let ext = url.pathExtension.lowercased()
            if !isSource, ext == "xcassets" { try addCatalog(path); return }
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw invalid("Xcode folder or compiled resource \(path) needs host preparation.")
            }
            if isSource {
                guard ext == "swift" else { throw invalid("Xcode source \(path) is not Swift. Use an explicit manifest for mixed-language targets.") }
                sources.insert(path)
            } else {
                guard rawResources.contains(ext) else { throw invalid("Resource \(path) needs host preparation.") }
                let key = url.lastPathComponent.lowercased()
                guard resources[key] == nil || resources[key] == path else {
                    throw invalid("Two Xcode resources would have the same bundle name: \(url.lastPathComponent).")
                }
                resources[key] = path
            }
        }
        for phaseID in (target["buildPhases"] as? [String] ?? []) {
            let phase = try at(phaseID)
            let type = phase["isa"] as? String ?? "(unknown)"
            guard ["PBXSourcesBuildPhase", "PBXResourcesBuildPhase", "PBXFrameworksBuildPhase"].contains(type) else {
                throw CompatibilityIssue.needsHost("Unsupported \(type). Use an Xcode host; XTool never runs those phases on iPad.")
            }
            for member in (phase["files"] as? [String] ?? []) {
                let file = try at(member)
                guard try appliesToIPhoneOS(file) else { continue }
                guard (file["settings"] as? Record ?? [:]).isEmpty,
                      let fileID = file["fileRef"] as? String else {
                    throw invalid("Unsupported per-file Xcode settings or dependency reference.")
                }
                let ref = try at(fileID)
                guard ref["isa"] as? String == "PBXFileReference" else {
                    throw invalid("Unsupported Xcode resource or reference type \(ref["isa"] as? String ?? "unknown").")
                }
                if type == "PBXFrameworksBuildPhase" {
                    let path = ref["path"] as? String ?? ""
                    let prefix = "System/Library/Frameworks/"
                    let name = String(path.dropFirst(prefix.count).dropLast(".framework".count))
                    guard ref["sourceTree"] as? String == "SDKROOT", path.hasPrefix(prefix), path.hasSuffix(".framework") else {
                        throw invalid("Non-SDK framework or library \(path) needs an explicit manifest.")
                    }
                    try MobileAppManifest.validateName(name)
                    frameworks.insert(name)
                } else {
                    try addFile(try projectPath(fileID), isSource: type == "PBXSourcesBuildPhase")
                }
            }
        }
        let excludedDirectoryTypes: Set<String> = ["xcassets", "lproj", "xcframework", "framework", "bundle", "xcodeproj", "xcworkspace"]
        for folderID in (target["fileSystemSynchronizedGroups"] as? [String] ?? []) {
            let dir = try at(folderID)
            guard dir["isa"] as? String == "PBXFileSystemSynchronizedRootGroup",
                  (dir["exceptions"] as? [String] ?? []).isEmpty,
                  (dir["explicitFileTypes"] as? Record ?? [:]).isEmpty,
                  (dir["explicitFolders"] as? [String] ?? []).isEmpty else {
                throw invalid("Synchronized folders with exceptions or explicit file types need an explicit manifest.")
            }
            let folder = try MobileProjectPaths.input(try projectPath(folderID), root: root)
            let fm = FileManager.default
            guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                             options: [.skipsHiddenFiles]) else { throw invalid("Cannot enumerate \(folder.lastPathComponent).") }
            let base = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
            var count = 0
            while let file = walker.nextObject() as? URL {
                count += 1
                guard count <= 4096 else { throw invalid("Synchronized Xcode folder has too many files.") }
                let info = try file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard info.isSymbolicLink != true, file.path.hasPrefix(base) else { throw invalid("Synchronized folders must stay inside the project and cannot contain symlinks.") }
                if info.isDirectory == true {
                    if file.pathExtension.lowercased() == "xcassets" {
                        try addCatalog(String(file.path.dropFirst(base.count)))
                        walker.skipDescendants()
                        continue
                    }
                    guard !excludedDirectoryTypes.contains(file.pathExtension.lowercased()) else {
                        throw invalid("\(file.lastPathComponent) needs Xcode resource preparation on a host.")
                    }
                    continue
                }
                try addFile(String(file.path.dropFirst(base.count)), isSource: file.pathExtension.lowercased() == "swift")
            }
        }
        guard !sources.isEmpty else { throw invalid("The Xcode application has no Swift sources.") }
        if usesPreparedCatalog {
            // Xcode 15+ generates typed color/image symbols by default. Swift
            // code such as Image(.brandMark) cannot build from Assets.car alone.
            let setting = s["ASSETCATALOG_COMPILER_GENERATE_ASSET_SYMBOLS"]?.uppercased() ?? "YES"
            switch setting {
            case "NO", "FALSE", "0":
                break
            case "YES", "TRUE", "1":
                guard let source = try? MobileProjectPaths.input(preparedAssetSymbols, root: root),
                      let info = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      info.isRegularFile == true, let size = info.fileSize, (1...4_194_304).contains(size) else {
                    throw CompatibilityIssue.needsPreparation(
                        "Build the same iOS target on a Mac and copy Xcode’s GeneratedAssetSymbols.swift to \(preparedAssetSymbols), or build the app on that Mac. Projects that don’t use typed asset symbols can set Generate Asset Symbols to NO."
                    )
                }
                sources.insert(preparedAssetSymbols)
            default:
                throw CompatibilityIssue.needsHost("The Xcode asset symbol setting must be a literal YES or NO; build this configuration on a Mac.")
            }
        }
        var swiftFlags: [String] = []
        if let raw = s["SWIFT_VERSION"], !raw.isEmpty {
            let modes = ["4": "4", "4.0": "4", "4.2": "4.2", "5": "5", "5.0": "5", "6": "6", "6.0": "6"]
            guard let mode = modes[raw] else { throw invalid("Unsupported SWIFT_VERSION \(raw).") }
            swiftFlags = ["-swift-version", mode]
        }
        for flag in (s["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] ?? "").split(whereSeparator: \.isWhitespace) {
            try MobileAppManifest.validateName(String(flag))
            swiftFlags += ["-D", String(flag)]
        }
        let manifest = MobileAppManifest(name: targetName, bundleIdentifier: bundle,
            deploymentTarget: deployment.contains(".") ? deployment : deployment + ".0",
            executableTarget: targetName,
            targets: [.init(name: targetName, sources: sources.sorted(), swiftFlags: swiftFlags.isEmpty ? nil : swiftFlags)],
            resources: resources.keys.sorted().compactMap { key in
                resources[key].map { .init(path: $0, destination: URL(fileURLWithPath: $0).lastPathComponent) }
            },
            frameworks: frameworks.sorted(),
            infoPlist: usesPreparedCatalog && FileManager.default.fileExists(atPath:
                root.appendingPathComponent(preparedAssetInfo).path) ? preparedAssetInfo : nil,
            xcodeInfoPlist: try infoPlistSettings(s),
            shortVersion: try literalVersion(s["MARKETING_VERSION"], name: "MARKETING_VERSION"),
            buildVersion: try literalVersion(s["CURRENT_PROJECT_VERSION"], name: "CURRENT_PROJECT_VERSION"))
        _ = try manifest.allOrderedTargets()
        return manifest
    }

    private static func appliesToIPhoneOS(_ file: Record) throws -> Bool {
        var platforms: [String] = []
        if let single = file["platformFilter"] {
            guard let value = single as? String, !value.isEmpty else {
                throw invalid("Invalid Xcode platformFilter.")
            }
            platforms.append(value)
        }
        if let multi = file["platformFilters"] {
            guard let values = multi as? [String] else {
                throw invalid("Invalid Xcode platformFilters.")
            }
            platforms += values
        }
        let known: Set<String> = ["ios", "maccatalyst", "macos", "osx", "watchos", "tvos", "visionos", "xros", "driverkit"]
        guard platforms.allSatisfy(known.contains) else {
            throw invalid("Unsupported Xcode platform filter: \(platforms.joined(separator: ", ")).")
        }
        return platforms.isEmpty || platforms.contains("ios")
    }

    private static func infoPlistSettings(_ settings: [String: String]) throws -> MobileAppManifest.XcodeInfoPlist {
        func orientations(_ key: String) throws -> [MobileAppManifest.XcodeInfoPlist.Orientation]? {
            guard let raw = settings[key], !raw.isEmpty else { return nil }
            return try raw.split(whereSeparator: \.isWhitespace).map { value in
                guard let orientation = MobileAppManifest.XcodeInfoPlist.Orientation(rawValue: String(value)) else {
                    throw invalid("Unsupported Xcode orientation in \(key): \(value).")
                }
                return orientation
            }
        }
        func boolean(_ key: String) throws -> Bool? {
            guard let raw = settings[key], !raw.isEmpty else { return nil }
            switch raw.uppercased() {
            case "YES", "TRUE", "1": return true
            case "NO", "FALSE", "0": return false
            default: throw invalid("Expected a literal Boolean for \(key).")
            }
        }
        let deviceFamilies: [Int]?
        if let raw = settings["TARGETED_DEVICE_FAMILY"], !raw.isEmpty {
            let parts = raw.split { $0 == "," || $0.isWhitespace }
            let parsed = parts.compactMap { Int($0) }
            guard !parsed.isEmpty, parsed.count == parts.count,
                  parsed.allSatisfy({ $0 == 1 || $0 == 2 }), Set(parsed).count == parsed.count else {
                throw invalid("Only literal iPhone (1) and iPad (2) device families are supported.")
            }
            deviceFamilies = parsed
        } else {
            deviceFamilies = nil
        }
        return .init(
            deviceFamilies: deviceFamilies,
            orientations: try orientations("INFOPLIST_KEY_UISupportedInterfaceOrientations"),
            phoneOrientations: try orientations("INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone"),
            padOrientations: try orientations("INFOPLIST_KEY_UISupportedInterfaceOrientations_iPad"),
            indirectInputEvents: try boolean("INFOPLIST_KEY_UIApplicationSupportsIndirectInputEvents"),
            generateSceneManifest: try boolean("INFOPLIST_KEY_UIApplicationSceneManifest_Generation"),
            generateLaunchScreen: try boolean("INFOPLIST_KEY_UILaunchScreen_Generation"),
            requiresFullScreen: try boolean("INFOPLIST_KEY_UIRequiresFullScreen")
        )
    }

    private static func settings(project: Record, target: Record, objects: [String: Record]) throws -> [String: String] {
        func configs(_ o: Record) throws -> [Record] {
            guard let id = o["buildConfigurationList"] as? String,
                  let list = objects[id], let ids = list["buildConfigurations"] as? [String] else { throw invalid("Missing Xcode build configurations.") }
            return try ids.map {
                guard let cfg = objects[$0] else { throw invalid("Missing configuration record.") }
                return cfg
            }
        }
        let targetConfigs = try configs(target)
        guard let selected = targetConfigs.first(where: { $0["name"] as? String == "Release" }) ?? targetConfigs.first,
              let name = selected["name"] as? String,
              let projectConfig = try configs(project).first(where: { $0["name"] as? String == name }) else {
            throw invalid("No matching project and target build configurations.")
        }
        var result: [String: String] = [:]
        for config in [projectConfig, selected] {
            guard config["baseConfigurationReference"] == nil, config["baseConfigurationReferenceAnchor"] == nil else {
                throw invalid("External .xcconfig files are not supported by the first importer.")
            }
            for (key, value) in (config["buildSettings"] as? Record ?? [:]) {
                if let str = value as? String {
                    result[key] = str.replacingOccurrences(of: "$(inherited)", with: result[key] ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } else if let list = value as? [String] {
                    result[key] = list.joined(separator: " ").replacingOccurrences(of: "$(inherited)", with: result[key] ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } else if let number = value as? NSNumber {
                    result[key] = number.stringValue
                }
            }
        }
        return result
    }
    private static func literalVersion(_ value: String?, name: String) throws -> String? {
        guard let value, !value.isEmpty else { return nil }
        guard value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ UInt($0) != nil }) else {
            throw invalid("Expected a literal numeric \(name).")
        }
        return value
    }
    private static func hasVariable(_ value: String) -> Bool { value.contains("$(") || value.contains("${") }
    private static func invalid(_ message: String) -> MobileProjectBuildError { .invalid(message) }
}
