import Foundation
#if canImport(Compression)
import Compression
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

struct ResolvedMobileBinaryFramework: Sendable {
    let name: String
    let frameworkURL: URL

    var searchPath: URL { frameworkURL.deletingLastPathComponent() }

    /// Static XCFramework slices are linked into the app. Dylibs also need
    /// their complete runtime bundle at the install-name path for dyld.
    func embeddedFiles() throws -> [MobileIPAFile] {
        let fm = FileManager.default
        let root = frameworkURL.resolvingSymlinksInPath().standardizedFileURL
        let binary = root.appendingPathComponent(name)
        guard try binary.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw MobileProjectBuildError.invalid("Missing executable for \(name).framework")
        }
        guard try isDynamic(binary) else { return [] }

        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                         options: [.skipsHiddenFiles]) else {
            throw MobileProjectBuildError.invalid("Cannot read \(name).framework")
        }
        let prefix = root.path + "/"
        let developmentFiles: Set<String> = ["Headers", "PrivateHeaders", "Modules", "_CodeSignature"]
        var files: [MobileIPAFile] = []
        for case let item as URL in walker {
            let values = try item.resourceValues(forKeys: keys)
            if developmentFiles.contains(item.lastPathComponent) {
                if values.isDirectory == true { walker.skipDescendants() }
                continue
            }
            // The ZIP resolver materializes valid framework symlinks on import.
            let canonical = item.resolvingSymlinksInPath().standardizedFileURL
            guard values.isSymbolicLink != true, canonical.path.hasPrefix(prefix) else {
                throw MobileProjectBuildError.invalid("Invalid file in \(name).framework: \(item.lastPathComponent)")
            }
            if values.isRegularFile == true {
                let relative = String(canonical.path.dropFirst(prefix.count))
                files.append(.init(sourceURL: canonical,
                    relativePath: "Frameworks/\(root.lastPathComponent)/\(relative)",
                    isExecutable: item.lastPathComponent == name || fm.isExecutableFile(atPath: item.path)))
            }
        }
        guard files.contains(where: { $0.sourceURL.path == binary.path }) else {
            throw MobileProjectBuildError.invalid("Cannot package the \(name).framework executable")
        }
        return files.sorted { $0.relativePath < $1.relativePath }
    }

    private func isDynamic(_ binary: URL) throws -> Bool {
        let file = try FileHandle(forReadingFrom: binary)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        func invalid() -> MobileProjectBuildError {
            .invalid("\(name).framework does not contain a supported arm64 iOS library")
        }
        func read(_ count: Int, at offset: UInt64) throws -> [UInt8] {
            guard offset <= length, UInt64(count) <= length - offset else { throw invalid() }
            try file.seek(toOffset: offset)
            let bytes = [UInt8](try file.read(upToCount: count) ?? Data())
            guard bytes.count == count else { throw invalid() }
            return bytes
        }
        func word(_ bytes: [UInt8], at offset: Int, count: Int = 4, littleEndian: Bool) -> UInt64 {
            (0..<count).reduce(UInt64(0)) { value, index in
                value | (UInt64(bytes[offset + index]) << (8 * (littleEndian ? index : count - 1 - index)))
            }
        }
        func classify(at offset: UInt64, size: UInt64) throws -> Bool {
            guard size >= 8 else { throw invalid() }
            if try read(8, at: offset).elementsEqual("!<arch>\n".utf8) { return false }
            guard size >= 32 else { throw invalid() }
            let entry = try read(32, at: offset)
            guard word(entry, at: 0, littleEndian: true) == 0xfeedfacf,
                  word(entry, at: 4, littleEndian: true) == 0x0100000c,
                  (word(entry, at: 8, littleEndian: true) & 0xffffff) <= 1 else { throw invalid() }
            switch word(entry, at: 12, littleEndian: true) {
            case 6: return true  // MH_DYLIB
            case 1: return false // MH_OBJECT
            default: throw invalid()
            }
        }

        let header = try read(8, at: 0)
        let magic = word(header, at: 0, littleEndian: false)
        guard [0xcafebabe, 0xcafebabf, 0xbebafeca, 0xbfbafeca].contains(magic) else {
            return try classify(at: 0, size: length)
        }
        let littleEndian = magic == 0xbebafeca || magic == 0xbfbafeca
        let wide = magic == 0xcafebabf || magic == 0xbfbafeca
        let stride = wide ? 32 : 20
        let count = word(header, at: 4, littleEndian: littleEndian)
        guard count <= 64, count * UInt64(stride) <= length - 8 else { throw invalid() }
        for i in 0..<count {
            let entry = try read(stride, at: 8 + i * UInt64(stride))
            guard word(entry, at: 0, littleEndian: littleEndian) == 0x0100000c,
                  (word(entry, at: 4, littleEndian: littleEndian) & 0xffffff) <= 1 else { continue }
            let sizeWidth = wide ? 8 : 4
            let offset = word(entry, at: 8, count: sizeWidth, littleEndian: littleEndian)
            let size = word(entry, at: 8 + sizeWidth, count: sizeWidth, littleEndian: littleEndian)
            guard offset <= length, size <= length - offset else { throw invalid() }
            return try classify(at: offset, size: size)
        }
        throw invalid()
    }
}

