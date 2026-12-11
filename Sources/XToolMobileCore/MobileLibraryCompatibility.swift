import Foundation

/// Read-only diagnostics. A compatible binary can still miss symbols, Apple
/// frameworks, a C shim, or deployment-time entitlements.
public enum MobileLibraryCompatibility {
    public struct Entry: Identifiable, Hashable, Sendable {
        public enum Status: String, Hashable, Sendable {
            case compatible = "Device compatible"
            case incompatible = "Incompatible"
            case needsVerification = "Verified during build"
        }
        public let name: String
        public let target: String
        public let status: Status
        public let detail: String
        public var id: String { "\(target):\(name)" }
    }

    public static func report(in root: URL) throws -> [Entry] {
        let manifest = try MobileAppManifest.load(from: root)
        func native(_ inputs: [MobileAppManifest.NativeArtifact]?, target: String) -> [Entry] {
            (inputs ?? []).map { artifact in
                do {
                    _ = try MobileNativeArtifacts.resolve([artifact], root: root, deploymentTarget: manifest.deploymentTarget)
                    return Entry(name: artifact.path, target: target, status: .compatible,
                                 detail: "\(artifact.language.rawValue) • arm64 iOS device; meets iOS \(manifest.deploymentTarget) deployment target.")
                } catch {
                    return Entry(name: artifact.path, target: target, status: .incompatible,
                                 detail: String(describing: error))
                }
            }
        }
        var rows = native(manifest.nativeArtifacts, target: manifest.name)
        for appExtension in manifest.extensions ?? [] {
            rows += native(appExtension.nativeArtifacts, target: appExtension.name)
        }
        rows += (manifest.binaryFrameworks ?? []).map {
            Entry(name: $0.name, target: manifest.name, status: .needsVerification,
                  detail: "Pinned XCFramework archive. Download, checksum and arm64 device slice are checked during build.")
        }
        return rows
    }
}
