import Foundation
#if canImport(CoreGraphics) && canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// Loose PNG home-screen icons supported by unsigned device IPAs. This is not
/// actool: we do not compile xcassets or claim App Store icon validation.
public enum MobileProjectIcon {
    struct Rendition: Sendable {
        let base: String
        let scale: Int
        let pixels: Int
        var filename: String { base + (scale == 1 ? "" : "@\(scale)x") + ".png" }
        func path(in directory: String) -> String { directory + "/" + filename }
    }

    // The point-based names are shared between devices; all pixel variants
    // are real images. The 83.5-point iPad Pro icon is 167 pixels, not 166.
    static let renditions: [Rendition] = [
        ("20", [(1, 20), (2, 40), (3, 60)]),
        ("29", [(1, 29), (2, 58), (3, 87)]),
        ("40", [(1, 40), (2, 80), (3, 120)]),
        ("60", [(2, 120), (3, 180)]),
        ("76", [(1, 76), (2, 152)]),
        ("83p5", [(2, 167)])
    ].flatMap { (label: String, sizes: [(Int, Int)]) in
        sizes.map { Rendition(base: "XToolMobileIcon" + label, scale: $0.0, pixels: $0.1) }
    }

    /// The precise prepared PNG inputs, relative to the checkout even for a
    /// nested manifest. Do not include unrelated files from the icon folder.
    public static func declaredPaths(
        in manifestData: Data, relativeTo manifestPath: String = MobileAppManifest.filename
    ) throws -> [String] {
        let manifest = try JSONDecoder().decode(MobileAppManifest.self, from: manifestData)
        return declaredPaths(in: manifest, relativeTo: manifestPath)
    }

    static func declaredPaths(
        in manifest: MobileAppManifest, relativeTo manifestPath: String = MobileAppManifest.filename
    ) -> [String] {
        guard let directory = manifest.projectSettings?.iconDirectory else { return [] }
        let prefix = manifestPath.lastIndex(of: "/").map { String(manifestPath[...$0]) } ?? ""
        return renditions.map { prefix + $0.path(in: directory) }
    }

    static func applyMetadata(to plist: inout [String: Any]) {
        func set(_ key: String, names: [String]) {
            var icons = plist[key] as? [String: Any] ?? [:]
            var primary = icons["CFBundlePrimaryIcon"] as? [String: Any] ?? [:]
            primary.removeValue(forKey: "CFBundleIconName") // catalog name must not shadow PNGs
            primary["CFBundleIconFiles"] = names
            icons["CFBundlePrimaryIcon"] = primary
            plist[key] = icons // alternate icons and auxiliary keys survive
        }
        let prefix = "XToolMobileIcon"
        let phone = ["20", "29", "40", "60"].map { prefix + $0 }
        let pad = ["20", "29", "40", "76", "83p5"].map { prefix + $0 }
        set("CFBundleIcons", names: phone)
        if plist["CFBundleIcons~iphone"] != nil { set("CFBundleIcons~iphone", names: phone) }
        set("CFBundleIcons~ipad", names: pad)
        for legacy in ["CFBundleIconFile", "CFBundleIconName"] { plist.removeValue(forKey: legacy) }
        plist["CFBundleIconFiles"] = phone
        plist["CFBundleIconFiles~ipad"] = pad
    }

    static func dimensions(of data: Data) throws -> (Int, Int) {
        let bytes = [UInt8](data.prefix(24))
        guard bytes.count == 24,
              Array(bytes[0..<16]) == [137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82] else {
            throw MobileProjectBuildError.invalid("Choose a PNG image, not a renamed file or an asset catalog.")
        }
        func read32(_ start: Int) -> Int {
            bytes[start..<(start + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        return (read32(16), read32(20))
    }

    // Also reject renamed/truncated files on Linux, where ImageIO is unavailable.
    private static func isCompletePNG(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        var offset = 8, sawData = false
        while offset <= bytes.count - 12 {
            let length = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            guard length <= bytes.count - offset - 12 else { return false }
            let id = String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self)
            offset += 12 + length
            if id == "acTL" { return false }
            if id == "IDAT", length > 0 { sawData = true }
            if id == "IEND" { return sawData && length == 0 && offset == bytes.count }
        }
        return false
    }

    static func files(in directory: String, root: URL) throws -> [MobileIPAFile] {
        guard !directory.isEmpty else { throw MobileProjectBuildError.invalid("The icon folder is empty.") }
        return try renditions.map { size in
            let url = try MobileProjectPaths.input(size.path(in: directory), root: root)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let limit = 2 * 1024 * 1024
            let bytes = try handle.read(upToCount: limit + 1) ?? Data()
            let (w, h) = try dimensions(of: bytes)
            guard bytes.count <= limit, w == size.pixels, h == size.pixels, isCompletePNG(bytes) else {
                throw MobileProjectBuildError.invalid("Icon \(size.filename) must be a complete \(size.pixels) × \(size.pixels) PNG, up to 2 MiB.")
            }
#if canImport(CoreGraphics) && canImport(ImageIO)
            guard let decoder = CGImageSourceCreateWithData(bytes as CFData, nil), CGImageSourceGetCount(decoder) == 1,
                  CGImageSourceCreateImageAtIndex(decoder, 0, nil) != nil, CGImageSourceGetStatusAtIndex(decoder, 0) == .statusComplete else {
                throw MobileProjectBuildError.invalid("Could not decode prepared PNG \(size.filename).")
            }
#endif
            return MobileIPAFile(sourceURL: url, relativePath: size.filename)
        }
    }

    /// Writes a *new* folder only. The editor publishes the manifest last and
    /// removes this folder on failure. Never alters a user's source PNG/catalog.
    static func writeRenditions(from data: Data, toNewFolder folder: URL) throws {
        let (w, h) = try dimensions(of: data)
        guard w == h, (180...4096).contains(w), data.count <= 16 * 1024 * 1024 else {
            throw MobileProjectBuildError.invalid("Use a square 180–4096 px PNG, up to 16 MiB. 1024 × 1024 is a good source size.")
        }
#if canImport(CoreGraphics) && canImport(ImageIO)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let sourceType = CGImageSourceGetType(source), sourceType as String == "public.png",
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == w, image.height == h, let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw MobileProjectBuildError.invalid("The PNG cannot be decoded as a complete, single image.")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            for size in renditions {
                guard let context = CGContext(data: nil, width: size.pixels, height: size.pixels,
                    bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                    throw MobileProjectBuildError.invalid("Could not create the app icon canvas.")
                }
                let rect = CGRect(x: 0, y: 0, width: size.pixels, height: size.pixels)
                context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
                context.fill(rect)
                context.interpolationQuality = .high
                context.draw(image, in: rect)
                guard let scaled = context.makeImage(),
                      let destination = CGImageDestinationCreateWithURL(folder.appendingPathComponent(size.filename) as CFURL,
                        "public.png" as CFString, 1, nil) else {
                    throw MobileProjectBuildError.invalid("Could not write \(size.filename).")
                }
                CGImageDestinationAddImage(destination, scaled, nil)
                guard CGImageDestinationFinalize(destination) else {
                    throw MobileProjectBuildError.invalid("Could not finish \(size.filename).")
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
#else
        throw MobileProjectBuildError.invalid("Preparing a source PNG requires ImageIO on iPad, iPhone or Mac. Existing prepared PNG icon folders can still be packaged here.")
#endif
    }
}