enum MobileBinaryFrameworkResolver {
    static func resolve(
        _ specifications: [MobileAppManifest.BinaryFramework],
        cacheDirectory: URL,
        log: @Sendable (String) -> Void = { _ in },
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> [ResolvedMobileBinaryFramework] {
        guard !specifications.isEmpty else { return [] }

        let fm = FileManager.default
        let cacheRoot = cacheDirectory.appendingPathComponent("BinaryFrameworks", isDirectory: true)
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)

        return try specifications.map { specification in
            if isCancelled() { throw CancellationError() }
            let checksum = specification.checksum.lowercased()
            let artifactRoot = cacheRoot.appendingPathComponent("\(checksum)-\(specification.name)", isDirectory: true)
            let marker = artifactRoot.appendingPathComponent("resolved-framework.txt")

            if let relativePath = try? String(contentsOf: marker, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !relativePath.isEmpty {
                let cached = artifactRoot.appendingPathComponent(relativePath).resolvingSymlinksInPath().standardizedFileURL
                if cached.path.hasPrefix(artifactRoot.resolvingSymlinksInPath().standardizedFileURL.path + "/"),
                   cached.lastPathComponent == "\(specification.name).framework",
                   fm.fileExists(atPath: cached.appendingPathComponent(specification.name).path) {
                    log("Binary framework cache hit: \(specification.name)")
                    return ResolvedMobileBinaryFramework(name: specification.name, frameworkURL: cached)
                }
            }

            guard let remoteURL = URL(string: specification.url),
                  remoteURL.scheme?.lowercased() == "https" else {
                throw MobileProjectBuildError.invalid(
                    "Binary framework \(specification.name) has an invalid HTTPS URL"
                )
            }

            let temporary = cacheRoot.appendingPathComponent(".\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: temporary) }

            log("Downloading binary framework: \(specification.name)")
            let archiveData: Data
            do {
                archiveData = try Data(contentsOf: remoteURL)
            } catch {
                throw MobileProjectBuildError.invalid(
                    "Could not download \(specification.name): \(error.localizedDescription)"
                )
            }

            if isCancelled() { throw CancellationError() }
            let actualChecksum = MobileSHA256.hexDigest(archiveData)
            guard actualChecksum == checksum else {
                throw MobileProjectBuildError.invalid(
                    "SHA-256 mismatch for \(specification.name): expected \(checksum), got \(actualChecksum)"
                )
            }
            log("Verified SHA-256: \(specification.name)")

            let extracted = temporary.appendingPathComponent("extracted", isDirectory: true)
            try fm.createDirectory(at: extracted, withIntermediateDirectories: true)
            try MobileZIPExtractor.extract(archiveData, to: extracted)
            if isCancelled() { throw CancellationError() }

            let xcframework = try findXCFramework(in: extracted, fileManager: fm)
            let framework = try selectDeviceFramework(
                in: xcframework,
                expectedName: specification.name,
                fileManager: fm
            )

            // iOS commonly exposes app-container paths through both /var/... and
            // /private/var/.... FileManager enumeration may return the canonical
            // /private/var spelling even when the extraction URL was created from
            // /var, so compare canonical paths while both locations still exist.
            let canonicalExtractedPath = extracted
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            let canonicalFrameworkPath = framework
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            guard canonicalFrameworkPath.hasPrefix(canonicalExtractedPath + "/") else {
                throw MobileProjectBuildError.invalid("Resolved framework escaped extraction root")
            }
            let relative = String(canonicalFrameworkPath.dropFirst(canonicalExtractedPath.count + 1))

            if fm.fileExists(atPath: artifactRoot.path) {
                try fm.removeItem(at: artifactRoot)
            }
            try fm.createDirectory(at: artifactRoot.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: extracted, to: artifactRoot)

            let finalFramework = artifactRoot.appendingPathComponent(relative)
            guard fm.fileExists(atPath: finalFramework.path) else {
                throw MobileProjectBuildError.invalid(
                    "Resolved framework disappeared while caching \(specification.name)"
                )
            }
            try (relative + "\n").write(to: marker, atomically: true, encoding: .utf8)
            log("Resolved arm64 iOS framework: \(specification.name)")
            return ResolvedMobileBinaryFramework(name: specification.name, frameworkURL: finalFramework)
        }
    }

    private static func findXCFramework(in root: URL, fileManager: FileManager) throws -> URL {
        if root.pathExtension.lowercased() == "xcframework" { return root }
        guard let walker = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw MobileProjectBuildError.invalid("Could not inspect extracted binary framework archive")
        }
        var matches: [URL] = []
        for case let item as URL in walker where item.pathExtension.lowercased() == "xcframework" {
            matches.append(item)
            walker.skipDescendants()
        }
        guard matches.count == 1, let result = matches.first else {
            throw MobileProjectBuildError.invalid(
                "Expected exactly one XCFramework in binary archive, found \(matches.count)"
            )
        }
        return result
    }

    private static func selectDeviceFramework(
        in xcframework: URL,
        expectedName: String,
        fileManager: FileManager
    ) throws -> URL {
        let infoURL = xcframework.appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: infoURL)
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let libraries = plist["AvailableLibraries"] as? [[String: Any]] else {
            throw MobileProjectBuildError.invalid("Invalid XCFramework Info.plist for \(expectedName)")
        }

        let candidates = libraries.filter { library in
            guard (library["SupportedPlatform"] as? String) == "ios",
                  let architectures = library["SupportedArchitectures"] as? [String],
                  architectures.contains("arm64") else { return false }
            if let variant = library["SupportedPlatformVariant"] as? String,
               !variant.isEmpty {
                return false
            }
            return true
        }

        guard candidates.count == 1,
              let library = candidates.first,
              let identifier = library["LibraryIdentifier"] as? String,
              let libraryPath = library["LibraryPath"] as? String else {
            throw MobileProjectBuildError.invalid(
                "Could not select one arm64 iOS device slice for \(expectedName)"
            )
        }

        let root = xcframework.standardizedFileURL
        let sliceRoot = xcframework
            .appendingPathComponent(identifier, isDirectory: true)
            .standardizedFileURL
        let libraryURL = sliceRoot
            .appendingPathComponent(libraryPath)
            .standardizedFileURL
        guard libraryURL.path.hasPrefix(root.path + "/"),
              fileManager.fileExists(atPath: libraryURL.path) else {
            throw MobileProjectBuildError.invalid(
                "XCFramework slice for \(expectedName) points to a missing library"
            )
        }

        if libraryURL.pathExtension.lowercased() == "framework" {
            guard libraryURL.lastPathComponent == "\(expectedName).framework",
                  fileManager.fileExists(atPath: libraryURL.appendingPathComponent(expectedName).path) else {
                throw MobileProjectBuildError.invalid("XCFramework does not contain \(expectedName).framework/\(expectedName)")
            }
            return libraryURL
        }

        // SwiftPM binary targets frequently ship static XCFramework slices as a
        // .a plus HeadersPath (for example CArchive/libarchive). The rest of
        // XTool Mobile already understands framework search/link flags, so wrap
        // the selected static archive in a small framework-shaped directory.
        // The binary remains a static archive; this only supplies the standard
        // Framework/Headers layout expected by Clang and LLD.
        if libraryURL.pathExtension.lowercased() == "a" {
            guard let headersPath = library["HeadersPath"] as? String,
                  !headersPath.isEmpty else {
                throw MobileProjectBuildError.invalid(
                    "Static XCFramework slice for \(expectedName) has no HeadersPath"
                )
            }
            let headersURL = sliceRoot
                .appendingPathComponent(headersPath, isDirectory: true)
                .standardizedFileURL
            guard headersURL.path.hasPrefix(sliceRoot.path + "/") else {
                throw MobileProjectBuildError.invalid(
                    "Static XCFramework headers escaped the selected slice for \(expectedName)"
                )
            }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: headersURL.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw MobileProjectBuildError.invalid(
                    "Static XCFramework headers are missing for \(expectedName)"
                )
            }

            let wrapperRoot = sliceRoot.appendingPathComponent("XToolStaticFrameworks", isDirectory: true)
            let framework = wrapperRoot.appendingPathComponent("\(expectedName).framework", isDirectory: true)
            let frameworkBinary = framework.appendingPathComponent(expectedName)
            let frameworkHeaders = framework.appendingPathComponent("Headers", isDirectory: true)

            try fileManager.createDirectory(at: wrapperRoot, withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: framework.path) {
                try fileManager.removeItem(at: framework)
            }
            try fileManager.createDirectory(at: framework, withIntermediateDirectories: true)
            try fileManager.copyItem(at: libraryURL, to: frameworkBinary)
            try fileManager.copyItem(at: headersURL, to: frameworkHeaders)
            return framework
        }

