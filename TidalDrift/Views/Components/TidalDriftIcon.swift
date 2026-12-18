import AppKit
import SwiftUI

struct TidalDriftAppIcon: View {
    let size: CGFloat

    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable().frame(width: size, height: size)
    }
}

enum TidalDriftMenuBarIcon {
    // One continuous crest with a cutout broad enough for a non-Retina menu bar.
    static func image() -> NSImage {
        let icon = NSImage(size: NSSize(width: 20, height: 18), flipped: true) { _ in
            let wave = NSBezierPath()
            wave.move(to: NSPoint(x: 19.5, y: 12))
            wave.curve(to: NSPoint(x: 1, y: 10), controlPoint1: NSPoint(x: 14, y: 19), controlPoint2: NSPoint(x: 1, y: 19))
            wave.curve(to: NSPoint(x: 15, y: 8), controlPoint1: NSPoint(x: 1, y: 0), controlPoint2: NSPoint(x: 14, y: -2))
            wave.curve(to: NSPoint(x: 8, y: 9), controlPoint1: NSPoint(x: 13, y: 5), controlPoint2: NSPoint(x: 8, y: 6))
            wave.curve(to: NSPoint(x: 19.5, y: 12), controlPoint1: NSPoint(x: 8, y: 13), controlPoint2: NSPoint(x: 15, y: 14))
            wave.close()
            NSColor.black.setFill()
            wave.fill()
            return true
        }
        icon.isTemplate = true
        return icon
    }
}
