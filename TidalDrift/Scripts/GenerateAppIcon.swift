#!/usr/bin/env swift
import AppKit

// The opaque master is shared with iOS. macOS needs built-in padding and a mask.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let source = root.appendingPathComponent("Scripts/AppIconMaster.png")
let directory = root.appendingPathComponent("Resources/AppIcon.iconset")
let image = try NSBitmapImageRep(data: Data(contentsOf: source))!
precondition(image.pixelsWide == 1024 && image.pixelsHigh == 1024 && !image.hasAlpha)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
for points in [16,32,128,256,512] {
    for scale in [1,2] {
        let n = points * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32)!
        let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
        ctx.scaleBy(x: CGFloat(n)/1024, y: CGFloat(n)/1024)
        ctx.interpolationQuality = .high
        let pad: CGFloat = points <= 32 ? 64 : 100
        let rect = CGRect(x: pad, y: pad, width: 1024-2*pad, height: 1024-2*pad)
        let mask = CGPath(roundedRect: rect, cornerWidth: rect.width*0.224, cornerHeight: rect.height*0.224, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 24, color: CGColor(gray: 0, alpha: 0.35))
        ctx.addPath(mask)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.addPath(mask)
        ctx.clip()
        ctx.draw(image.cgImage!, in: rect)
        ctx.addPath(mask)
        ctx.setLineWidth(5)
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.24))
        ctx.strokePath()
        let name = "icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name))
    }
}
// Modern ICNS chunks contain the original PNG data and big-endian lengths.
func chunk(_ tag: String, _ payload: Data) -> Data {
    var length = UInt32(payload.count + 8).bigEndian
    return Data(tag.utf8) + withUnsafeBytes(of: &length) { Data($0) } + payload
}
var icons = Data()
for (points, standard, retina) in [(16,"icp4","ic11"), (32,"icp5","ic12"),
                                  (128,"ic07","ic13"), (256,"ic08","ic14"), (512,"ic09","ic10")] {
    for (tag, suffix) in [(standard,""), (retina,"@2x")] {
        let file = directory.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
        icons.append(chunk(tag, try Data(contentsOf: file)))
    }
}
let output = root.appendingPathComponent("Resources/AppIcon.icns")
try chunk("icns", icons).write(to: output, options: .atomic)
let decoded = NSImage(contentsOf: output)!
precondition(decoded.representations.contains { $0.pixelsWide == 1024 })
print(decoded.representations.map { $0.pixelsWide })
