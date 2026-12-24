// Rebuilds the iPhone and iPad app icon PNGs from their SVG sources:
//     swift scripts/dev/render-app-icons.swift [repository-root]
// The default appearance is written without an alpha channel, which App Store Connect requires.
// The dark and tinted appearances keep their transparent background for the system's own ground.

import AppKit
import ImageIO
import UniformTypeIdentifiers

let side = 1024
let iconSets = [
    (sources: "Sources/Mobile/AppIconSource",
     catalog: "Sources/Mobile/Resources/MobileAssets.xcassets/MobileAppIcon.appiconset",
     name: "icon-1024"),
]
let appearances = [
    (source: "icon.svg", suffix: "", opaque: true),
    (source: "icon-dark.svg", suffix: "-dark", opaque: false),
    (source: "icon-tinted.svg", suffix: "-tinted", opaque: false),
]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func render(_ source: URL, to destination: URL, opaque: Bool) {
    guard let image = NSImage(contentsOf: source), image.isValid else { fail("Cannot read \(source.path)") }
    let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: alpha.rawValue)
    else { fail("Cannot create a \(side) x \(side) sRGB canvas") }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
    NSGraphicsContext.current = nil
    guard let bitmap = context.makeImage(),
          let output = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { fail("Cannot write \(destination.path)") }
    CGImageDestinationAddImage(output, bitmap, nil)
    guard CGImageDestinationFinalize(output) else { fail("Cannot write \(destination.path)") }
}

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : FileManager.default.currentDirectoryPath, isDirectory: true)
for set in iconSets {
    for appearance in appearances {
        let destination = root.appendingPathComponent("\(set.catalog)/\(set.name)\(appearance.suffix).png")
        render(root.appendingPathComponent("\(set.sources)/\(appearance.source)"), to: destination, opaque: appearance.opaque)
        print(destination.path)
    }
}
