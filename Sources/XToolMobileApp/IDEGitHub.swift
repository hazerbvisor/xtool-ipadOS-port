import Foundation
import SwiftUI
import CryptoKit
import Security
import XToolMobileCore

enum IDESecretStore {
    static func read(_ account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "XToolIDE",
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func save(_ value: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "XToolIDE",
            kSecAttrAccount as String: account,
        ]
        if value.isEmpty {
            let result = SecItemDelete(query as CFDictionary)
            guard result == errSecSuccess || result == errSecItemNotFound else {
                throw MobileProjectBuildError.invalid("Could not remove credential from Keychain (\(result))")
            }
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let result = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if result == errSecItemNotFound {
            let added = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
            guard added == errSecSuccess else {
                throw MobileProjectBuildError.invalid("Could not store credential in Keychain (\(added))")
            }
        } else if result != errSecSuccess {
            throw MobileProjectBuildError.invalid("Could not update Keychain (\(result))")
        }
    }
}

/// Prevent a public raw response from downloading more than its Git tree entry
/// advertised (for example if GitHub serves Git LFS content instead of a pointer).
private final class IDEGitHubRawDownloadLimit: NSObject, URLSessionDownloadDelegate {
    private let expectedSize: Int64

    init(expectedSize: Int) {
        self.expectedSize = Int64(expectedSize)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > expectedSize || totalBytesExpectedToWrite > expectedSize {
            downloadTask.cancel()
        }
    }
}

@MainActor
final class IDEGitHubClient: ObservableObject {
    @Published var status = "Public repositories are ready to import."
    @Published var lastError = ""
    @Published var credentialWarning = ""
    @Published var busy = false
    @Published private(set) var repositoryPreview = ""
    @Published private(set) var candidates: [MobileGitHubSnapshot.Candidate] = []
    @Published private(set) var browsedBranches: [String] = []
    @Published private(set) var reviewedChanges: [IDEGitChange] = []
    @Published private(set) var reviewedIconsByManifest: [String: [String]] = [:]
    @Published private(set) var displayedDiff: IDEGitDiff?
    @Published private(set) var draftCommit: IDEGitDraft?
    @Published private(set) var isPublishingRef = false
    private var preview: RepositoryTree?
    @Published var userCode = ""
    @Published var verificationURL: URL?
    @Published var account = ""

