// Draws LunaTV's layered tvOS app icon and top shelf images into LunaTV/Assets.xcassets.
// Run from tvOS-test: swift tools/make-icon.swift
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

let root = "LunaTV/Assets.xcassets/App Icon & Top Shelf Image.brandassets"
func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
}
let space = CGColorSpace(name: CGColorSpace.sRGB)!

enum Layer { case back, middle, front }

// MARK: Luna artwork, traced from Luna's own splash screen

/// Coverage mask (0...1, white on Luna violet) of Luna's 2732x2048 iPad splash: the mark above the "luna" wordmark.
struct Mask {
    let w: Int, h: Int, v: [Float]
    func at(_ x: Int, _ y: Int) -> Float { x < 0 || y < 0 || x >= w || y >= h ? 0 : v[y * w + x] }
    func bilinear(_ x: CGFloat, _ y: CGFloat) -> Float {
        let x0 = Int(floor(x)), y0 = Int(floor(y)), fx = Float(x - floor(x)), fy = Float(y - floor(y))
        let top = at(x0, y0) * (1 - fx) + at(x0 + 1, y0) * fx, bottom = at(x0, y0 + 1) * (1 - fx) + at(x0 + 1, y0 + 1) * fx
        return top * (1 - fy) + bottom * fy
    }
}
let splash: Mask = {
    let url = URL(string: "https://m.media-amazon.com/images/G/01/T/TC05316420/A07531864/brand/apple-splash-2732-2048.png")!
    let src = CGImageSourceCreateWithData(try! Data(contentsOf: url) as CFData, nil)!
    let img = CGImageSourceCreateImageAtIndex(src, 0, nil)!
    let w = img.width, h = img.height
    let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    let px = c.data!.assumingMemoryBound(to: UInt8.self)  // row 0 is the top of the image
    // Green separates white (255) from the violet (about 0x1E to 0x46).
    return Mask(w: w, h: h, v: (0..<w * h).map { max(0, min(1, (Float(px[$0 * 4 + 1]) - 80) / 175)) })
}()

/// Bounding boxes of the mark and the wordmark: the two runs of rows that contain white.
let (markBox, wordBox): (CGRect, CGRect) = {
    let rows = (0..<splash.h).map { y in (0..<splash.w).contains { splash.at($0, y) > 0.5 } }
    var runs: [ClosedRange<Int>] = [], start: Int?
    for (y, on) in rows.enumerated() {
        if on, start == nil { start = y }
        if !on, let s = start { runs.append(s...(y - 1)); start = nil }
    }
    precondition(runs.count == 2, "expected mark + wordmark in the splash, found \(runs.count) runs")
    func box(_ r: ClosedRange<Int>) -> CGRect {
        let cols = (0..<splash.w).filter { x in r.contains { splash.at(x, $0) > 0.5 } }
        return CGRect(x: cols.first! - 3, y: r.lowerBound - 3, width: cols.last! - cols.first! + 7, height: r.count + 6)
    }
    return (box(runs[0]), box(runs[1]))
}()

/// White image of the `box` region of the splash, `size` pixels big. Upscaling re-sharpens the edge
/// (bilinear coverage pushed through a ramp one output pixel wide); downscaling supersamples.
func trace(_ box: CGRect, _ size: CGSize) -> CGImage {
    let w = Int(size.width.rounded()), h = Int(size.height.rounded()), scale = size.height / box.height
    let n = max(1, Int(ceil(1 / scale)))
    var out = [UInt8](repeating: 0, count: w * h * 4)
    for y in 0..<h { for x in 0..<w {
        var v: Float = 0
        for sy in 0..<n { for sx in 0..<n {
            v += splash.bilinear(box.minX + (CGFloat(x) + (CGFloat(sx) + 0.5) / CGFloat(n)) / scale - 0.5,
                                 box.minY + (CGFloat(y) + (CGFloat(sy) + 0.5) / CGFloat(n)) / scale - 0.5)
        } }
        v /= Float(n * n)
        if scale > 1 { v = max(0, min(1, (v - 0.5) * Float(scale) + 0.5)) }
        let a = UInt8(v * 255), i = ((h - 1 - y) * w + x) * 4  // rows stored bottom-up: our contexts are flipped to y-down
        out[i] = a; out[i + 1] = a; out[i + 2] = a; out[i + 3] = a
    } }
    let provider = CGDataProvider(data: Data(out) as CFData)!
    return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                   decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
}

