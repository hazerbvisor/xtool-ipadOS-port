import Foundation

enum HostAndSwiftPMChecks {
    static func run(in root: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        func require(_ value: @autoclosure () -> Bool, _ reason: String) throws {
            if !value() { throw MobileProjectBuildError.invalid("Host / SwiftPM test: " + reason) }
        }
        func json(_ values: [String: Any], _ name: String) throws {
            try JSONSerialization.data(withJSONObject: values).write(to: root.appendingPathComponent(name))
        }

        let log = Data("test".utf8)
        let logURL = root.appendingPathComponent("build.log")
        try log.write(to: logURL)
        let checksum = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
        func makeHostResult(_ file: String) throws {
            try json(["schemaVersion": 1, "sourceRevision": String(repeating: "a", count: 40),
                      "workflow": "xcode", "files": [["kind": "buildLog", "name": file,
                      "byteCount": log.count, "sha256": checksum]]], MobileHostArtifactBundle.manifestName)
        }
        try makeHostResult("build.log")
        let result = try MobileHostArtifactBundle.load(from: root)
        try result.verifyFiles()
        try require(result.manifest.files.first?.kind == .buildLog, "log role")
        try Data("fail".utf8).write(to: logURL)
        var rejected = false
        do { try result.verifyFiles() }
        catch { rejected = String(describing: error).contains("SHA-256 mismatch") }
        try require(rejected, "equal-size tampered payload rejected")
        try makeHostResult("../build.log")
        rejected = false
        do { _ = try MobileHostArtifactBundle.load(from: root) } catch { rejected = true }
        try require(rejected, "escaping manifest path rejected")

        let package = root.appendingPathComponent("Package.swift")
        try Data("// .plugin(name: \"NotAPlugin\")\nlet x = \".macro(name: foo)\"".utf8).write(to: package)
        try require(!MobileSwiftPMPreparation.inspect(in: root).declaresPluginsOrMacros, "strings/comments are not a macro")
        let unprepared = MobileBuildCheck.inspect(in: root)
        let unpreparedReport = MobileBuildDoctor.check(entry: unprepared, toolchain: nil, engine: nil)
        try require(unprepared.route == .setup && unpreparedReport.status == .needsHost
                    && unpreparedReport.findings.first?.action == .prepareOnHost,
                    "unlocked SwiftPM app has the host preparation action")
        try log.write(to: root.appendingPathComponent("Package.resolved"))
        let locked = MobileBuildCheck.inspect(in: root)
        let lockedReport = MobileBuildDoctor.check(entry: locked, toolchain: nil, engine: nil)
        try require(locked.route == .setup && lockedReport.status == .needsHost
                    && lockedReport.findings.first?.action == .prepareOnHost,
                    "package lock still requires a prepared graph and a host action")
        try Data("targets: [.macro(name: \"MacroTool\")]".utf8).write(to: package)
        try require(MobileSwiftPMPreparation.inspect(in: root).declaresPluginsOrMacros, "real macro requires host")
        try require(MobileBuildCheck.discover(in: root).first?.route == .host, "Build Check routes the plugin to a host")
        try json(["schemaVersion": 1, "product": "Demo", "swiftVersion": "Swift 6.4.3",
                  "pinCount": 1, "pinsSHA256": checksum], MobileSwiftPMPreparation.receiptName)
        let receipt = try MobileSwiftPMPreparation.validateReceipt(in: root)
        try require(receipt?.pinCount == 1, "pin receipt loaded")
        try Data("other lock".utf8).write(to: root.appendingPathComponent("Package.resolved"))
        rejected = false
        do { _ = try MobileSwiftPMPreparation.validateReceipt(in: root) }
        catch { rejected = String(describing: error).contains("pins changed") }
        try require(rejected, "modified lock cannot silently reuse prepared sources")
        print("PASS: host artifact integrity and SwiftPM frozen pin diagnostics")
    }
}
