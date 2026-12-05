// Renders assets/icon.svg to the PNG sizes the extension uses. Run: swift scripts/render-icons.swift
import AppKit

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
guard let svg = NSImage(contentsOf: root.appendingPathComponent("assets/icon.svg")) else {
    fatalError("could not load assets/icon.svg")
}
for size in [48, 96, 128] {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)
    else {
        fatalError("could not allocate a \(size)px bitmap")
    }
    rep.size = NSSize(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    svg.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
    NSGraphicsContext.restoreGraphicsState()
    let out = root.appendingPathComponent("extension/icons/icon-\(size).png")
    try! rep.representation(using: .png, properties: [:])!.write(to: out)
    print("wrote \(out.path)")
}
