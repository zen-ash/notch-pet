// Draws the app's icon: the pet, pixel for pixel, on a dark rounded square.
//   swift make-icon.swift icon-1024.png
import AppKit

// The pet as the app draws it at rest: tail up, eyes open.
let rows = [
    "o.......o..",
    "oo.....oo..",
    "ooooooooo..",
    "oo.ooo.oo..",
    "ooooooooo.o",
    "oooopoooo.o",
    ".ooooooo..o",
    ".oooooooooo",
    ".oo...oo...",
]

let side = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let context = CGContext(
    data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

// macOS's icon shape: a rounded square inset from the canvas, lit from above.
let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = CGPath(roundedRect: plate, cornerWidth: 186, cornerHeight: 186, transform: nil)
context.addPath(shape)
context.clip()
let shades =
    [
        CGColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 1),
        CGColor(srgbRed: 0.04, green: 0.04, blue: 0.05, alpha: 1),
    ] as CFArray
let gradient = CGGradient(colorsSpace: space, colors: shades, locations: [0, 1])!
context.drawLinearGradient(
    gradient, start: CGPoint(x: 0, y: plate.maxY), end: CGPoint(x: 0, y: plate.minY), options: [])

// The pet, centred: whole pixels, so every edge stays sharp.
let pixel = 50
let left = (side - 11 * pixel) / 2
let top = (side + 9 * pixel) / 2 - 6
let orange = CGColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1)
let nose = CGColor(srgbRed: 0.97, green: 0.70, blue: 0.76, alpha: 1)

for (y, row) in rows.enumerated() {
    for (x, mark) in row.enumerated() where mark != "." {
        context.setFillColor(mark == "p" ? nose : orange)
        context.fill(
            CGRect(x: left + x * pixel, y: top - (y + 1) * pixel, width: pixel, height: pixel))
    }
}

let image = NSBitmapImageRep(cgImage: context.makeImage()!)
let path = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"
try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
