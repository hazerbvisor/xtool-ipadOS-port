import Foundation

/// Build discovery and checkout planning over Git tree metadata. No source
/// needs to be transferred to show projects, even if the checkout is too big.
public enum MobileGitHubSnapshot {
    public static let maximumFiles = 2_000
    public static let maximumBytes = 200_000_000
    public static let maximumBlob = 20_000_000

    public struct Blob: Sendable, Hashable, Identifiable {
        public let path: String
        public let sha: String
        public let mode: String
        public let size: Int

        public init(path: String, sha: String, mode: String, size: Int) {
            self.path = path
            self.sha = sha
            self.mode = mode
            self.size = size
        }
        public var id: String { path }
        public var isRegular: Bool { mode == "100644" || mode == "100755" }
    }

    public struct Scope: Codable, Sendable, Hashable {
        public var directory: String
        public var manifestOnly: Bool

        public init(directory: String = ".", manifestOnly: Bool = false) {
            self.directory = directory
            self.manifestOnly = manifestOnly
        }

        public func checkoutPath(_ repositoryPath: String) -> String? {
            guard Self.validPath(repositoryPath) else { return nil }
            if directory == "." { return repositoryPath }
            guard Self.validPath(directory), repositoryPath.hasPrefix(directory + "/") else { return nil }
            return String(repositoryPath.dropFirst(directory.count + 1))
        }

        public func repositoryPath(_ checkoutPath: String) -> String? {
            guard Self.validPath(checkoutPath) else { return nil }
            if directory == "." { return checkoutPath }
            guard Self.validPath(directory) else { return nil }
            return directory + "/" + checkoutPath
        }

        private static func validPath(_ path: String) -> Bool { validComponents(path) != nil }

        fileprivate static func validComponents(_ path: String) -> [Substring]? {
            guard !path.isEmpty, !path.contains("\\"), !path.contains("\0") else { return nil }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
            return parts
        }
    }

    public struct Candidate: Identifiable, Sendable, Hashable {
        public let directory: String
        public let kind: Kind
        public let fileCount: Int
        public let importBytes: Int
        public let oversized: Int
        public let hasSpecialFiles: Bool
        public var id: String { directory }
        public var permitsFolder: Bool {
            fileCount > 0 && fileCount <= maximumFiles && importBytes <= maximumBytes && !hasSpecialFiles
        }

        public enum Kind: String, Sendable, Hashable {
            case mobile = "XTool app"
            case xcode = "Xcode project"
            case workspace = "Xcode workspace"
            case swift = "Swift package"
            case rust = "Cargo / Rust"
            case host = "Other build files"
            case repository = "Repository root"

            public var nextStep: String {
                switch self {
                case .mobile: "Check SDK and declared inputs after import."
                case .xcode: "Run Build Check for targets, assets, and build steps after import."
                case .swift: "Needs a build host to prepare its SwiftPM graph."
                case .rust: "Rust source needs a build host. The iPad can link a supported prebuilt iOS library."
                case .workspace: "Needs a build host, or select a supported standalone iOS project."
                case .host: "Open for editing; verify an iOS target with its build tools."
                case .repository: "Browse source; no supported build is inferred."
                }
            }
            fileprivate var rank: Int {
                switch self {
                case .mobile: 0; case .xcode: 1; case .workspace: 2; case .swift: 3; case .rust: 4; case .host: 5; case .repository: 6
                }
            }
        }
    }

    private struct CandidateStats {
        var fileCount = 0
        var bytes = 0
        var oversized = 0
        var hasSpecialFiles = false

        mutating func include(_ item: Blob) {
            fileCount += 1
            if !item.isRegular || item.size < 0 { hasSpecialFiles = true }
            else if item.size > maximumBlob { oversized += 1 }
            else { bytes = min(maximumBytes + 1, bytes + item.size) }
        }
    }

    public static func candidates(in tree: [Blob]) -> [Candidate] {
        var kinds: [String: Candidate.Kind] = [".": .repository]
        for blob in tree where blob.isRegular && MobileBuildCheck.isBuildMarkerPath(blob.path) {
            guard var parts = Scope.validComponents(blob.path) else { continue }
            let marker = String(parts.removeLast())
            let kind: Candidate.Kind
            switch marker {
            case MobileAppManifest.filename: kind = .mobile
            case "project.pbxproj": kind = .xcode; if !parts.isEmpty { parts.removeLast() }
            case "contents.xcworkspacedata": kind = .workspace; if !parts.isEmpty { parts.removeLast() }
            case "Package.swift": kind = .swift
            case "Cargo.toml": kind = .rust
            default: kind = .host
            }
            let path = parts.isEmpty ? "." : parts.joined(separator: "/")
            if kind.rank < (kinds[path]?.rank ?? Int.max) { kinds[path] = kind }
        }

        // Aggregate each blob into its recognized ancestor folders once, so the
        // full discoverable list is searchable without rescanning per candidate.
        let depth = kinds.keys.lazy.filter { $0 != "." }.map { $0.split(separator: "/").count }.max() ?? 0
        var summaries: [String: CandidateStats] = [:]
        for item in tree {
            guard let parts = Scope.validComponents(item.path) else { continue }
            summaries[".", default: CandidateStats()].include(item)
            var ancestor = ""
            for part in parts.dropLast().prefix(depth) {
                ancestor += (ancestor.isEmpty ? "" : "/") + part
                if kinds[ancestor] != nil { summaries[ancestor, default: CandidateStats()].include(item) }
            }
        }
        return kinds.sorted { lhs, rhs in
            lhs.value.rank == rhs.value.rank ? lhs.key < rhs.key : lhs.value.rank < rhs.value.rank
        }.map { path, kind in
            let summary = summaries[path] ?? CandidateStats()
            return Candidate(directory: path, kind: kind, fileCount: summary.fileCount, importBytes: summary.bytes,
                             oversized: summary.oversized, hasSpecialFiles: summary.hasSpecialFiles)
        }
    }