// MARK: Layout

/// Where the mark, the wordmark and the "atv" label go; y points down.
struct Scene {
    let w: CGFloat, h: CGFloat, wide: Bool
    var markH: CGFloat { 0.40 * h }
    var markSize: CGSize { CGSize(width: markBox.width * markH / markBox.height, height: markH) }
    /// Luna's lockup sets the wordmark a little shorter than the mark.
    var wordSize: CGSize { let wh = 0.86 * markH; return CGSize(width: wordBox.width * wh / wordBox.height, height: wh) }
    /// System font (SF), sized so its x-height matches the wordmark's (about 0.68 of its height).
    var atvFont: CTFont {
        let probe = CTFontCreateUIFontForLanguage(.system, 100, nil)!
        let traits = [kCTFontWeightTrait: wide ? 0.1 : 0.23] as CFDictionary  // match the wordmark stroke on the shelf
        let desc = CTFontDescriptorCreateCopyWithAttributes(CTFontCopyFontDescriptor(probe), [kCTFontTraitsAttribute: traits] as CFDictionary)
        let xHeight = wide ? 0.68 * wordSize.height : 0.09 * h
        return CTFontCreateWithFontDescriptor(desc, 100 * xHeight / CTFontGetXHeight(probe), nil)
    }
    var atv: CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: "atv", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): atvFont,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true]))
    }
    var atvWidth: CGFloat { CTLineGetTypographicBounds(atv, nil, nil, nil) }
    /// Icon: mark above "atv", like Luna's stacked splash. Top shelf: mark, "luna", "atv" in a row.
    var mark: CGRect {
        if wide {
            let gap = 0.22 * markH, space = 0.28 * markH
            let total = markSize.width + gap + wordSize.width + space + atvWidth
            return CGRect(origin: CGPoint(x: (w - total) / 2, y: (h - markH) / 2), size: markSize)
        }
        let total = markH + 0.08 * h + CTFontGetXHeight(atvFont) * 1.25
        return CGRect(origin: CGPoint(x: (w - markSize.width) / 2, y: (h - total) / 2), size: markSize)
    }
    var word: CGRect { CGRect(origin: CGPoint(x: mark.maxX + 0.22 * markH, y: mark.maxY - wordSize.height), size: wordSize) }
    /// Baseline origin of "atv": after the wordmark on the shelf (the wordmark's box bottom is its baseline), under the mark on the icon.
    var atvOrigin: CGPoint {
        wide ? CGPoint(x: word.maxX + 0.28 * markH, y: word.maxY - 0.01 * h)
             : CGPoint(x: (w - atvWidth) / 2, y: mark.maxY + 0.08 * h + CTFontGetXHeight(atvFont) * 1.25)
    }
}