        throw MobileProjectBuildError.invalid(
            "XCFramework slice for \(expectedName) is neither a .framework nor a static .a library"
        )
    }
}

enum MobileZIPExtractor {
    private struct Entry {
        let path: String
        let method: UInt16
        let flags: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
        let externalAttributes: UInt32
        let crc32: UInt32
    }

    static func extract(_ archive: Data, to destination: URL, importingWorkspace: Bool = false) throws {
        // Use Data indexing rather than allocating a second full-size buffer.
        let bytes = archive
        guard let eocd = findEOCD(bytes) else {
            throw MobileProjectBuildError.invalid("Binary framework archive is not a supported ZIP file")
        }

        let disk = Int(read16(bytes, eocd + 4))
        let centralDisk = Int(read16(bytes, eocd + 6))
        let entriesOnDisk = Int(read16(bytes, eocd + 8))
        let entryCount = Int(read16(bytes, eocd + 10))
        let centralSize = Int(read32(bytes, eocd + 12))
        let centralOffset = Int(read32(bytes, eocd + 16))
        guard disk == 0, centralDisk == 0, entriesOnDisk == entryCount,
              centralOffset >= 0, centralSize >= 0,
              centralOffset + centralSize <= bytes.count else {
            throw MobileProjectBuildError.invalid("Multi-disk or ZIP64 binary archives are not supported")
        }

        guard !importingWorkspace || entryCount <= MobileWorkspaceImport.maxEntries else {
            throw MobileProjectBuildError.invalid("ZIP contains too many project files.")
        }
        var entries: [Entry] = []
        entries.reserveCapacity(entryCount)
        var cursor = centralOffset
        var expandedBytes = 0
        var acceptedLargeRustudioLibrary = false
        for _ in 0..<entryCount {
            guard cursor + 46 <= centralOffset + centralSize, read32(bytes, cursor) == 0x02014b50 else {
                throw MobileProjectBuildError.invalid("Corrupt ZIP central directory")
            }
            let flags = read16(bytes, cursor + 8)
            let method = read16(bytes, cursor + 10)
            let compressed = read32(bytes, cursor + 20)
            let uncompressed = read32(bytes, cursor + 24)
            let nameLength = Int(read16(bytes, cursor + 28))
            let extraLength = Int(read16(bytes, cursor + 30))
            let commentLength = Int(read16(bytes, cursor + 32))
            let externalAttributes = read32(bytes, cursor + 38)
            let localOffset = read32(bytes, cursor + 42)
            guard compressed != UInt32.max, uncompressed != UInt32.max, localOffset != UInt32.max else {
                throw MobileProjectBuildError.invalid("ZIP64 binary archives are not supported")
            }
            let end = cursor + 46 + nameLength + extraLength + commentLength
            guard nameLength > 0, end <= centralOffset + centralSize else {
                throw MobileProjectBuildError.invalid("Corrupt ZIP entry metadata")
            }
            let nameData = Data(bytes[(cursor + 46)..<(cursor + 46 + nameLength)])
            guard let name = String(data: nameData, encoding: .utf8) else {
                throw MobileProjectBuildError.invalid("Binary archive contains a non-UTF8 path")
            }
            if importingWorkspace {
                let size = Int(uncompressed)
                guard size <= MobileWorkspaceImport.maxExpanded - expandedBytes else {
                    throw MobileProjectBuildError.invalid("ZIP expands beyond the 512 MiB project limit.")
                }
                if size > MobileWorkspaceImport.maxFile {
                    let relative = MobileWorkspaceImport.rustudioLibraryPath
                    let type = (externalAttributes >> 16) & 0o170000
                    guard !acceptedLargeRustudioLibrary, (type == 0 || type == 0o100000),
                          name == relative || name == "Rustudio-XTool/" + relative else {
                        throw MobileProjectBuildError.invalid("ZIP exceeds the 64 MiB file limit at \(name).")
                    }
                    guard size <= MobileWorkspaceImport.maxRustudioLibrary else {
                        throw MobileProjectBuildError.invalid("The Rustudio static library exceeds 384 MiB.")
                    }
                    guard method == 0, compressed == uncompressed else {
                        throw MobileProjectBuildError.invalid(
                            "This Rustudio kit contains a large compressed library. Extract it in Files and open the Rustudio-XTool folder, or download a newly built kit."
                        )
                    }
                    acceptedLargeRustudioLibrary = true
                }
                expandedBytes += size
            }
            entries.append(
                Entry(
                    path: name,
                    method: method,
                    flags: flags,
                    compressedSize: Int(compressed),
                    uncompressedSize: Int(uncompressed),
                    localHeaderOffset: Int(localOffset),
                    externalAttributes: externalAttributes,
                    crc32: read32(bytes, cursor + 16)
                )
            )
            cursor = end
        }

        let fm = FileManager.default
        let root = destination.standardizedFileURL

        struct DeferredSymlink {
            let path: String
            let output: URL
            let target: URL
        }

        func payloadRange(for entry: Entry) throws -> Range<Int> {
            let local = entry.localHeaderOffset
            guard local + 30 <= bytes.count, read32(bytes, local) == 0x04034b50 else {
                throw MobileProjectBuildError.invalid("Corrupt ZIP local header for \(entry.path)")
            }
            let localNameLength = Int(read16(bytes, local + 26))
            let localExtraLength = Int(read16(bytes, local + 28))
            let dataStart = local + 30 + localNameLength + localExtraLength
            let dataEnd = dataStart + entry.compressedSize
            guard dataStart >= 0, dataEnd <= centralOffset else {
                throw MobileProjectBuildError.invalid("Corrupt ZIP payload for \(entry.path)")
            }

            return dataStart..<dataEnd
        }

        func decodedPayload(for entry: Entry) throws -> Data {
            let compressedData = Data(bytes[try payloadRange(for: entry)])
            let decoded: Data
            switch entry.method {
            case 0:
                decoded = compressedData
            case 8:
                decoded = try inflate(compressedData, expectedSize: entry.uncompressedSize, path: entry.path)
            default:
                throw MobileProjectBuildError.invalid(
                    "Unsupported ZIP compression method \(entry.method) for \(entry.path)"
                )
            }
            guard decoded.count == entry.uncompressedSize,
                  !importingWorkspace || Self.checksum(decoded) == entry.crc32 else {
                throw MobileProjectBuildError.invalid("ZIP size or checksum mismatch for \(entry.path)")
            }
            return decoded
        }

        // Only workspace imports can reach this path, after the central
        // directory has validated the one allowed large, uncompressed library.
        // Write/check it a chunk at a time rather than allocate a second copy.
        func writeLargeStoredPayload(for entry: Entry, to output: URL) throws {
            let range = try payloadRange(for: entry)
            guard range.count == entry.uncompressedSize,
                  fm.createFile(atPath: output.path, contents: nil) else {
                throw MobileProjectBuildError.invalid("Could not create \(entry.path).")
            }
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            var crc = UInt32.max
            var start = range.lowerBound
            while start < range.upperBound {
                try Task.checkCancellation()
                let end = min(start + 1_048_576, range.upperBound)
                let chunk = Data(bytes[start..<end])
                crc = updateChecksum(crc, with: chunk)
                try handle.write(contentsOf: chunk)
                start = end
            }
            guard ~crc == entry.crc32 else {
                throw MobileProjectBuildError.invalid("ZIP checksum mismatch for \(entry.path)")
            }
        }

        var deferredSymlinks: [DeferredSymlink] = []
        var spellings: [String: String] = [:]
        var written: Set<String> = []
        for entry in entries {
            if importingWorkspace { try Task.checkCancellation() }
            guard (entry.flags & 0x0001) == 0 else {
                throw MobileProjectBuildError.invalid("Encrypted ZIP entries are not supported")
            }
            let components = entry.path.split(separator: "/", omittingEmptySubsequences: false)
            guard !entry.path.hasPrefix("/"), !entry.path.contains("\\"),
                  !components.contains(where: { $0 == ".." || $0 == "." }) else {
                throw MobileProjectBuildError.invalid("Unsafe path in binary archive: \(entry.path)")
            }

            let unixMode = UInt16((entry.externalAttributes >> 16) & 0xffff)
            let fileType = unixMode & 0o170000
            let isDirectory = entry.path.hasSuffix("/") || fileType == 0o040000
            let output: URL
            if importingWorkspace {
                guard [0, 0o040000, 0o100000].contains(fileType) else {
                    throw MobileProjectBuildError.invalid("Project ZIPs cannot contain symbolic links or special files.")
                }
                let relative = entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
                if relative.split(separator: "/").contains(where: { MobileWorkspaceImport.ignored(String($0)) }) { continue }
                output = try MobileWorkspaceTools.destination(relative, in: root)
                try MobileWorkspaceImport.recordSpelling(relative, in: &spellings)
                guard written.insert(relative).inserted else {
                    throw MobileProjectBuildError.invalid("Repeated ZIP member: \(relative).")
                }
            } else {
                output = root.appendingPathComponent(entry.path).standardizedFileURL
            }
            guard output.path == root.path || output.path.hasPrefix(root.path + "/") else {
                throw MobileProjectBuildError.invalid("Unsafe path in binary archive: \(entry.path)")
            }

            if fileType == 0o120000 {
                let decoded = try decodedPayload(for: entry)
                guard let targetText = String(data: decoded, encoding: .utf8),
                      !targetText.isEmpty,
                      !targetText.hasPrefix("/"),
                      !targetText.contains("\\") else {
                    throw MobileProjectBuildError.invalid(
                        "Unsafe symlink target in binary framework archive: \(entry.path)"
                    )
                }
                let target = output.deletingLastPathComponent()
                    .appendingPathComponent(targetText)
                    .standardizedFileURL
                guard target.path.hasPrefix(root.path + "/") else {
                    throw MobileProjectBuildError.invalid(
                        "Symlink target escaped binary framework archive: \(entry.path)"
                    )
                }
                deferredSymlinks.append(
                    DeferredSymlink(path: entry.path, output: output, target: target)
                )
                continue
            }

            if isDirectory {
                try fm.createDirectory(at: output, withIntermediateDirectories: true)
                continue
            }

            try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            if importingWorkspace, entry.uncompressedSize > MobileWorkspaceImport.maxFile {
                try writeLargeStoredPayload(for: entry, to: output)
            } else {
                let decoded = try decodedPayload(for: entry)
                try decoded.write(to: output, options: .atomic)
            }

            // Data.write creates regular files with the process default mode
            // (typically 0644), which strips executable bits from framework
            // binaries such as Foo.framework/Foo. Preserve the UNIX permission
            // bits recorded in the ZIP central directory so embedded dynamic
            // frameworks remain installable and loadable on iOS.
            let permissions = importingWorkspace ? (unixMode & 0o100 == 0 ? 0o644 : 0o755) : Int(unixMode & 0o7777)
            if permissions != 0 {
                try fm.setAttributes(
                    [.posixPermissions: permissions],
                    ofItemAtPath: output.path
                )
            }
        }

        // Apple XCFramework release archives commonly preserve framework-layout
        // symlinks (for example Versions/Current). iPadOS project imports do not
        // need those links to remain links, so materialize only archive-internal
        // targets after all regular entries have been extracted. This keeps the
        // path traversal protections above while accepting standard frameworks.
        var pending = deferredSymlinks
        while !pending.isEmpty {
            var unresolved: [DeferredSymlink] = []
            var madeProgress = false

            for link in pending {
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: link.target.path, isDirectory: &isDirectory) else {
                    unresolved.append(link)
                    continue
                }

                try fm.createDirectory(
                    at: link.output.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                if fm.fileExists(atPath: link.output.path) {
                    try fm.removeItem(at: link.output)
                }
                try fm.copyItem(at: link.target, to: link.output)
                madeProgress = true
            }

            guard madeProgress || unresolved.isEmpty else {
                throw MobileProjectBuildError.invalid(
                    "Unresolved symlink in binary framework archive: \(unresolved[0].path)"
                )
            }
            pending = unresolved
        }
    }

