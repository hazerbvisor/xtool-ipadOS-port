import Foundation

/// Imports owned copies so availability does not depend on a Files provider
/// permission after relaunch. Source folders and archives are never modified.
public enum MobileWorkspaceImport {
    static let maxEntries = 8_192
    static let maxFile = 64 * 1024 * 1024
    // One specific, host-built static input is exempt from the ordinary
    // per-file limit. The full project still counts against maxExpanded.
    static let maxRustudioLibrary = 384 * 1024 * 1024
    static let rustudioLibraryPath = "target/aarch64-apple-ios/release/librustudio_ios.a"
    static let maxExpanded = 512 * 1024 * 1024
    private static let maxZIP = 200 * 1024 * 1024

    static func ignored(_ component: String) -> Bool {
        [".git", ".build", ".xtool", "__macosx", ".ds_store", "deriveddata"].contains(component.lowercased())
    }

    public static func copyFolder(_ source: URL, to projects: URL) throws -> URL {
        let fm = FileManager.default
        let origin = source.resolvingSymlinksInPath().standardizedFileURL
        let target = projects.resolvingSymlinksInPath().standardizedFileURL
        guard !(target.path + "/").hasPrefix(origin.path + "/"),
              (try origin.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true,
              !["xcodeproj", "xcworkspace"].contains(origin.pathExtension.lowercased()) else {
            throw MobileProjectBuildError.invalid("Choose the folder that contains the Xcode project and all its source files.")
        }

        return try publish(in: projects, name: origin.lastPathComponent) { stage in
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            var readFailure: Error?
            guard let walker = fm.enumerator(at: origin, includingPropertiesForKeys: Array(keys), errorHandler: { _, error in
                readFailure = error
                return false
            }) else {
                throw MobileProjectBuildError.invalid("The selected folder is not available in Files.")
            }
            var bytes = 0
            var count = 0
            var names: [String: String] = [:]
            for case let file as URL in walker {
                try Task.checkCancellation()
                if ignored(file.lastPathComponent) {
                    walker.skipDescendants()
                    continue
                }
                count += 1
                guard count <= maxEntries, file.path.hasPrefix(origin.path + "/") else {
                    throw MobileProjectBuildError.invalid("Import a smaller project folder (maximum \(maxEntries) entries).")
                }
                let relative = String(file.path.dropFirst(origin.path.count + 1))
                let values = try file.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true, values.isDirectory == true || values.isRegularFile == true else {
                    throw MobileProjectBuildError.invalid("Folder import needs regular files. Replace the link or special file at \(relative).")
                }
                try recordSpelling(relative, in: &names)
                let output = try MobileWorkspaceTools.destination(relative, in: stage)
                if values.isDirectory == true {
                    try fm.createDirectory(at: output, withIntermediateDirectories: true)
                } else {
                    let limit = relative == rustudioLibraryPath ? maxRustudioLibrary : maxFile
                    guard let size = values.fileSize, size >= 0, size <= limit, size <= maxExpanded - bytes else {
                        throw MobileProjectBuildError.invalid(
                            "Project exceeds 512 MiB total or the \(limit / 1_048_576) MiB file limit at \(relative)."
                        )
                    }
                    bytes += size
                    try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: file, to: output)
                }
            }
            if let readFailure { throw readFailure }
            return stage
        }
    }

    public static func expandZIP(_ source: URL, to projects: URL) throws -> URL {
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size > 0, size <= maxZIP else {
            throw MobileProjectBuildError.invalid("Choose a ZIP no larger than 200 MiB, or extract it in Files and open its project folder.")
        }
        let bytes = try Data(contentsOf: source, options: [.mappedIfSafe])
        guard bytes.count == size else { throw MobileProjectBuildError.invalid("The ZIP changed while being read. Reopen it from Files.") }
        return try publish(in: projects, name: source.deletingPathExtension().lastPathComponent) { stage in
            try MobileZIPExtractor.extract(bytes, to: stage, importingWorkspace: true)
            // The extractor already filters archive metadata. A hidden sibling
            // such as .gitignore is project data, so it must prevent unwrapping.
            let children = try FileManager.default.contentsOfDirectory(
                at: stage, includingPropertiesForKeys: [.isDirectoryKey]
            )
            if children.count == 1, let child = children.first, try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
               !["xcworkspace", "xcodeproj"].contains(child.pathExtension.lowercased()) {
                return child
            }
            return stage
        }
    }

    static func recordSpelling(_ relative: String, in names: inout [String: String]) throws {
        var path = ""
        for component in relative.split(separator: "/") {
            path += (path.isEmpty ? "" : "/") + component
            let folded = path.precomposedStringWithCanonicalMapping.lowercased()
            if let prior = names[folded], prior != path {
                throw MobileProjectBuildError.invalid("Two filenames differ only in spelling or case: \(relative).")
            }
            names[folded] = path
        }
    }

    private static func publish(in projects: URL, name: String, prepare: (URL) throws -> URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: projects, withIntermediateDirectories: true)
        let stage = projects.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let root = try prepare(stage)
        try Task.checkCancellation()
        try MobileProject(root: root).validate()

        let safeName = String(name.prefix(72).map { character in
            character == "/" || character == "\\" || character == ":" || character.isNewline ? "_" : character
        }).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let displayName = safeName.isEmpty ? "Imported Project" : safeName
        var destination = try MobileWorkspaceTools.destination(displayName, in: projects)
        if fm.fileExists(atPath: destination.path) {
            destination = try MobileWorkspaceTools.destination("\(displayName)-\(UUID().uuidString.prefix(8))", in: projects)
        }
        try fm.moveItem(at: root, to: destination)
        return destination
    }
}
