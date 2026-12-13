import Foundation

enum TargetSettingsChecks {
    private static func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw MobileProjectBuildError.invalid("Target settings fixture: " + message) }
    }
    private static func rejects(_ message: String, _ operation: () throws -> Void) throws {
        do { try operation() } catch { return }
        throw MobileProjectBuildError.invalid("Target settings erroneously accepted " + message)
    }

    static func run(in parent: URL, xcodeProject: MobileProject, toolchain: PreparedToolchain, engine: any MobileProjectCompiler) throws {
        let fm = FileManager.default
        let app = try MobileAppStarter.create(in: parent)
        let root = app.root
        let file = root.appendingPathComponent(MobileAppManifest.filename)
        func read() throws -> [String: Any] {
            guard let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else {
                throw MobileProjectBuildError.invalid("Bad settings fixture manifest")
            }
            return json
        }
        func write(_ json: [String: Any]) throws { try JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic) }
        let custom: [String: Any] = [
            "CFBundleDisplayName": "Studio Original",
            "CFBundleShortVersionString": "3.4", "CFBundleVersion": "90",
            "UIDeviceFamily": [1, 2],
            "CFBundleIcons": ["CFBundleAlternateIcons": ["Other": ["CFBundleIconFiles": ["Alt"]]],
                              "CFBundlePrimaryIcon": ["CFBundleIconName": "AssetName"]],
            "OptionalSourceKey": "untouched"
        ]
        let source = root.appendingPathComponent("AppInfo.plist")
        let sourceBytes = try PropertyListSerialization.data(fromPropertyList: custom, format: .binary, options: 0)
        try sourceBytes.write(to: source)
        var raw = try read()
        raw["future"] = ["v": [1, 2, 7], "enabled": true] as [String: Any]
        raw["projectSettings"] = ["someFutureField": ["untouched"]]
        raw["infoPlist"] = "AppInfo.plist"
        var targets = raw["targets"] as! [[String: Any]]
        targets[0]["futureTargetField"] = ["untouched"]
        raw["targets"] = targets
        try write(raw)
        let doc = try MobileProjectSettingsDocument.open(root: root)
        let before = try Data(contentsOf: file)
        try check(doc.isEditable && doc.initial.shortVersion == "3.4" && doc.initial.buildVersion == "90" &&
                 doc.initial.displayName == "Studio Original", "effective explicit source plist values")
        try doc.save(doc.initial)
        try check(Data(contentsOf: file) == before, "no-op reformatted original manifest")
        let xcode = try MobileProjectSettingsDocument.open(root: xcodeProject.root)
        try check(!xcode.isEditable, "Xcode-only target must be read-only")
        var xdraft = xcode.initial; xdraft.displayName = "Not written"
        try rejects("Xcode source write") { try xcode.save(xdraft) }
        try check(!fm.fileExists(atPath: xcodeProject.root.appendingPathComponent(MobileAppManifest.filename).path), "read-only converted Xcode source")

        var draft = doc.initial
        draft.bundleIdentifier = "com.example.studio2"; draft.displayName = "Studio Mobile"
        draft.shortVersion = "4.2.1"; draft.buildVersion = "104.2"; draft.deploymentTarget = "17.2"
        draft.deviceFamilies = [2]; draft.phoneOrientations = [MobileInterfaceOrientation.portrait.rawValue]
        draft.padOrientations = [MobileInterfaceOrientation.landscapeLeft.rawValue]
        draft.frameworks = ["Foundation", "CoreMotion"]
        let icons = root.appendingPathComponent("prepared-icons")
        try fm.createDirectory(at: icons, withIntermediateDirectories: false)
        let fixtures = URL(fileURLWithPath: "Tests/MobileProjectTests/Fixtures/TargetIcons", isDirectory: true)
        for rendition in MobileProjectIcon.renditions {
            try fm.copyItem(at: fixtures.appendingPathComponent("\(rendition.pixels).png"),
                            to: icons.appendingPathComponent(rendition.filename))
        }
        let variant = icons.appendingPathComponent(MobileProjectIcon.renditions[0].filename)
        let validPNG = try Data(contentsOf: variant)
        try validPNG.prefix(24).write(to: variant)
        try rejects("header-only icon") { _ = try MobileProjectIcon.files(in: icons.lastPathComponent, root: root) }
        try validPNG.write(to: variant)
        let aliasRoot = parent.appendingPathComponent("link-project")
        try fm.createDirectory(at: aliasRoot, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: aliasRoot.appendingPathComponent(MobileAppManifest.filename), withDestinationURL: file)
        try rejects("linked manifest replacement") { _ = try MobileProjectSettingsDocument.open(root: aliasRoot) }
#if canImport(CoreGraphics) && canImport(ImageIO)
        let generated = root.appendingPathComponent("generated-icon-check")
        try MobileProjectIcon.writeRenditions(from: Data(contentsOf: fixtures.appendingPathComponent("180.png")), toNewFolder: generated)
        try check(try MobileProjectIcon.files(in: generated.lastPathComponent, root: root).count == 14,
                  "source PNG did not generate each device variant")
