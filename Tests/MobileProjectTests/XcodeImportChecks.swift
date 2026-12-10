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
        try Data("import SwiftUI\n@main struct Hello: App { var body: some Scene { WindowGroup { Text(\"Hi\") } } }\n".utf8)
            .write(to: root.appendingPathComponent("App/Hello.swift"))
        try Data("{\"hello\":true}\n".utf8).write(to: root.appendingPathComponent("App/message.json"))
        let fixture = """
        // !$*UTF8*$!
        {
          archiveVersion = 1;
          objectVersion = 77;
          objects = {
            PROJECT = { isa = PBXProject; targets = (APP,); buildConfigurationList = PCL; mainGroup = MAIN; };
            MAIN = { isa = PBXGroup; sourceTree = "<group>"; children = (GROUP,); };
            GROUP = { isa = PBXGroup; path = App; sourceTree = "<group>"; children = (SWIFT, JSON,); };
            SWIFT = { isa = PBXFileReference; path = Hello.swift; sourceTree = "<group>"; };
            JSON = { isa = PBXFileReference; path = message.json; sourceTree = "<group>"; };
            APP = { isa = PBXNativeTarget; name = Hello; productType = "com.apple.product-type.application";
                    buildConfigurationList = TCL; buildPhases = (SOURCES, RESOURCES,); dependencies = (); };
            SOURCES = { isa = PBXSourcesBuildPhase; files = (S1,); };
            RESOURCES = { isa = PBXResourcesBuildPhase; files = (R1,); };
            S1 = { isa = PBXBuildFile; fileRef = SWIFT; };
            R1 = { isa = PBXBuildFile; fileRef = JSON; };
            PCL = { isa = XCConfigurationList; buildConfigurations = (P_REL,); defaultConfigurationName = Release; };
            TCL = { isa = XCConfigurationList; buildConfigurations = (T_REL,); defaultConfigurationName = Release; };
            P_REL = { isa = XCBuildConfiguration; name = Release; buildSettings = { SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 17.0; }; };
            T_REL = { isa = XCBuildConfiguration; name = Release; buildSettings = {
                PRODUCT_BUNDLE_IDENTIFIER = org.example.hello; SWIFT_VERSION = 5.0; MARKETING_VERSION = 1.2;
                CURRENT_PROJECT_VERSION = 7; SWIFT_ACTIVE_COMPILATION_CONDITIONS = "$(inherited) LOCAL";
                GENERATE_INFOPLIST_FILE = YES;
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
        try check(manifest.resources?.first?.destination == "message.json", "resource copied under its basename")
        try check(MobileBuildCheck.summary(in: root).hasPrefix("On iPad"), "Xcode readiness shown")
        try check(!fm.fileExists(atPath: root.appendingPathComponent(MobileAppManifest.filename).path), "no manifest written")
        try expectBlock(fixture.replacingOccurrences(of: "path = Hello.swift", with: "path = ../Hello.swift"), "leaves the project")
        try expectBlock(fixture.replacingOccurrences(of: "isa = PBXResourcesBuildPhase", with: "isa = PBXShellScriptBuildPhase"), "will not execute")
        try expectBlock(fixture.replacingOccurrences(of: "path = message.json", with: "path = Missing.xcassets"), "Missing input")
        try expectBlock(fixture.replacingOccurrences(of: "targets = (APP,)", with: "targets = (APP, TESTS,)"), "exactly one")
        try expectBlock(fixture.replacingOccurrences(of: "GENERATE_INFOPLIST_FILE = YES;",
            with: "GENERATE_INFOPLIST_FILE = YES; INFOPLIST_KEY_NSCameraUsageDescription = Camera;"), "NSCameraUsageDescription")
        let synced = fixture
            .replacingOccurrences(of: "GROUP = { isa = PBXGroup;", with: "GROUP = { isa = PBXFileSystemSynchronizedRootGroup;")
            .replacingOccurrences(of: "buildPhases = (SOURCES, RESOURCES,);", with: "buildPhases = (); fileSystemSynchronizedGroups = (GROUP,);")
        try write(synced)
        let syncedManifest = try MobileAppManifest.load(from: root)
        try check(syncedManifest.targets.first?.sources == ["App/Hello.swift"], "synchronized source directory mapped")
        let catalog = root.appendingPathComponent("App/Assets.xcassets")
        try fm.createDirectory(at: catalog, withIntermediateDirectories: true)
        try expectBlock(synced, "Assets.xcassets needs Xcode resource preparation")
        try fm.removeItem(at: catalog)
        try write(fixture)

        let cargo = root.appendingPathComponent("AnotherProject")
        try fm.createDirectory(at: cargo, withIntermediateDirectories: true)
        try Data("[package]\n".utf8).write(to: cargo.appendingPathComponent("Cargo.toml"))
        try MobileProject(root: cargo).validate()
        try check(MobileBuildCheck.summary(in: cargo).hasPrefix("Host build: Cargo"), "Cargo not mislabeled as local or iOS")
        return selected
    }
}
