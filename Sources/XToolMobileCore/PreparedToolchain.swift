import Foundation

/// A prepared Darwin SDK/runtime tree imported into the app container.
///
/// The mobile port intentionally separates the target SDK from the compiler
/// implementation. Linux-hosted `swift`, `swiftc`, and `swift-frontend`
/// executables cannot run on iOS/iPadOS, so the imported tree only needs to
/// provide the Apple platform SDK and target runtime files. The compiler bridge
/// will be embedded into xtool and invoked in-process.
public struct PreparedToolchain: Sendable, Hashable {
    /// Keep this in sync with scripts/prepare-mobile-runtime.sh and the one-shot
    /// runtime cache stamp. Bundled-runtime discovery uses it to avoid silently
    /// reusing an older extracted SDK/runtime after an app update.
    #if XTOOL_SWIFT_643_RUNTIME
    public static let expectedBundledRuntimeRevision = "swift-sdk-v8-swift643-ios272"
    public static let bundledRuntimeDirectoryName = "XToolMobileRuntime-swift643"
    #else
    public static let expectedBundledRuntimeRevision = "swift-sdk-v7-validated-swift-shims"
    public static let bundledRuntimeDirectoryName = "XToolMobileRuntime"
    #endif

    public let root: URL
    private let pinnedSDKName: String?

    public init(root: URL) {
        self.init(root: root, pinnedSDKName: nil)
    }

    private init(root: URL, pinnedSDKName: String?) {
        self.root = root
        self.pinnedSDKName = pinnedSDKName
    }

    /// Use an installed, compiler-compatible SDK without changing the global
    /// activation marker. Invalid or missing pins never fall back silently.
    public func usingInstalledSDK(named name: String, fileManager: FileManager = .default) throws -> Self {
        guard !name.contains("/"), !name.contains("\\"), !name.contains("\0"),
              name.hasPrefix("iPhoneOS"), name.hasSuffix(".sdk") else {
            throw MobileBuildBackendError.toolchainInvalid("Invalid pinned iPhoneOS SDK name")
        }
        let candidate = sdkDirectory.appendingPathComponent(name, isDirectory: true)
        if let blocker = activationBlocker(for: candidate, fileManager: fileManager) {
            throw MobileBuildBackendError.toolchainInvalid("Pinned SDK \(name): \(blocker)")
        }
        return Self(root: root, pinnedSDKName: name)
    }

    /// Accept either the artifact-bundle root or the Developer folder itself.
    public var developerDirectory: URL {
        if root.lastPathComponent == "Developer" {
            return root
        }
        return root.appendingPathComponent("Developer", isDirectory: true)
    }

    public var toolchainDirectory: URL {
        developerDirectory.appendingPathComponent(
            "Toolchains/XcodeDefault.xctoolchain",
            isDirectory: true
        )
    }

    /// Informational only. A frontend found here must not be assumed runnable on
    /// iOS; the mobile compiler path is an embedded in-process bridge.
    public var swiftFrontend: URL {
        toolchainDirectory.appendingPathComponent("usr/bin/swift-frontend")
    }

    public var hasBundledSwiftFrontend: Bool {
        FileManager.default.fileExists(atPath: swiftFrontend.path)
    }

    public var iPhoneOSPlatform: URL {
        developerDirectory.appendingPathComponent("Platforms/iPhoneOS.platform", isDirectory: true)
    }

    public var runtimeRevisionURL: URL {
        root.appendingPathComponent("XToolRuntimeRevision.txt")
    }

    /// Optional selection marker used when multiple iPhoneOS SDKs are installed.
    /// Without this marker older builds selected the lexicographically newest
    /// SDK, which is unsafe once users can import SDKs independently of the
    /// version-matched Swift runtime bundled by XTool.
    public var preferrediPhoneOSSDKURL: URL {
        root.appendingPathComponent("XToolPreferredSDK.txt")
    }

    var honorsInstalledSDKSelection: Bool { isXToolBundledRuntimeRoot || pinnedSDKName != nil }

    var isXToolBundledRuntimeRoot: Bool {
        root.lastPathComponent == Self.bundledRuntimeDirectoryName
    }

