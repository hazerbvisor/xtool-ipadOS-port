import Foundation

/// A project-scoped SDK override. The installed SDK list and the default SDK
/// for other projects are not changed by a pin or rollback.
public enum MobileProjectSDKSelection {
    public struct Selection: Codable, Sendable {
        public fileprivate(set) var sdkName: String?
        public fileprivate(set) var previousSDKName: String?
        public fileprivate(set) var canRollback: Bool = false
    }

    public static let filename = ".xtool-project-sdk.json"

    public static func current(in root: URL) throws -> Selection {
        let url = try settingsURL(in: root)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return Selection()
        }
        let flags = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard flags.isRegularFile == true, let size = flags.fileSize, size <= 4_096 else {
            throw MobileProjectBuildError.invalid("Invalid project SDK selection file.")
        }
        return try JSONDecoder().decode(Selection.self, from: Data(contentsOf: url))
    }

    public static func pin(_ sdkName: String?, in root: URL, using toolchain: PreparedToolchain) throws {
        var record = try current(in: root)
        if let sdkName { _ = try toolchain.usingInstalledSDK(named: sdkName) }
        guard record.sdkName != sdkName else { return }
        record.previousSDKName = record.sdkName
        record.sdkName = sdkName
        record.canRollback = true
        try save(record, in: root)
    }

    public static func rollback(in root: URL, using toolchain: PreparedToolchain) throws {
        var record = try current(in: root)
        guard record.canRollback else { return }
        if let previous = record.previousSDKName { _ = try toolchain.usingInstalledSDK(named: previous) }
        swap(&record.sdkName, &record.previousSDKName)
        try save(record, in: root)
    }

    static func applying(to toolchain: PreparedToolchain, in root: URL) throws -> PreparedToolchain {
        guard let sdk = try current(in: root).sdkName else { return toolchain }
        return try toolchain.usingInstalledSDK(named: sdk)
    }

    private static func save(_ selection: Selection, in root: URL) throws {
        try JSONEncoder().encode(selection).write(to: settingsURL(in: root), options: .atomic)
    }

    private static func settingsURL(in root: URL) throws -> URL {
        let url = root.appendingPathComponent(filename)
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil else {
            throw MobileProjectBuildError.invalid("The project SDK selection file cannot be a symbolic link.")
        }
        return url
    }
}
