import Foundation

public enum MobileInterfaceOrientation: String, CaseIterable, Sendable {
    case portrait = "UIInterfaceOrientationPortrait"
    case upsideDown = "UIInterfaceOrientationPortraitUpsideDown"
    case landscapeLeft = "UIInterfaceOrientationLandscapeLeft"
    case landscapeRight = "UIInterfaceOrientationLandscapeRight"

    public var title: String {
        switch self {
        case .portrait: return "Portrait"
        case .upsideDown: return "Portrait upside down"
        case .landscapeLeft: return "Landscape left"
        case .landscapeRight: return "Landscape right"
        }
    }
}

public struct MobileProjectSettingsDraft: Equatable, Sendable {
    public struct ExtensionTarget: Equatable, Sendable, Identifiable {
        public let name: String
        public let executable: String
        public var bundleIdentifier: String
        public var frameworks: [String]
        public var id: String { name }
    }
    public let productName: String
    public let executableTarget: String
    public let moduleNames: [String]
    public var bundleIdentifier: String
    public var displayName: String
    public var shortVersion: String
    public var buildVersion: String
    public var deploymentTarget: String
    public var deviceFamilies: [Int]
    public var phoneOrientations: [String]
    public var padOrientations: [String]
    public var frameworks: [String]
    public var extensions: [ExtensionTarget]
    /// nil = keep icon declarations from the project's original Info.plist/catalog.
    public var iconDirectory: String?
}

/// A deliberately small set of explicit per-app overrides. Fields not set here
/// keep the usual Xcode-generated / custom Info.plist precedence.
struct MobileTargetOverrides: Codable, Sendable {
    var displayName: String?
    var useManifestShortVersion: Bool?
    var useManifestBuildVersion: Bool?
    var deviceFamilies: [Int]?
    var phoneOrientations: [String]?
    var padOrientations: [String]?
    var iconDirectory: String?

    func apply(to plist: inout [String: Any], manifest: MobileAppManifest) throws {
        if let displayName {
            try MobileProjectSettingsDocument.validateDisplayName(displayName)
            plist["CFBundleDisplayName"] = displayName
        }
        if useManifestShortVersion == true, let value = manifest.shortVersion {
            try MobileProjectSettingsDocument.validateVersion(value, build: false)
            plist["CFBundleShortVersionString"] = value
        }
        if useManifestBuildVersion == true, let value = manifest.buildVersion {
            try MobileProjectSettingsDocument.validateVersion(value, build: true)
            plist["CFBundleVersion"] = value
        }
        if let deviceFamilies {
            try MobileProjectSettingsDocument.validateDevices(deviceFamilies)
            plist["UIDeviceFamily"] = deviceFamilies
        }
        if let phoneOrientations {
            try MobileProjectSettingsDocument.validateOrientations(phoneOrientations)
            plist["UISupportedInterfaceOrientations"] = phoneOrientations
            plist["UISupportedInterfaceOrientations~iphone"] = phoneOrientations
        }
        if let padOrientations {
            try MobileProjectSettingsDocument.validateOrientations(padOrientations)
            plist["UISupportedInterfaceOrientations~ipad"] = padOrientations
        }
        if iconDirectory != nil { MobileProjectIcon.applyMetadata(to: &plist) }
    }
}

/// Opens the *effective* settings, including an explicit source Info.plist.
/// Saves patch the original JSON object instead of re-encoding a partial model.
/// No .pbxproj or existing source Info.plist is ever written by this editor.
public struct MobileProjectSettingsDocument: Sendable {
    public let root: URL
    public let initial: MobileProjectSettingsDraft
    public var isEditable: Bool { baseline != nil }
    private let baseline: Data?
    private let infoPath: String?
    private let infoBaseline: Data?