    public func runtimeRevision(fileManager: FileManager = .default) -> String? {
        guard fileManager.fileExists(atPath: runtimeRevisionURL.path),
              let text = try? String(contentsOf: runtimeRevisionURL, encoding: .utf8) else {
            return nil
        }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    public func preferrediPhoneOSSDKName(fileManager: FileManager = .default) -> String? {
        guard fileManager.fileExists(atPath: preferrediPhoneOSSDKURL.path),
              let text = try? String(contentsOf: preferrediPhoneOSSDKURL, encoding: .utf8) else {
            return nil
        }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("iPhoneOS"), value.hasSuffix(".sdk"),
              !value.contains("/"), !value.contains("\\") else {
            return nil
        }
        return value
    }

    /// Pins the SDK used by subsequent builds. The SDK directory must already
    /// exist inside this prepared toolchain.
    public func setPreferrediPhoneOSSDK(
        named name: String,
        fileManager: FileManager = .default
    ) throws {
        guard name.hasPrefix("iPhoneOS"), name.hasSuffix(".sdk"),
              !name.contains("/"), !name.contains("\\") else {
            throw MobileBuildBackendError.toolchainInvalid("Invalid iPhoneOS SDK name: \(name)")
        }
        let sdkDirectory = iPhoneOSPlatform.appendingPathComponent("Developer/SDKs", isDirectory: true)
        let candidate = sdkDirectory.appendingPathComponent(name, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw MobileBuildBackendError.toolchainInvalid("Selected iPhoneOS SDK is missing: \(name)")
        }
        try Data((name + "\n").utf8).write(to: preferrediPhoneOSSDKURL, options: .atomic)
    }

    /// Validate the imported Darwin target SDK/runtime tree.
    ///
    /// This deliberately does NOT require `swift-frontend`. The Android xtool
    /// Darwin SDK keeps the Linux host compiler under /opt/swift while the
    /// artifact bundle provides the iPhoneOS target SDK/runtime data.
    ///
    /// External SDK folders remain revision-agnostic. XTool's own extracted
    /// Application Support runtime always uses a fixed, profile-specific
    /// directory name, so require both the current revision and the generated
    /// upstream Swift stdlib module. This makes discovery reject an old,
    /// truncated, or partially extracted runtime before SwiftDriver planning.
    public func validate(fileManager: FileManager = .default) throws {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: developerDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw MobileBuildBackendError.toolchainInvalid("Developer directory is missing")
        }

        guard fileManager.fileExists(atPath: iPhoneOSPlatform.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw MobileBuildBackendError.toolchainInvalid("iPhoneOS.platform is missing")
        }

        if isXToolBundledRuntimeRoot {
            guard runtimeRevision(fileManager: fileManager)
                    == Self.expectedBundledRuntimeRevision else {
                throw MobileBuildBackendError.toolchainInvalid(
                    "Bundled runtime revision is stale or missing"
                )
            }
        } else if fileManager.fileExists(atPath: runtimeRevisionURL.path),
                  runtimeRevision(fileManager: fileManager)
                    != Self.expectedBundledRuntimeRevision {
            // A manually imported tree that explicitly carries an XTool stamp
            // should not silently masquerade as a compatible current runtime.
            throw MobileBuildBackendError.toolchainInvalid(
                "XTool runtime revision is stale"
            )
        }

        let sdk = try iPhoneOSSDK(fileManager: fileManager)
        if isXToolBundledRuntimeRoot {
            try validateBundledSwiftModule(
                sdk: sdk,
                fileManager: fileManager
            )
        }
    }

    /// Stronger validation for callers that explicitly know they are handling
    /// XTool's bundled archive. The canonical Application Support runtime is
    /// already fully checked by `validate()`; this method also works for a
    /// bundled runtime staged under a different directory name.
    public func validateBundledRuntime(fileManager: FileManager = .default) throws {
        try validate(fileManager: fileManager)

        guard runtimeRevision(fileManager: fileManager)
                == Self.expectedBundledRuntimeRevision else {
            throw MobileBuildBackendError.toolchainInvalid(
                "Bundled runtime revision is stale or missing"
            )
        }

        let sdk = try iPhoneOSSDK(fileManager: fileManager)
        try validateBundledSwiftModule(
            sdk: sdk,
            fileManager: fileManager
        )
    }

    /// Returns whether XTool's embedded Swift frontend has the version-matched
    /// prebuilt Swift stdlib module required to safely make this SDK active.
    public func hasPrebuiltSwiftModule(
        for sdk: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        (try? validateBundledSwiftModule(sdk: sdk, fileManager: fileManager)) != nil
    }

