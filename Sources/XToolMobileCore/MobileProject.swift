import Foundation

/// A mobile app graph or SwiftPM source project selected in Files.
public struct MobileProject: Sendable, Hashable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var name: String {
        root.lastPathComponent
    }

    public var packageManifest: URL {
        root.appendingPathComponent("Package.swift")
    }

    public var xtoolConfiguration: URL {
        root.appendingPathComponent("xtool.yml")
    }

    public var hasXToolConfiguration: Bool {
        FileManager.default.fileExists(atPath: xtoolConfiguration.path)
    }

    public func validate(fileManager: FileManager = .default) throws {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw MobileBuildBackendError.backendUnavailable("Selected project folder is unavailable")
        }

        let snapshot = root.appendingPathComponent(".xtool/github.json")
        guard fileManager.fileExists(atPath: snapshot.path) ||
              MobileBuildCheck.hasBuildMarker(in: root) ||
              MobileBuildCheck.discover(in: root).contains(where: { $0.relativePath != "." }) else {
            throw MobileBuildBackendError.backendUnavailable("Select a GitHub checkout or a folder with a recognized build project")
        }
    }
}
