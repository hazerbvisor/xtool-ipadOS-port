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
        let project = base.appendingPathComponent("Pin-Test-Project")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        try MobileProjectSDKSelection.pin("iPhoneOS27.2.sdk", in: project, using: tc)
        let pinned = try MobileProjectSDKSelection.applying(to: tc, in: project)
        let pinnedConfiguration = try pinned.mobileSwiftSDKConfiguration()
        try require(pinnedConfiguration.sdkURL.lastPathComponent == "iPhoneOS27.2.sdk",
                    "project pin changes the effective SDK, including metadata override")
        try require(tc.preferrediPhoneOSSDKName() == "iPhoneOS26.5.sdk", "project pin leaves the global preference alone")
        try MobileProjectSDKSelection.rollback(in: project, using: tc)
        let rollback = try MobileProjectSDKSelection.current(in: project)
        try require(rollback.sdkName == nil && rollback.canRollback, "rollback restores project default without discarding its alternate")
        try MobileProjectSDKSelection.rollback(in: project, using: tc)
        let switched = try MobileProjectSDKSelection.current(in: project)
        try require(switched.sdkName == "iPhoneOS27.2.sdk", "second rollback switches to the retained compatible pin")
        try checkSDKInstallationAndRuntimeRepair(in: base.appendingPathComponent("installation"))
    }

    private static func checkSDKInstallationAndRuntimeRepair(in base: URL) throws {
        let fm = FileManager.default
        let runtimeName = PreparedToolchain.bundledRuntimeDirectoryName
        let support = base.appendingPathComponent("Application Support")
        let current = PreparedToolchain(root: support.appendingPathComponent(runtimeName))

        func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            if !condition() { throw MobileProjectBuildError.invalid("SDK installation test: " + message) }
        }
        func sdkDirectory(_ toolchain: PreparedToolchain) -> URL {
            toolchain.iPhoneOSPlatform.appendingPathComponent("Developer/SDKs")
        }
        @discardableResult
        func makeSDK(in directory: URL, named name: String, version: String) throws -> URL {
            let sdk = directory.appendingPathComponent(name)
            for path in ["System/Library/Frameworks/UIKit.framework", "usr/lib"] {
                try fm.createDirectory(at: sdk.appendingPathComponent(path), withIntermediateDirectories: true)
            }
            try JSONSerialization.data(withJSONObject: ["Version": version])
                .write(to: sdk.appendingPathComponent("SDKSettings.json"))
            try Data(version.utf8).write(to: sdk.appendingPathComponent("usr/lib/version-fixture"))
            return sdk
        }
        func makeModule(for version: String, in toolchain: PreparedToolchain) throws {
            let directory = toolchain.toolchainDirectory
                .appendingPathComponent("usr/lib/swift/iphoneos/xtool-prebuilt-modules/\(version)/Swift.swiftmodule")
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("module-presence fixture".utf8).write(to: directory.appendingPathComponent("arm64-apple-ios.swiftmodule"))
        }
        func link(_ name: String, to target: String, in directory: URL) throws {
            try fm.createSymbolicLink(atPath: directory.appendingPathComponent(name).path, withDestinationPath: target)
        }
        func fixtureVersion(at url: URL) throws -> String {
            try String(contentsOf: url.appendingPathComponent("usr/lib/version-fixture"), encoding: .utf8)
        }

        let installed = sdkDirectory(current)
        let old = try makeSDK(in: installed, named: "iPhoneOS.sdk", version: "26.5")
        try link("iPhoneOS26.5.sdk", to: "iPhoneOS.sdk", in: installed)
        // Simulate the unusable alias left by the older importer.
        try link("iPhoneOS27.2.sdk", to: "iPhoneOS.sdk", in: installed)
        try makeModule(for: "26.5", in: current)
        try makeModule(for: "27.2", in: current)
        try Data(PreparedToolchain.expectedBundledRuntimeRevision.utf8).write(to: current.runtimeRevisionURL)

        let genericDirectory = base.appendingPathComponent("GenericDirectory")
        try makeSDK(in: genericDirectory, named: "iPhoneOS.sdk", version: "27.2")
        try link("iPhoneOS27.2.sdk", to: "iPhoneOS.sdk", in: genericDirectory)
        let normalized = try MobileManagedRuntime.installSDKs(from: genericDirectory,
            named: ["iPhoneOS27.2.sdk", "iPhoneOS.sdk"], into: current)
        let new = installed.appendingPathComponent("iPhoneOS27.2.sdk")
        let oldVersion = try fixtureVersion(at: old)
        let newVersion = try fixtureVersion(at: new)
        let active = try current.iPhoneOSSDK().lastPathComponent
        try require(normalized == ["iPhoneOS27.2.sdk"], "one real directory installed from the two Xcode aliases")
        try require((try? fm.destinationOfSymbolicLink(atPath: new.path)) == nil, "reinstall repairs the stale alias")
        try require(oldVersion == "26.5" && newVersion == "27.2", "imports do not change the installed generic SDK")
        try require(active == "iPhoneOS26.5.sdk", "install does not switch the active SDK")

        let versionedDirectory = base.appendingPathComponent("VersionedDirectory")
        try makeSDK(in: versionedDirectory, named: "iPhoneOS27.3.sdk", version: "27.3")
        try link("iPhoneOS.sdk", to: "iPhoneOS27.3.sdk", in: versionedDirectory)
        let reverseLayout = try MobileManagedRuntime.installSDKs(from: versionedDirectory,
            named: ["iPhoneOS.sdk", "iPhoneOS27.3.sdk"], into: current)
        try require(reverseLayout == ["iPhoneOS27.3.sdk"], "versioned directory with generic alias is also supported")
        let unversioned = base.appendingPathComponent("Unversioned")
        try makeSDK(in: unversioned, named: "iPhoneOS.sdk", version: "27.4")
        let genericOnly = try MobileManagedRuntime.installSDKs(from: unversioned,
            named: ["iPhoneOS.sdk"], into: current)
        try require(genericOnly == ["iPhoneOS27.4.sdk"], "SDK metadata supplies the version in the absence of an alias")

        let duplicate = base.appendingPathComponent("Duplicate")
        try makeSDK(in: duplicate, named: "iPhoneOS27.2.sdk", version: "27.2")
        let duplicateNames = try MobileManagedRuntime.installSDKs(from: duplicate,
            named: ["iPhoneOS27.2.sdk"], into: current)
        try require(duplicateNames.isEmpty, "a valid installed version is not replaced")

        let broken = base.appendingPathComponent("Broken")
        try makeSDK(in: broken, named: "iPhoneOS27.5.sdk", version: "27.6")
        do {
            _ = try MobileManagedRuntime.installSDKs(from: broken, named: ["iPhoneOS27.5.sdk"], into: current)
            throw MobileProjectBuildError.invalid("Expected mismatched SDK metadata to be rejected")
        } catch MobileSDKImportError.invalidSDK { /* expected */ }
        try require(!fm.fileExists(atPath: installed.appendingPathComponent("iPhoneOS27.5.sdk").path),
            "invalid metadata never reaches the managed runtime")

        let archiveSource = base.appendingPathComponent("ArchiveSource")
        let bundled = PreparedToolchain(root: archiveSource.appendingPathComponent(runtimeName))
        let bundledSDK = try makeSDK(in: sdkDirectory(bundled), named: "iPhoneOS.sdk", version: "27.2")
        try link("iPhoneOS27.2.sdk", to: "iPhoneOS.sdk", in: sdkDirectory(bundled))
        try makeModule(for: "27.2", in: bundled)
        try Data("new archive payload".utf8).write(to: bundledSDK.appendingPathComponent("BundleFixture"))
        try Data(PreparedToolchain.expectedBundledRuntimeRevision.utf8).write(to: bundled.runtimeRevisionURL)
        try Data("outdated".utf8).write(to: current.runtimeRevisionURL)

        let invalidArchive = base.appendingPathComponent("Invalid.tar")
        try Data().write(to: invalidArchive)
        var rejected = false
        do {
            _ = try MobileManagedRuntime.installBundledArchive(at: invalidArchive, to: current.root)
        } catch { rejected = true }
        try require(rejected, "invalid replacement rejected")
        try require(current.runtimeRevision() == "outdated", "failed replacement leaves previous runtime intact")
        try require(fm.fileExists(atPath: installed.appendingPathComponent("iPhoneOS27.3.sdk").path),
            "failed replacement keeps previously imported SDKs")

        let archive = base.appendingPathComponent("Runtime.tar")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        tar.arguments = ["tar", "--format=pax", "-cf", archive.path, "-C", archiveSource.path, runtimeName]
        try tar.run()
        tar.waitUntilExit()
        try require(tar.terminationStatus == 0, "could not create the test archive")

        let repaired = try MobileManagedRuntime.installBundledArchive(at: archive, to: current.root)
        try repaired.validateBundledRuntime()
        let repairedActive = try repaired.iPhoneOSSDK()
        try require(repairedActive.lastPathComponent == "iPhoneOS27.2.sdk", "incompatible old preference falls back to bundled SDK")
        try require(fm.fileExists(atPath: repairedActive.appendingPathComponent("BundleFixture").path),
            "the signed bundle's SDK wins if the version already exists")
        for version in ["26.5", "27.3", "27.4"] {
            let retainedVersion = try fixtureVersion(at: installed.appendingPathComponent("iPhoneOS\(version).sdk"))
            try require(retainedVersion == version, "bundled runtime refresh retains SDK \(version) as its own directory")
        }

        let previous = support.appendingPathComponent(".\(runtimeName)-previous")
        try fm.moveItem(at: repaired.root, to: previous)
        try MobileManagedRuntime.recoverInterruptedUpdate(at: repaired.root)
        try repaired.validateBundledRuntime()
        print("PASS: Xcode SDK alias normalization, stale alias repair, and SDK-preserving runtime replacement")
    }
}
