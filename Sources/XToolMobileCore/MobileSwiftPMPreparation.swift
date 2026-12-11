import Foundation

/// SwiftPM manifests are inspected as text only. Never run a manifest on iPad
/// or infer that plugins/macros will execute in the embedded IDE.
public enum MobileSwiftPMPreparation {
    public static let receiptName = "xtool-swiftpm.json"

    public struct Assessment: Sendable {
        public let hasLockedDependencies: Bool
        public let declaresPluginsOrMacros: Bool
        public var detail: String {
            if declaresPluginsOrMacros {
                return "SwiftPM declares plugins or macros. Their executable code needs a host; build there or export a supported frozen graph."
            }
            if hasLockedDependencies {
                return "Package.resolved found. Prepare the pinned SwiftPM graph on a host, then import it for offline builds."
            }
            return "Resolve dependencies and prepare the SwiftPM graph on a host. XTool does not execute Package.swift on iPad."
        }
    }

    public struct Receipt: Codable, Sendable {
        public let schemaVersion: Int
        public let product: String
        public let swiftVersion: String
        public let pinsSHA256: String?
        public let pinCount: Int
    }

    public static func inspect(in root: URL) -> Assessment {
        let lock = root.appendingPathComponent("Package.resolved")
        let hasLock = (try? readLocalFile(lock, limit: 2_097_152)) != nil
        let manifest = root.appendingPathComponent("Package.swift")
        let mentionsPlugins: Bool
        if let data = try? readLocalFile(manifest, limit: 524_288),
           let source = String(data: data, encoding: .utf8) {
            let withoutCommentsOrStrings = source.replacingOccurrences(
                of: #"(?s:/\*.*?\*/)|//[^\n]*|"(?:\\.|[^"\\])*""#,
                with: " ", options: .regularExpression)
            mentionsPlugins = withoutCommentsOrStrings.range(
                of: #"\.\s*(plugin|macro)\s*\(|\bplugins\s*:\s*\[\s*\."#,
                options: .regularExpression) != nil
        } else {
            mentionsPlugins = false
        }
        return Assessment(hasLockedDependencies: hasLock, declaresPluginsOrMacros: mentionsPlugins)
    }

    /// A prepared graph freezes pinned dependency code and generated inputs.
    /// Warn instead of silently using a stale graph after Package.resolved edits.
    public static func validateReceipt(in root: URL) throws -> Receipt? {
        let file = root.appendingPathComponent(receiptName)
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: file.path) ||
            (try? fm.destinationOfSymbolicLink(atPath: file.path)) != nil
        guard exists else { return nil }
        let receipt = try JSONDecoder().decode(Receipt.self, from: readLocalFile(file, limit: 65_536))
        guard receipt.schemaVersion == 1, receipt.pinCount >= 0, !receipt.product.isEmpty else {
            throw MobileProjectBuildError.invalid("Invalid SwiftPM preparation receipt.")
        }
        let lock = root.appendingPathComponent("Package.resolved")
        let installed = try? readLocalFile(lock, limit: 2_097_152)
        guard installed.map(MobileSHA256.hexDigest) == receipt.pinsSHA256 else {
            throw MobileProjectBuildError.invalid("SwiftPM pins changed after export. Re-prepare this project on its build host.")
        }
        return receipt
    }

    private static func readLocalFile(_ file: URL, limit: Int) throws -> Data {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= limit else {
            throw MobileProjectBuildError.invalid("Invalid SwiftPM metadata file: \(file.lastPathComponent)")
        }
        return try Data(contentsOf: file)
    }
}
