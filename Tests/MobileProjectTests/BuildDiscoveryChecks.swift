import Foundation

enum BuildDiscoveryChecks {
    static func run(in root: URL) throws {
        let fm = FileManager.default
        func directory(_ name: String) throws -> URL {
            let dir = root.appendingPathComponent(name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        let ios = try directory("apps/ios")
        let json = """
        {
            "schemaVersion": 1, "name": "NestedApp", "bundleIdentifier": "org.example.nested",
            "deploymentTarget": "17.0", "executableTarget": "NestedApp",
            "targets": [{"name": "NestedApp", "sources": ["Nested.swift"]}]
        }
        """
        let appMarker = ios.appendingPathComponent(MobileAppManifest.filename)
        try Data(json.utf8).write(to: appMarker)
        let dotted = try directory("apps/ios.v2")
        try Data(json.utf8).write(to: dotted.appendingPathComponent(MobileAppManifest.filename))
        let archived = try directory("artifacts/saved.xcarchive")
        try Data(json.utf8).write(to: archived.appendingPathComponent(MobileAppManifest.filename))
        let rust = try directory("services/worker")
        try Data("[package]\n".utf8).write(to: rust.appendingPathComponent("Cargo.toml"))
        let script = try directory("web")
        try Data("{}".utf8).write(to: script.appendingPathComponent("package.json"))
        let thirdParty = try directory("vendor/Dependency")
        try Data(json.utf8).write(to: thirdParty.appendingPathComponent(MobileAppManifest.filename))
        let outside = root.deletingLastPathComponent().appendingPathComponent("BuildDiscoveryOutside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: outside.appendingPathComponent(MobileAppManifest.filename))
        try fm.createSymbolicLink(at: root.appendingPathComponent("outsider"), withDestinationURL: outside)
        _ = try directory(".github/workflows")
        try MobileProject(root: root).validate()
        let entries = MobileBuildCheck.discover(in: root)
        let byPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.relativePath, $0) })
        guard entries.count == 5,
              byPath["."]?.hostConfigs.first?.contains("GitHub Actions") == true,
              byPath["apps/ios"]?.permitsLocalBuild == true,
              byPath["apps/ios.v2"]?.permitsLocalBuild == true,
              byPath["artifacts/saved.xcarchive"] == nil,
              byPath["services/worker"]?.route == .host,
              byPath["web"]?.route == .script else {
            throw MobileProjectBuildError.invalid("Invalid monorepo route table: \(entries)")
        }
        guard MobileBuildCheck.isBuildMarkerPath("apps/ios.v2/xtool-mobile.json"),
              MobileBuildCheck.isBuildMarkerPath("apps/ios/Foo.xcodeproj/project.pbxproj"),
              MobileBuildCheck.isBuildMarkerPath("apps/ios/Foo.xcworkspace/contents.xcworkspacedata"),
              MobileBuildCheck.isBuildMarkerPath("services/worker/Cargo.toml"),
              !MobileBuildCheck.isBuildMarkerPath("artifacts/saved.xcarchive/xtool-mobile.json"),
              !MobileBuildCheck.isBuildMarkerPath("vendor/Dependency/xtool-mobile.json"),
              !MobileBuildCheck.isBuildMarkerPath("a/b/c/d/e/Package.swift"),
              !MobileBuildCheck.isBuildMarkerPath("a/README.md") else {
            throw MobileProjectBuildError.invalid("Remote build markers do not match local depth, bundles, and nested projects.")
        }
        try Data("{invalid".utf8).write(to: appMarker)
        guard MobileBuildCheck.discover(in: root).first(where: { $0.relativePath == "apps/ios" })?.route == .setup else {
            throw MobileProjectBuildError.invalid("Malformed manifest was incorrectly labeled local.")
        }
    }
}
