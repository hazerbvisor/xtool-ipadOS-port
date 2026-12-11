import Foundation

public struct MobileWorkspacePreferences {
    public struct Entry: Codable, Sendable, Hashable {
        public var lastOpened: Date?
        public var target: String?
        public var sdk: String?
        public init(lastOpened: Date? = nil, target: String? = nil, sdk: String? = nil) {
            self.lastOpened = lastOpened
            self.target = target
            self.sdk = sdk
        }
    }

    private let defaults: UserDefaults
    private let directory: URL
    private let key: String

    public init(projectsDirectory: URL, defaults: UserDefaults = .standard, key: String = "XToolWorkspacePreferences.v1") {
        self.directory = projectsDirectory.resolvingSymlinksInPath().standardizedFileURL
        self.defaults = defaults
        self.key = key
    }

    public func entry(for project: URL) -> Entry? { entries()[identity(project)] }

    public func recordOpen(_ project: URL, now: Date = Date()) {
        update(project) { $0.lastOpened = now }
    }

    public func recordTarget(_ target: URL, in project: URL) {
        let root = project.resolvingSymlinksInPath().standardizedFileURL.path
        let path = target.resolvingSymlinksInPath().standardizedFileURL.path
        guard path == root || path.hasPrefix(root + "/") else { return }
        update(project) { $0.target = path == root ? "." : String(path.dropFirst(root.count + 1)) }
    }

    public func preferredTarget(in project: URL) -> URL? {
        guard let path = entry(for: project)?.target else { return nil }
        if path == "." { return project.resolvingSymlinksInPath().standardizedFileURL }
        guard let target = try? MobileWorkspaceTools.destination(path, in: project),
              (try? target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
        return target
    }

    public func recordSDK(_ sdk: String, in project: URL) {
        guard !sdk.isEmpty, sdk.count <= 128, !sdk.contains("/"), !sdk.contains("\\") else { return }
        update(project) { $0.sdk = sdk }
    }

    public func rename(_ old: URL, to new: URL) {
        var map = entries()
        if let value = map.removeValue(forKey: identity(old)) {
            map[identity(new)] = value
            save(map)
        }
    }

    public func forget(_ project: URL) {
        var map = entries()
        if map.removeValue(forKey: identity(project)) != nil { save(map) }
    }

    private func identity(_ project: URL) -> String {
        let root = project.resolvingSymlinksInPath().standardizedFileURL.path
        // Managed paths remain stable across changes to the app's sandbox UUID.
        if root.hasPrefix(directory.path + "/") { return "owned:" + root.dropFirst(directory.path.count + 1) }
        return "external:" + root
    }

    private func entries() -> [String: Entry] {
        guard let data = defaults.data(forKey: key), data.count <= 256_000 else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }

    private func update(_ project: URL, _ revise: (inout Entry) -> Void) {
        let id = identity(project)
        var map = entries()
        revise(&map[id, default: Entry()])
        if map.count > 100 {
            let prune = map.filter { $0.key != id }.sorted {
                ($0.value.lastOpened ?? .distantPast) < ($1.value.lastOpened ?? .distantPast)
            }.prefix(map.count - 100)
            for item in prune { map.removeValue(forKey: item.key) }
        }
        save(map)
    }

    private func save(_ entries: [String: Entry]) {
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: key) }
    }
}
