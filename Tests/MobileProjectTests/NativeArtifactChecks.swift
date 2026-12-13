import Foundation

enum NativeArtifactChecks {
    static func run(in root: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        func object(platform: UInt32 = 2, arch: UInt32 = 0x0100000c,
                    subtype: UInt32 = 0, minimum: UInt32 = 16 << 16) -> Data {
            let words: [UInt32] = [0xfeedfacf, arch, subtype, 1, 1, 24, 0, 0, 0x32, 24, platform, minimum, minimum, 0]
            return words.reduce(into: Data()) { result, word in
                var littleEndian = word.littleEndian
                withUnsafeBytes(of: &littleEndian) { result.append(contentsOf: $0) }
            }
        }
        func member(name: String, bytes: Data) -> Data {
            func field(_ value: String, _ size: Int) -> String {
                value + String(repeating: " ", count: size - value.utf8.count)
            }
            let header = field(name, 16) + field("0", 12) + field("0", 6) + field("0", 6)
                + field("644", 8) + field(String(bytes.count), 10) + String(decoding: [0x60, 0x0a], as: UTF8.self)
            return Data(header.utf8) + bytes + (bytes.count.isMultiple(of: 2) ? Data() : Data([0x0a]))
        }
        func resolve(_ path: String) throws -> [URL] {
            try MobileNativeArtifacts.resolve([.init(language: .rust, path: path)], root: root, deploymentTarget: "16.0")
        }
        func reject(_ name: String, _ description: String) throws {
            do {
                _ = try resolve(name)
                throw Failure.unexpected("accepted \(name)")
            } catch MobileProjectBuildError.invalid(let message) {
                guard message.contains(description) else { throw Failure.unexpected(message) }
            }
        }

        let knownExtensions = ["c": "c", "C": "c++", "cp": "c++", "c++": "c++", "m": "objective-c", "M": "objective-c++"]
        for (suffix, language) in knownExtensions {
            guard MobileClangProjectSource(root.appendingPathComponent("source.\(suffix)"))?.language == language else {
                throw Failure.unexpected("wrong compiler language for .\(suffix)")
            }
        }
        guard MobileClangProjectSource(root.appendingPathComponent("source.rs")) == nil else {
            throw Failure.unexpected("Rust source is not an on-device Clang input")
        }

        try object().write(to: root.appendingPathComponent("zig.o"))
        let archive = Data("!<arch>\n".utf8)
        let symbolTable = member(name: "#1/10", bytes: Data("__.SYMDEF\0".utf8) + Data([0]))
        let longName = Data("a_long_member_name.o".utf8)
        let archiveObject = member(name: "#1/\(longName.count)", bytes: longName + object())
        try (archive + symbolTable + archiveObject).write(to: root.appendingPathComponent("librust.a"))
        guard try resolve("zig.o").count == 1, try resolve("librust.a").count == 1 else {
            throw Failure.unexpected("did not resolve device artifact")
        }

        try object(platform: 7).write(to: root.appendingPathComponent("simulator.o"))
        try reject("simulator.o", "not built for an iOS device")
        try (archive + archiveObject + member(name: "wrong.o/", bytes: object(platform: 1)))
            .write(to: root.appendingPathComponent("mixed.a"))
        try reject("mixed.a", "member wrong.o/")
        try object(subtype: 2).write(to: root.appendingPathComponent("arm64e.o"))
        try reject("arm64e.o", "expected a regular arm64 Mach-O object")
        try object(minimum: 17 << 16 | 1 << 8).write(to: root.appendingPathComponent("newer.o"))
        try reject("newer.o", "requires iOS 17.1.0")
        try Data("!<thin>\n".utf8).write(to: root.appendingPathComponent("thin.a"))
        try reject("thin.a", "thin and universal")
        try (archive + Data([0])).write(to: root.appendingPathComponent("truncated.a"))
        try reject("truncated.a", "malformed archive member")
        try reject("../escape.o", "project-relative")
        let manifest = """
        { "schemaVersion":1, "name":"Demo", "bundleIdentifier":"org.example.demo",
          "deploymentTarget":"16.0", "executableTarget":"Demo",
          "targets":[{"name":"Demo","sources":["Demo.swift"]}],
          "nativeArtifacts":[{"language":"rust","path":"librust.a"},{"language":"zig","path":"simulator.o"}] }
        """
        try Data(manifest.utf8).write(to: root.appendingPathComponent(MobileAppManifest.filename))
        let report = try MobileLibraryCompatibility.report(in: root)
        guard report.map(\.status) == [.compatible, .incompatible], report.last?.detail.contains("iOS device") == true else {
            throw Failure.unexpected("library compatibility report failed: \(report)")
        }
    }

    enum Failure: Error {
        case unexpected(String)
    }
}