#endif
        draft.iconDirectory = icons.lastPathComponent
        try doc.save(draft)
        let updated = try read()
        try check((updated["future"] as? [String: Any])?["v"] as? [Int] == [1, 2, 7], "unknown root fields lost")
        try check((updated["projectSettings"] as? [String: Any])?["someFutureField"] as? [String] == ["untouched"], "unknown settings lost")
        try check((updated["targets"] as? [[String: Any]])?.first?["futureTargetField"] as? [String] == ["untouched"], "unknown target fields lost")
        try check(Data(contentsOf: source) == sourceBytes, "source Info.plist should stay byte-for-byte unchanged")
        let reloaded = try MobileProjectSettingsDocument.open(root: root)
        try check(reloaded.initial == draft, "saved values do not round-trip")
        try rejects("stale file write") { try doc.save(draft) }

        let output = try MobileProjectBuilder.build(project: app, toolchain: toolchain, engine: engine,
                                                     outputDirectory: parent.appendingPathComponent("build"))
        let ipa = try Data(contentsOf: output.ipaURL)
        guard let left = ipa.range(of: Data("<?xml".utf8)), let right = ipa.range(of: Data("</plist>".utf8)),
              let plist = try PropertyListSerialization.propertyList(from: ipa.subdata(in: left.lowerBound..<right.upperBound), format: nil) as? [String: Any] else {
            throw MobileProjectBuildError.invalid("Could not inspect packaged app Info.plist")
        }
        try check(plist["CFBundleDisplayName"] as? String == "Studio Mobile" && plist["CFBundleIdentifier"] as? String == "com.example.studio2"
                && plist["CFBundleShortVersionString"] as? String == "4.2.1" && plist["CFBundleVersion"] as? String == "104.2"
                && plist["MinimumOSVersion"] as? String == "17.2" && plist["UIDeviceFamily"] as? [Int] == [2],
                  "built IPA metadata differs from editor")
        try check(plist["UISupportedInterfaceOrientations~ipad"] as? [String] == draft.padOrientations &&
                  plist["UISupportedInterfaceOrientations~iphone"] as? [String] == draft.phoneOrientations,
                  "device-specific orientation packaging")
        let iconsInPlist = plist["CFBundleIcons"] as? [String: Any]
        let primary = iconsInPlist?["CFBundlePrimaryIcon"] as? [String: Any]
        try check(primary?["CFBundleIconName"] == nil && (primary?["CFBundleIconFiles"] as? [String])?.contains("XToolMobileIcon60") == true,
                  "separate PNG references")
        try check(iconsInPlist?["CFBundleAlternateIcons"] != nil && plist["OptionalSourceKey"] as? String == "untouched", "partial override masked custom plist")
        for rendition in MobileProjectIcon.renditions {
            try check(ipa.range(of: Data(("Payload/HelloApp.app/" + rendition.filename).utf8)) != nil, "missing packaged PNG " + rendition.filename)
        }
        try check((try String(contentsOf: output.logURL, encoding: .utf8)).contains("CoreMotion"), "framework edit never reached linker")
        let saved = try Data(contentsOf: file)
        for transform in [
            { (draft: inout MobileProjectSettingsDraft) in draft.bundleIdentifier = "bad..id" },
            { $0.buildVersion = "-1" }, { $0.shortVersion = "unreleased" }, { $0.deviceFamilies = [] },
            { $0.padOrientations = ["raw"] }, { $0.frameworks = ["-Xlinker"] }, { $0.deploymentTarget = "12.0" },
            { $0.iconDirectory = "../outside" }, { $0.iconDirectory = "Icon.xcassets" }, { $0.displayName = "" }
        ] {
            var bad = draft; transform(&bad)
            try rejects("invalid project setting") { try reloaded.save(bad) }
        }
        try rejects("invalid PNG input") { try reloaded.save(draft, newIconPNG: Data("bad".utf8)) }
        try check(Data(contentsOf: file) == saved, "invalid edit changed manifest")
        var reverted = draft; reverted.iconDirectory = nil
        try reloaded.save(reverted)
        let restoredManifest = try MobileAppManifest.load(from: root)
        var restored = custom; try restoredManifest.projectSettings?.apply(to: &restored, manifest: restoredManifest)
        try check(((restored["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any])?["CFBundleIconName"] as? String == "AssetName", "restoring source icons")
        var extFixture = try read()
        extFixture["extensions"] = [["name": "Widget", "executableTarget": "Greeting", "infoPlist": "Widget.plist",
                                    "bundleIdentifier": "com.example.studio2.widget", "futureExtSetting": "keep"]]
        try write(extFixture)
        let exts = try MobileProjectSettingsDocument.open(root: root)
        var extEdit = exts.initial; extEdit.bundleIdentifier = "com.test.renamed"
        try rejects("renamed app orphaning extension ID") { try exts.save(extEdit) }
        extEdit.extensions[0].bundleIdentifier = "com.test.renamed.widget"; extEdit.extensions[0].frameworks = ["WidgetKit"]
        try exts.save(extEdit)
        let extRaw = (try read())["extensions"] as? [[String: Any]]
        try check(extRaw?.first?["frameworks"] as? [String] == ["WidgetKit"] &&
                  extRaw?.first?["futureExtSetting"] as? String == "keep", "extension-specific updates damaged other fields")
        let drift = try MobileProjectSettingsDocument.open(root: root)
        try Data("other contents".utf8).write(to: source)
        var drifted = drift.initial; drifted.buildVersion = "111"
        try rejects("source Info.plist changed") { try drift.save(drifted) }
        print("Project settings: metadata, 14 PNG renditions in unsigned IPA, linking, extension IDs, safe edits, stale writes and Xcode read-only checks passed")
    }
}