    private func validateBundledSwiftModule(
        sdk: URL,
        fileManager: FileManager
    ) throws {
        let sdkStem = sdk.deletingPathExtension().lastPathComponent
        let sdkPrefix = "iPhoneOS"
        var sdkVersion = sdkStem.hasPrefix(sdkPrefix)
            ? String(sdkStem.dropFirst(sdkPrefix.count))
            : ""

        if sdkVersion.isEmpty,
           let data = try? Data(contentsOf: sdk.appendingPathComponent("SDKSettings.json")),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let value = object["Version"] as? String {
            sdkVersion = value
        }

        guard !sdkVersion.isEmpty else {
            throw MobileBuildBackendError.toolchainInvalid(
                "Bundled runtime SDK version could not be determined"
            )
        }

        let prebuiltSwift = toolchainDirectory
            .appendingPathComponent("usr/lib/swift/iphoneos/xtool-prebuilt-modules", isDirectory: true)
            .appendingPathComponent(sdkVersion, isDirectory: true)
            .appendingPathComponent("Swift.swiftmodule", isDirectory: true)
        let candidates = [
            prebuiltSwift.appendingPathComponent("arm64e-apple-ios.swiftmodule"),
            prebuiltSwift.appendingPathComponent("arm64-apple-ios.swiftmodule"),
        ]
        guard candidates.contains(where: { fileManager.fileExists(atPath: $0.path) }) else {
            throw MobileBuildBackendError.toolchainInvalid(
                "Bundled upstream Swift stdlib module is missing"
            )
        }
    }

    public struct InstalledSDK: Sendable, Hashable, Identifiable {
        public let name: String
        public let isActive: Bool
        public let blocker: String?
        public var id: String { name }
    }

    private var sdkDirectory: URL {
        iPhoneOSPlatform.appendingPathComponent("Developer/SDKs", isDirectory: true)
    }

