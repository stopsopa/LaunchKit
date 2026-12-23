// Draws Resources/AppIcon.icns (Finder, Dock, the window switcher): a rocket leaving to the
// upper right on a night-sky tile, because the app is about launching things at startup.
// Everything is drawn here with paths, there is no source image. The result is committed,
// so run it only after changing the look of the icon.
//
// (Resources/icons/streamline-freehand-color-product-launch-laptop.svg was the icon for a
// while; it is kept, but not used by this script.)
//
// Usage, from the root of the project:
//   swift scripts/make-icon.swift                    # writes Resources/AppIcon.icns
//   swift scripts/make-icon.swift /tmp/preview.png   # also writes a 1024 px preview to look at

import AppKit

let output = "Resources/AppIcon.icns"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("scripts/make-icon.swift error: \(message)\n".utf8))
    exit(1)
}

guard FileManager.default.fileExists(atPath: "Resources") else { fail("no Resources directory, run it from the root of the project") }

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

/// The rocket, nose up, around the point (0, 0), in units of the 1024 canvas.
func drawRocket() {
    // flame, behind the body
    let flame = NSBezierPath()
    flame.move(to: NSPoint(x: -62, y: -150))
    flame.curve(to: NSPoint(x: 0, y: -345), controlPoint1: NSPoint(x: -70, y: -235), controlPoint2: NSPoint(x: -22, y: -295))
    flame.curve(to: NSPoint(x: 62, y: -150), controlPoint1: NSPoint(x: 22, y: -295), controlPoint2: NSPoint(x: 70, y: -235))
    flame.close()
    NSGradient(starting: color(255, 214, 92), ending: color(255, 122, 48))!.draw(in: flame, angle: -90)

    // fins
    for side: CGFloat in [-1, 1] {
        let fin = NSBezierPath()
        fin.move(to: NSPoint(x: side * 92, y: -10))
        fin.curve(to: NSPoint(x: side * 205, y: -235), controlPoint1: NSPoint(x: side * 190, y: -60), controlPoint2: NSPoint(x: side * 215, y: -150))
        fin.curve(to: NSPoint(x: side * 92, y: -150), controlPoint1: NSPoint(x: side * 165, y: -190), controlPoint2: NSPoint(x: side * 125, y: -165))
        fin.close()
        color(198, 205, 255).setFill()
        fin.fill()
    }

    // body
    let body = NSBezierPath()
    body.move(to: NSPoint(x: 0, y: 320))
    body.curve(to: NSPoint(x: 100, y: -160), controlPoint1: NSPoint(x: 150, y: 190), controlPoint2: NSPoint(x: 128, y: -30))
    body.line(to: NSPoint(x: -100, y: -160))
    body.curve(to: NSPoint(x: 0, y: 320), controlPoint1: NSPoint(x: -128, y: -30), controlPoint2: NSPoint(x: -150, y: 190))
    body.close()
    NSGradient(starting: color(255, 255, 255), ending: color(226, 230, 255))!.draw(in: body, angle: 0)

    // window
    let window = NSBezierPath(ovalIn: NSRect(x: -52, y: 38, width: 104, height: 104))
    color(64, 52, 168).setFill()
    window.fill()
    let glass = NSBezierPath(ovalIn: NSRect(x: -36, y: 54, width: 72, height: 72))
    NSGradient(starting: color(126, 200, 255), ending: color(72, 120, 235))!.draw(in: glass, angle: -60)
}

/// Sizes follow the macOS icon grid: on a 1024 canvas the tile is 824 wide.
func png(pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let unit = CGFloat(pixels) / 1024

    // from here on everything is in units of the 1024 canvas
    let scale = NSAffineTransform()
    scale.scale(by: unit)
    scale.concat()

    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
    NSGradient(starting: color(104, 84, 232), ending: color(24, 22, 78))!.draw(in: shape, angle: -70)

    shape.addClip()

    // stars, skipped in the smallest sizes where they would be noise
    if pixels >= 64 {
        let stars: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (230, 760, 9, 0.85), (330, 640, 5, 0.6), (200, 520, 6, 0.55), (760, 250, 8, 0.7),
            (660, 190, 5, 0.5), (820, 420, 5, 0.5), (420, 820, 5, 0.55), (250, 300, 4, 0.4),
        ]
        for (x, y, r, a) in stars {
            NSColor(white: 1, alpha: a).setFill()
            NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)).fill()
        }
    }

    // the rocket flies to the upper right, slightly below the centre so the flame has room
    let place = NSAffineTransform()
    place.translateX(by: 530, yBy: 530)
    place.rotate(byDegrees: -45)
    place.scale(by: 1.02)
    place.concat()
    drawRocket()

    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}

if CommandLine.arguments.count > 1 {
    try png(pixels: 1024).write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
    print("Created \(CommandLine.arguments[1])")
}

let folder = FileManager.default.temporaryDirectory.appending(path: "AppIcon-\(UUID().uuidString).iconset")
defer { try? FileManager.default.removeItem(at: folder) }
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try png(pixels: size).write(to: folder.appending(path: "icon_\(size)x\(size).png"))
    try png(pixels: size * 2).write(to: folder.appending(path: "icon_\(size)x\(size)@2x.png"))
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", folder.path, "-o", output]
try iconutil.run()
iconutil.waitUntilExit()
if iconutil.terminationStatus != 0 { fail("iconutil exit code \(iconutil.terminationStatus)") }
print("Created \(output)")
