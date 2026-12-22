// Draws the app icon with CoreGraphics and writes an .iconset folder.
// Usage: swift scripts/make-icon.swift <out.iconset>
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func draw(_ pixels: Int) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let c = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let s = CGFloat(pixels) / 1024
    c.scaleBy(x: s, y: s)

    // macOS icon grid: 824 pt body centred in a 1024 pt canvas.
    let body = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                      cornerWidth: 185, cornerHeight: 185, transform: nil)
    c.saveGState()
    c.addPath(body)
    c.clip()
    let colors = [CGColor(srgbRed: 0.42, green: 0.36, blue: 0.95, alpha: 1),
                  CGColor(srgbRed: 0.10, green: 0.11, blue: 0.36, alpha: 1)] as CFArray
    let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1])!
    c.drawLinearGradient(gradient, start: CGPoint(x: 300, y: 924), end: CGPoint(x: 724, y: 100),
                         options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.restoreGState()

    func bar(_ x: CGFloat, _ height: CGFloat, _ width: CGFloat) {
        let r = CGRect(x: x - width / 2, y: 512 - height / 2, width: width, height: height)
        c.addPath(CGPath(roundedRect: r, cornerWidth: width / 2, cornerHeight: width / 2, transform: nil))
        c.fillPath()
    }
    // Voice (waveform) on the left, text cursor on the right.
    c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    for (i, height) in [CGFloat(150), 300, 440, 250].enumerated() {
        bar(258 + CGFloat(i) * 104, height, 62)
    }
    c.setFillColor(CGColor(srgbRed: 0.45, green: 0.93, blue: 0.86, alpha: 1))
    bar(724, 440, 40)
    for y in [CGFloat(712), 280] {
        c.addPath(CGPath(roundedRect: CGRect(x: 662, y: y, width: 124, height: 40),
                         cornerWidth: 20, cornerHeight: 20, transform: nil))
        c.fillPath()
    }
    return c.makeImage()!
}

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <out.iconset>\n".utf8))
    exit(2)
}
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        let url = out.appendingPathComponent(name) as CFURL
        let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, draw(points * scale), nil)
        guard CGImageDestinationFinalize(dest) else { exit(1) }
    }
}
