// Generates the tvOS "App Icon & Top Shelf Image" brand assets from the iOS
// app icon: the square icon centered, with its edge columns stretched out to
// the sides so the background gradient continues seamlessly.
//
//   swift scripts/make-tv-icons.swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let source = root.appendingPathComponent("Sources/Assets.xcassets/AppIcon.appiconset/icon_1024.png")
let out = root.appendingPathComponent("Sources/TV/Assets.xcassets/App Icon & Top Shelf Image.brandassets")

guard let src = CGImageSourceCreateWithURL(source as CFURL, nil),
      let icon = CGImageSourceCreateImageAtIndex(src, 0, nil) else { fatalError("can't read \(source.path)") }

func context(_ w: Int, _ h: Int) -> CGContext {
    CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

/// The icon at full height, centered, edges stretched to fill the width.
func banner(_ w: Int, _ h: Int) -> CGImage {
    let ctx = context(w, h)
    ctx.interpolationQuality = .high
    let side = CGFloat(h), x = (CGFloat(w) - side) / 2
    let left = icon.cropping(to: CGRect(x: 0, y: 0, width: 1, height: icon.height))!
    let right = icon.cropping(to: CGRect(x: icon.width - 1, y: 0, width: 1, height: icon.height))!
    ctx.draw(left, in: CGRect(x: 0, y: 0, width: x + 1, height: side))
    ctx.draw(right, in: CGRect(x: x + side - 1, y: 0, width: CGFloat(w) - x - side + 1, height: side))
    ctx.draw(icon, in: CGRect(x: x, y: 0, width: side, height: side))
    return ctx.makeImage()!
}

func transparent(_ w: Int, _ h: Int) -> CGImage { context(w, h).makeImage()! }

func write(_ image: CGImage, _ url: URL) {
    try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("can't write \(url.path)") }
}

func json(_ object: Any, _ url: URL) {
    try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try! data.write(to: url)
}

let info = ["author": "xcode", "version": 1] as [String: Any]

/// An image set of `scales` (1x, 2x…) at base size w×h.
func imageset(_ dir: URL, _ name: String, _ w: Int, _ h: Int, idiom: String, scales: [Int],
              _ render: (Int, Int) -> CGImage) {
    var images: [[String: Any]] = []
    for s in scales {
        let file = "\(name)@\(s)x.png"
        write(render(w * s, h * s), dir.appendingPathComponent(file))
        images.append(["filename": file, "idiom": idiom, "scale": "\(s)x"])
    }
    json(["images": images, "info": info], dir.appendingPathComponent("Contents.json"))
}

/// A two-layer image stack: the banner behind a transparent front layer
/// (tvOS requires at least two layers).
func imagestack(_ name: String, _ w: Int, _ h: Int, idiom: String, scales: [Int]) {
    let dir = out.appendingPathComponent("\(name).imagestack")
    for (layer, render) in [("Front", transparent), ("Back", banner)] {
        let layerDir = dir.appendingPathComponent("\(layer).imagestacklayer")
        json(["info": info], layerDir.appendingPathComponent("Contents.json"))
        imageset(layerDir.appendingPathComponent("Content.imageset"), layer.lowercased(), w, h,
                 idiom: idiom, scales: scales, render)
    }
    json(["info": info, "layers": [["filename": "Front.imagestacklayer"], ["filename": "Back.imagestacklayer"]]],
         dir.appendingPathComponent("Contents.json"))
}

try? FileManager.default.removeItem(at: out)
imagestack("App Icon", 400, 240, idiom: "tv", scales: [1, 2])
imagestack("App Icon - App Store", 1280, 768, idiom: "tv-marketing", scales: [1])
imageset(out.appendingPathComponent("Top Shelf Image.imageset"), "top_shelf", 1920, 720,
         idiom: "tv", scales: [1, 2], banner)
imageset(out.appendingPathComponent("Top Shelf Image Wide.imageset"), "top_shelf_wide", 2320, 720,
         idiom: "tv", scales: [1, 2], banner)
json(["assets": [
    ["filename": "App Icon - App Store.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "1280x768"],
    ["filename": "App Icon.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "400x240"],
    ["filename": "Top Shelf Image Wide.imageset", "idiom": "tv", "role": "top-shelf-image-wide", "size": "2320x720"],
    ["filename": "Top Shelf Image.imageset", "idiom": "tv", "role": "top-shelf-image", "size": "1920x720"],
], "info": info], out.appendingPathComponent("Contents.json"))
json(["info": info], out.deletingLastPathComponent().appendingPathComponent("Contents.json"))
print("wrote \(out.path)")
