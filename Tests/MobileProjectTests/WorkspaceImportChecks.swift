import Foundation

enum WorkspaceImportChecks {
    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw MobileProjectBuildError.invalid("Workspace import test: " + message) }
    }

    static func run(in root: URL) throws {
        let fm = FileManager.default
        let source = root.appendingPathComponent("SourceApp")
        let projects = root.appendingPathComponent("Projects")
        try fm.createDirectory(at: source.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        let manifest = Data("""
        {"schemaVersion":1,"name":"Demo","bundleIdentifier":"org.example.demo","deploymentTarget":"17.0",
         "executableTarget":"Demo","targets":[{"name":"Demo","sources":["Sources/App.swift"]}],
         "resources":[{"path":"Asset/hello.txt","destination":"hello.txt"}]}
        """.utf8)
        let swift = Data("struct Sample {}\n".utf8)
        let asset = Data("Sample file\n".utf8)
        try manifest.write(to: source.appendingPathComponent("xtool-mobile.json"))
        try swift.write(to: source.appendingPathComponent("Sources/App.swift"))
        try fm.createDirectory(at: source.appendingPathComponent("Asset"), withIntermediateDirectories: true)
        try asset.write(to: source.appendingPathComponent("Asset/hello.txt"))
        try fm.createDirectory(at: source.appendingPathComponent(".build"), withIntermediateDirectories: true)
        try Data([0]).write(to: source.appendingPathComponent(".build/cached"))

        let imported = try MobileWorkspaceImport.copyFolder(source, to: projects)
        try check(imported != source && imported.deletingLastPathComponent().path == projects.path, "a folder is imported as a separate copy")
        let importedSource = try Data(contentsOf: imported.appendingPathComponent("Sources/App.swift"))
        try check(importedSource == swift && !fm.fileExists(atPath: imported.appendingPathComponent(".build").path), "only project data copied")
        try check(fm.fileExists(atPath: source.appendingPathComponent(".build/cached").path), "original folder unchanged")

        let archive = root.appendingPathComponent("DemoArchive.zip")
        try storedZIP([
            ("Demo/xtool-mobile.json", manifest),
            ("Demo/Sources/App.swift", swift),
            ("Demo/Asset/hello.txt", asset),
            ("__MACOSX/.DS_Store", Data()),
        ]).write(to: archive)
        let expanded = try MobileWorkspaceImport.expandZIP(archive, to: projects)
        try MobileProject(root: expanded).validate()
        let expandedSource = try Data(contentsOf: expanded.appendingPathComponent("Sources/App.swift"))
        try check(expandedSource == swift && expanded.lastPathComponent == "DemoArchive", "stored ZIP unwrapped into managed workspace")
        try check(fm.fileExists(atPath: archive.path), "ZIP left unchanged")

        let suite = "XToolWorkspaceImportTests-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw MobileProjectBuildError.invalid("Cannot create isolated preferences.")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MobileWorkspacePreferences(projectsDirectory: projects, defaults: defaults)
        let picked = imported.appendingPathComponent("Sources")
        let date = Date(timeIntervalSince1970: 10)
        store.recordOpen(imported, now: date)
        store.recordTarget(picked, in: imported)
        store.recordSDK("iPhoneOS27.1.sdk", in: imported)
        let restored = MobileWorkspacePreferences(projectsDirectory: projects, defaults: defaults)
        try check(restored.entry(for: imported)?.lastOpened == date, "recent survives store recreation")
        try check(restored.preferredTarget(in: imported)?.path == picked.path, "target restored")
        try check(restored.entry(for: imported)?.sdk == "iPhoneOS27.1.sdk", "SDK restored")
        let renamed = projects.appendingPathComponent("MyProject")
        try fm.moveItem(at: imported, to: renamed)
        store.rename(imported, to: renamed)
        try check(store.entry(for: imported) == nil && store.preferredTarget(in: renamed)?.lastPathComponent == "Sources", "recents follow project rename")

        typealias Tree = MobileGitHubSnapshot
        func file(_ path: String) -> Tree.Blob { .init(path: path, sha: "example", mode: "100644", size: 64) }
        let unrelated = (0..<3_063).map { file("Unrelated/S\( $0 ).rs") }
        let tree = unrelated + [file("Cargo.toml"), file("apps/ios.v2/xtool-mobile.json"), file("apps/ios.v2/Sources/App.swift"),
                                file("apps/ios.v2/Asset/hello.txt"), file("apps/ios.v2/Notes.md")]
        let targets = Tree.candidates(in: tree)
        try check(tree.count == 3_068 && targets.contains(where: { $0.directory == "." && $0.kind == .rust && !$0.permitsFolder }),
                  "3,068-entry tree can be inspected without asserting Cargo builds on-device")
        let scope = Tree.Scope(directory: "apps/ios.v2")
        try check(targets.first?.directory == scope.directory && targets.first?.permitsFolder == true, "mobile folder prioritized and selectable")
        let selected = try Tree.selectedFiles(in: tree, scope: scope)
        try check(Set(selected.compactMap { scope.checkoutPath($0.path) }) == ["xtool-mobile.json", "Sources/App.swift", "Asset/hello.txt", "Notes.md"],
                  "folder import schedules only its own files and keeps relative paths")
        let sparse = Tree.Scope(directory: scope.directory, manifestOnly: true)
        let inputs = try Tree.selectedFiles(in: tree, scope: sparse, manifest: manifest)
        try check(Set(inputs.compactMap { sparse.checkoutPath($0.path) }) == ["xtool-mobile.json", "Sources/App.swift", "Asset/hello.txt"],
                  "sparse plan skips unrelated files and preserves declared resources")
        let whole = try? Tree.selectedFiles(in: tree, scope: .init())
        try check(whole == nil, "oversized full checkout remains disabled")

        let diff = MobileGitReview.diff(before: "First\nOld\nLast", after: "First\nNew\nLast")
        try check(diff?.map(\.prefix) == [" ", "-", "+", " "] && diff?.map(\.text) == ["First", "Old", "New", "Last"],
                  "text diff identifies actual additions and deletions")
        try MobileGitReview.validateBranch("feature/new-import")
        let stale: Void? = try? MobileGitReview.validatePush(baseCommit: "previous", branchHead: "moved", isDefaultBranch: false,
                                                             isProtected: false, creatingBranch: false)
        let protected: Void? = try? MobileGitReview.validatePush(baseCommit: "previous", branchHead: "previous", isDefaultBranch: true,
                                                                 isProtected: false, creatingBranch: false)
        try check(stale == nil && protected == nil, "stale and default branch pushes stop before network mutation")
        try MobileGitReview.validatePush(baseCommit: "previous", branchHead: "previous", isDefaultBranch: true,
                                         isProtected: false, creatingBranch: true)
        print("PASS: folder and ZIP copies, persisted target and SDK, 3,068-file target discovery, sparse inputs, diff, push safeguards")
    }

    // Generate an ordinary stored ZIP for a portable fixture. Deflate is tested
    // with Compression on Apple hosts, not required for this Linux fixture.
    private static func storedZIP(_ files: [(String, Data)]) -> Data {
        var data = Data(), directory = Data()
        func u16(_ value: UInt16, to bytes: inout Data) {
            bytes.append(UInt8(truncatingIfNeeded: value)); bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        }
        func u32(_ value: UInt32, to bytes: inout Data) {
            u16(UInt16(truncatingIfNeeded: value), to: &bytes); u16(UInt16(truncatingIfNeeded: value >> 16), to: &bytes)
        }
        func crc32(_ data: Data) -> UInt32 {
            var value: UInt32 = 0xffff_ffff
            for byte in data {
                value ^= UInt32(byte)
                for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 0 ? 0 : 0xedb8_8320) }
            }
            return ~value
        }
        for (path, file) in files {
            let name = Data(path.utf8), offset = UInt32(data.count), size = UInt32(file.count), crc = crc32(file)
            u32(0x04034b50, to: &data)
            for field: UInt16 in [20, 0x0800, 0, 0, 0] { u16(field, to: &data) }
            for field in [crc, size, size] { u32(field, to: &data) }
            u16(UInt16(name.count), to: &data); u16(0, to: &data)
            data.append(name); data.append(file)
            u32(0x02014b50, to: &directory)
            for field: UInt16 in [0x0314, 20, 0x0800, 0, 0, 0] { u16(field, to: &directory) }
            for field in [crc, size, size] { u32(field, to: &directory) }
            for field: UInt16 in [UInt16(name.count), 0, 0, 0, 0] { u16(field, to: &directory) }
            u32(0o100644 << 16, to: &directory); u32(offset, to: &directory); directory.append(name)
        }
        let start = UInt32(data.count)
        data.append(directory)
        u32(0x06054b50, to: &data)
        for field: UInt16 in [0, 0, UInt16(files.count), UInt16(files.count)] { u16(field, to: &data) }
        u32(UInt32(directory.count), to: &data); u32(start, to: &data); u16(0, to: &data)
        return data
    }
}
