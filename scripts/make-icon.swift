// Draws Resources/AppIcon.icns (Finder, Dock, the window switcher) from the SVG of a rocket
// leaving a laptop, because the app is about launching things when the computer starts.
// The SVG keeps its own colors (black lines, blue flame), this script only puts it on a light
// tile of the macOS icon shape. The result is committed, so run it only after changing the SVG
// or the look of the tile.
//
// The SVG is "product-launch-laptop" of Streamline Freehand color icons, license CC BY 4.0
// (credit in README.md).
//
// Usage, from the root of the project:
//   swift scripts/make-icon.swift                    # writes Resources/AppIcon.icns
//   swift scripts/make-icon.swift /tmp/preview.png   # also writes a 1024 px preview to look at

import AppKit

let svgPath = "Resources/icons/streamline-freehand-color-product-launch-laptop.svg"
let output = "Resources/AppIcon.icns"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("scripts/make-icon.swift error: \(message)\n".utf8))
    exit(1)
}

guard let svg = FileManager.default.contents(atPath: svgPath), let glyph = NSImage(data: svg)
else { fail("cannot read \(svgPath), run it from the root of the project") }

/// Sizes follow the macOS icon grid: on a 1024 canvas the tile is 824 wide.
func png(pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let unit = CGFloat(pixels) / 1024
    let tile = NSRect(x: 100 * unit, y: 100 * unit, width: 824 * unit, height: 824 * unit)
    let shape = NSBezierPath(roundedRect: tile, xRadius: 185 * unit, yRadius: 185 * unit)
    NSGradient(
        starting: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        ending: NSColor(srgbRed: 0.86, green: 0.91, blue: 1, alpha: 1))!.draw(in: shape, angle: -90)
    glyph.draw(in: tile.insetBy(dx: 120 * unit, dy: 120 * unit))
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
