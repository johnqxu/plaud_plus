// SPDX-License-Identifier: MPL-2.0
import AppKit

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let transform = NSAffineTransform()
        transform.scale(by: CGFloat(pixels) / 1024)
        transform.translateX(by: 512, yBy: 512)
        transform.concat()
        let plate = NSBezierPath(roundedRect: NSRect(x: -420, y: -420, width: 840, height: 840), xRadius: 190, yRadius: 190)
        NSGradient(starting: NSColor(red: 0.04, green: 0.48, blue: 0.5, alpha: 1),
                   ending: NSColor(red: 0.06, green: 0.15, blue: 0.22, alpha: 1))!.draw(in: plate, angle: -70)
        NSColor.white.withAlphaComponent(0.32).setStroke()
        for r: CGFloat in [210, 310] {
            let ring = NSBezierPath(ovalIn: NSRect(x: -r, y: -r, width: 2*r, height: 2*r))
            ring.lineWidth = 13
            ring.stroke()
        }
        let angle = NSAffineTransform()
        angle.rotate(byDegrees: -22)
        angle.concat()
        NSColor.white.setFill()
        NSBezierPath(roundedRect: NSRect(x: -101, y: -293, width: 202, height: 586), xRadius: 101, yRadius: 101).fill()
        NSColor(red: 0.06, green: 0.25, blue: 0.3, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: -21, y: 186, width: 42, height: 42)).fill()
        NSBezierPath(roundedRect: NSRect(x: -36, y: -92, width: 72, height: 184), xRadius: 36, yRadius: 36).fill()
        NSGraphicsContext.current = nil
        let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name))
    }
}
