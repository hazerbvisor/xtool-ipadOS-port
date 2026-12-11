import Foundation

/// Validates first-class prebuilt inputs without loading their code or invoking an external tool.
enum MobileNativeArtifacts {
    static func resolve(
        _ artifacts: [MobileAppManifest.NativeArtifact]?,
        root: URL,
        deploymentTarget: String
    ) throws -> [URL] {
        var seen: Set<URL> = []
        return try (artifacts ?? []).map { artifact in
            let url = try MobileProjectPaths.input(artifact.path, root: root)
            func problem(_ message: String) -> MobileProjectBuildError {
                .invalid("Native artifact \(artifact.path) (\(artifact.language.rawValue)): \(message)")
            }
            guard seen.insert(url).inserted else { throw problem("duplicate input") }
            let suffix = url.pathExtension.lowercased()
            guard ["a", "o"].contains(suffix),
                  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw problem("expected a regular .a archive or .o object")
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let minimum = try MachODeviceInput.validate(data, archive: suffix == "a", error: problem)
            let components = deploymentTarget.split(separator: ".").compactMap { UInt32($0) }
            guard (2...3).contains(components.count), components[0] <= 0xffff,
                  components.dropFirst().allSatisfy({ $0 <= 0xff }) else {
                throw problem("cannot compare deployment target \(deploymentTarget)")
            }
            let deployment = components[0] << 16 | components[1] << 8 | (components.count == 3 ? components[2] : 0)
            guard minimum <= deployment else {
                throw problem("requires iOS \(minimum >> 16).\((minimum >> 8) & 255).\(minimum & 255), above deployment target \(deploymentTarget)")
            }
            return url
        }
    }

    private enum MachODeviceInput {
        typealias Failure = (String) -> MobileProjectBuildError

        static func validate(_ bytes: Data, archive: Bool, error: Failure) throws -> UInt32 {
            if !archive { return try object(bytes, range: 0..<bytes.count, error: error) }

            guard bytes.prefix(8).elementsEqual("!<arch>\n".utf8) else {
                throw error("expected a regular static archive; thin and universal archives are not supported")
            }
            var cursor = 8
            var minimum: UInt32 = 0
            var foundObject = false
            while cursor < bytes.count {
                guard bytes.count - cursor >= 60, bytes[cursor + 58] == 0x60, bytes[cursor + 59] == 0x0a,
                      let size = Int(ascii(bytes, (cursor + 48)..<(cursor + 58))),
                      size >= 0, size <= bytes.count - cursor - 60 else {
                    throw error("malformed archive member header or size")
                }
                var name = ascii(bytes, cursor..<(cursor + 16))
                var start = cursor + 60
                let end = start + size
                if name.hasPrefix("#1/") {
                    guard let nameSize = Int(name.dropFirst(3)), nameSize > 0, nameSize <= size else {
                        throw error("malformed BSD archive member name")
                    }
                    name = ascii(bytes, start..<(start + nameSize))
                    start += nameSize
                }
                let indexNames = ["/", "//", "/SYM64/", "__.SYMDEF", "__.SYMDEF SORTED",
                                  "__.SYMDEF_64", "__.SYMDEF_64 SORTED"]
                if !indexNames.contains(name) {
                    minimum = max(minimum, try object(bytes, range: start..<end) {
                        error("member \(name): \($0)")
                    })
                    foundObject = true
                }
                if size % 2 != 0 {
                    guard end < bytes.count, bytes[end] == 0x0a else {
                        throw error("malformed archive member padding")
                    }
                }
                cursor = end + size % 2
            }
            guard foundObject else { throw error("archive has no Mach-O objects") }
            return minimum
        }

