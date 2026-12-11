import Foundation

public enum MobileSDKImportError: Error, LocalizedError, Sendable {
    case invalidXIP(String)
    case malformedArchive(String)
    case decompressionFailed(String)
    case noSDKFound
    case runtimeUnavailable(String)
    case invalidSDK(String)

    public var errorDescription: String? {
        switch self {
        case .invalidXIP(let reason):
            return "Invalid Xcode XIP: \(reason)"
        case .malformedArchive(let reason):
            return "Malformed Xcode archive: \(reason)"
        case .decompressionFailed(let reason):
            return "Xcode archive decompression failed: \(reason)"
        case .noSDKFound:
            return "No iPhoneOS SDK was found in this Xcode archive."
        case .runtimeUnavailable(let reason):
            return "XTool runtime is unavailable: \(reason)"
        case .invalidSDK(let reason):
            return "Extracted iPhoneOS SDK is invalid: \(reason)"
        }
    }
}

/// Installation policy for the app-managed runtime and SDKs. Kept separate
/// from decompression so the filesystem transactions can be tested on a host.
public enum MobileManagedRuntime {
    private struct SDK {
        let url: URL
        let version: String
        let key: [UInt]

        var name: String { "iPhoneOS\(version).sdk" }

        static func versionKey(_ version: String) -> [UInt]? {
            let parts = version.split(separator: ".", omittingEmptySubsequences: false)
            guard version.utf8.count < 64, parts.allSatisfy({ part in
                part.utf8.allSatisfy { (48...57).contains($0) }
            }) else { return nil }
            var key = parts.compactMap { UInt($0) }
            guard !key.isEmpty, key.count == parts.count else { return nil }
            while key.count > 1 && key.last == 0 { key.removeLast() }
            return key
        }
    }

    private static func sdkDirectory(in toolchain: PreparedToolchain) -> URL {
        toolchain.iPhoneOSPlatform.appendingPathComponent("Developer/SDKs", isDirectory: true)
    }

    private static func isLink(_ url: URL, fileManager: FileManager) -> Bool {
        (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private static func exists(_ url: URL, fileManager: FileManager) -> Bool {
        fileManager.fileExists(atPath: url.path) || isLink(url, fileManager: fileManager)
    }

    private static func readSDK(
        named name: String, under directory: URL, fileManager: FileManager
    ) throws -> SDK {
        let prefix = "iPhoneOS", suffix = ".sdk"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix),
              !name.contains("/"), !name.contains("\\"), !name.contains("\0") else {
            throw MobileSDKImportError.invalidSDK("invalid SDK directory name")
        }
        let base = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let sdk = directory.appendingPathComponent(name, isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard sdk.deletingLastPathComponent().path == base,
              !isLink(sdk, fileManager: fileManager),
              fileManager.fileExists(atPath: sdk.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw MobileSDKImportError.invalidSDK("\(name) does not resolve to an SDK directory")
        }
        for (path, needsDirectory) in [
            ("SDKSettings.json", false), ("System/Library/Frameworks", true), ("usr/lib", true)
        ] {
            let entry = sdk.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
            guard entry.path.hasPrefix(sdk.path + "/"),
                  fileManager.fileExists(atPath: entry.path, isDirectory: &isDirectory),
                  isDirectory.boolValue == needsDirectory else {
                throw MobileSDKImportError.invalidSDK("\(name) is missing \(path)")
            }
        }
        let settings = sdk.appendingPathComponent("SDKSettings.json")
        guard let size = try settings.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1_048_576,
              let object = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any],
              let version = object["Version"] as? String, let key = SDK.versionKey(version) else {
            throw MobileSDKImportError.invalidSDK("\(name) has no valid SDKSettings.json version")
        }
        let folderVersion = name.dropFirst(prefix.count).dropLast(suffix.count)
        guard folderVersion.isEmpty || SDK.versionKey(String(folderVersion)) == key else {
            throw MobileSDKImportError.invalidSDK("\(name) does not match SDKSettings.json version \(version)")
        }
        return SDK(url: sdk, version: version, key: key)
    }

    private static func sdkEntries(in directory: URL, fileManager: FileManager) throws -> [URL] {
        let entries = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])
        return entries.filter { $0.lastPathComponent.hasPrefix("iPhoneOS") && $0.pathExtension == "sdk" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Move complete SDK directories, never top-level Xcode aliases. Xcode
    /// may ship either a generic directory with a versioned alias or the
    /// inverse; storing real versioned directories avoids cross-version links
    /// to the already installed SDK.
    static func installSDKs(
        from staging: URL, named names: [String], into toolchain: PreparedToolchain,
        fileManager: FileManager = .default
    ) throws -> [String] {
        var candidates: [[UInt]: SDK] = [:]
        for name in names.sorted() {
            let sdk = try readSDK(named: name, under: staging, fileManager: fileManager)
            if candidates[sdk.key] == nil || sdk.url.lastPathComponent == sdk.name {
                candidates[sdk.key] = sdk
            }
        }

        let destination = sdkDirectory(in: toolchain)
        let installedVersions = Set(try sdkEntries(in: destination, fileManager: fileManager).compactMap {
            (try? readSDK(named: $0.lastPathComponent, under: destination, fileManager: fileManager))?.key
        })
        let pending = candidates.values.filter { !installedVersions.contains($0.key) }
            .sorted { $0.key.lexicographicallyPrecedes($1.key) }
        guard !pending.isEmpty else { return [] }
        let oldSelection = try? toolchain.iPhoneOSSDK(fileManager: fileManager).lastPathComponent
        var moved: [(from: URL, to: URL)] = []

        func move(_ from: URL, to: URL) throws {
            try fileManager.moveItem(at: from, to: to)
            moved.append((from, to))
        }

        do {
            try Task.checkCancellation()
            for sdk in pending {
                let target = destination.appendingPathComponent(sdk.name, isDirectory: true)
                // Older releases could leave a versioned alias pointing at
                // the wrong generic SDK. Move that alias, not its target.
                if isLink(target, fileManager: fileManager) {
                    try move(target, to: staging.appendingPathComponent("PreviousAlias-\(UUID().uuidString)"))
                }
                try move(sdk.url, to: target)
                _ = try readSDK(named: sdk.name, under: destination, fileManager: fileManager)
            }
            if let oldSelection, toolchain.preferrediPhoneOSSDKName(fileManager: fileManager) != oldSelection {
                try toolchain.setPreferrediPhoneOSSDK(named: oldSelection, fileManager: fileManager)
            }
        } catch {
            for step in moved.reversed() { try? fileManager.moveItem(at: step.to, to: step.from) }
            throw error
        }
        return pending.map(\.name)
    }

    private static func previousRuntimeURL(for destination: URL) -> URL {
        destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent)-previous", isDirectory: true)
    }

