// Draws the icons of both apps: swift Tools/make-icons.swift (from the repository root).
// The motif is a joint with a measured angle. Mac: a grid of cameras, iPhone: one camera from that grid.
import AppKit
import SwiftUI

typealias RGB = (r: Double, g: Double, b: Double)
let orangeTop: RGB = (1.00, 0.55, 0.16), orangeBottom: RGB = (0.93, 0.29, 0.09)
let inkTop: RGB = (0.15, 0.19, 0.25), inkBottom: RGB = (0.05, 0.07, 0.10)
let slateTop: RGB = (0.37, 0.44, 0.53), slateBottom: RGB = (0.27, 0.33, 0.41)
let white: RGB = (1, 1, 1), black: RGB = (0, 0, 0)

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ c: RGB, _ alpha: Double = 1) -> CGColor {
    CGColor(colorSpace: space, components: [c.r, c.g, c.b, alpha])!
}

/// A 1024×1024 canvas, Y axis down.
func render(_ pixels: Int, opaque: Bool, to path: String, _ draw: (CGContext) -> Void) throws {
    let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: alpha.rawValue)!
    let scale = Double(pixels) / 1024
    ctx.translateBy(x: 0, y: Double(pixels))
    ctx.scaleBy(x: scale, y: -scale)
    draw(ctx)
    let png = NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
    try png.write(to: URL(fileURLWithPath: path))
}

func fill(_ ctx: CGContext, _ rect: CGRect, radius: Double, _ top: RGB, _ bottom: RGB) {
    ctx.saveGState()
    ctx.addPath(RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: space, colors: [color(top), color(bottom)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.midX, y: rect.minY),
                           end: CGPoint(x: rect.midX, y: rect.maxY), options: [])
    ctx.restoreGState()
}

/// Two limbs, three joints and the sector of the angle. `size` is half the height of the motif.
func joint(_ ctx: CGContext, center: CGPoint, size: Double, _ ink: RGB, arc: Bool, weight: Double = 1) {
    func point(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: center.x + x * size, y: center.y + y * size) }
    let hip = point(-0.34, -0.80), knee = point(0.44, -0.06), ankle = point(-0.20, 0.80)
    if arc {
        ctx.setFillColor(color(ink, 0.38))
        ctx.move(to: knee)
        ctx.addArc(center: knee, radius: size * 0.66, startAngle: atan2(ankle.y - knee.y, ankle.x - knee.x),
                   endAngle: atan2(hip.y - knee.y, hip.x - knee.x) + 2 * .pi, clockwise: false)
        ctx.closePath()
        ctx.fillPath()
    }
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setStrokeColor(color(ink))
    ctx.setFillColor(color(ink))
    ctx.setLineWidth(size * 0.15 * weight)
    ctx.addLines(between: [hip, knee, ankle])
    ctx.strokePath()
    for p in [hip, knee, ankle] {
        let r = size * 0.19 * weight
        ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
    }
}

func brackets(_ ctx: CGContext, _ rect: CGRect, _ ink: RGB) {
    let arm = 150.0, radius = 70.0
    ctx.setStrokeColor(color(ink))
    ctx.setLineWidth(44)
    ctx.setLineCap(.round)
    for (x, y, dx, dy) in [(rect.minX, rect.minY, 1.0, 1.0), (rect.maxX, rect.minY, -1, 1),
                           (rect.maxX, rect.maxY, -1, -1), (rect.minX, rect.maxY, 1, -1)] {
        ctx.move(to: CGPoint(x: x, y: y + dy * arm))
        ctx.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: CGPoint(x: x + dx * arm, y: y), radius: radius)
        ctx.addLine(to: CGPoint(x: x + dx * arm, y: y))
    }
    ctx.strokePath()
}

func mac(_ ctx: CGContext, pixels: Int) {
    let small = pixels <= 32
    let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
    // The shadow is set in canvas pixels, not in drawing coordinates.
    let scale = Double(pixels) / 1024
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 24 * scale, color: color(black, 0.35))
    ctx.setFillColor(color(inkBottom))
    ctx.addPath(RoundedRectangle(cornerRadius: 185, style: .continuous).path(in: plate).cgPath)
    ctx.fillPath()
    ctx.restoreGState()
    fill(ctx, plate, radius: 185, inkTop, inkBottom)

    let area = plate.insetBy(dx: small ? 88 : 96, dy: small ? 88 : 96)
    let gap = small ? 56.0 : 34.0, radius = small ? 56.0 : 72.0
    let wide = (area.width - gap) * 0.64, half = (area.height - gap) / 2
    let main = CGRect(x: area.minX, y: area.minY, width: wide, height: area.height)
    let sideX = main.maxX + gap, sideWidth = area.maxX - main.maxX - gap
    fill(ctx, main, radius: radius, orangeTop, orangeBottom)
    for y in [area.minY, area.minY + half + gap] {
        fill(ctx, CGRect(x: sideX, y: y, width: sideWidth, height: half), radius: radius, slateTop, slateBottom)
    }
    joint(ctx, center: CGPoint(x: main.midX - 8, y: main.midY), size: 222, white, arc: !small, weight: small ? 1.45 : 1)
}

func phone(_ ctx: CGContext, _ top: RGB, _ bottom: RGB, frame: RGB, motif: RGB) {
    fill(ctx, CGRect(x: 0, y: 0, width: 1024, height: 1024), radius: 0, top, bottom)
    brackets(ctx, CGRect(x: 197, y: 197, width: 630, height: 630), frame)
    joint(ctx, center: CGPoint(x: 500, y: 512), size: 250, motif, arc: true)
}

let macSet = "App/macOS/Assets.xcassets/AppIcon.appiconset"
let phoneSet = "App/iOS/Assets.xcassets/AppIcon.appiconset"
for set in [macSet, phoneSet] {
    try FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
}
for pixels in [16, 32, 64, 128, 256, 512, 1024] {
    try render(pixels, opaque: false, to: "\(macSet)/icon-\(pixels).png") { mac($0, pixels: pixels) }
}
try render(1024, opaque: true, to: "\(phoneSet)/icon.png") {
    phone($0, orangeTop, orangeBottom, frame: white, motif: white)
}
try render(1024, opaque: true, to: "\(phoneSet)/icon-dark.png") {
    phone($0, inkTop, inkBottom, frame: white, motif: orangeTop)
}
try render(1024, opaque: true, to: "\(phoneSet)/icon-tinted.png") {
    phone($0, black, black, frame: (0.72, 0.72, 0.72), motif: white)
}
