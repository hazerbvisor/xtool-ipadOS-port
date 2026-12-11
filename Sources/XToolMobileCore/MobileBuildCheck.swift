import Foundation

/// Static project routing. No scripts, configuration evaluators or network
/// requests ever run as part of discovery.
public enum MobileBuildCheck {
    public enum Route: String, Sendable, Hashable {
        case local = "On iPad"
        case host = "Host build"
        case setup = "Needs setup"
        case script = "Script project"
        case unsupported = "Not supported yet"
    }

    enum SetupRequirement: Sendable, Hashable {
        case projectConfiguration
        case hostPreparation
    }

    public struct Entry: Identifiable, Hashable, Sendable {
        public let root: URL
        public let relativePath: String
        public let route: Route
        public let detail: String
        public let hostConfigs: [String]
        let setupRequirement: SetupRequirement
        public var id: URL { root }
        public var summary: String { "\(route.rawValue): \(detail)" }
        public var permitsLocalBuild: Bool { route == .local }
    }

    private static let ignoredDirectories: Set<String> = [
        "node_modules", "vendor", "pods", "carthage", "target", "build", "dist",
        "deriveddata", "tests", "test", "fixtures", "examples", "docs",
        "xcassets", "checkouts", "packages-cache"
    ]

    private static let bundleExtensions: Set<String> = [
        "app", "appex", "bundle", "framework", "xcframework", "xcarchive",
        "xcodeproj", "xcworkspace", "xcassets", "lproj", "playground", "playgroundbook", "swiftpm",
    ]

    private static let maximumFolderDepth = 4
    private static let markerNames: Set<String> = [
        MobileAppManifest.filename, "Package.swift", "Cargo.toml", "pubspec.yaml", "build.gradle",
        "build.gradle.kts", "go.mod", "build.zig", "package.json", "pyproject.toml", "requirements.txt",
        "main.lua", "CMakeLists.txt", "Makefile", "meson.build", "pom.xml", "deno.json",
        "mix.exs", "Gemfile", "composer.json", "dune-project", "stack.yaml", "fpm.toml",
    ]
    private static let markerExtensions: Set<String> = ["xcodeproj", "xcworkspace", "csproj", "fsproj", "sln", "slnx"]

    private static func isWorkspaceDirectory(_ name: String) -> Bool {
        !name.hasPrefix(".") && !ignoredDirectories.contains(name.lowercased()) &&
            !bundleExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    private static func isBuildMarker(_ name: String) -> Bool {
        markerNames.contains(name) || markerExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// Filename-only hint for a GitHub tree; does not imply the target builds.
    public static func isBuildMarkerPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard let filename = parts.last else { return false }
        var parents = parts.dropLast()
        if let bundle = parents.last,
           (filename == "project.pbxproj" && (bundle as NSString).pathExtension.lowercased() == "xcodeproj") ||
           (filename == "contents.xcworkspacedata" && (bundle as NSString).pathExtension.lowercased() == "xcworkspace") {
            parents = parents.dropLast()
        } else if !isBuildMarker(filename) {
            return false
        }
        return parents.count <= maximumFolderDepth && parents.allSatisfy(isWorkspaceDirectory)
    }

    public static func summary(in root: URL) -> String {
        inspect(in: root).summary
    }

    public static func inspect(in root: URL) -> Entry {
        assess(root, relativePath: ".")
    }

    /// Breadth-first discovery stays inside the selected folder and bounds
    /// work on large snapshots. Package bundles and dependency trees aren't
    /// walked, so test/dependency fixtures cannot become accidental app targets.
    public static func discover(in workspace: URL) -> [Entry] {
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        var queue: [(URL, String, Int)] = [(root, ".", 0)]
        var results: [Entry] = []
        var index = 0
        while index < queue.count && index < 256 && results.count < 32 {
            let (dir, path, level) = queue[index]
            index += 1
            if level == 0 || hasBuildMarker(in: dir) {
                let result = assess(dir, relativePath: path)
                if result.route != .unsupported || level == 0 {
                    results.append(result)
                }
            }
            guard level < maximumFolderDepth, queue.count < 256 else { continue }
            let children = directoryChildren(in: dir).sorted { $0.lastPathComponent < $1.lastPathComponent }
            for child in children {
                guard queue.count < 256 else { break }
                let name = child.lastPathComponent
                guard isWorkspaceDirectory(name),
                      let flags = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      flags.isDirectory == true, flags.isSymbolicLink != true,
                      child.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root.path + "/") else { continue }
                queue.append((child, path == "." ? name : path + "/" + name, level + 1))
            }
        }
        return results
    }

    static func hasBuildMarker(in root: URL) -> Bool {
        let names = buildNames(in: root)
        return !names.isEmpty
    }

