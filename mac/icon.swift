// 앱 아이콘을 그립니다. build.sh가 AppIcon.icns가 없을 때 한 번 실행합니다.
import AppKit
let folder = CommandLine.arguments[1]
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let c = NSGraphicsContext.current!.cgContext
    c.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ color: Int) {
        NSColor(srgbRed: CGFloat(color >> 16 & 255) / 255, green: CGFloat(color >> 8 & 255) / 255, blue: CGFloat(color & 255) / 255, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r).fill()
    }
    box(100, 100, 824, 824, 186, 0xf3f2ee)
    box(218, 262, 588, 30, 4, 0x2a2a2c)            // the shelf
    box(262, 292, 104, 430, 8, 0x2a2a2c)           // books of different heights on it
    box(384, 292, 76, 356, 8, 0xb9b8b2)
    box(478, 292, 124, 470, 8, 0x0b5c50)
    c.saveGState(); c.translateBy(x: 634, y: 292); c.rotate(by: 0.0); box(0, 0, 118, 396, 8, 0xd9a520); c.restoreGState()
    box(262, 622, 104, 20, 0, 0xf3f2ee); box(478, 660, 124, 20, 0, 0xf3f2ee); box(478, 372, 124, 20, 0, 0xf3f2ee); box(634, 590, 118, 20, 0, 0xf3f2ee)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: folder + "/icon_" + name + ".png"))
}
