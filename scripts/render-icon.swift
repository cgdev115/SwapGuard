// Render SwapGuard's shield at native and Retina sizes for iconutil.
// Run from the repository root. The README uses icon_256x256.png.
import CoreGraphics
import Foundation
import ImageIO

let directory = URL(fileURLWithPath: ".build/SwapGuard.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
    CGColor(colorSpace: space, components: [r, g, b, 1])!
}

func drawShield(_ c: CGContext) {
    let shield = CGMutablePath()
    shield.move(to: CGPoint(x: 44, y: 4))
    shield.addCurve(to: CGPoint(x: 80, y: 15), control1: CGPoint(x: 48, y: 4), control2: CGPoint(x: 73, y: 12))
    shield.addQuadCurve(to: CGPoint(x: 84, y: 22), control: CGPoint(x: 84, y: 17))
    shield.addLine(to: CGPoint(x: 84, y: 45))
    shield.addCurve(to: CGPoint(x: 44, y: 94), control1: CGPoint(x: 84, y: 69), control2: CGPoint(x: 64, y: 86))
    shield.addCurve(to: CGPoint(x: 4, y: 45), control1: CGPoint(x: 24, y: 86), control2: CGPoint(x: 4, y: 69))
    shield.addLine(to: CGPoint(x: 4, y: 22))
    shield.addQuadCurve(to: CGPoint(x: 8, y: 15), control: CGPoint(x: 4, y: 17))
    shield.addCurve(to: CGPoint(x: 44, y: 4), control1: CGPoint(x: 15, y: 12), control2: CGPoint(x: 40, y: 4))
    shield.closeSubpath()
    c.addPath(shield)
    c.clip()
    let colors = [rgb(0.34, 1, 0.92), rgb(0.11, 0.54, 1)]
    let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
    c.drawLinearGradient(gradient, start: CGPoint(x: 18, y: 4), end: CGPoint(x: 64, y: 94),
                         options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.setLineJoin(.round)
    c.setLineWidth(7)
    c.setStrokeColor(rgb(0.012, 0.045, 0.19))
    c.addLines(between: [
        CGPoint(x: 0, y: 48), CGPoint(x: 25, y: 48), CGPoint(x: 36, y: 28),
        CGPoint(x: 49, y: 65), CGPoint(x: 60, y: 43), CGPoint(x: 87, y: 43)
    ])
    c.strokePath()
}

func canvas(_ size: Int) -> CGContext {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func icon() -> CGImage {
    let c = canvas(2048)
    c.translateBy(x: 0, y: 2048)
    c.scaleBy(x: 2, y: -2)

    // Leave transparent margins around a deep navy tile with continuous corners.
    let tile = CGMutablePath()
    tile.move(to: CGPoint(x: 512, y: 100))
    for i in 0..<4 {
        let rotation = CGAffineTransform(translationX: 512, y: 512)
            .rotated(by: CGFloat(i) * .pi / 2)
        tile.addLine(to: CGPoint(x: 117, y: -412), transform: rotation)
        tile.addCurve(to: CGPoint(x: 412, y: -117), control1: CGPoint(x: 350, y: -412),
                      control2: CGPoint(x: 412, y: -350), transform: rotation)
    }
    tile.closeSubpath()
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12), blur: 22, color: CGColor(gray: 0, alpha: 0.32))
    c.addPath(tile)
    c.fillPath()
    c.restoreGState()
    c.addPath(tile)
    c.clip()
    let colors = [rgb(0.075, 0.18, 0.38), rgb(0.012, 0.045, 0.19), rgb(0.02, 0.085, 0.29)]
    let background = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
    c.drawLinearGradient(background, start: CGPoint(x: 360, y: 100), end: CGPoint(x: 664, y: 924),
                         options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.addPath(tile)
    c.setStrokeColor(CGColor(gray: 1, alpha: 0.20))
    c.setLineWidth(9)
    c.strokePath()
    c.translateBy(x: 512 - 44 * 6.5, y: 512 - 49 * 6.5)
    c.scaleBy(x: 6.5, y: 6.5)
    drawShield(c)
    return c.makeImage()!
}

let master = icon()
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = points * scale
        let c = canvas(size)
        c.interpolationQuality = .high
        c.draw(master, in: CGRect(x: 0, y: 0, width: size, height: size))
        let suffix = scale == 2 ? "@2x" : ""
        let url = directory.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
        let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, c.makeImage()!, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }
}
