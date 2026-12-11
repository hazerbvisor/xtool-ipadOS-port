import Foundation

enum XcodeImportChecks {
    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw MobileProjectBuildError.invalid("Xcode import test: " + message) }
    }

    static func run(root: URL) throws -> MobileProject {
        let fm = FileManager.default
        let project = root.appendingPathComponent("Hello.xcodeproj")
        let pbxURL = project.appendingPathComponent("project.pbxproj")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("App"), withIntermediateDirectories: true)
        let hello = root.appendingPathComponent("App/Hello.swift")
        let plainSource = "import SwiftUI\n@main struct Hello: App { var body: some Scene { WindowGroup { Text(\"Hi\") } } }\n"
        try Data(plainSource.utf8).write(to: hello)
        try Data("{\"hello\":true}\n".utf8).write(to: root.appendingPathComponent("App/message.json"))
        try Data("let catalystOnly = true\n".utf8).write(to: root.appendingPathComponent("App/Catalyst.swift"))
        try Data("Catalyst resource\n".utf8).write(to: root.appendingPathComponent("App/catalyst.txt"))
        let fixture = """
        // !$*UTF8*$!
        {
          archiveVersion = 1;
          objectVersion = 77;
          objects = {
            PROJECT = { isa = PBXProject; targets = (APP,); buildConfigurationList = PCL; mainGroup = MAIN; };
            MAIN = { isa = PBXGroup; sourceTree = "<group>"; children = (GROUP,); };
            GROUP = { isa = PBXGroup; path = App; sourceTree = "<group>"; children = (SWIFT, JSON, CAT_SWIFT, CAT_TEXT,); };
            SWIFT = { isa = PBXFileReference; path = Hello.swift; sourceTree = "<group>"; };
            JSON = { isa = PBXFileReference; path = message.json; sourceTree = "<group>"; };
            CAT_SWIFT = { isa = PBXFileReference; path = Catalyst.swift; sourceTree = "<group>"; };
            CAT_TEXT = { isa = PBXFileReference; path = catalyst.txt; sourceTree = "<group>"; };
            APP = { isa = PBXNativeTarget; name = Hello; productType = "com.apple.product-type.application";
                    buildConfigurationList = TCL; buildPhases = (SOURCES, RESOURCES,); dependencies = (); };
            SOURCES = { isa = PBXSourcesBuildPhase; files = (S1, S2,); };
            RESOURCES = { isa = PBXResourcesBuildPhase; files = (R1, R2,); };
            S1 = { isa = PBXBuildFile; fileRef = SWIFT; platformFilters = (ios, maccatalyst,); };
            S2 = { isa = PBXBuildFile; fileRef = CAT_SWIFT; platformFilter = maccatalyst; };
            R1 = { isa = PBXBuildFile; fileRef = JSON; };
            R2 = { isa = PBXBuildFile; fileRef = CAT_TEXT; platformFilters = (macos, maccatalyst,); };
            PCL = { isa = XCConfigurationList; buildConfigurations = (P_REL,); defaultConfigurationName = Release; };
            TCL = { isa = XCConfigurationList; buildConfigurations = (T_REL,); defaultConfigurationName = Release; };
            P_REL = { isa = XCBuildConfiguration; name = Release; buildSettings = { SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 17.0; }; };
            T_REL = { isa = XCBuildConfiguration; name = Release; buildSettings = {
                PRODUCT_BUNDLE_IDENTIFIER = org.example.hello; SWIFT_VERSION = 5.0; MARKETING_VERSION = 1.2;
                CURRENT_PROJECT_VERSION = 7; SWIFT_ACTIVE_COMPILATION_CONDITIONS = "$(inherited) LOCAL";
                GENERATE_INFOPLIST_FILE = YES;
                TARGETED_DEVICE_FAMILY = 2;
                INFOPLIST_KEY_UISupportedInterfaceOrientations_iPad = UIInterfaceOrientationLandscapeLeft;
                INFOPLIST_KEY_UIRequiresFullScreen = YES;
                INFOPLIST_KEY_UIApplicationSupportsIndirectInputEvents = NO;
                INFOPLIST_KEY_UIApplicationSceneManifest_Generation = YES;
                INFOPLIST_KEY_UILaunchScreen_Generation = NO;
              }; };
          };
          rootObject = PROJECT;
        }
        """
        func write(_ text: String) throws { try Data(text.utf8).write(to: pbxURL, options: .atomic) }
        func expectBlock(_ text: String, _ message: String) throws {
            try write(text)
            do {
                _ = try MobileAppManifest.load(from: root)
            } catch {
                try check(String(describing: error).contains(message), "expected \(message), got \(error)")
                return
            }
            throw MobileProjectBuildError.invalid("Xcode import test: unexpectedly accepted \(message)")
        }
        try write(fixture)
        let selected = MobileProject(root: root)
        try selected.validate()
        let manifest = try MobileAppManifest.load(from: root)
        try check(manifest.deploymentTarget == "17.0", "project settings inherited")
        try check(manifest.bundleIdentifier == "org.example.hello", "bundle identifier propagated")
        try check(manifest.targets.first?.sources == ["App/Hello.swift"], "group-relative source mapped")
        try check(manifest.targets.first?.swiftFlags == ["-swift-version", "5", "-D", "LOCAL"], "compiler mode and conditions")
        try check(manifest.resources?.map(\.destination) == ["message.json"], "only iOS resources, copied under their basenames")
        try check(manifest.xcodeInfoPlist?.deviceFamilies == [2], "targeted device family propagated")
        try check(manifest.xcodeInfoPlist?.padOrientations == [.landscapeLeft], "device-specific orientations propagated")
        try check(MobileBuildCheck.summary(in: root).hasPrefix("On iPad"), "Xcode readiness shown")
        try check(!fm.fileExists(atPath: root.appendingPathComponent(MobileAppManifest.filename).path), "no manifest written")
        try expectBlock(fixture.replacingOccurrences(of: "path = Hello.swift", with: "path = ../Hello.swift"), "leaves the project")
        try expectBlock(fixture.replacingOccurrences(of: "isa = PBXResourcesBuildPhase", with: "isa = PBXShellScriptBuildPhase"), "never runs")
        try expectBlock(fixture.replacingOccurrences(of: "path = message.json", with: "path = Missing.xcassets"), "Missing input")
        let multi = fixture.replacingOccurrences(of: "targets = (APP,)", with: "targets = (APP, TESTS,)")
            .replacingOccurrences(of: "objects = {", with: """
                objects = {
                TESTS = { isa = PBXNativeTarget; name = HelloTests; productType = "com.apple.product-type.bundle.unit-test"; };
                """)
        try write(multi)
        let testCompanion = try MobileAppManifest.load(from: root)
        try check(testCompanion.targets.map(\.name) == ["Hello"], "single app only, independent unit-test target not built")
        let extensionProject = multi.replacingOccurrences(of: "com.apple.product-type.bundle.unit-test", with: "com.apple.product-type.app-extension")
        try expectBlock(extensionProject, "multi-product graph")
        let packageProject = fixture
            .replacingOccurrences(of: "targets = (APP,);", with: "targets = (APP,); packageReferences = (PKG,);")
            .replacingOccurrences(of: "dependencies = ();", with: "dependencies = (); packageProductDependencies = (LIB,);")
            .replacingOccurrences(of: "objects = {", with: """
                objects = {
                PKG = { isa = XCLocalSwiftPackageReference; relativePath = Modules/Custom; };
                LIB = { isa = XCSwiftPackageProductDependency; productName = CustomModule; };
                """)
        try expectBlock(packageProject, "Local Swift package products: CustomModule")
        try check(MobileBuildCheck.summary(in: root).hasPrefix("Host build"), "local package has a precise host route")
        try expectBlock(fixture.replacingOccurrences(of: "GENERATE_INFOPLIST_FILE = YES;",
            with: "GENERATE_INFOPLIST_FILE = YES; INFOPLIST_KEY_NSCameraUsageDescription = Camera;"), "NSCameraUsageDescription")
        try expectBlock(fixture.replacingOccurrences(of: "platformFilter = maccatalyst", with: "platformFilter = unknown"), "Unsupported Xcode platform filter")
        try expectBlock(fixture.replacingOccurrences(of: "TARGETED_DEVICE_FAMILY = 2", with: "TARGETED_DEVICE_FAMILY = 3"), "device families")
        try fm.removeItem(at: root.appendingPathComponent("App/Catalyst.swift"))
        try fm.removeItem(at: root.appendingPathComponent("App/catalyst.txt"))
        let synced = fixture
            .replacingOccurrences(of: "GROUP = { isa = PBXGroup;", with: "GROUP = { isa = PBXFileSystemSynchronizedRootGroup;")
            .replacingOccurrences(of: "buildPhases = (SOURCES, RESOURCES,);", with: "buildPhases = (); fileSystemSynchronizedGroups = (GROUP,);")
        try write(synced)
        let syncedManifest = try MobileAppManifest.load(from: root)
        try check(syncedManifest.targets.first?.sources == ["App/Hello.swift"], "synchronized source directory mapped")
        let catalog = root.appendingPathComponent("App/Assets.xcassets")
        try fm.createDirectory(at: catalog, withIntermediateDirectories: true)
        try expectBlock(synced, MobileXcodeProject.preparedCatalog)
        try check(MobileBuildCheck.summary(in: root).hasPrefix("Needs setup"), "unprepared assets aren't labeled buildable")
        let compiled = root.appendingPathComponent(MobileXcodeProject.preparedCatalog)
        try fm.createDirectory(at: compiled.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("compiled asset fixture".utf8).write(to: compiled)
        let assetInfo = root.appendingPathComponent("XToolPrepared/AssetInfo.plist")
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIconName": "FixtureIcon"], format: .xml, options: 0)
            .write(to: assetInfo)
        try expectBlock(synced, MobileXcodeProject.preparedAssetSymbols)
        let missingSymbols = MobileBuildDoctor.check(entry: MobileBuildCheck.inspect(in: root), toolchain: nil, engine: nil)
        try check(missingSymbols.status == .needsHost && missingSymbols.findings.first?.action == .prepareOnHost,
                  "Assets.car alone cannot advertise readiness when Xcode normally generates symbols")
        let symbolsOff = synced.replacingOccurrences(of: "GENERATE_INFOPLIST_FILE = YES;",
            with: "GENERATE_INFOPLIST_FILE = YES; ASSETCATALOG_COMPILER_GENERATE_ASSET_SYMBOLS = NO;")
        try write(symbolsOff)
        let stringAssets = try MobileAppManifest.load(from: root)
        try check(stringAssets.targets.first?.sources == ["App/Hello.swift"], "explicitly disabling symbols preserves the string-only asset path")

        try write(synced)
        try Data("import SwiftUI\n@main struct Hello: App { var body: some Scene { WindowGroup { Image(.brandMark) } } }\n".utf8).write(to: hello)
        let generated = root.appendingPathComponent(MobileXcodeProject.preparedAssetSymbols)
        try Data("import UIKit\nextension ImageResource { static let brandMark = ImageResource(name: \"BrandMark\", bundle: .main) }\n".utf8)
            .write(to: generated)
        let prepared = try MobileAppManifest.load(from: root)
        try check(prepared.targets.first?.sources == ["App/Hello.swift", MobileXcodeProject.preparedAssetSymbols],
                  "typed consumer and host-prepared Swift symbols are in the same compile target")
        try check(prepared.resources?.contains { $0.path == MobileXcodeProject.preparedCatalog && $0.destination == "Assets.car" } == true,
                  "prepared asset bundle is copied as Assets.car")
        try check(prepared.infoPlist == "XToolPrepared/AssetInfo.plist", "prepared icon metadata copied")
        try fm.removeItem(at: catalog)
        try Data(plainSource.utf8).write(to: hello)
        try write(fixture)

        let cargo = root.appendingPathComponent("AnotherProject")
        try fm.createDirectory(at: cargo, withIntermediateDirectories: true)
        try Data("[package]\n".utf8).write(to: cargo.appendingPathComponent("Cargo.toml"))
        try MobileProject(root: cargo).validate()
        try check(MobileBuildCheck.summary(in: cargo).hasPrefix("Host build: Cargo"), "Cargo not mislabeled as local or iOS")
        return selected
    }
}