        private static func object(_ bytes: Data, range: Range<Int>, error: Failure) throws -> UInt32 {
            let start = range.lowerBound
            guard range.count >= 32, u32(bytes, start) == 0xfeedfacf,
                  u32(bytes, start + 4) == 0x0100000c,
                  (u32(bytes, start + 8) & 0x00ffffff) <= 1,
                  u32(bytes, start + 12) == 1 else {
                throw error("expected a regular arm64 Mach-O object, not ELF, arm64e, a dylib, or a universal binary")
            }
            let commands = Int(u32(bytes, start + 16))
            let commandSize = Int(u32(bytes, start + 20))
            guard commandSize <= range.count - 32, commands <= commandSize / 8 else {
                throw error("malformed Mach-O load commands")
            }
            var cursor = start + 32
            let end = cursor + commandSize
            var foundPlatform = false
            var minimum: UInt32 = 0
            for _ in 0..<commands {
                guard end - cursor >= 8 else { throw error("truncated Mach-O load command") }
                let cmd = u32(bytes, cursor)
                let size = Int(u32(bytes, cursor + 4))
                guard size >= 8, size % 8 == 0, size <= end - cursor else {
                    throw error("malformed Mach-O load command size")
                }
                switch cmd {
                case 0x32: // LC_BUILD_VERSION
                    guard size >= 24, u32(bytes, cursor + 8) == 2 else {
                        throw error("object was not built for an iOS device (simulator and Mac Catalyst do not count)")
                    }
                    foundPlatform = true
                    minimum = max(minimum, u32(bytes, cursor + 12))
                case 0x25: // LC_VERSION_MIN_IPHONEOS; legacy arm64 iOS object
                    guard size == 16 else { throw error("malformed iOS version load command") }
                    foundPlatform = true
                    minimum = max(minimum, u32(bytes, cursor + 8))
                case 0x24, 0x2f, 0x30: // Legacy macOS, tvOS, watchOS
                    throw error("object was not built for an iOS device")
                default: break
                }
                cursor += size
            }
            guard cursor == end, foundPlatform else { throw error("missing iOS device platform metadata") }
            return minimum
        }

        private static func u32(_ bytes: Data, _ at: Int) -> UInt32 {
            UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
        }

        private static func ascii(_ bytes: Data, _ range: Range<Int>) -> String {
            let slice = bytes[range]
            return String(decoding: slice.prefix(while: { $0 != 0 }), as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
        }
    }
}

/// Shared native source handling for apps and extensions.
struct MobileClangProjectSource {
    let url: URL
    let language: String

    init?(_ url: URL) {
        switch url.pathExtension {
        case "c": language = "c"
        case "m": language = "objective-c"
        case "mm", "M": language = "objective-c++"
        case "C", "cc", "cp", "cpp", "CPP", "c++", "cxx": language = "c++"
        default: return nil
        }
        self.url = url
    }

    func frontendArguments(
        triple: String, deploymentTarget: String, sdk: MobileSwiftSDKConfiguration,
        moduleCache: URL, moduleMaps: [URL]
    ) -> [String] {
        var args = [
            "-triple", triple,
            "-emit-obj",
            "-x", language,
            "-isysroot", sdk.sdkURL.path,
            "-mrelocation-model", "pic",
            "-pic-level", "2",
            "-fblocks",
            // Match the driver compatibility macros required by Apple's SDK headers.
            "-fgnuc-version=4.2.1",
            "-O0",
        ]
        if language.contains("++") {
            // libc++ wrappers use include_next; keep them ahead of the builtin/SDK C headers.
            args += [
                "-std=c++17", "-fcxx-exceptions", "-fexceptions",
                "-internal-isystem", sdk.sdkURL.appendingPathComponent("usr/include/c++/v1").path,
            ]
        }
        if let clang = sdk.clangBuiltinHeaders {
            args += [
                "-resource-dir", clang.deletingLastPathComponent().path,
                "-internal-isystem", clang.path,
            ]
        }
        args += [
            "-internal-isystem", sdk.sdkURL.appendingPathComponent("usr/include").path,
            "-iframework", sdk.sdkURL.appendingPathComponent("System/Library/Frameworks").path,
        ]
        if language.hasPrefix("objective-c") {
            args += [
                "-fobjc-runtime=ios-\(deploymentTarget)", "-fobjc-arc",
                "-fmodules", "-fimplicit-module-maps",
                "-fmodules-cache-path=\(moduleCache.appendingPathComponent("NativeClang").path)",
            ]
            args += moduleMaps.map { "-fmodule-map-file=\($0.path)" }
        }
        return args
    }
}
