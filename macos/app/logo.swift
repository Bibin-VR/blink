// Draws the Blink logo: the interlocked Ø of TØVEX as a face that blinks. Colours and shape are from tovex.cc.
// Only needed when the logo changes: swiftc logo.swift -o /tmp/logo && /tmp/logo .   (writes logo.svg and AppIcon.icns)
import AppKit
import SwiftUI

let black = "#0C0C0A", concrete = "#ECE9E0", green = "#12B457", red = "#E5231B"

/// The mark on a 32 by 32 grid, as in the site's tovex-mark.svg. The through line stops at the ring, to leave room for the eyes.
struct Mark {
    enum Part { case arc(Double, Double), line(Double, Double, Double, Double), dot(Double, Double, Double) }
    var parts: [(Part, String, Double)]  // shape, colour, stroke width
    /// Small icons get thicker strokes, or they would vanish.
    init(small: Bool) {
        let w = small ? 3.1 : 2.4, eye = small ? 3.7 : 3.1
        parts = [
            (.arc(152, 298), concrete, w), (.arc(332, 478), concrete, w),                                 // the ring, open where the line passes
            (.line(5.9, 26.1, 8.9, 23.1), concrete, w), (.line(23.1, 8.9, 24.2, 7.8), concrete, w),       // the through line
            (.line(11.7, 13.6, 11.7, 18.4), green, eye), (.line(18.5, 16, 22.1, 16), green, eye),         // one eye open, one shut
            (.dot(27.6, 4.4, small ? 2.4 : 1.9), red, 0),                                                 // the signal dot
        ]
    }
}

/// The shape of a macOS icon: 824 of 1024 wide, with Apple's rounded corners.
let tile = RoundedRectangle(cornerRadius: 185.4, style: .continuous).path(in: CGRect(x: 100, y: 100, width: 824, height: 824)).cgPath
let place = (x: 166.5, y: 185.4, scale: 21.0)  // the mark in the middle of the tile

func color(_ hex: String, _ alpha: CGFloat = 1) -> CGColor {
    let v = Int(hex.dropFirst(), radix: 16)!
    return CGColor(srgbRed: CGFloat(v >> 16) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: alpha)
}

func picture(_ pixels: Int, _ mark: Mark) -> CGImage {
    let c = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let unit = CGFloat(pixels) / 1024
    c.translateBy(x: 0, y: CGFloat(pixels))
    c.scaleBy(x: unit, y: -unit)  // like SVG, with y going down
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10 * unit), blur: 22 * unit, color: color("#000000", 0.35))
    c.addPath(tile)
    c.setFillColor(color(black))
    c.fillPath()
    c.restoreGState()
    c.addPath(tile)
    c.setStrokeColor(color(concrete, 0.16))
    c.setLineWidth(max(6, 0.8 / unit))
    c.strokePath()
    c.translateBy(x: place.x, y: place.y)
    c.scaleBy(x: place.scale, y: place.scale)
    c.setLineCap(.round)
    for (part, hex, width) in mark.parts {
        c.setStrokeColor(color(hex))
        c.setFillColor(color(hex))
        c.setLineWidth(width)
        switch part {
        case .arc(let from, let to): c.addArc(center: CGPoint(x: 16, y: 16), radius: 10.5, startAngle: from * .pi / 180, endAngle: to * .pi / 180, clockwise: false); c.strokePath()
        case .line(let x1, let y1, let x2, let y2): c.move(to: CGPoint(x: x1, y: y1)); c.addLine(to: CGPoint(x: x2, y: y2)); c.strokePath()
        case .dot(let x, let y, let r): c.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
        }
    }
    return c.makeImage()!
}

func svg(_ mark: Mark) -> String {
    func n(_ v: Double) -> String { String(format: "%g", (v * 100).rounded() / 100) }
    var d = ""
    tile.applyWithBlock { e in
        let q = e.pointee.points, count = [CGPathElementType.moveToPoint: 1, .addLineToPoint: 1, .addQuadCurveToPoint: 2, .addCurveToPoint: 3][e.pointee.type] ?? 0
        d += ["M", "L", "Q", "C", "Z"][Int(e.pointee.type.rawValue)] + (0..<count).map { " \(n(q[$0].x)) \(n(q[$0].y))" }.joined() + " "
    }
    let shapes = mark.parts.map { part, hex, width -> String in
        switch part {
        case .arc(let from, let to):
            func at(_ a: Double) -> String { "\(n(16 + 10.5 * cos(a * .pi / 180))) \(n(16 + 10.5 * sin(a * .pi / 180)))" }
            return "<path d=\"M \(at(from)) A 10.5 10.5 0 0 1 \(at(to))\" stroke=\"\(hex)\" stroke-width=\"\(n(width))\"/>"
        case .line(let x1, let y1, let x2, let y2): return "<line x1=\"\(n(x1))\" y1=\"\(n(y1))\" x2=\"\(n(x2))\" y2=\"\(n(y2))\" stroke=\"\(hex)\" stroke-width=\"\(n(width))\"/>"
        case .dot(let x, let y, let r): return "<circle cx=\"\(n(x))\" cy=\"\(n(y))\" r=\"\(n(r))\" fill=\"\(hex)\"/>"
        }
    }
    return """
    <svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024" fill="none">
      <title>Blink</title>
      <path d="\(d)" fill="\(black)" stroke="\(concrete)" stroke-opacity="0.16" stroke-width="6"/>
      <g transform="translate(\(place.x) \(place.y)) scale(\(n(place.scale)))" stroke-linecap="round">
        \(shapes.joined(separator: "\n    "))
      </g>
    </svg>

    """
}

func save(_ image: CGImage, _ file: URL) throws { try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: file) }

let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true), set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(getpid()).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] { try save(picture(points * scale, Mark(small: points * scale <= 32)), set.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png")) }
}
let pack = Process()
pack.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
pack.arguments = ["-c", "icns", set.path, "-o", out.appendingPathComponent("AppIcon.icns").path]
try pack.run()
pack.waitUntilExit()
try FileManager.default.removeItem(at: set)
try svg(Mark(small: false)).write(to: out.appendingPathComponent("logo.svg"), atomically: true, encoding: .utf8)
print(pack.terminationStatus == 0 ? "logo.svg and AppIcon.icns written" : "iconutil failed")
