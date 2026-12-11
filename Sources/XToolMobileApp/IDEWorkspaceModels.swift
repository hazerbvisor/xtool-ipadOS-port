import Foundation

enum IDELanguage: String, Sendable {
    case swift
    case c
    case cpp
    case objectiveC
    case objectiveCpp
    case plainText

    static func infer(from fileName: String) -> IDELanguage {
        switch URL(fileURLWithPath: fileName).pathExtension.lowercased() {
        case "swift": return .swift
        case "c", "h": return .c
        case "cc", "cpp", "cxx", "hpp", "hh": return .cpp
        case "m": return .objectiveC
        case "mm": return .objectiveCpp
        default: return .plainText
        }
    }
}

struct IDEFileEntry: Identifiable, Hashable, Sendable {
    let id: URL
    let url: URL
    let name: String
    let relativePath: String
    let depth: Int
    let isDirectory: Bool

    var language: IDELanguage {
        IDELanguage.infer(from: name)
    }

    var systemImage: String {
        if isDirectory { return "folder" }
        switch language {
        case .swift: return "swift"
        case .c, .cpp, .objectiveC, .objectiveCpp: return "chevron.left.forwardslash.chevron.right"
        case .plainText:
            switch url.pathExtension.lowercased() {
            case "plist": return "list.bullet.rectangle"
            case "json", "yml", "yaml": return "curlybraces"
            default: return "doc.text"
            }
        }
    }
}

struct IDEDocument: Identifiable, Equatable, Sendable {
    let id: URL
    let url: URL
    let title: String
    let language: IDELanguage
    var text: String
    var isDirty: Bool

    init(url: URL, text: String) {
        self.id = url
        self.url = url
        self.title = url.lastPathComponent
        self.language = IDELanguage.infer(from: url.lastPathComponent)
        self.text = text
        self.isDirty = false
    }

    static func canonicalPath(of url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Opening and navigating to an existing document must not reload its text
    /// or clear its dirty flag. Only explicitly regenerated, clean files refresh.
    static func open(_ url: URL, in documents: inout [Self], refreshClean: Bool = false) throws -> URL {
        let path = canonicalPath(of: url)
        if let index = documents.firstIndex(where: { $0.id == url || canonicalPath(of: $0.url) == path }) {
            if refreshClean && !documents[index].isDirty {
                documents[index].text = try readText(from: url)
            }
            return documents[index].id
        }

        documents.append(Self(url: url, text: try readText(from: url)))
        return url
    }

    private static func readText(from url: URL) throws -> String {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values.fileSize, size <= 2_000_000 else { throw OpenError.fileTooLarge }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private enum OpenError: LocalizedError {
        case fileTooLarge
        var errorDescription: String? { "Editor files are limited to 2 MB." }
    }
}

enum IDEBuildAttemptStatus: Equatable {
    case idle, running, succeeded, failed, cancelled

    var unsuccessfulSummary: String? {
        switch self {
        case .failed: return "Build failed"
        case .cancelled: return "Build cancelled"
        default: return nil
        }
    }
}

/// The console log can be cleared or recovered independently of the attempt.
/// Keep the previous successful export, but never present it as a new result.
struct IDEBuildAttempt<Artifact> {
    struct Export {
        let artifact: Artifact
        let isPrevious: Bool
    }

    private(set) var status: IDEBuildAttemptStatus = .idle
    private var lastSuccess: Artifact?

    var export: Export? {
        lastSuccess.map { Export(artifact: $0, isPrevious: status != .succeeded) }
    }

    mutating func start() { status = .running }

    mutating func succeed(with artifact: Artifact) {
        lastSuccess = artifact
        status = .succeeded
    }

    mutating func fail() { status = .failed }
    mutating func cancel() { status = .cancelled }

    mutating func invalidateExport() {
        lastSuccess = nil
        // Route discovery can select a different target during preflight.
        if status != .running { status = .idle }
    }
}

enum IDEWorkspaceScanner {
    private static let allowedExtensions: Set<String> = [
        "swift", "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm",
        "plist", "json", "yml", "yaml", "txt", "md"
    ]

    private static let ignoredDirectories: Set<String> = [
        ".git", ".build", ".swiftpm", "DerivedData", "Pods", "Carthage"
    ]

    static func scan(root: URL, maxDepth: Int = 5) -> [IDEFileEntry] {
        var entries: [IDEFileEntry] = []
        walk(root: root, directory: root, depth: 0, maxDepth: maxDepth, entries: &entries)
        return entries
    }

    private static func walk(
        root: URL,
        directory: URL,
        depth: Int,
        maxDepth: Int,
        entries: inout [IDEFileEntry]
    ) {
        guard depth <= maxDepth else { return }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isHiddenKey, .isSymbolicLinkKey]
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return }

        let sorted = children.sorted { lhs, rhs in
            let lDir = (try? lhs.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let rDir = (try? rhs.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if lDir != rDir { return lDir && !rDir }
            return lhs.lastPathComponent.localizedCaseInsensitiveCompare(rhs.lastPathComponent) == .orderedAscending
        }

        for child in sorted {
            guard let values = try? child.resourceValues(forKeys: Set(keys)), values.isHidden != true, values.isSymbolicLink != true else { continue }
            let isDirectory = values.isDirectory == true
            if isDirectory && ignoredDirectories.contains(child.lastPathComponent) { continue }

            let relative = child.path.replacingOccurrences(of: root.path + "/", with: "")
            if isDirectory {
                entries.append(
                    IDEFileEntry(
                        id: child,
                        url: child,
                        name: child.lastPathComponent,
                        relativePath: relative,
                        depth: depth,
                        isDirectory: true
                    )
                )
                walk(root: root, directory: child, depth: depth + 1, maxDepth: maxDepth, entries: &entries)
                continue
            }

            let name = child.lastPathComponent
            let ext = child.pathExtension.lowercased()
            let specialName = name == "Package.swift" || name == "xtool.yml" || name == "Info.plist"
            guard specialName || allowedExtensions.contains(ext) else { continue }
            entries.append(
                IDEFileEntry(
                    id: child,
                    url: child,
                    name: name,
                    relativePath: relative,
                    depth: depth,
                    isDirectory: false
                )
            )
        }
    }
}