    private var restored = false
    private var token = IDESecretStore.read("github")
    private var operation: Task<Void, Never>?
    private let publicBlobSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration)
    }()

    struct Baseline: Codable, Hashable, Sendable {
        let sha: String
        let hash: String
        // Missing on snapshots written before executable-bit tracking.
        let mode: String?
        var byteCount: Int? = nil
    }

    struct Checkout: Codable, Hashable, Sendable {
        let repository: String
        let branch: String
        let commit: String
        let files: [String: Baseline]
        var scope: MobileGitHubSnapshot.Scope? = nil
    }

    static func checkout(in root: URL) -> Checkout? {
        guard let url = try? metadataFile("github.json", in: root),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 8_388_608, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Checkout.self, from: data)
    }

    nonisolated static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func component(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
    }

    private func apiJSON(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Any {
        guard let url = URL(string: "https://api.github.com/" + path) else {
            throw MobileProjectBuildError.invalid("Invalid GitHub request.")
        }
        if method != "GET" && token.isEmpty {
            throw MobileProjectBuildError.invalid("Connect a token with Contents read/write to push.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if !token.isEmpty {
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let http = response as? HTTPURLResponse
            if method != "GET", let code = http?.statusCode, [409, 422].contains(code) {
                throw MobileProjectBuildError.invalid("GitHub refused the change (HTTP \(code)). Check the remote branch and its permissions; no force push is attempted.")
            }
            throw MobileProjectBuildError.invalid(
                MobileConnectionSettings.githubFailure(
                    status: http?.statusCode ?? 0,
                    rateLimited: http?.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
                )
            )
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    private func api(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
        guard let object = try await apiJSON(path, method: method, body: body) as? [String: Any] else {
            throw MobileProjectBuildError.invalid("Unexpected GitHub response")
        }
        return object
    }

    private func oauth(_ path: String, fields: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://github.com/" + path)!)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(
            fields.sorted(by: { $0.key < $1.key })
                .map { component($0.key) + "=" + component($0.value) }
                .joined(separator: "&").utf8
        )
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MobileProjectBuildError.invalid("GitHub sign-in request failed")
        }
        return object
    }

    func useToken(_ value: String) async throws {
        let previous = token
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw MobileProjectBuildError.invalid("Paste a personal access token from GitHub. Your password will not work here.")
        }
        token = value
        do {
            let user = try await api("user")
            try Task.checkCancellation()
            do {
                try IDESecretStore.save(token, account: "github")
                credentialWarning = ""
            } catch {
                credentialWarning = "Connected for this session, but Keychain could not save the token. Re-enter it after restarting XTool."
            }
            account = user["login"] as? String ?? "GitHub"
            status = "Connected as \(account)"
        } catch {
            token = previous
            throw error
        }
    }

    func restoreAccount() async {
        guard !restored, !busy else { return }
        restored = true
        guard !token.isEmpty else { return }
        await connectToken(token)
    }

    func connectToken(_ value: String) async {
        guard !busy else { return }
        busy = true
        lastError = ""
        status = "Checking GitHub account…"
        defer { busy = false }
        do {
            try await useToken(value)
        } catch {
            lastError = String(describing: error)
            status = "Account connection failed"
        }
    }

    func login(clientID input: String) {
        let clientID = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy else { return }
        guard !clientID.isEmpty else {
            status = "Enter an OAuth app client ID with Device Flow enabled, or use a personal access token."
            return
        }
        busy = true
        lastError = ""
        operation = Task {
            defer {
                busy = false
                userCode = ""
                verificationURL = nil
            }
            do {
                let start = try await oauth("login/device/code", fields: ["client_id": clientID, "scope": "repo"])
                guard let device = start["device_code"] as? String,
                      let code = start["user_code"] as? String,
                      let uri = start["verification_uri"] as? String,
                      let url = URL(string: uri),
                      url.scheme == "https", url.host == "github.com" else {
                    throw MobileProjectBuildError.invalid(
                        "GitHub could not start device sign-in (\(start["error"] as? String ?? "invalid response")). Check your OAuth client ID and enable Device Flow, or use a personal access token."
                    )
                }
                userCode = code
                verificationURL = url
                status = "Enter the code on GitHub, then return here."
                var interval = max(5, start["interval"] as? Int ?? 5)
                let expires = Date().addingTimeInterval(Double(start["expires_in"] as? Int ?? 900))
                while Date() < expires {
                    try await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
                    let result = try await oauth(
                        "login/oauth/access_token",
                        fields: [
                            "client_id": clientID,
                            "device_code": device,
                            "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                        ]
                    )
                    if let accessToken = result["access_token"] as? String {
                        try await useToken(accessToken)
                        return
                    }
                    switch result["error"] as? String {
                    case "authorization_pending":
                        continue
                    case "slow_down":
                        interval += 5
                    default:
                        throw MobileProjectBuildError.invalid(
                            "GitHub sign-in ended: \(result["error"] as? String ?? "unknown response")"
                        )
                    }
                }
                status = "Sign-in code expired. Start again."
            } catch is CancellationError {
                status = "Cancelled"
            } catch {
                lastError = String(describing: error)
                status = "GitHub action failed"
            }
        }
    }

    func cancel() {
        guard !isPublishingRef else { return }
        operation?.cancel()
    }

    func usePublicAccess() {
        guard !busy else { return }
        token = ""
        account = ""
        lastError = ""
        status = "Public access for this session. Saved token remains in Keychain."
    }

    func logout() {
        guard !busy else { return }
        cancel()
        lastError = ""
        restored = true
        do {
            try IDESecretStore.save("", account: "github")
            token = ""
            account = ""
            credentialWarning = ""
            status = "Signed out"
        } catch {
            lastError = String(describing: error)
            status = "GitHub action failed"
        }
    }

    private struct RepositoryTree {
        let repository: String
        let prefix: String
        let branch: String
        let commit: String
        let treeSHA: String
        let entries: [RemoteBlob]
        let publicRepository: String?
    }

    private typealias RemoteBlob = MobileGitHubSnapshot.Blob

    private static func matchesGitBlob(_ data: Data, _ entry: RemoteBlob) -> Bool {
        guard data.count == entry.size else { return false }
        let header = Data("blob \(data.count)\0".utf8)
        if entry.sha.utf8.count == 40 {
            var hasher = Insecure.SHA1()
            hasher.update(data: header)
            hasher.update(data: data)
            return hasher.finalize().map { String(format: "%02x", $0) }.joined() == entry.sha.lowercased()
        }
        if entry.sha.utf8.count == 64 {
            var hasher = SHA256()
            hasher.update(data: header)
            hasher.update(data: data)
            return hasher.finalize().map { String(format: "%02x", $0) }.joined() == entry.sha.lowercased()
        }
        return false
    }

    private func publicBlob(_ entry: RemoteBlob, path: String, snapshot: RepositoryTree) async throws -> Data? {
        guard token.isEmpty, let repository = snapshot.publicRepository,
              let url = MobileConnectionSettings.githubPublicSourceURL(
                repository: repository, commit: snapshot.commit, path: path
              ) else { return nil }
        // Raw content is served without using the unauthenticated REST quota.
        // Use a separate, credential-free session and never forward the token.
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (temporaryURL, response) = try await publicBlobSession.download(
            for: request, delegate: IDEGitHubRawDownloadLimit(expectedSize: entry.size)
        )
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https", http.url?.host == "raw.githubusercontent.com",
              try temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize == entry.size else {
            return nil
        }
        let data = try Data(contentsOf: temporaryURL)
        return Self.matchesGitBlob(data, entry) ? data : nil
    }

    private func snapshotBlob(_ entry: RemoteBlob, path: String, snapshot: RepositoryTree) async throws -> Data {
        // Some raw responses can differ from the actual Git blob, e.g. Git LFS.
        // Use the blob API only when the raw response cannot supply exact bytes.
        if let raw = try? await publicBlob(entry, path: path, snapshot: snapshot) { return raw }
        try Task.checkCancellation()
        let blob = try await api(snapshot.prefix + "/git/blobs/" + component(entry.sha))
        guard blob["encoding"] as? String == "base64",
              let content = blob["content"] as? String,
              let data = Data(base64Encoded: content, options: .ignoreUnknownCharacters),
              Self.matchesGitBlob(data, entry) else {
            throw MobileProjectBuildError.invalid("GitHub blob did not match the selected commit: \(path)")
        }
        return data
    }

    private func repositoryAddress(_ input: String) throws -> (name: String, prefix: String) {
        var repository = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URLComponents(string: repository), url.scheme == "https", url.host?.lowercased() == "github.com",
           url.port == nil, url.user == nil, url.password == nil {
            repository = String(url.path.dropFirst())
        }
        while repository.hasSuffix("/") { repository.removeLast() }
        if repository.hasSuffix(".git") { repository.removeLast(4) }
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." &&
                part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        }) else {
            throw MobileProjectBuildError.invalid("Use owner/repository or the GitHub repository homepage. Enter branches separately.")
        }
        return (repository, "repos/\(component(String(parts[0])))/\(component(String(parts[1])))")
    }

    private func repositoryTree(_ input: String, branch requestedBranch: String) async throws -> RepositoryTree {
        let address = try repositoryAddress(input)
        let repo = try await api(address.prefix)
        let requested = requestedBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = requested.isEmpty ? (repo["default_branch"] as? String ?? "main") : requested
        let commitObject = try await api(address.prefix + "/commits/" + component(branch))
        guard let commitSHA = commitObject["sha"] as? String,
              let details = commitObject["commit"] as? [String: Any],
              let tree = details["tree"] as? [String: Any],
              let treeSHA = tree["sha"] as? String else {
            throw MobileProjectBuildError.invalid("Could not resolve branch.")
        }

        let response = try await api(address.prefix + "/git/trees/" + component(treeSHA) + "?recursive=1")
        guard response["truncated"] as? Bool != true,
              let treeEntries = response["tree"] as? [[String: Any]] else {
            throw MobileProjectBuildError.invalid("GitHub truncated the repository tree. Prepare a smaller project folder on a host.")
        }
        let entries = try treeEntries.filter { $0["type"] as? String != "tree" }.map { row in
            guard let path = row["path"] as? String, let sha = row["sha"] as? String, let mode = row["mode"] as? String else {
                throw MobileProjectBuildError.invalid("Malformed GitHub tree entry.")
            }
            return RemoteBlob(path: path, sha: sha, mode: mode, size: row["size"] as? Int ?? -1)
        }
        return RepositoryTree(repository: address.name, prefix: address.prefix, branch: branch, commit: commitSHA,
                              treeSHA: treeSHA, entries: entries,
                              publicRepository: repo["private"] as? Bool == false
                                  ? (repo["full_name"] as? String ?? address.name) : nil)
    }

    func inspect(repository: String, branch: String) {
        guard !busy else { return }
        preview = nil
        candidates = []
        repositoryPreview = ""
        runOperation("Finding build targets without downloading sources…") {
            let tree = try await self.repositoryTree(repository, branch: branch)
            let entries = tree.entries
            let worker = Task.detached(priority: .userInitiated) { MobileGitHubSnapshot.candidates(in: entries) }
            let targets = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            try Task.checkCancellation()
            self.preview = tree
            self.candidates = targets
            let hasCI = tree.entries.contains { $0.path.hasPrefix(".github/workflows/") || $0.path == "codemagic.yaml" }
            self.repositoryPreview = "\(tree.repository) · \(tree.branch) · \(tree.entries.count.formatted()) entries" +
                (hasCI ? "\nHost build configuration found." : "")
            self.status = "Choose a project folder. No source files downloaded."
        }
    }

    func browseBranches(repository: String) {
        guard !busy else { return }
        browsedBranches = []
        runOperation("Reading remote branches…") {
            let address = try self.repositoryAddress(repository)
            var branches: [String] = []
            for page in 1...3 {
                let list = try await self.apiJSON(address.prefix + "/branches?per_page=100&page=\(page)")
                guard let rows = list as? [[String: Any]] else {
                    throw MobileProjectBuildError.invalid("Unexpected GitHub branches response.")
                }
                branches += rows.compactMap { $0["name"] as? String }
                if rows.count < 100 { break }
            }
            self.browsedBranches = Array(Set(branches)).sorted()
            self.status = branches.count == 300 ? "Showing first 300 branches. You can also enter a branch by name." : "Choose a branch to inspect."
        }
    }

    /// Snapshot-based GitHub sync. Pulls keep local-only files and reject
    /// conflicts when a remotely changed path has also changed locally.
    private func synchronize(snapshot: RepositoryTree, root: URL, scope requestedScope: MobileGitHubSnapshot.Scope?) async throws {
        let repository = snapshot.repository, branch = snapshot.branch, commitSHA = snapshot.commit
        let previous = Self.checkout(in: root)
        let scope = requestedScope ?? previous?.scope ?? .init()
        if let previous,
           previous.repository != repository || previous.branch != branch || (previous.scope ?? .init()) != scope {
            throw MobileProjectBuildError.invalid("Import a different branch or target into a new folder.")
        }
        let manifest: Data?
        if scope.manifestOnly {
            guard let path = scope.repositoryPath(MobileAppManifest.filename),
                  let entry = snapshot.entries.first(where: { $0.path == path }),
                  entry.isRegular, (0...1_048_576).contains(entry.size) else {
                throw MobileProjectBuildError.invalid("This selection has no usable XTool manifest.")
            }
            manifest = try await snapshotBlob(entry, path: entry.path, snapshot: snapshot)
        } else { manifest = nil }
        let entries = try MobileGitHubSnapshot.selectedFiles(in: snapshot.entries, scope: scope, manifest: manifest)
        let oversizedPaths = Set(entries.filter { $0.size > MobileGitHubSnapshot.maximumBlob }
            .compactMap { scope.checkoutPath($0.path) })
        let baseline = previous?.files ?? [:]
        var remote: [String: RemoteBlob] = [:]
        var folded: Set<String> = []
        for entry in entries {
            guard let path = scope.checkoutPath(entry.path) else {
                throw MobileProjectBuildError.invalid("Malformed project tree.")
            }
            _ = try MobileWorkspaceTools.destination(path, in: root)
            guard folded.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                throw MobileProjectBuildError.invalid("Repository has colliding paths: \(path)")
            }
            remote[path] = entry
        }

        let changed = Set(remote.keys)
            .union(baseline.keys)
            // Snapshot sync intentionally leaves very large tracked blobs alone. This keeps
            // repository backups/artifacts local without forcing GitHub's base64 blob API
            // through the iPad process. Existing local copies are preserved.
            .filter { !oversizedPaths.contains($0) }
            .filter { path in
                let old = baseline[path]
                return remote[path]?.sha != old?.sha ||
                    (old?.mode != nil && remote[path]?.mode != old?.mode)
            }
            .sorted()
        let fm = FileManager.default

        func currentHash(_ path: String) throws -> String? {
            let url = try MobileWorkspaceTools.destination(path, in: root)
            guard fm.fileExists(atPath: url.path) else { return nil }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, size <= MobileGitHubSnapshot.maximumBlob else {
                throw MobileProjectBuildError.invalid("Local file is not a regular snapshot file: \(path)")
            }
            return Self.hash(try Data(contentsOf: url, options: [.mappedIfSafe]))
        }

        func matchesBaseline(_ path: String) throws -> Bool {
            guard try currentHash(path) == baseline[path]?.hash else { return false }
            guard let mode = baseline[path]?.mode else { return true }
            let url = try MobileWorkspaceTools.destination(path, in: root)
            let permissions = try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            guard let permissions else { return false }
            return ((permissions.intValue & 0o100) != 0 ? "100755" : "100644") == mode
        }

        for path in changed {
            guard try matchesBaseline(path) else {
                throw MobileProjectBuildError.invalid(
                    "Pull conflict: \(path). Local changes were preserved. Resolve it or import a fresh snapshot."
                )
            }
        }

        let identity = [repository, branch, commitSHA, scope.directory, scope.manifestOnly ? "manifest" : "folder"].joined(separator: "\0")
        let stage = try Self.downloadCache(for: Self.hash(Data(identity.utf8)), fm: fm)
        var completed = false
        defer { if completed { try? fm.removeItem(at: stage) } }

        var next = baseline
        for (path, entry) in remote where next[path]?.sha == entry.sha {
            next[path]?.byteCount = entry.size
        }
        for (index, path) in changed.enumerated() {
            try Task.checkCancellation()
            status = "Downloading \(index + 1)/\(changed.count): \(path)"
            guard let entry = remote[path] else {
                next.removeValue(forKey: path)
                continue
            }
            let staged = try MobileWorkspaceTools.destination(path, in: stage)
            let values = try? staged.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            let data: Data
            if path == MobileAppManifest.filename, let manifest {
                data = manifest
            } else if values?.isRegularFile == true, values?.fileSize == entry.size,
                      let cached = try? Data(contentsOf: staged), Self.matchesGitBlob(cached, entry) {
                data = cached
            } else {
                data = try await snapshotBlob(entry, path: entry.path, snapshot: snapshot)
            }
            try fm.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: staged, options: .atomic)
            next[path] = Baseline(sha: entry.sha, hash: Self.hash(data), mode: entry.mode, byteCount: entry.size)
        }

        try Task.checkCancellation()
        for path in changed {
            guard try matchesBaseline(path) else {
                throw MobileProjectBuildError.invalid("File changed while downloading: \(path)")
            }
        }

        let backup = try Self.metadataFile("PullBackups/\(UUID().uuidString)", in: root)
        var applied: [String] = []
        do {
            for path in changed {
                let target = try MobileWorkspaceTools.destination(path, in: root)
                if fm.fileExists(atPath: target.path) {
                    let saved = backup.appendingPathComponent(path)
                    try fm.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: target, to: saved)
                }
                applied.append(path)
                if let entry = remote[path] {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(contentsOf: stage.appendingPathComponent(path)).write(to: target, options: .atomic)
                    try fm.setAttributes(
                        [.posixPermissions: entry.mode == "100755" ? 0o755 : 0o644],
                        ofItemAtPath: target.path
                    )
                } else {
                    try fm.removeItem(at: target)
                }
            }
            let metadata = Checkout(repository: repository, branch: branch, commit: commitSHA, files: next, scope: scope)
            try Self.save(metadata, file: "github.json", in: root)
            completed = true
        } catch {
            for path in applied.reversed() {
                let target = root.appendingPathComponent(path)
                let saved = backup.appendingPathComponent(path)
                if fm.fileExists(atPath: saved.path) {
                    try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if let attributes = try? fm.attributesOfItem(atPath: saved.path),
                       let permissions = attributes[.posixPermissions],
                       (try? Data(contentsOf: saved).write(to: target, options: .atomic)) != nil {
                        try? fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: target.path)
                    }
                } else {
                    try? fm.removeItem(at: target)
                }
            }
            throw error
        }

        if oversizedPaths.isEmpty {
            status = "Updated \(changed.count) files at \(commitSHA.prefix(8)). Local-only changes preserved."
        } else {
            status = "Updated \(changed.count) files at \(commitSHA.prefix(8)). Skipped \(oversizedPaths.count) tracked blob(s) over 20 MB; existing local copies preserved."
        }
    }

    func perform(repository: String, branch: String, root: URL, completion: @escaping (URL) -> Void) {
        runOperation("Checking for changes…") {
            let snapshot = try await self.repositoryTree(repository, branch: branch)
            try await self.synchronize(snapshot: snapshot, root: root, scope: nil)
            completion(root)
        }
    }

    func importCandidate(_ scope: MobileGitHubSnapshot.Scope, completion: @escaping (URL) -> Void) {
        guard let snapshot = preview else { return }
        runOperation("Preparing selected project…") {
            let name = (scope.directory == "." ? snapshot.repository.split(separator: "/").last.map(String.init) ?? "GitHub"
                        : scope.directory.split(separator: "/").last.map(String.init) ?? "GitHub")
                .map { character in character.isLetter || character.isNumber || "-_.".contains(character) ? character : "_" }
            let projects = IDEWorkspacePersistence.projects
            let root = try MobileWorkspaceTools.destination(String(name.prefix(48)) + "-" + UUID().uuidString.prefix(8), in: projects)
            try await self.synchronize(snapshot: snapshot, root: root, scope: scope)
            completion(root)
        }
    }

    private func runOperation(_ description: String, _ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        lastError = ""
        status = description
        operation = Task {
            defer { busy = false }
            do { try await work() }
            catch is CancellationError { status = "Cancelled. Verified downloads can be reused on retry." }
            catch { lastError = String(describing: error); status = "GitHub action failed" }
        }
    }

    var canWriteGit: Bool { !token.isEmpty && !account.isEmpty }
    func clearDiff() { displayedDiff = nil }

    func reviewChanges(in root: URL) throws {
        guard !busy, let checkout = Self.checkout(in: root) else { return }
        reviewedChanges = []
        reviewedIconsByManifest = [:]
        displayedDiff = nil
        lastError = ""
        draftCommit = try Self.readDraft(in: root)
        if draftCommit != nil { return }

        runOperation("Checking local files…") {
            let worker = Task.detached(priority: .utility) {
                try Self.collectChanges(in: root, checkout: checkout)
            }
            let result = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
            self.reviewedIconsByManifest = result.iconsByManifest
            self.reviewedChanges = result.changes
            self.status = result.status
        }
    }

    private nonisolated static func collectChanges(in path: URL, checkout: Checkout) throws
        -> (changes: [IDEGitChange], status: String, iconsByManifest: [String: [String]]) {
        let root = path.resolvingSymlinksInPath().standardizedFileURL
        let fm = FileManager.default
        var changes: [IDEGitChange] = []
        var omitted = 0
        var manifestPaths = Set(checkout.files.keys.filter(Self.isMobileManifest))
        manifestPaths.insert(MobileAppManifest.filename)
        let known = Set(checkout.files.keys.map { $0.precomposedStringWithCanonicalMapping.lowercased() })
        for (path, baseline) in checkout.files.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            guard !Self.excludedFromReview(path) else { continue }
            let destination = try MobileWorkspaceTools.destination(path, in: root)
            if !fm.fileExists(atPath: destination.path) {
                changes.append(.init(path: path, kind: .deleted, old: baseline, hash: nil, mode: baseline.mode ?? "100644", bytes: 0))
                continue
            }
            guard let current = try Self.readReviewFile(path, in: root) else { omitted += 1; continue }
            let hash = Self.hash(current.data)
            if hash != baseline.hash || (baseline.mode != nil && current.mode != baseline.mode) {
                changes.append(.init(path: path, kind: .modified, old: baseline, hash: hash, mode: current.mode, bytes: current.data.count))
            }
        }

        if checkout.scope?.manifestOnly != true {
            let flags: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
            if let walker = fm.enumerator(at: root, includingPropertiesForKeys: Array(flags), options: [.skipsHiddenFiles]) {
                var inspected = 0
                for case let file as URL in walker {
                    try Task.checkCancellation()
                    inspected += 1
                    if inspected > 5_000 { omitted += 1; break }
                    guard file.path.hasPrefix(root.path + "/") else { continue }
                    let path = String(file.path.dropFirst(root.path.count + 1))
                    if Self.excludedFromReview(path) { walker.skipDescendants(); continue }
                    let values = try file.resourceValues(forKeys: flags)
                    guard values.isSymbolicLink != true else { walker.skipDescendants(); continue }
                    guard values.isRegularFile == true, Self.acceptsNewFile(file),
                          !known.contains(path.precomposedStringWithCanonicalMapping.lowercased()),
                          let current = try Self.readReviewFile(path, in: root) else { continue }
                    changes.append(.init(path: path, kind: .added, old: nil, hash: Self.hash(current.data),
                                         mode: current.mode, bytes: current.data.count))
                    if Self.isMobileManifest(path) { manifestPaths.insert(path) }
                }
            }
        }

        // Target Settings writes PNGs outside the normal source-file list. In
        // both full and sparse snapshots, offer only the renditions that the
        // manifest explicitly references; don't suggest arbitrary binary files.
        var iconsByManifest: [String: [String]] = [:]
        for manifestPath in manifestPaths.sorted() where !Self.excludedFromReview(manifestPath) {
            try Task.checkCancellation()
            guard let manifest = try? Self.readReviewFile(manifestPath, in: root),
                  let paths = try? MobileProjectIcon.declaredPaths(in: manifest.data, relativeTo: manifestPath),
                  !paths.isEmpty else { continue }
            iconsByManifest[manifestPath] = paths
        }
        let iconPaths = Set(iconsByManifest.values.flatMap { $0 })
        var seen = known
        for path in iconPaths.sorted() where !Self.excludedFromReview(path) {
            try Task.checkCancellation()
            let folded = path.precomposedStringWithCanonicalMapping.lowercased()
            guard seen.insert(folded).inserted,
                  let current = try? Self.readReviewFile(path, in: root) else { continue }
            changes.append(.init(path: path, kind: .added, old: nil, hash: Self.hash(current.data),
                                 mode: current.mode, bytes: current.data.count))
        }

        // Keep referenced icons and their manifests visible within the review limit.
        let priority = iconPaths.union(iconsByManifest.keys)
        let sorted = Array(changes.sorted {
            let lhs = priority.contains($0.path), rhs = priority.contains($1.path)
            return lhs == rhs ? $0.path < $1.path : lhs
        }.prefix(200))
        let status = changes.count > 200 || omitted > 0
            ? "Showing up to 200 reviewable changes. Large, unsupported, or additional files are left untouched."
            : "\(changes.count) local changes. Nothing sent."
        return (sorted, status, iconsByManifest)
    }

    private nonisolated static func isMobileManifest(_ path: String) -> Bool {
        path == MobileAppManifest.filename || path.hasSuffix("/" + MobileAppManifest.filename)
    }

    private nonisolated static func excludedFromReview(_ path: String) -> Bool {
        let parts = path.lowercased().split(separator: "/")
        guard let leaf = parts.last else { return true }
        let privateExtensions: Set<String> = ["p12", "pfx", "pem", "key", "mobileprovision", "provisionprofile", "jks", "keystore"]
        return parts.contains { $0.hasPrefix(".") || ["build", "deriveddata", "node_modules", "target"].contains($0) } ||
            privateExtensions.contains((String(leaf) as NSString).pathExtension) ||
            ["credentials.json", "secrets.json", "google-services.json"].contains(leaf)
    }

    private nonisolated static func acceptsNewFile(_ file: URL) -> Bool {
        let allowed: Set<String> = ["swift", "m", "mm", "c", "cc", "cpp", "h", "hpp", "rs", "zig", "json", "md",
            "txt", "xml", "toml", "yaml", "yml", "plist", "xcconfig", "pbxproj", "strings", "metal", "modulemap",
            "dart", "lua", "go", "ts", "js", "css", "html", "py"]
        return allowed.contains(file.pathExtension.lowercased())
    }

    private nonisolated static func readReviewFile(_ path: String, in root: URL) throws -> (data: Data, mode: String)? {
        let url = try MobileWorkspaceTools.destination(path, in: root)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, (0...2_000_000).contains(size) else { return nil }
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        guard data.count == size else { return nil }
        return (data, (permissions?.intValue ?? 0) & 0o100 == 0 ? "100644" : "100755")
    }

    func reviewDiff(_ change: IDEGitChange, in root: URL) {
        guard let checkout = Self.checkout(in: root) else { return }
        displayedDiff = nil
        runOperation("Reading \(change.path)…") {
            let now = try Self.readReviewFile(change.path, in: root)
            guard now.map({ Self.hash($0.data) }) == change.hash,
                  change.kind == .deleted || now?.mode == change.mode else {
                throw MobileProjectBuildError.invalid("This file changed during review. Refresh local changes.")
            }

            let before: Data
            if let original = change.old {
                guard (original.byteCount ?? 0) <= 120_000 else {
                    self.displayedDiff = IDEGitDiff(file: change.path, lines: nil, detail: "This file is too large for an inline diff.")
                    self.status = "Diff preview is limited to smaller text files."
                    return
                }
                let address = try self.repositoryAddress(checkout.repository)
                let blob = try await self.api(address.prefix + "/git/blobs/" + self.component(original.sha))
                guard let base64 = blob["content"] as? String, blob["encoding"] as? String == "base64",
                      let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
                      Self.hash(data) == original.hash else {
                    throw MobileProjectBuildError.invalid("Could not confirm the base revision for this file.")
                }
                before = data
            } else { before = Data() }

            let after = now?.data ?? Data()
            if before.count <= 120_000, after.count <= 120_000,
               let previous = String(data: before, encoding: .utf8), let updated = String(data: after, encoding: .utf8),
               !previous.contains("\0"), !updated.contains("\0"),
               let lines = MobileGitReview.diff(before: previous, after: updated) {
                let note = if before == after { "File permissions changed; text is unchanged." } else { "\(change.kind.rawValue) · \(lines.filter { $0.prefix == "+" }.count) inserted · \(lines.filter { $0.prefix == "-" }.count) removed" }
                self.displayedDiff = IDEGitDiff(file: change.path, lines: lines, detail: note)
            } else {
                self.displayedDiff = IDEGitDiff(file: change.path, lines: nil, detail: "Binary or large text file. Compare \(before.count) bytes → \(after.count) bytes.")
            }
            self.status = "Diff ready."
        }
    }

    func prepareDraft(in root: URL, paths: Set<String>, message raw: String) throws {
        guard !busy, draftCommit == nil, let checkout = Self.checkout(in: root) else { return }
        let message = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = reviewedChanges.filter { paths.contains($0.path) }
        guard !message.isEmpty, message.utf8.count <= 2_048, !chosen.isEmpty, chosen.count == paths.count,
              chosen.count <= 50, chosen.reduce(0, { $0 + $1.bytes }) <= 8_000_000 else {
            throw MobileProjectBuildError.invalid("Review up to 50 files and 8 MB, and enter a short commit message.")
        }
        let files = try chosen.map { item in
            guard item.old == checkout.files[item.path] else {
                throw MobileProjectBuildError.invalid("This checkout changed. Refresh and review again.")
            }
            let current = try Self.readReviewFile(item.path, in: root)
            if item.kind == .deleted {
                let file = try MobileWorkspaceTools.destination(item.path, in: root)
                guard !FileManager.default.fileExists(atPath: file.path) else {
                    throw MobileProjectBuildError.invalid("\(item.path) is no longer deleted. Refresh the review.")
                }
            } else {
                guard let current, Self.hash(current.data) == item.hash, current.mode == item.mode else {
                    throw MobileProjectBuildError.invalid("\(item.path) changed. Refresh the review.")
                }
            }
            return IDEGitDraft.File(change: item, contents: current?.data)
        }
        try Self.validateStagedAppIcons(files, tracked: Set(checkout.files.keys))
        let draft = IDEGitDraft(id: UUID(), repository: checkout.repository, branch: checkout.branch, base: checkout.commit,
                             message: message, files: files)
        try Self.save(draft, file: "git-draft.json", in: root)
        draftCommit = draft
        status = "Commit prepared locally. Nothing sent to GitHub."
    }

    private nonisolated static func validateStagedAppIcons(_ files: [IDEGitDraft.File], tracked: Set<String>) throws {
        var present = tracked
        var manifests: [String: Data] = [:]
        for file in files {
            if let data = file.contents {
                present.insert(file.change.path)
                if Self.isMobileManifest(file.change.path) { manifests[file.change.path] = data }
            } else {
                present.remove(file.change.path)
            }
        }
        try MobileGitReview.validateStagedAppIcons(manifests: manifests, presentPaths: present)
    }

    func discardDraft(in root: URL) throws {
        guard !busy else { return }
        let url = try Self.metadataFile("git-draft.json", in: root)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        draftCommit = nil
        status = "Prepared commit discarded. Local edits were kept."
    }

    private static func readDraft(in root: URL) throws -> IDEGitDraft? {
        let url = try metadataFile("git-draft.json", in: root)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 12_000_000 else {
            throw MobileProjectBuildError.invalid("This saved commit review exceeds its size limit.")
        }
        return try JSONDecoder().decode(IDEGitDraft.self, from: Data(contentsOf: url))
    }

    func pushDraft(in root: URL, newBranch: String) {
        guard let draft = draftCommit, let checkout = Self.checkout(in: root) else { return }
        runOperation("Checking remote permissions and commit base…") {
            guard self.canWriteGit, draft.repository == checkout.repository, draft.branch == checkout.branch, draft.base == checkout.commit,
                  !draft.files.isEmpty, draft.files.count <= 50, draft.message.utf8.count <= 2_048 else {
                throw MobileProjectBuildError.invalid("Connect a write token and prepare a fresh commit for this checkout.")
            }

            let destination = newBranch.isEmpty ? draft.branch : newBranch
            let creatingBranch = destination != draft.branch
            try MobileGitReview.validateBranch(destination)
            try MobileGitReview.validateBranch(draft.branch)
            let snapshot = try await self.repositoryTree(draft.repository, branch: draft.branch)
            let scope = checkout.scope ?? .init()
            let baseBranch = try await self.api(snapshot.prefix + "/branches/" + self.component(draft.branch))
            let repo = try await self.api(snapshot.prefix)
            let branchHead = (baseBranch["commit"] as? [String: Any])?["sha"] as? String
            guard let defaultBranch = repo["default_branch"] as? String, !defaultBranch.isEmpty else {
                throw MobileProjectBuildError.invalid("Could not verify the default branch. Nothing was pushed.")
            }
            try MobileGitReview.validatePush(baseCommit: draft.base, branchHead: branchHead ?? "",
                isDefaultBranch: defaultBranch == draft.branch,
                isProtected: baseBranch["protected"] as? Bool != false, creatingBranch: creatingBranch)
            guard snapshot.commit == draft.base else {
                throw MobileProjectBuildError.invalid("The remote branch moved. Pull before retrying.")
            }

            var remote: [String: String] = [:]
            for item in snapshot.entries { remote[item.path] = item.sha }
            let rememberedBytes = draft.files.reduce(0) { $0 + ($1.contents?.count ?? 0) }
            guard rememberedBytes <= 8_000_000 else { throw MobileProjectBuildError.invalid("The prepared commit exceeds 8 MB.") }
            var seen: Set<String> = []
            for file in draft.files {
                let change = file.change
                let local = try MobileWorkspaceTools.destination(change.path, in: root)
                let current = try Self.readReviewFile(change.path, in: root)
                guard !Self.excludedFromReview(change.path), seen.insert(change.path.lowercased()).inserted,
                      let path = scope.repositoryPath(change.path), checkout.files[change.path] == change.old,
                      remote[path] == change.old?.sha,
                      ["100644", "100755"].contains(change.mode) else {
                    throw MobileProjectBuildError.invalid("The checked-out base of \(change.path) no longer matches the reviewed file.")
                }
                if let contents = file.contents {
                    guard change.kind != .deleted, let current, Self.hash(contents) == change.hash,
                          Self.hash(current.data) == change.hash, current.mode == change.mode else {
                        throw MobileProjectBuildError.invalid("\(change.path) changed after review. No commit was pushed.")
                    }
                } else {
                    guard change.kind == .deleted, !FileManager.default.fileExists(atPath: local.path) else {
                        throw MobileProjectBuildError.invalid("\(change.path) is no longer deleted. No commit was pushed.")
                    }
                }
            }

            // Recheck before creating remote objects, including any persisted
            // draft prepared by an older version of XTool.
            let tracked = Set(snapshot.entries.lazy.filter(\.isRegular).compactMap { scope.checkoutPath($0.path) })
            try Self.validateStagedAppIcons(draft.files, tracked: tracked)

            var updates: [[String: Any]] = []
            var next = checkout.files
            for (index, file) in draft.files.enumerated() {
                try Task.checkCancellation()
                let change = file.change
                guard let path = scope.repositoryPath(change.path) else {
                    throw MobileProjectBuildError.invalid("Invalid reviewed path.")
                }
                self.status = "Preparing GitHub object \(index + 1)/\(draft.files.count)…"
                if let contents = file.contents, let hash = change.hash {
                    let blob = try await self.api(snapshot.prefix + "/git/blobs", method: "POST", body: [
                        "encoding": "base64", "content": contents.base64EncodedString(),
                    ])
                    guard let sha = blob["sha"] as? String else { throw MobileProjectBuildError.invalid("GitHub did not return a blob ID.") }
                    updates.append(["path": path, "mode": change.mode, "type": "blob", "sha": sha])
                    next[change.path] = Baseline(sha: sha, hash: hash, mode: change.mode, byteCount: contents.count)
                } else {
                    updates.append(["path": path, "mode": change.mode, "type": "blob", "sha": NSNull()])
                    next.removeValue(forKey: change.path)
                }
            }

            let tree = try await self.api(snapshot.prefix + "/git/trees", method: "POST", body: ["base_tree": snapshot.treeSHA, "tree": updates])
            guard let treeID = tree["sha"] as? String else { throw MobileProjectBuildError.invalid("GitHub did not return a tree ID.") }
            let commit = try await self.api(snapshot.prefix + "/git/commits", method: "POST",
                body: ["message": draft.message, "tree": treeID, "parents": [draft.base]])
            guard let commitID = commit["sha"] as? String else { throw MobileProjectBuildError.invalid("GitHub did not return a commit ID.") }
            try Task.checkCancellation()

            let baseRef = draft.branch.split(separator: "/").map { self.component(String($0)) }.joined(separator: "/")
            let latestBase = try await self.api(snapshot.prefix + "/git/ref/heads/" + baseRef)
            guard (latestBase["object"] as? [String: Any])?["sha"] as? String == draft.base else {
                throw MobileProjectBuildError.invalid("The remote branch moved while preparing this commit. Pull and review again.")
            }
            try Task.checkCancellation()
            // No cancellation or force update once advancing the visible ref.
            self.isPublishingRef = true
            defer { self.isPublishingRef = false }
            self.status = "Publishing \(destination)…"
            let encoded = destination.split(separator: "/").map { self.component(String($0)) }.joined(separator: "/")
            do {
                let reference: [String: Any]
                if creatingBranch {
                    reference = try await self.api(snapshot.prefix + "/git/refs", method: "POST",
                                                    body: ["ref": "refs/heads/" + destination, "sha": commitID])
                } else {
                    reference = try await self.api(snapshot.prefix + "/git/refs/heads/" + encoded, method: "PATCH",
                                                    body: ["sha": commitID, "force": false])
                }
                guard (reference["object"] as? [String: Any])?["sha"] as? String == commitID else {
                    throw MobileProjectBuildError.invalid("GitHub did not confirm the new branch head.")
                }
            } catch {
                let refreshed = try? await self.api(snapshot.prefix + "/git/ref/heads/" + encoded)
                guard (refreshed?["object"] as? [String: Any])?["sha"] as? String == commitID else {
                    throw MobileProjectBuildError.invalid("Could not confirm the push to \(destination). Check GitHub before retrying. \(error)")
                }
            }

            self.reviewedChanges = []
            self.reviewedIconsByManifest = [:]
            self.draftCommit = nil
            let pushed = Checkout(repository: checkout.repository, branch: destination, commit: commitID, files: next, scope: scope)
            do {
                try Self.save(pushed, file: "github.json", in: root)
                try FileManager.default.removeItem(at: Self.metadataFile("git-draft.json", in: root))
                self.status = "Pushed \(commitID.prefix(8)) to \(destination)."
            } catch {
                self.status = "Pushed \(commitID.prefix(8)) to \(destination). Reopen that branch to refresh this local snapshot."
            }
        }
    }


    private static func downloadCache(for key: String, fm: FileManager) throws -> URL {
        let directory = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("XToolPendingSnapshots", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let stage = try MobileWorkspaceTools.destination(key, in: directory)
        // Retain at most one other interrupted download.
        let others = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]))?
            .filter { $0.path != stage.path && $0.lastPathComponent.count == 64 && $0.lastPathComponent.allSatisfy(\.isHexDigit) }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return l > r
            } ?? []
        for old in others.dropFirst() { try? fm.removeItem(at: old) }
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        return stage
    }

    private static func metadataFile(_ name: String, in root: URL) throws -> URL {
        let folder = root.appendingPathComponent(".xtool", isDirectory: true)
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: folder.path)) == nil else {
            throw MobileProjectBuildError.invalid("Project metadata path is not a local folder.")
        }
        return try MobileWorkspaceTools.destination(name, in: folder)
    }

    private static func save<T: Encodable>(_ data: T, file: String, in root: URL) throws {
        let url = try metadataFile(file, in: root)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(data).write(to: url, options: .atomic)
    }
}