    private static let maxDocumentBytes = 8 * 1024 * 1024
    private static func readFile(_ url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= maxDocumentBytes else {
            throw MobileProjectBuildError.invalid("Expected a regular file of at most 8 MiB: \(url.lastPathComponent).")
        }
        // Bound the read as well as the preflight: file providers may replace
        // a document between the size check and the open.
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: maxDocumentBytes + 1) ?? Data()
        guard data.count <= maxDocumentBytes else {
            throw MobileProjectBuildError.invalid("\(url.lastPathComponent) exceeds the editor's 8 MiB limit.")
        }
        return data
    }

    private static func rejectManifestLink(_ url: URL) throws {
        guard (try url.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true else {
            throw MobileProjectBuildError.invalid("For safety, target settings cannot replace a symlinked manifest.")
        }
    }

    public static func open(root input: URL) throws -> Self {
        let root = input.standardizedFileURL.resolvingSymlinksInPath()
        let url = root.appendingPathComponent(MobileAppManifest.filename)
        let original: Data?
        let manifest: MobileAppManifest
        if FileManager.default.fileExists(atPath: url.path) {
            try rejectManifestLink(url)
            let data = try readFile(url)
            manifest = try JSONDecoder().decode(MobileAppManifest.self, from: data)
            _ = try manifest.allOrderedTargets()
            original = data
        } else {
            guard !MobileXcodeProject.candidates(in: root).isEmpty else {
                throw MobileProjectBuildError.invalid("No editable xtool-mobile.json at this build root. Choose the app's build root, or add a mobile build manifest. Xcode projects are shown read-only.")
            }
            manifest = try MobileXcodeProject.manifest(in: root)
            original = nil
        }

        var plist = manifest.xcodeInfoPlist?.values ?? [:]
        var infoData: Data?
        if let path = manifest.infoPlist {
            let data = try readFile(try MobileProjectPaths.input(path, root: root))
            guard let custom = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                throw MobileProjectBuildError.invalid("The project's Info.plist is not a dictionary.")
            }
            plist.merge(custom) { _, src in src }
            infoData = data
        }
        try manifest.projectSettings?.apply(to: &plist, manifest: manifest)
        let all = MobileInterfaceOrientation.allCases.map(\.rawValue)
        let phoneDefault = MobileInterfaceOrientation.allCases.filter { $0 != .upsideDown }.map(\.rawValue)
        let draft = MobileProjectSettingsDraft(
            productName: manifest.name, executableTarget: manifest.executableTarget, moduleNames: manifest.targets.map(\.name),
            bundleIdentifier: manifest.bundleIdentifier,
            displayName: plist["CFBundleDisplayName"] as? String ?? manifest.name,
            shortVersion: plist["CFBundleShortVersionString"] as? String ?? manifest.shortVersion ?? "1.0",
            buildVersion: plist["CFBundleVersion"] as? String ?? manifest.buildVersion ?? "1",
            deploymentTarget: manifest.deploymentTarget,
            deviceFamilies: plist["UIDeviceFamily"] as? [Int] ?? [1, 2],
            phoneOrientations: plist["UISupportedInterfaceOrientations~iphone"] as? [String]
                ?? plist["UISupportedInterfaceOrientations"] as? [String] ?? phoneDefault,
            padOrientations: plist["UISupportedInterfaceOrientations~ipad"] as? [String] ?? all,
            frameworks: manifest.frameworks ?? [],
            extensions: (manifest.extensions ?? []).map {
                .init(name: $0.name, executable: $0.executableTarget, bundleIdentifier: $0.bundleIdentifier, frameworks: $0.frameworks ?? [])
            }, iconDirectory: manifest.projectSettings?.iconDirectory)
        return Self(root: root, initial: draft, baseline: original, infoPath: manifest.infoPlist, infoBaseline: infoData)
    }

    static func validateDisplayName(_ value: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.utf8.count <= 255,
              value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw MobileProjectBuildError.invalid("Display name must be nonblank, with no control characters, and fit in 255 bytes.")
        }
    }

    static func validateVersion(_ value: String, build: Bool) throws {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        let limits = [4, 2, 2]
        guard (1...3).contains(parts.count), parts.allSatisfy({ part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber }
        }), (!build || ((Int(parts[0]) ?? 0) > 0 && zip(parts, limits).allSatisfy { $0.0.count <= $0.1 })) else {
            throw MobileProjectBuildError.invalid(build
                ? "Build must use one to three numeric parts (e.g. 12 or 12.3.1); first part 1–9999, remaining parts up to two digits."
                : "Version must use one to three numeric parts, for example 2.1.0.")
        }
    }

    static func validateDevices(_ values: [Int]) throws {
        guard !values.isEmpty, Set(values).count == values.count, values.allSatisfy({ [1, 2].contains($0) }) else {
            throw MobileProjectBuildError.invalid("Select iPhone, iPad or both.")
        }
    }
    static func validateOrientations(_ values: [String]) throws {
        guard !values.isEmpty, Set(values).count == values.count,
              values.allSatisfy({ MobileInterfaceOrientation(rawValue: $0) != nil }) else {
            throw MobileProjectBuildError.invalid("Choose at least one supported orientation for each device.")
        }
    }
    private static func validateFrameworks(_ values: [String]) throws {
        guard Set(values).count == values.count else { throw MobileProjectBuildError.invalid("Each framework must appear only once.") }
        for value in values {
            do { try MobileAppManifest.validateName(value) }
            catch { throw MobileProjectBuildError.invalid("Enter a framework name such as CoreMotion, not a path, flag or filename: \(value)") }
        }
    }
    private static func validateDeployment(_ value: String) throws {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts.allSatisfy({ part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber } && UInt(part) != nil
        }), (UInt(parts[0]) ?? 0) >= 16 else {
            throw MobileProjectBuildError.invalid("Minimum iOS must be 16.0 or later; enter a number like 17.0.")
        }
    }

    public func save(_ draft: MobileProjectSettingsDraft, newIconPNG: Data? = nil) throws {
        guard let baseline else {
            throw MobileProjectBuildError.invalid("Xcode-derived targets are read-only here. Edit the original project in Xcode; no .pbxproj was changed.")
        }
        let target = root.appendingPathComponent(MobileAppManifest.filename)
        guard draft != initial || newIconPNG != nil else { return }
        func write(at url: URL) throws {
            try Self.rejectManifestLink(url)
            guard try Self.readFile(url) == baseline else { throw Self.conflict }
            if let infoPath, try Self.readFile(try MobileProjectPaths.input(infoPath, root: root)) != infoBaseline {
                throw Self.conflict
            }
            guard var json = try JSONSerialization.jsonObject(with: baseline) as? [String: Any] else {
                throw MobileProjectBuildError.invalid("The manifest must be a JSON object.")
            }
            var setting = json["projectSettings"] as? [String: Any] ?? [:]
            if draft.bundleIdentifier != initial.bundleIdentifier {
                try MobileAppManifest.validateBundleIdentifier(draft.bundleIdentifier)
                json["bundleIdentifier"] = draft.bundleIdentifier
            }
            if draft.displayName != initial.displayName {
                try Self.validateDisplayName(draft.displayName); setting["displayName"] = draft.displayName
            }
            if draft.shortVersion != initial.shortVersion {
                try Self.validateVersion(draft.shortVersion, build: false)
                json["shortVersion"] = draft.shortVersion; setting["useManifestShortVersion"] = true
            }
            if draft.buildVersion != initial.buildVersion {
                try Self.validateVersion(draft.buildVersion, build: true)
                json["buildVersion"] = draft.buildVersion; setting["useManifestBuildVersion"] = true
            }
            if draft.deploymentTarget != initial.deploymentTarget {
                try Self.validateDeployment(draft.deploymentTarget); json["deploymentTarget"] = draft.deploymentTarget
            }
            if draft.deviceFamilies != initial.deviceFamilies {
                try Self.validateDevices(draft.deviceFamilies); setting["deviceFamilies"] = draft.deviceFamilies
            }
            if draft.phoneOrientations != initial.phoneOrientations {
                try Self.validateOrientations(draft.phoneOrientations); setting["phoneOrientations"] = draft.phoneOrientations
            }
            if draft.padOrientations != initial.padOrientations {
                try Self.validateOrientations(draft.padOrientations); setting["padOrientations"] = draft.padOrientations
            }
            if draft.frameworks != initial.frameworks {
                try Self.validateFrameworks(draft.frameworks); json["frameworks"] = draft.frameworks
            }
            if draft.extensions != initial.extensions || draft.bundleIdentifier != initial.bundleIdentifier {
                var raw = json["extensions"] as? [[String: Any]] ?? []
                guard initial.extensions.map(\.name) == draft.extensions.map(\.name), raw.count == draft.extensions.count else {
                    throw MobileProjectBuildError.invalid("The extension list changed. Reload target settings.")
                }
                for (i, ext) in draft.extensions.enumerated() {
                    let old = initial.extensions[i]
                    if old.bundleIdentifier != ext.bundleIdentifier || draft.bundleIdentifier != initial.bundleIdentifier {
                        try MobileAppManifest.validateBundleIdentifier(ext.bundleIdentifier)
                        guard ext.bundleIdentifier.hasPrefix(draft.bundleIdentifier + ".") else {
                            throw MobileProjectBuildError.invalid("Set the \(ext.name) extension ID to begin with \(draft.bundleIdentifier).")
                        }
                        if old.bundleIdentifier != ext.bundleIdentifier { raw[i]["bundleIdentifier"] = ext.bundleIdentifier }
                    }
                    if old.frameworks != ext.frameworks {
                        try Self.validateFrameworks(ext.frameworks); raw[i]["frameworks"] = ext.frameworks
                    }
                }
                if !raw.isEmpty { json["extensions"] = raw }
            }

            // Prepare only in a fresh project-local folder. Publishing the JSON
            // is the commit point; existing icon files are never overwritten.
            var createdIconFolder: URL?
            var committed = false
            defer {
                if !committed, let createdIconFolder { try? FileManager.default.removeItem(at: createdIconFolder) }
            }
            if let newIconPNG {
                let folder = root.appendingPathComponent("XToolAppIcons-" + UUID().uuidString, isDirectory: true)
                try MobileProjectIcon.writeRenditions(from: newIconPNG, toNewFolder: folder)
                createdIconFolder = folder
                setting["iconDirectory"] = folder.lastPathComponent
            } else if draft.iconDirectory != initial.iconDirectory {
                if let directory = draft.iconDirectory {
                    _ = try MobileProjectIcon.files(in: directory, root: root)
                    setting["iconDirectory"] = directory
                } else { setting.removeValue(forKey: "iconDirectory") }
            }
            if !setting.isEmpty { json["projectSettings"] = setting }
            else if json["projectSettings"] != nil { json.removeValue(forKey: "projectSettings") }
            var encoded = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
            encoded.append(0x0A)
            // Reject duplicate bundle IDs, missing targets/cycles, schema errors etc.
            let checked = try JSONDecoder().decode(MobileAppManifest.self, from: encoded)
            _ = try checked.allOrderedTargets()
            guard try Self.readFile(url) == baseline else { throw Self.conflict }
            try encoded.write(to: url, options: .atomic)
            committed = true
        }
#if canImport(Darwin)
        var coordinatorError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &coordinatorError) { url in
            do { try write(at: url) } catch { writeError = error }
        }
        if let writeError { throw writeError }
        if let coordinatorError { throw coordinatorError }
#else
        try write(at: target)
#endif
    }

    private static var conflict: MobileProjectBuildError {
        .invalid("The manifest or its Info.plist changed since this editor was opened. Nothing was overwritten. Reopen target settings before saving.")
    }
}
