import Foundation

public enum MobileBuildCacheMode: String, Hashable, Sendable {
    case reuse, fresh
}

public struct MobileBuildEvent: Identifiable, Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case preparation, dependency, compile, link, package, verification, cache, success, failure, cancelled

        static func phase(for title: String) -> Self {
            if title.hasPrefix("Compiling ") { return .compile }
            if title.hasPrefix("Linking ") { return .link }
            if title.hasPrefix("Packaging ") { return .package }
            if title.hasPrefix("Validating ") { return .verification }
            if title.hasPrefix("Resolving ") { return .dependency }
            return .preparation
        }
    }

    public let id: UUID
    public let timestamp: Date
    public let kind: Kind
    public let title: String

    init(kind: Kind, title: String) {
        self.id = UUID()
        self.timestamp = Date()
        self.kind = kind
        self.title = title
    }
}

public struct MobileRecoveredBuildLog: Sendable {
    public let reportURL: URL
    public let preview: String
    public let summary: String
    public let wasInterrupted: Bool
    public let events: [MobileBuildEvent]

    public var diagnostics: [MobileSourceDiagnostic] {
        var seen: Set<MobileSourceDiagnostic> = []
        return Array(MobileSourceDiagnostic.parse(preview)
            .filter { $0.severity != "note" && seen.insert($0).inserted }.prefix(200))
    }
}

/// Checkpoints survive process termination; no crash handler is needed.
public enum MobileBuildLogRecovery {
    public enum Status: String, Codable, Sendable {
        case running, succeeded, failed, cancelled
    }

    private struct State: Codable {
        let status: Status
        let stage: String
    }

    public static func checkpoint(in directory: URL, stage: String, status: Status = .running) throws {
        let data = try JSONEncoder().encode(State(status: status, stage: stage))
        try data.write(to: directory.appendingPathComponent("build-state.json"), options: .atomic)
    }

    /// Read only the tail for display, while streaming the complete saved log
    /// and native stderr files into a shareable report off the UI thread.
    public static func latest(in builds: URL) throws -> MobileRecoveredBuildLog? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: builds.path) else { return nil }
        let folders = try fm.contentsOfDirectory(at: builds,
            includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        let candidates: [(URL, Date)] = folders.compactMap { folder in
            let log = folder.appendingPathComponent("build.log")
            guard let values = try? log.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true else { return nil }
            return (folder, values.contentModificationDate ?? .distantPast)
        }
        guard let directory = candidates.sorted(by: {
            $0.1 == $1.1 ? $0.0.lastPathComponent > $1.0.lastPathComponent : $0.1 > $1.1
        }).first?.0 else { return nil }
        return try recover(in: directory)
    }

    public static func recover(in directory: URL) throws -> MobileRecoveredBuildLog {
        let fm = FileManager.default
        let logURL = directory.appendingPathComponent("build.log")
        let state = (try? Data(contentsOf: directory.appendingPathComponent("build-state.json")))
            .flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        let logTail = try tail(of: logURL)
        let status = state?.status ?? legacyStatus(logTail)
        let interrupted = status == .running
        let summary: String
        switch status {
        case .running:
            summary = state.map { "Previous build was interrupted during: \($0.stage)." }
                ?? "Previous build has no recorded completion."
        case .succeeded: summary = "Previous build completed successfully."
        case .failed: summary = "Previous build failed."
        case .cancelled: summary = "Previous build was cancelled."
        }

        // Visit only known build locations, not resources or module caches.
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
        func items(in folder: URL) throws -> [URL] {
            try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        }
        func isDirectory(_ url: URL) -> Bool {
            guard let values = try? url.resourceValues(forKeys: keys) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }
        func captures(_ items: [URL]) -> [URL] {
            items.filter { item in
                guard item.pathExtension == "stderr",
                      let values = try? item.resourceValues(forKeys: keys) else { return false }
                return values.isRegularFile == true && values.isSymbolicLink != true
            }
        }
        func targetCaptures(in folder: URL) throws -> [URL] {
            try items(in: folder).filter(isDirectory).flatMap { try captures(items(in: $0)) }
        }

        let children = try items(in: directory)
        var diagnostics = captures(children)
        for child in children where isDirectory(child) {
            switch child.lastPathComponent {
            case "Targets":
                diagnostics += try targetCaptures(in: child)
            case "AppExtensions":
                for product in try items(in: child).filter(isDirectory) {
                    diagnostics += try captures(items(in: product))
                    let targets = product.appendingPathComponent("Targets", isDirectory: true)
                    if isDirectory(targets) { diagnostics += try targetCaptures(in: targets) }
                }
            case "Modules", "ModuleCache", "Products":
                continue
            default:
                // Older releases wrote captures under <target> at the root.
                diagnostics += try captures(items(in: child))
            }
        }
        let reportURL = directory.appendingPathComponent("recovered-build-log.txt")
        let temporary = directory.appendingPathComponent("recovery-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? fm.removeItem(at: temporary) }
        let output = try FileHandle(forWritingTo: temporary)
        defer { try? output.close() }
        func write(_ text: String) throws { try output.write(contentsOf: Data(text.utf8)) }
        try write("XTool saved build log\nProject build: \(directory.lastPathComponent)\n\(summary)\n")
        let eventURL = directory.appendingPathComponent("build-events.jsonl")
        let events = ((try? tail(of: eventURL)) ?? "").split(separator: "\n").compactMap { line in
            try? JSONDecoder().decode(MobileBuildEvent.self, from: Data(line.utf8))
        }.suffix(200)
        if !events.isEmpty {
            let formatter = ISO8601DateFormatter()
            try write("\n===== Timeline =====\n")
            for event in events { try write("\(formatter.string(from: event.timestamp)) · \(event.title)\n") }
        }
        if interrupted {
            try write("An interrupted build does not establish whether the cause was a compiler crash, memory pressure, or the app being closed. Only diagnostics written before termination can be recovered.\n")
        }
        let orderedDiagnostics = diagnostics.sorted {
            let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return left == right ? $0.path < $1.path : left < right
        }
        for source in [logURL] + orderedDiagnostics {
            let relative = String(source.path.dropFirst(directory.path.count + 1))
            try write("\n===== \(relative) =====\n")
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
        }
        try output.synchronize()
        try output.close()
        if fm.fileExists(atPath: reportURL.path) { try fm.removeItem(at: reportURL) }
        try fm.moveItem(at: temporary, to: reportURL)
        return MobileRecoveredBuildLog(reportURL: reportURL, preview: try tail(of: reportURL),
            summary: summary, wasInterrupted: interrupted, events: Array(events))
    }

    private static func tail(of url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        let limit: UInt64 = 64 * 1024
        try file.seek(toOffset: size > limit ? size - limit : 0)
        let text = String(decoding: try file.read(upToCount: Int(limit)) ?? Data(), as: UTF8.self)
        return (size > limit ? "[Showing the last 64 KiB. Share Build Log exports the full saved output.]\n" : "") + text
    }

    private static func legacyStatus(_ text: String) -> Status {
        if text.contains("\nSUCCESS:") { return .succeeded }
        if text.contains("\nBUILD FAILED:") { return .failed }
        if text.contains("\nBUILD CANCELLED") { return .cancelled }
        return .running
    }
}