    private static let crcTable: [UInt32] = (0..<256).map { value in
        (0..<8).reduce(UInt32(value)) { crc, _ in
            (crc >> 1) ^ ((crc & 1) == 0 ? 0 : 0xedb8_8320)
        }
    }

    private static func checksum(_ data: Data) -> UInt32 {
        ~updateChecksum(UInt32.max, with: data)
    }

    private static func updateChecksum(_ initial: UInt32, with data: Data) -> UInt32 {
        data.withUnsafeBytes { buffer in
            var crc = initial
            for byte in buffer {
                crc = (crc >> 8) ^ crcTable[Int((crc ^ UInt32(byte)) & 0xff)]
            }
            return crc
        }
    }

    private static func findEOCD(_ bytes: Data) -> Int? {
        guard bytes.count >= 22 else { return nil }
        let minimum = max(0, bytes.count - 22 - Int(UInt16.max))
        var index = bytes.count - 22
        while index >= minimum {
            if read32(bytes, index) == 0x06054b50 { return index }
            if index == 0 { break }
            index -= 1
        }
        return nil
    }

    private static func inflate(_ data: Data, expectedSize: Int, path: String) throws -> Data {
        guard expectedSize >= 0 else {
            throw MobileProjectBuildError.invalid("Invalid ZIP size for \(path)")
        }
        if expectedSize == 0 { return Data() }
        #if canImport(Compression)
        var output = Data(count: expectedSize)
        let decodedCount: Int = output.withUnsafeMutableBytes { outputBuffer in
            data.withUnsafeBytes { inputBuffer in
                guard let outputBase = outputBuffer.bindMemory(to: UInt8.self).baseAddress,
                      let inputBase = inputBuffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    outputBase,
                    expectedSize,
                    inputBase,
                    data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedCount == expectedSize else {
            throw MobileProjectBuildError.invalid("Could not inflate ZIP entry \(path)")
        }
        return output
        #else
        throw MobileProjectBuildError.invalid(
            "Deflated XCFramework archives require Apple's Compression framework"
        )
        #endif
    }

    private static func read16(_ bytes: Data, _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func read32(_ bytes: Data, _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}

enum MobileSHA256 {
    static func fileDigest(_ url: URL, maxSize: UInt64) throws -> String {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize, size >= 0, UInt64(size) <= maxSize else {
            throw MobileProjectBuildError.invalid("Cannot fingerprint \(url.lastPathComponent)")
        }
        #if canImport(CryptoKit)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hasher = SHA256()
        var total: UInt64 = 0
        while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty {
            total += UInt64(chunk.count)
            guard total <= UInt64(size) else {
                throw MobileProjectBuildError.invalid("Input changed while fingerprinting")
            }
            hasher.update(data: chunk)
        }
        guard total == UInt64(size) else { throw MobileProjectBuildError.invalid("Input changed while fingerprinting") }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        #else
        guard size <= 32_000_000 else { throw MobileProjectBuildError.invalid("Large-file hashing needs CryptoKit") }
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        guard bytes.count == size else { throw MobileProjectBuildError.invalid("Input changed while fingerprinting") }
        return hexDigest(bytes)
        #endif
    }

    static func hexDigest(_ data: Data) -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #else
        return fallback(data).map { String(format: "%02x", $0) }.joined()
        #endif
    }

    #if !canImport(CryptoKit)
    private static let initial: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ]
    private static let constants: [UInt32] = [
        0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
        0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
        0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
        0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
        0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
        0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
        0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
        0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2,
    ]

    private static func fallback(_ data: Data) -> [UInt8] {
        var message = [UInt8](data)
        let bitLength = UInt64(message.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8((bitLength >> UInt64(shift)) & 0xff))
        }

        var hash = initial
        var words = [UInt32](repeating: 0, count: 64)
        for chunkStart in stride(from: 0, to: message.count, by: 64) {
            for index in 0..<16 {
                let offset = chunkStart + index * 4
                words[index] = (UInt32(message[offset]) << 24)
                    | (UInt32(message[offset + 1]) << 16)
                    | (UInt32(message[offset + 2]) << 8)
                    | UInt32(message[offset + 3])
            }
            for index in 16..<64 {
                let s0 = rotateRight(words[index - 15], 7) ^ rotateRight(words[index - 15], 18) ^ (words[index - 15] >> 3)
                let s1 = rotateRight(words[index - 2], 17) ^ rotateRight(words[index - 2], 19) ^ (words[index - 2] >> 10)
                words[index] = words[index - 16] &+ s0 &+ words[index - 7] &+ s1
            }

            var a = hash[0], b = hash[1], c = hash[2], d = hash[3]
            var e = hash[4], f = hash[5], g = hash[6], h = hash[7]
            for index in 0..<64 {
                let s1 = rotateRight(e, 6) ^ rotateRight(e, 11) ^ rotateRight(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = h &+ s1 &+ ch &+ constants[index] &+ words[index]
                let s0 = rotateRight(a, 2) ^ rotateRight(a, 13) ^ rotateRight(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                h = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }
            hash[0] &+= a; hash[1] &+= b; hash[2] &+= c; hash[3] &+= d
            hash[4] &+= e; hash[5] &+= f; hash[6] &+= g; hash[7] &+= h
        }

        var digest: [UInt8] = []
        digest.reserveCapacity(32)
        for word in hash {
            digest.append(UInt8((word >> 24) & 0xff))
            digest.append(UInt8((word >> 16) & 0xff))
            digest.append(UInt8((word >> 8) & 0xff))
            digest.append(UInt8(word & 0xff))
        }
        return digest
    }

    private static func rotateRight(_ value: UInt32, _ count: UInt32) -> UInt32 {
        (value >> count) | (value << (32 - count))
    }
    #endif
}