    /// Reports what the bundled engine can attempt to use, without changing
    /// selection. A compatible row has passed disk checks, not a live compile.
    public func installedSDKs(fileManager: FileManager = .default) throws -> [InstalledSDK] {
        let activeName = try? iPhoneOSSDK(fileManager: fileManager).lastPathComponent
        let urls = try fileManager.contentsOfDirectory(at: sdkDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
        return urls.filter {
            $0.lastPathComponent.hasPrefix("iPhoneOS") && $0.pathExtension == "sdk" &&
                ((try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true ||
                 (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true)
        }.sorted {
            compareSDKNames($0.lastPathComponent, $1.lastPathComponent) == .orderedDescending
        }.map { url in
            InstalledSDK(name: url.lastPathComponent, isActive: url.lastPathComponent == activeName,
                blocker: activationBlocker(for: url, fileManager: fileManager))
        }
    }

    /// Keeps installed SDKs side by side. The only write is the existing atomic
    /// selection marker, after validating the requested SDK.
    public func activateInstalledSDK(named name: String, fileManager: FileManager = .default) throws {
        let candidate = sdkDirectory.appendingPathComponent(name, isDirectory: true)
        guard !name.contains("/"), !name.contains("\\"),
              name == candidate.lastPathComponent, name.hasPrefix("iPhoneOS"), name.hasSuffix(".sdk") else {
            throw MobileBuildBackendError.toolchainInvalid("Invalid SDK name: \(name)")
        }
        if let blocker = activationBlocker(for: candidate, fileManager: fileManager) {
            throw MobileBuildBackendError.toolchainInvalid(blocker)
        }
        try setPreferrediPhoneOSSDK(named: name, fileManager: fileManager)
    }

    /// Lists directories from the public SDK frameworks tree, never
    /// PrivateFrameworks. This is discovery, not an import/link test.
    public func publicFrameworks(in sdkName: String, fileManager: FileManager = .default) throws -> [String] {
        guard !sdkName.contains("/"), !sdkName.contains("\\"),
              sdkName.hasPrefix("iPhoneOS"), sdkName.hasSuffix(".sdk") else {
            throw MobileBuildBackendError.toolchainInvalid("Invalid SDK name: \(sdkName)")
        }
        let candidate = sdkDirectory.appendingPathComponent(sdkName, isDirectory: true)
        try validateSDKLocation(candidate, fileManager: fileManager)
        let directory = candidate.appendingPathComponent("System/Library/Frameworks", isDirectory: true)
        let contained = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let base = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        guard contained.hasPrefix(base + "/") else {
            throw MobileBuildBackendError.toolchainInvalid("Public frameworks directory is outside the SDK.")
        }
        let frameworks = try fileManager.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
        return frameworks.filter {
            $0.pathExtension == "framework" &&
            $0.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(contained + "/") &&
            (try? $0.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.map { $0.deletingPathExtension().lastPathComponent }.sorted()
    }

    private func validateSDKLocation(_ sdk: URL, fileManager: FileManager) throws {
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let parent = sdkDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let resolved = sdk.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard parent.hasPrefix(rootPath + "/"), resolved.path.hasPrefix(parent + "/"),
              fileManager.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw MobileBuildBackendError.toolchainInvalid("The SDK is missing or points outside the installed SDK directory.")
        }
    }

    private func activationBlocker(for sdk: URL, fileManager: FileManager) -> String? {
        guard runtimeRevision(fileManager: fileManager) == Self.expectedBundledRuntimeRevision else {
            return "The installed compiler runtime revision is missing or incompatible."
        }
        do { try validateSDKLocation(sdk, fileManager: fileManager) }
        catch { return String(describing: error) }
        let resolved = sdk.resolvingSymlinksInPath().standardizedFileURL.path
        for (path, directory) in [("SDKSettings.json", false), ("System/Library/Frameworks", true), ("usr/lib", true)] {
            let item = sdk.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
            var kind: ObjCBool = false
            guard item.path.hasPrefix(resolved + "/"),
                  fileManager.fileExists(atPath: item.path, isDirectory: &kind), kind.boolValue == directory else {
                return "SDK is incomplete: \(path) is missing or invalid."
            }
        }
        let settingsURL = sdk.appendingPathComponent("SDKSettings.json")
        guard let settingsSize = try? settingsURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              settingsSize <= 1_048_576,
              let settingsData = try? Data(contentsOf: settingsURL),
              let settings = try? JSONSerialization.jsonObject(with: settingsData) as? [String: Any],
              let version = settings["Version"] as? String,
              !version.isEmpty, version.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ UInt($0) != nil }) else {
            return "SDKSettings.json has no valid SDK version."
        }
        let prefix = "iPhoneOS"
        let folderVersion = sdk.deletingPathExtension().lastPathComponent.dropFirst(prefix.count)
        guard folderVersion.isEmpty || compareSDKNames(sdk.lastPathComponent, "iPhoneOS\(version).sdk") == .orderedSame else {
            return "The SDK folder version does not match SDKSettings.json."
        }
        guard hasPrebuiltSwiftModule(for: sdk, fileManager: fileManager) else {
            return "This compiler runtime has no prebuilt Swift module for SDK \(version)."
        }
        return nil
    }

    /// Finds the selected iPhoneOS SDK in the prepared Darwin tree. When no
    /// explicit selection exists, falls back to the newest installed SDK to
    /// preserve behavior for imported/external toolchains.
    public func iPhoneOSSDK(fileManager: FileManager = .default) throws -> URL {
        let sdkDirectory = iPhoneOSPlatform.appendingPathComponent("Developer/SDKs", isDirectory: true)
        let contents = try fileManager.contentsOfDirectory(
            at: sdkDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        let candidates = contents.filter {
            $0.pathExtension == "sdk" && $0.lastPathComponent.hasPrefix("iPhoneOS")
                && (!isXToolBundledRuntimeRoot || (try? validateSDKLocation($0, fileManager: fileManager)) != nil)
        }
        if let pinnedSDKName {
            _ = try usingInstalledSDK(named: pinnedSDKName, fileManager: fileManager)
            return sdkDirectory.appendingPathComponent(pinnedSDKName, isDirectory: true)
        }
        if let preferredName = preferrediPhoneOSSDKName(fileManager: fileManager),
           let preferred = candidates.first(where: { $0.lastPathComponent == preferredName }) {
            if !isXToolBundledRuntimeRoot || activationBlocker(for: preferred, fileManager: fileManager) == nil {
                return preferred
            }
        }

        // A staged newer SDK is not selected by accident if the setting is
        // missing; bundled runtimes must have their corresponding Swift data.
        guard let sdk = candidates.sorted(by: {
            compareSDKNames($0.lastPathComponent, $1.lastPathComponent) == .orderedDescending
        }).first(where: { !isXToolBundledRuntimeRoot || activationBlocker(for: $0, fileManager: fileManager) == nil }) else {
            throw MobileBuildBackendError.toolchainInvalid("No compatible iPhoneOS SDK was found")
        }
        return sdk
    }

    private func compareSDKNames(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsVersion = sdkVersionComponents(lhs)
        let rhsVersion = sdkVersionComponents(rhs)
        let count = max(lhsVersion.count, rhsVersion.count)
        for index in 0..<count {
            let l = index < lhsVersion.count ? lhsVersion[index] : 0
            let r = index < rhsVersion.count ? rhsVersion[index] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return lhs.compare(rhs)
    }

    private func sdkVersionComponents(_ name: String) -> [Int] {
        let stem = name.hasSuffix(".sdk") ? String(name.dropLast(4)) : name
        let version = stem.hasPrefix("iPhoneOS") ? String(stem.dropFirst("iPhoneOS".count)) : stem
        return version.split(separator: ".").map { Int($0) ?? 0 }
    }
}

