import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Read a Files-exported host result. Inspection never runs a build, installs
/// a binary, or contacts the host. The caller must trust the CI run separately.
public struct MobileHostArtifactBundle: Sendable {
    public struct Manifest: Codable, Sendable {
        public let schemaVersion: Int
        public let sourceRevision: String
        public let workflow: String
        public let sourceDirty: Bool?
        public let signing: String?
        public let compilerProfile: CompilerProfile?
        public let files: [Artifact]
    }

    public struct CompilerProfile: Codable, Sendable {
        public let name: String
        public let swiftVersion: String
        public let sdkVersion: String
        public let runtimeRevision: String
    }

    public struct Artifact: Codable, Identifiable, Hashable, Sendable {
        public enum Kind: String, Codable, Sendable {
            case ipa, buildLog, rustudioProject, compilerEngine, releaseIPA
        }
        public let kind: Kind
        public let name: String
        public let byteCount: Int64
        public let sha256: String
        public var id: String { name }
    }

    public static let manifestName = "xtool-artifacts.json"
    public let root: URL
    public let manifest: Manifest

    public static func load(from directory: URL) throws -> Self {
        let root = directory.resolvingSymlinksInPath().standardizedFileURL
        let file = try regularFile(manifestName, in: root)
        guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 65_536 else {
            throw MobileProjectBuildError.invalid("The host artifact manifest is larger than 64 KiB.")
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: file))
        guard manifest.schemaVersion == 1,
              isHex(manifest.sourceRevision, count: 40),
              (1...16).contains(manifest.files.count),
              Set(manifest.files.map(\.name)).count == manifest.files.count,
              manifest.files.allSatisfy({ validName($0.name) && $0.byteCount > 0 && isHex($0.sha256, count: 64) }) else {
            throw MobileProjectBuildError.invalid("Invalid host artifact manifest version, source revision, or file list.")
        }
        return Self(root: root, manifest: manifest)
    }

    public func fileURL(for artifact: Artifact) throws -> URL {
        guard manifest.files.contains(artifact) else {
            throw MobileProjectBuildError.invalid("This file does not belong to the host artifact manifest.")
        }
        let file = try Self.regularFile(artifact.name, in: root)
        guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) == artifact.byteCount else {
            throw MobileProjectBuildError.invalid("\(artifact.name) has the wrong size. Download the complete result again.")
        }
        return file
    }

    public func verifyFiles() throws {
        for artifact in manifest.files {
            try Task.checkCancellation()
            let file = try fileURL(for: artifact)
            guard try MobileArtifactDigest.sha256(file) == artifact.sha256.lowercased() else {
                throw MobileProjectBuildError.invalid("SHA-256 mismatch for \(artifact.name). Do not use this result.")
            }
        }
    }

    private static func regularFile(_ name: String, in root: URL) throws -> URL {
        guard root.isFileURL, validName(name) else {
            throw MobileProjectBuildError.invalid("Invalid file name in the host result.")
        }
        let child = root.appendingPathComponent(name, isDirectory: false)
        let values = try child.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              child.resolvingSymlinksInPath().deletingLastPathComponent().path == root.path else {
            throw MobileProjectBuildError.invalid("Host result file is missing or invalid: \(name)")
        }
        return child
    }

    private static func validName(_ name: String) -> Bool {
        guard let first = name.utf8.first, (48...57).contains(first) || (65...90).contains(first) ||
                (97...122).contains(first), name.utf8.count <= 128 else { return false }
        return name.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
            (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    fileprivate static func isHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }
}

enum MobileArtifactDigest {
    static func sha256(_ file: URL) throws -> String {
        #if canImport(CryptoKit)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var digest = SHA256()
        while let page = try handle.read(upToCount: 1024 * 1024), !page.isEmpty {
            try Task.checkCancellation()
            digest.update(data: page)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
        #else
        // The Linux host test fallback has no CryptoKit. iOS always streams.
        return MobileSHA256.hexDigest(try Data(contentsOf: file, options: .mappedIfSafe))
        #endif
    }
}
