import Foundation

enum RustudioKitImportChecks {
    static func run(in root: URL) throws {
        let fm = FileManager.default
        let source = root.appendingPathComponent("Rustudio-XTool")
        let relative = MobileWorkspaceImport.rustudioLibraryPath
        let library = source.appendingPathComponent(relative)
        let projects = root.appendingPathComponent("Projects")
        try fm.createDirectory(at: library.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"schemaVersion":1,"name":"Rustudio","bundleIdentifier":"org.example.rustudio","deploymentTarget":"17.0",
         "executableTarget":"Rustudio","targets":[{"name":"Rustudio","sources":["App.swift"]}],
         "nativeArtifacts":[{"language":"rust","path":"\(relative)"}]}
        """.utf8).write(to: source.appendingPathComponent(MobileAppManifest.filename))
        try Data("struct Fixture {}\n".utf8).write(to: source.appendingPathComponent("App.swift"))

        // A small Mach-O header inside a sparse archive with a logical size
        // just over the regular workspace limit. No production binary needed.
        let memberBytes = MobileWorkspaceImport.maxFile
        let member = "device.o/       0           0     0     644     \(memberBytes)  "
        var start = Data(("!<arch>\n" + member).utf8)
        start.append(contentsOf: [0x60, 0x0a])
        try expect(start.count == 68, "fixture has a valid static archive member header")
        let words: [UInt32] = [0xfeedfacf, 0x0100000c, 0, 1, 1, 24, 0, 0, 0x32, 24, 2, 17 << 16, 17 << 16, 0]
        for word in words {
            var little = word.littleEndian
            withUnsafeBytes(of: &little) { start.append(contentsOf: $0) }
        }
        try start.write(to: library)
        let writer = try FileHandle(forWritingTo: library)
        let size = 68 + memberBytes
        try writer.seek(toOffset: UInt64(size - 1))
        try writer.write(contentsOf: Data([0x58]))
        try writer.close()

        let copied = try MobileWorkspaceImport.copyFolder(source, to: projects)
        try checkLibrary(at: copied)
        let zip = root.appendingPathComponent("Rustudio-XTool.zip")
        try zipFixture(zip, from: source, library: relative, zipMethod: "ZIP_STORED")
        let expanded = try MobileWorkspaceImport.expandZIP(zip, to: projects)
        try checkLibrary(at: expanded)
        let oldZIP = root.appendingPathComponent("OldRustudio.zip")
        try zipFixture(oldZIP, from: source, library: relative, zipMethod: "ZIP_DEFLATED")
        try rejects("Extract it in Files") {
            _ = try MobileWorkspaceImport.expandZIP(oldZIP, to: projects)
        }
        let ordinary = source.appendingPathComponent("Ordinary.a")
        try fm.moveItem(at: library, to: ordinary)
        try rejects("64 MiB file limit at Ordinary.a") {
            _ = try MobileWorkspaceImport.copyFolder(source, to: projects)
        }
        let ordinaryZIP = root.appendingPathComponent("Ordinary.zip")
        try zipFixture(ordinaryZIP, from: source, library: ordinary.lastPathComponent, zipMethod: "ZIP_DEFLATED")
        try rejects("64 MiB file limit at Rustudio-XTool/Ordinary.a") {
            _ = try MobileWorkspaceImport.expandZIP(ordinaryZIP, to: projects)
        }
        print("PASS: stored Rustudio kit archive over 64 MiB (ZIP and Files folder), safe fallback for older kits, ordinary limits preserved")

        func checkLibrary(at project: URL) throws {
            let manifest = try MobileAppManifest.load(from: project)
            let resolved = try MobileNativeArtifacts.resolve(manifest.nativeArtifacts, root: project,
                                                              deploymentTarget: manifest.deploymentTarget)
            let exported = project.appendingPathComponent(relative)
            let reader = try FileHandle(forReadingFrom: exported)
            defer { try? reader.close() }
            let savedSize = try reader.seekToEnd()
            try reader.seek(toOffset: UInt64(size - 1))
            let byte = try reader.read(upToCount: 1)
            try expect(resolved.count == 1 && savedSize == size && byte == Data([0x58]), "copied bytes are intact, and native input resolves")
        }
    }

    private static func expect(_ value: @autoclosure () -> Bool, _ detail: String) throws {
        guard value() else { throw MobileProjectBuildError.invalid("Rustudio kit test: " + detail) }
    }

    private static func rejects(_ message: String, _ body: () throws -> Void) throws {
        do { try body() }
        catch { try expect(String(describing: error).contains(message), "expected \(message); got \(error)"); return }
        throw MobileProjectBuildError.invalid("Rustudio kit test: should reject \(message)")
    }

    private static func zipFixture(_ output: URL, from folder: URL, library: String, zipMethod: String) throws {
        // Python is already a dependency of scripts/test-mobile-project.sh.
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        command.arguments = ["python3", "-c", """
            import pathlib, sys, zipfile
            root, output, library, method = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
            with zipfile.ZipFile(output, 'w') as archive:
                for name in ('xtool-mobile.json', 'App.swift', library):
                    archive.write(root / name, 'Rustudio-XTool/' + name,
                                  compress_type=getattr(zipfile, method) if name == library else zipfile.ZIP_STORED)
            """, folder.path, output.path, library, zipMethod]
        try command.run()
        command.waitUntilExit()
        try expect(command.terminationStatus == 0, "write ZIP fixture")
    }
}