struct IDEGitHubView: View {
    let projectRoot: URL?
    let prepareMutation: () throws -> Void
    let onOpen: (URL) -> Void
    @ObservedObject var client: IDEGitHubClient

    @AppStorage("githubOAuthClientID") private var clientID = ""
    @XToolState private var tab = "Repositories"
    @XToolState private var repository = ""
    @XToolState private var branch = ""
    @XToolState private var personalToken = ""
    @XToolState private var error = ""
    @XToolState private var inspectedInput: String?
    @XToolState private var branchesInput: String?
    @XToolState private var targetSearch = ""
    @XToolState private var visibleTargets = 32
    @XToolState private var showingSourceControl = false

    private var inspectionMatches: Bool { inspectedInput == repository + "\0" + branch }

    var body: some View {
        VStack(spacing: 0) {
            IDEConnectionBanner(
                title: tab == "Projects" ? "Projects" : "GitHub",
                subtitle: bannerSubtitle,
                symbol: tab == "Projects" ? "square.grid.2x2" : "point.3.connected.trianglepath.dotted",
                connected: tab == "Projects" || !client.account.isEmpty
            )

            Picker("Workspace", selection: $tab) {
                Text("Import").tag("Repositories")
                Text("Projects").tag("Projects")
                Text("Account").tag("Account")
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.bottom, 12)

            Form {
                switch tab {
                case "Projects":
                    IDEProjectManagerView(currentRoot: projectRoot, onOpen: onOpen)
                case "Account":
                    accountSection
                default:
                    repositorySection
                }

                if tab != "Projects" {
                    Section("Activity") {
                        if client.busy {
                            ProgressView(client.status)
                            if !client.isPublishingRef { Button("Cancel") { client.cancel() } }
                        } else {
                            Text(client.status)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        if !client.credentialWarning.isEmpty {
                            Text(client.credentialWarning)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        if !client.lastError.isEmpty {
                            Label(client.lastError, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                                .textSelection(.enabled)
                        }
                        if !error.isEmpty {
                            Text(error)
                                .foregroundStyle(.orange)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(tab == "Projects" ? "Project Manager" : "GitHub")
        .task { await client.restoreAccount() }
        .sheet(isPresented: $showingSourceControl) {
            if let projectRoot { IDEGitReviewView(root: projectRoot, prepareMutation: prepareMutation, client: client) }
        }
    }

    private var bannerSubtitle: String {
        if tab == "Projects" {
            return projectRoot.map { "Current: \($0.lastPathComponent)" } ?? "Manage projects saved on this iPad"
        }
        return client.account.isEmpty
            ? "Import public projects without signing in"
            : "Signed in as @" + client.account
    }

    @ViewBuilder
    private var repositorySection: some View {
        Section {
            TextField("GitHub URL or owner/repository", text: $repository)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            HStack(spacing: 12) {
                TextField("Default branch", text: $branch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Browse branches") {
                    branchesInput = repository
                    client.browseBranches(repository: repository)
                }
                .buttonStyle(.borderless)
            }
            if branchesInput == repository && !client.browsedBranches.isEmpty {
                Picker("Remote branch", selection: $branch) {
                    Text("Default").tag("")
                    if !branch.isEmpty && !client.browsedBranches.contains(branch) { Text(branch).tag(branch) }
                    ForEach(client.browsedBranches, id: \.self) { name in Text(name).tag(name) }
                }
            }
            Button {
                inspectedInput = repository + "\0" + branch
                targetSearch = ""
                visibleTargets = 32
                client.inspect(repository: repository, branch: branch)
            } label: {
                Label("Find build targets", systemImage: "doc.text.magnifyingglass")
            }
            .buttonStyle(.borderedProminent)
            .disabled(client.busy || repository.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if client.account.isEmpty {
                Button("Connect an account for private repositories") { tab = "Account" }
            }
        } header: { Text("GitHub repository") } footer: {
            Text("Inspect any readable branch before choosing what to download. No repository scripts run.")
        }
        .disabled(client.busy)

        if inspectionMatches && !client.repositoryPreview.isEmpty {
            targetResults
        }

        if let root = projectRoot, let checkout = IDEGitHubClient.checkout(in: root) {
            Section {
                Label(checkout.repository, systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.headline)
                Text("\(checkout.branch) · \(checkout.commit.prefix(8))" + (checkout.scope?.directory == "." ? "" : checkout.scope.map { " · " + $0.directory } ?? ""))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                Button("Review local changes & commits") { showingSourceControl = true }
                Button("Pull latest changes") {
                    do {
                        error = ""
                        try prepareMutation()
                        client.perform(repository: checkout.repository, branch: checkout.branch, root: root, completion: onOpen)
                    } catch { self.error = String(describing: error) }
                }
                Button("Browse another branch") {
                    repository = checkout.repository
                    branch = checkout.branch
                    branchesInput = checkout.repository
                    client.browseBranches(repository: checkout.repository)
                }
            } header: { Text("Current workspace") } footer: {
                Text("Opening a different branch makes a separate local copy. Pull stops if it would overwrite a local edit.")
            }
            .disabled(client.busy)
        }
    }

    private var targetResults: some View {
        let query = targetSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = client.candidates.filter { candidate in
            candidate.directory != "." && (query.isEmpty || candidate.directory.localizedCaseInsensitiveContains(query))
        }
        return Section {
            Text(client.repositoryPreview)
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if client.candidates.count > 1 {
                TextField("Search project folders", text: $targetSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: targetSearch) { _ in visibleTargets = 32 }
            }
            if query.isEmpty, let root = client.candidates.first(where: { $0.directory == "." }) {
                candidateRow(root)
            }
            ForEach(Array(matches.prefix(visibleTargets))) { candidate in
                candidateRow(candidate)
            }
            if matches.count > visibleTargets {
                Button("Show \(min(32, matches.count - visibleTargets)) more (\(matches.count) total)") {
                    visibleTargets += 32
                }
                .disabled(client.busy)
            } else if !query.isEmpty && matches.isEmpty {
                Text("No project folders match.").foregroundStyle(.secondary)
            }
        } header: { Text("Project folders") } footer: {
            Text("A filename hint is not a build result. Build Check validates the imported project and explains what to do next.")
        }
    }

    private func candidateRow(_ candidate: MobileGitHubSnapshot.Candidate) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(candidate.directory == "." ? "Repository root" : candidate.directory)
                    .font(.headline)
                Spacer(minLength: 4)
                Text(candidate.kind.rawValue).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            Text(candidate.kind.nextStep).font(.caption).foregroundStyle(.secondary)
            Text("\(candidate.fileCount.formatted()) files · \(ByteCountFormatter.string(fromByteCount: Int64(candidate.importBytes), countStyle: .file))")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if candidate.permitsFolder {
                Button(candidate.oversized == 0 ? "Import this folder" : "Import, skipping \(candidate.oversized) large files") {
                    importSelection(.init(directory: candidate.directory))
                }
                .buttonStyle(.bordered)
            } else {
                Text(candidate.hasSpecialFiles ? "This folder has links or submodules." : "This folder exceeds the 2,000-file or 200 MB download budget.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if candidate.kind == .mobile {
                Button("Fetch declared app inputs only") {
                    importSelection(.init(directory: candidate.directory, manifestOnly: true))
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 4)
        .disabled(client.busy)
    }

    @ViewBuilder
    private var accountSection: some View {
        if !client.account.isEmpty {
            Section("Connected account") {
                Label("@" + client.account, systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                Button("Sign out", role: .destructive) { client.logout() }
                    .disabled(client.busy)
            }
        }

        Section {
            Label("Connect with a personal access token", systemImage: "key.fill")
                .font(.headline)
            Text("1. Create a fine-grained token on GitHub for these repositories. Use Contents: Read for import, or Contents: Read and write if you’ll publish reviewed commits.")
            Link(
                "Create token on GitHub",
                destination: URL(string: "https://github.com/settings/personal-access-tokens/new")!
            )
            Text("2. Copy the token, return here and paste it below. Use a token, not your GitHub password.")
            SecureField("Paste GitHub token", text: $personalToken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Connect GitHub") {
                Task {
                    await client.connectToken(personalToken)
                    if client.lastError.isEmpty {
                        personalToken = ""
                        tab = "Repositories"
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(client.busy || personalToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } footer: {
            Text("Saved on this iPad in Keychain. Private organization repositories may require organization approval.")
        }

        Section("Other options") {
            Button("Continue with public repositories") {
                client.usePublicAccess()
                tab = "Repositories"
            }
            .disabled(client.busy)

            DisclosureGroup("Advanced: OAuth device sign-in") {
                Text("Requires your own registered GitHub OAuth app with Device Flow enabled. A GitHub username is not a client ID.")
                    .font(.caption)
                Link("Register an OAuth app", destination: URL(string: "https://github.com/settings/developers")!)
                TextField("OAuth client ID", text: $clientID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Get sign-in code") { client.login(clientID: clientID) }
                    .disabled(client.busy || clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !client.userCode.isEmpty {
                Text(client.userCode)
                    .font(.title.monospaced())
                    .textSelection(.enabled)
                if let url = client.verificationURL {
                    Link("Open GitHub to enter this code", destination: url)
                }
                Text("Return here after approving. You can close this panel while sign-in finishes.")
                    .font(.caption)
            }
        }
    }

    private func importSelection(_ scope: MobileGitHubSnapshot.Scope) {
        do {
            error = ""
            try prepareMutation()
            client.importCandidate(scope, completion: onOpen)
        } catch {
            self.error = String(describing: error)
        }
    }
}
