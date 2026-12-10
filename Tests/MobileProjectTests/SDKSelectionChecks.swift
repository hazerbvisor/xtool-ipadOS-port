import Foundation

enum SDKSelectionChecks {
    static func run(in base: URL) throws {
        let fm = FileManager.default
        let tc = PreparedToolchain(root: base.appendingPathComponent("XToolMobileRuntime"))
        let sdkRoot = tc.iPhoneOSPlatform.appendingPathComponent("Developer/SDKs")
        func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            if !condition() { throw MobileProjectBuildError.invalid("SDK selection test: " + message) }
        }
        func makeSDK(_ nameVersion: String, settingsVersion: String? = nil) throws -> URL {
            let dir = sdkRoot.appendingPathComponent("iPhoneOS\(nameVersion).sdk")
            for path in ["System/Library/Frameworks/UIKit.framework", "System/Library/Frameworks/SwiftUI.framework",
                         "System/Library/PrivateFrameworks/Hidden.framework", "usr/lib"] {
                try fm.createDirectory(at: dir.appendingPathComponent(path), withIntermediateDirectories: true)
            }
            let settings = try JSONSerialization.data(withJSONObject: ["Version": settingsVersion ?? nameVersion])
            try settings.write(to: dir.appendingPathComponent("SDKSettings.json"))
            return dir
        }
        func runtimeModule(_ version: String) throws {
            let parent = tc.toolchainDirectory.appendingPathComponent("usr/lib/swift/iphoneos/xtool-prebuilt-modules/\(version)/Swift.swiftmodule")
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            try Data("fixture for Swift module presence, not an actual Swift module".utf8)
                .write(to: parent.appendingPathComponent("arm64-apple-ios.swiftmodule"))
        }
        @discardableResult
        func expectFailure(_ name: String, _ errorPart: String) throws -> String {
            var reason: String?
            let before = tc.preferrediPhoneOSSDKName()
            do { try tc.activateInstalledSDK(named: name) }
            catch { reason = String(describing: error) }
            try require(reason?.contains(errorPart) == true, "expected \(errorPart); got \(reason ?? "no error")")
            try require(tc.preferrediPhoneOSSDKName() == before, "failed validation preserved the old setting")
            return reason ?? ""
        }
        let known = try makeSDK("26.5")
        try fm.createSymbolicLink(at: known.appendingPathComponent("System/Library/Frameworks/Leaked.framework"),
                                  withDestinationURL: known.appendingPathComponent("System/Library/PrivateFrameworks/Hidden.framework"))
        _ = try makeSDK("27.2")
        _ = try makeSDK("27.3", settingsVersion: "27.4")
        try runtimeModule("26.5")
        try runtimeModule("27.3")
        try Data(PreparedToolchain.expectedBundledRuntimeRevision.utf8).write(to: tc.runtimeRevisionURL)
        let implicit = try tc.iPhoneOSSDK()
        try require(implicit.lastPathComponent == "iPhoneOS26.5.sdk", "fallback skips unprepared and inconsistent SDKs")
        try tc.activateInstalledSDK(named: "iPhoneOS26.5.sdk")
        try expectFailure("iPhoneOS27.2.sdk", "no prebuilt Swift module")
        try expectFailure("iPhoneOS27.3.sdk", "does not match")
        try expectFailure("iPhoneOS../27.2.sdk", "Invalid SDK name")
        let foreign = base.appendingPathComponent("Outside")
        try fm.createDirectory(at: foreign, withIntermediateDirectories: true)
        let alias = sdkRoot.appendingPathComponent("iPhoneOS99.0.sdk")
        try fm.createSymbolicLink(at: alias, withDestinationURL: foreign)
        try expectFailure(alias.lastPathComponent, "outside")
        let choices = try tc.installedSDKs()
        try require(choices.first(where: { $0.isActive })?.name == known.lastPathComponent, "inventory shows the active SDK")
        let frameworks = try tc.publicFrameworks(in: known.lastPathComponent)
        try require(frameworks == ["SwiftUI", "UIKit"], "public inventory does not include private framework directory")
        try runtimeModule("27.2")
        try tc.activateInstalledSDK(named: "iPhoneOS27.2.sdk")
        let metadataBase = "Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS26.5.sdk"
        let raw = try JSONSerialization.data(withJSONObject: ["targetTriples": ["arm64-apple-ios": [
            "sdkRootPath": metadataBase, "includeSearchPaths": [metadataBase + "/usr/lib"]
        ]]])
        try raw.write(to: tc.root.appendingPathComponent("swift-sdk.json"))
        let effective = try tc.mobileSwiftSDKConfiguration()
        try require(effective.sdkURL.lastPathComponent == "iPhoneOS27.2.sdk", "metadata cannot override the managed SDK picker")
        try require(effective.includeSearchPaths.contains { $0.path.contains("iPhoneOS27.2.sdk/usr/lib") },
                    "metadata include paths follow the managed SDK picker")
        let selected = try tc.iPhoneOSSDK()
        try require(selected.lastPathComponent == "iPhoneOS27.2.sdk", "compatible SDK switched")
        try tc.activateInstalledSDK(named: "iPhoneOS26.5.sdk")
        try require(tc.preferrediPhoneOSSDKName() == "iPhoneOS26.5.sdk", "rollback to the earlier SDK")
        try require(fm.fileExists(atPath: selected.path), "rolling back does not delete the newer SDK")
    }
}