func back(_ c: CGContext, _ s: Scene) {
    // Luna's splash gradient: #9146FF top left to #731EFF bottom right.
    let field = CGGradient(colorsSpace: space, colors: [rgb(0x9146FF), rgb(0x731EFF)] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(field, start: .zero, end: CGPoint(x: s.w, y: s.h), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func middle(_ c: CGContext, _ s: Scene) {
    // Soft halo behind the mark, so it lifts off the field when the icon tilts.
    let halo = CGGradient(colorsSpace: space, colors: [rgb(0xC9A2FF, 0.25), rgb(0xC9A2FF, 0)] as CFArray, locations: [0, 1])!
    let m = CGPoint(x: s.mark.midX, y: s.mark.midY)
    c.drawRadialGradient(halo, startCenter: m, startRadius: 0, endCenter: m, endRadius: s.markH * 1.1, options: [])
}

func front(_ c: CGContext, _ s: Scene) {
    c.setShadow(offset: CGSize(width: 0, height: 0.012 * s.h), blur: 0.04 * s.h, color: rgb(0x2A0870, 0.4))
    c.beginTransparencyLayer(auxiliaryInfo: nil)
    c.draw(trace(markBox, s.markSize), in: s.mark)
    if s.wide { c.draw(trace(wordBox, s.wordSize), in: s.word) }
    c.saveGState()
    c.setFillColor(rgb(0xFFFFFF, s.wide ? 0.7 : 1))
    c.textMatrix = CGAffineTransform(scaleX: 1, y: -1)  // the context is flipped to y-down
    c.textPosition = s.atvOrigin
    CTLineDraw(s.atv, c)
    c.restoreGState()
    c.endTransparencyLayer()
}

func render(_ w: Int, _ h: Int, _ layers: [Layer], to path: String) {
    // tvOS wants the back layer and Top Shelf images opaque; only the upper icon layers carry alpha.
    let alpha: CGImageAlphaInfo = layers.contains(.back) ? .noneSkipLast : .premultipliedLast
    let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                      bitmapInfo: alpha.rawValue)!
    c.translateBy(x: 0, y: CGFloat(h)); c.scaleBy(x: 1, y: -1)  // y down
    let s = Scene(w: CGFloat(w), h: CGFloat(h), wide: CGFloat(w) / CGFloat(h) > 2)
    for l in layers {
        c.saveGState()
        switch l { case .back: back(c, s); case .middle: middle(c, s); case .front: front(c, s) }
        c.restoreGState()
    }
    try! FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, c.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(dest), "failed to write \(path)")
}

func json(_ obj: Any, _ path: String) {
    try! FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try! JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path))
}
let info = ["author": "xcode", "version": 1] as [String: Any]

func stack(_ name: String, _ w: Int, _ h: Int, idiom: String, scales: [Int]) {
    let dir = "\(root)/\(name).imagestack"
    let names: [(String, Layer)] = [("Front", .front), ("Middle", .middle), ("Back", .back)]
    json(["info": info, "layers": names.map { ["filename": "\($0.0).imagestacklayer"] }], "\(dir)/Contents.json")
    for (n, l) in names {
        let set = "\(dir)/\(n).imagestacklayer/Content.imageset"
        json(["info": info], "\(dir)/\(n).imagestacklayer/Contents.json")
        var images: [[String: String]] = []
        for k in scales {
            let file = "\(n.lowercased())\(k > 1 ? "@\(k)x" : "").png"
            render(w * k, h * k, [l], to: "\(set)/\(file)")
            images.append(["filename": file, "idiom": idiom, "scale": "\(k)x"])
        }
        json(["images": images, "info": info], "\(set)/Contents.json")
    }
}

func flat(_ name: String, _ w: Int, _ h: Int) {
    let set = "\(root)/\(name).imageset"
    var images: [[String: String]] = []
    for k in [1, 2] {
        let file = "\(name.lowercased().replacingOccurrences(of: " ", with: "-"))\(k > 1 ? "@2x" : "").png"
        render(w * k, h * k, [.back, .middle, .front], to: "\(set)/\(file)")
        images.append(["filename": file, "idiom": "tv", "scale": "\(k)x"])
    }
    json(["images": images, "info": info], "\(set)/Contents.json")
}

json(["info": info], "LunaTV/Assets.xcassets/Contents.json")
stack("App Icon", 400, 240, idiom: "tv", scales: [1, 2])
stack("App Icon - App Store", 1280, 768, idiom: "tv-marketing", scales: [1])
flat("Top Shelf Image", 1920, 720)
flat("Top Shelf Image Wide", 2320, 720)
json(["assets": [
    ["filename": "App Icon - App Store.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "1280x768"],
    ["filename": "App Icon.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "400x240"],
    ["filename": "Top Shelf Image Wide.imageset", "idiom": "tv", "role": "top-shelf-image-wide", "size": "2320x720"],
    ["filename": "Top Shelf Image.imageset", "idiom": "tv", "role": "top-shelf-image", "size": "1920x720"],
], "info": info], "\(root)/Contents.json")

// Flat preview of the icon for review (git-ignored *.png at the tvOS-test root).
if CommandLine.arguments.count > 1 {
    let path = (CommandLine.arguments[1] as NSString).expandingTildeInPath
    render(800, 480, [.back, .middle, .front], to: path.hasPrefix("/") ? path : "./" + path)
}
print("done")