    /// Restore a preserved runtime if the app was stopped between the two
    /// same-volume directory moves in an update.
    public static func recoverInterruptedUpdate(
        at destination: URL, fileManager: FileManager = .default
    ) throws {
        let previous = previousRuntimeURL(for: destination)
        if !exists(destination, fileManager: fileManager), exists(previous, fileManager: fileManager) {
            try fileManager.moveItem(at: previous, to: destination)
        }
    }

    /// Never remove the current runtime to make room for an unvalidated
    /// archive. Carry valid installed SDK versions into the new runtime first;
    /// the bundled copy wins when it already includes the same SDK version.
    public static func installBundledArchive(
        at archive: URL, to destination: URL, fileManager: FileManager = .default
    ) throws -> PreparedToolchain {
        try recoverInterruptedUpdate(at: destination, fileManager: fileManager)
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".XToolRuntimeUpdate-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }

        try MobileRuntimeArchive.extractTar(at: archive, to: staging, fileManager: fileManager)
        let staged = PreparedToolchain(root: staging.appendingPathComponent(destination.lastPathComponent, isDirectory: true))
        try staged.validateBundledRuntime(fileManager: fileManager)
        let bundledSelection = try staged.iPhoneOSSDK(fileManager: fileManager).lastPathComponent
        try staged.setPreferrediPhoneOSSDK(named: bundledSelection, fileManager: fileManager)

        let current = PreparedToolchain(root: destination)
        let currentSDKDirectory = sdkDirectory(in: current)
        let stagedSDKDirectory = sdkDirectory(in: staged)
        if fileManager.fileExists(atPath: currentSDKDirectory.path) {
            var versions = try sdkEntries(in: stagedSDKDirectory, fileManager: fileManager)
                .reduce(into: [[UInt]: String]()) { versions, url in
                    if let sdk = try? readSDK(named: url.lastPathComponent, under: stagedSDKDirectory, fileManager: fileManager) {
                        versions[sdk.key] = url.lastPathComponent
                    }
                }
            for entry in try sdkEntries(in: currentSDKDirectory, fileManager: fileManager)
                where !isLink(entry, fileManager: fileManager) {
                try Task.checkCancellation()
                guard let sdk = try? readSDK(named: entry.lastPathComponent, under: currentSDKDirectory, fileManager: fileManager),
                      versions[sdk.key] == nil else { continue }
                let target = stagedSDKDirectory.appendingPathComponent(sdk.name, isDirectory: true)
                try fileManager.copyItem(at: sdk.url, to: target)
                _ = try readSDK(named: sdk.name, under: stagedSDKDirectory, fileManager: fileManager)
                versions[sdk.key] = sdk.name
            }
            if let preferred = current.preferrediPhoneOSSDKName(fileManager: fileManager),
               let sdk = try? readSDK(named: preferred, under: currentSDKDirectory, fileManager: fileManager),
               let migratedName = versions[sdk.key],
               let installed = try staged.installedSDKs(fileManager: fileManager).first(where: { $0.name == migratedName }),
               installed.blocker == nil {
                try staged.activateInstalledSDK(named: migratedName, fileManager: fileManager)
            }
        }
        try staged.validateBundledRuntime(fileManager: fileManager)
        try Task.checkCancellation()

        let previous = previousRuntimeURL(for: destination)
        let replacing = exists(destination, fileManager: fileManager)
        if replacing { try fileManager.moveItem(at: destination, to: previous) }
        do {
            try fileManager.moveItem(at: staged.root, to: destination)
        } catch {
            if replacing { try fileManager.moveItem(at: previous, to: destination) }
            throw error
        }
        if replacing { try? fileManager.removeItem(at: previous) }
        return PreparedToolchain(root: destination)
    }
}