    public static func selectedFiles(in tree: [Blob], scope: Scope, manifest: Data? = nil) throws -> [Blob] {
        let candidates = tree.filter { scope.checkoutPath($0.path) != nil }
        guard !candidates.isEmpty else {
            throw MobileProjectBuildError.invalid("The selected remote project folder no longer exists. Inspect the branch again.")
        }
        let selected: [Blob]
        if scope.manifestOnly {
            guard let manifest, manifest.count <= 1_048_576 else {
                throw MobileProjectBuildError.invalid("The selected XTool manifest is missing or exceeds 1 MiB.")
            }
            selected = try declaredInputs(of: JSONDecoder().decode(MobileAppManifest.self, from: manifest),
                                          in: candidates, scope: scope)
        } else {
            selected = candidates
        }
        var bytes = 0
        guard selected.count <= maximumFiles, selected.allSatisfy({ $0.isRegular && $0.size >= 0 }) else {
            throw MobileProjectBuildError.invalid("This selection exceeds 2,000 files or contains links or submodules. Choose a smaller project folder or prepare it on a host.")
        }
        for item in selected where item.size <= maximumBlob {
            bytes += item.size
            guard bytes <= maximumBytes else {
                throw MobileProjectBuildError.invalid("This selection exceeds 200 MB. Choose a smaller project folder.")
            }
        }
        if scope.manifestOnly && selected.contains(where: { $0.size > maximumBlob }) {
            throw MobileProjectBuildError.invalid("An input required by the manifest exceeds 20 MB. Prepare this project on a host.")
        }
        return selected
    }

    private static func declaredInputs(of manifest: MobileAppManifest, in tree: [Blob], scope: Scope) throws -> [Blob] {
        let closure = try manifest.allOrderedTargets()
        var paths = [MobileAppManifest.filename]
        var flags = manifest.linkerFlags ?? []
        for target in closure {
            paths += target.sources + (target.headerSearchPaths ?? [])
            if let map = target.moduleMap { paths.append(map) }
            flags += (target.swiftFlags ?? []) + (target.cFlags ?? [])
        }
        paths += (manifest.resources ?? []).map(\.path)
        paths += (manifest.linkFiles ?? []) + (manifest.librarySearchPaths ?? []) + (manifest.moduleSearchPaths ?? [])
        paths += (manifest.nativeArtifacts ?? []).map(\.path)
        if let plist = manifest.infoPlist { paths.append(plist) }
        for item in manifest.extensions ?? [] {
            paths += [item.infoPlist] + (item.resources ?? []).map(\.path)
            paths += (item.linkFiles ?? []) + (item.librarySearchPaths ?? []) + (item.moduleSearchPaths ?? [])
            paths += (item.nativeArtifacts ?? []).map(\.path)
            flags += item.linkerFlags ?? []
        }
        if flags.contains(where: { $0.contains("$") || $0.hasPrefix("@") }) {
            throw MobileProjectBuildError.invalid("This manifest has compiler flags with additional paths. Import its whole project folder or prepare it on a host.")
        }
        var matched: Set<Blob> = []
        for path in Set(paths) {
            guard let remote = scope.repositoryPath(path) else {
                throw MobileProjectBuildError.invalid("The manifest input \(path) is not project-relative.")
            }
            let inputs = tree.filter { $0.path == remote || $0.path.hasPrefix(remote + "/") }
            guard !inputs.isEmpty else {
                throw MobileProjectBuildError.invalid("The manifest input \(path) is not tracked in this project folder.")
            }
            matched.formUnion(inputs)
        }
        for path in MobileProjectIcon.declaredPaths(in: manifest) {
            guard let remote = scope.repositoryPath(path),
                  let icon = tree.first(where: { $0.path == remote && $0.isRegular }) else {
                throw MobileProjectBuildError.invalid("Required app icon is not tracked in this project folder: \(path)")
            }
            matched.insert(icon)
        }
        return matched.sorted { $0.path < $1.path }
    }
}