    private static func buildNames(in root: URL) -> Set<String> {
        Set(directoryChildren(in: root).lazy
            .filter { isBuildMarker($0.lastPathComponent) }
            .filter {
                ((try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false)
            }
            .map(\.lastPathComponent))
    }

    private static func directoryChildren(in root: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []
    }

    private static func assess(_ root: URL, relativePath: String) -> Entry {
        let names = buildNames(in: root)
        let fm = FileManager.default
        var hostConfigs: [String] = []
        if fm.fileExists(atPath: root.appendingPathComponent(".github/workflows").path) {
            hostConfigs.append("GitHub Actions configuration found; jobs are not started by Build Check.")
        }
        if ["codemagic.yaml", "codemagic.yml"].contains(where: { fm.fileExists(atPath: root.appendingPathComponent($0).path) }) {
            hostConfigs.append("Codemagic configuration found; run the desired workflow on your build host.")
        }
        func result(_ route: Route, _ detail: String, setup: SetupRequirement = .projectConfiguration) -> Entry {
            Entry(root: root, relativePath: relativePath, route: route, detail: detail, hostConfigs: hostConfigs,
                  setupRequirement: setup)
        }
        if names.contains(MobileAppManifest.filename) {
            do {
                let url = try MobileProjectPaths.input(MobileAppManifest.filename, root: root)
                guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1_048_576 else {
                    return result(.setup, "The mobile manifest exceeds the 1 MiB preflight limit.")
                }
                let manifest = try JSONDecoder().decode(MobileAppManifest.self, from: Data(contentsOf: url))
                _ = try manifest.allOrderedTargets()
                do {
                    if let swiftPM = try MobileSwiftPMPreparation.validateReceipt(in: root) {
                        return result(.local, "\(manifest.name) · frozen SwiftPM graph · \(swiftPM.pinCount) pinned dependencies.")
                    }
                } catch {
                    return result(.setup, "Re-export the frozen SwiftPM graph: \(error)", setup: .hostPreparation)
                }
                return result(.local, "\(manifest.name) · iOS \(manifest.deploymentTarget) · unsigned IPA. Build inputs and SDK are validated at build time.")
            } catch {
                return result(.setup, "Fix xtool-mobile.json: \(error)")
            }
        }
        if names.contains(where: { $0.lowercased().hasSuffix(".xcodeproj") }) {
            do {
                let manifest = try MobileXcodeProject.manifest(in: root)
                return result(.local, "\(manifest.name) · iOS \(manifest.deploymentTarget) · unsigned IPA.")
            } catch let issue as MobileXcodeProject.CompatibilityIssue {
                switch issue {
                case .needsHost(let detail): return result(.host, detail)
                case .needsPreparation(let detail): return result(.setup, detail, setup: .hostPreparation)
                }
            } catch {
                return result(.setup, "Use a Mac build or prepare this project: \(error)")
            }
        }
        if names.contains(where: { $0.lowercased().hasSuffix(".xcworkspace") }) {
            return result(.host, "Xcode workspace detected. Open a supported standalone project or use a Mac build host.")
        }
        if names.contains("Package.swift") {
            let assessment = MobileSwiftPMPreparation.inspect(in: root)
            return result(assessment.declaresPluginsOrMacros ? .host : .setup, assessment.detail, setup: .hostPreparation)
        }
        if names.contains("Cargo.toml") { return result(.host, "Cargo project detected. Verify an iOS target and toolchain before expecting an IPA.") }
        if names.contains("pubspec.yaml") { return result(.host, "Dart/Flutter project detected. Use its normal toolchain and verify an iOS target.") }
        if !names.isDisjoint(with: ["build.gradle", "build.gradle.kts", "pom.xml"]) { return result(.host, "Gradle or Maven project detected. The project may not have an iOS target.") }
        if names.contains("go.mod") { return result(.host, "Go module detected. Use Go tools on a host; native iOS output is not inferred.") }
        if names.contains("build.zig") { return result(.host, "Zig project detected. Use its host compiler or link a supported prebuilt iOS library.") }
        if names.contains(where: { ["csproj", "fsproj", "sln", "slnx"].contains(URL(fileURLWithPath: $0).pathExtension.lowercased()) }) {
            return result(.host, ".NET project detected. Verify the workload and target on the host.")
        }
        if !names.isDisjoint(with: ["CMakeLists.txt", "Makefile", "meson.build", "dune-project", "stack.yaml", "fpm.toml"]) {
            return result(.host, "Native build files detected. XTool does not execute these tools during import.")
        }
        if !names.isDisjoint(with: ["package.json", "deno.json", "pyproject.toml", "requirements.txt", "main.lua", "mix.exs", "Gemfile", "composer.json"]) {
            return result(.script, "Script or web project detected. Edit its files here; no native iOS package is inferred.")
        }
        return result(.unsupported, "No recognized build entry point in this folder.")
    }
}
