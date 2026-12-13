#!/usr/bin/env swift

import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

private func colour(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(
        colorSpace: sRGB,
        components: [
            CGFloat((hex >> 16) & 0xff) / 255,
            CGFloat((hex >> 8) & 0xff) / 255,
            CGFloat(hex & 0xff) / 255,
            alpha,
        ]
    )!
}

private func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
    CGPoint(x: x, y: y)
}

private func squircle(in rect: CGRect) -> CGPath {
    // Sample the superellipse by direction so the axes and corners are exact.
    let path = CGMutablePath()
    let exponent = 5.0
    for index in 0..<720 {
        let angle = Double(index) * .pi / 360
        let x = cos(angle)
        let y = sin(angle)
        let radius = 1 / pow(pow(abs(x), exponent) + pow(abs(y), exponent), 1 / exponent)
        let vertex = point(rect.midX + rect.width / 2 * x * radius,
                           rect.midY + rect.height / 2 * y * radius)
        if index == 0 {
            path.move(to: vertex)
        } else {
            path.addLine(to: vertex)
        }
    }
    path.closeSubpath()
    return path
}

private func rounded(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

private func line(_ context: CGContext, from: CGPoint, to: CGPoint, width: CGFloat, ink: CGColor) {
    context.setLineCap(.round)
    context.setLineWidth(width)
    context.setStrokeColor(ink)
    context.move(to: from)
    context.addLine(to: to)
    context.strokePath()
}

private func fill(_ context: CGContext, _ path: CGPath, _ ink: CGColor) {
    context.setFillColor(ink)
    context.addPath(path)
    context.fillPath()
}

private func gradient(_ context: CGContext, in path: CGPath, colours: [CGColor], stops: [CGFloat]? = nil,
                      from start: CGPoint, to end: CGPoint) {
    context.saveGState()
    context.addPath(path)
    context.clip()
    let blend = CGGradient(colorsSpace: sRGB, colors: colours as CFArray, locations: stops)!
    context.drawLinearGradient(blend, start: start, end: end,
                         options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.restoreGState()
}

private func glow(_ context: CGContext, at centre: CGPoint, radius: CGFloat, hex: UInt32, opacity: CGFloat) {
    let blend = CGGradient(colorsSpace: sRGB,
                           colors: [colour(hex, alpha: opacity), colour(hex, alpha: 0)] as CFArray,
                           locations: [0, 1])!
    context.drawRadialGradient(blend, startCenter: centre, startRadius: 0, endCenter: centre,
                         endRadius: radius, options: [])
}

private func strokeOutline(_ path: CGPath, width: CGFloat) -> CGPath {
    path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1)
}

private func drawBase(_ context: CGContext, size: Int) {
    let rect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let base = squircle(in: rect)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -12), blur: 25, color: colour(0x11152a, alpha: 0.38))
    fill(context, base, colour(0x202954))
    context.restoreGState()

    gradient(context, in: base,
             colours: [colour(0x627baa), colour(0x344b83), colour(0x242e57), colour(0x15203b)],
             stops: [0, 0.34, 0.68, 1], from: point(195, 105), to: point(787, 935))

    context.saveGState()
    context.addPath(base)
    context.clip()
    if size >= 32 {
        glow(context, at: point(760, 288), radius: 520, hex: 0x5489db, opacity: 0.32)
        glow(context, at: point(220, 732), radius: 430, hex: 0x5048b9, opacity: 0.25)
    }
    let rim = squircle(in: rect.insetBy(dx: 8, dy: 8))
    gradient(context, in: strokeOutline(rim, width: size >= 64 ? 8 : 16),
             colours: [colour(0xd2e8ff, alpha: 0.68), colour(0xa5d2f8, alpha: 0.10),
                       colour(0x0c173d, alpha: 0.30), colour(0x7f9ace, alpha: 0.42)],
             stops: [0, 0.39, 0.73, 1], from: point(212, 100), to: point(645, 925))
    context.restoreGState()
}

private func drawPaper(_ context: CGContext, size: Int) {
    if size >= 64 {
        context.saveGState()
        context.translateBy(x: 525, y: 507)
        context.rotate(by: .pi / 27)
        let rear = rounded(CGRect(x: -190, y: -243, width: 399, height: 494), radius: 49)
        gradient(context, in: rear,
                 colours: [colour(0xb0cdf7, alpha: 0.79), colour(0x657cb1, alpha: 0.45)],
                 from: point(-165, -230), to: point(175, 247))
        gradient(context, in: strokeOutline(rear, width: 3),
                 colours: [colour(0xe7f3ff, alpha: 0.64), colour(0x9cb4f4, alpha: 0.16)],
                 from: point(-120, -230), to: point(140, 220))
        context.restoreGState()
    }

    context.saveGState()
    context.translateBy(x: size >= 64 ? 476 : 512, y: size >= 64 ? 500 : 512)
    if size >= 64 {
        context.rotate(by: -.pi / 24)
    }
    let faceRect = size >= 64
        ? CGRect(x: -205, y: -249, width: 410, height: 498)
        : CGRect(x: -230, y: -272, width: 460, height: 544)
    let face = rounded(faceRect, radius: size >= 64 ? 51 : 64)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 2, height: -14), blur: 24, color: colour(0x101a40, alpha: 0.52))
    // A second translucent fill provides the underlying occlusion through the page.
    fill(context, face, colour(0x8eacd9, alpha: size >= 64 ? 0.74 : 0.94))
    context.restoreGState()

    gradient(context, in: face,
             colours: [colour(0xf5fbff, alpha: 0.98), colour(0xd8eaff, alpha: 0.92),
                       colour(0xaecdf5, alpha: 0.84), colour(0x87a7dd, alpha: 0.86)],
             stops: [0, 0.29, 0.67, 1], from: point(-148, -248), to: point(162, 242))
    if size >= 32 {
        gradient(context, in: strokeOutline(face, width: size >= 64 ? 6 : 16),
                 colours: [colour(0xffffff, alpha: 0.96), colour(0xedfbff, alpha: 0.45),
                           colour(0xd5e9ff, alpha: 0.09), colour(0xcce9ff, alpha: 0.60)],
                 stops: [0, 0.36, 0.7, 1], from: point(-153, -245), to: point(165, 250))
        let rows: [(CGFloat, CGFloat)] = size >= 64
            ? [(-106, 117), (-20, 117), (66, 42)]
            : [(-96, 132), (8, 132), (112, 48)]
        let leftX: CGFloat = size >= 64 ? -119 : -132
        for (y, end) in rows {
            if size >= 64 {
                line(context, from: point(leftX, y + 5), to: point(end, y + 5), width: 12,
                     ink: colour(0xe5f2ff, alpha: 0.53))
            }
            line(context, from: point(leftX, y), to: point(end, y), width: size >= 64 ? 14 : 34,
                 ink: colour(0x284372, alpha: size >= 64 ? 0.64 : 0.78))
        }
    } else {
        line(context, from: point(-124, -64), to: point(124, -64), width: 58,
             ink: colour(0x253f6e, alpha: 0.82))
        line(context, from: point(-124, 64), to: point(56, 64), width: 58,
             ink: colour(0x253f6e, alpha: 0.82))
    }
    context.restoreGState()
}

private func drawNib(_ context: CGContext, size: Int) {
    guard size >= 64 else { return }
    context.saveGState()
    context.translateBy(x: 686, y: 651)
    context.rotate(by: .pi * 0.20)
    let nib = CGMutablePath()
    nib.move(to: point(0, -149))
    nib.addQuadCurve(to: point(18, -135), control: point(12, -149))
    nib.addLine(to: point(60, -58))
    nib.addQuadCurve(to: point(61, -42), control: point(65, -50))
    nib.addLine(to: point(43, 37))
    nib.addQuadCurve(to: point(31, 47), control: point(41, 47))
    nib.addLine(to: point(-31, 47))
    nib.addQuadCurve(to: point(-43, 37), control: point(-41, 47))
    nib.addLine(to: point(-61, -42))
    nib.addQuadCurve(to: point(-60, -58), control: point(-65, -50))
    nib.addLine(to: point(-18, -135))
    nib.addQuadCurve(to: point(0, -149), control: point(-12, -149))
    nib.closeSubpath()

    context.saveGState()
    context.setShadow(offset: CGSize(width: 1, height: -7), blur: 12, color: colour(0x0a1738, alpha: 0.65))
    fill(context, nib, colour(0xb1d7ed))
    context.restoreGState()
    gradient(context, in: nib,
             colours: [colour(0xfff6dc), colour(0xf5fcff), colour(0xb3e4f5), colour(0x74accb)],
             stops: [0, 0.36, 0.68, 1], from: point(-68, -110), to: point(68, 15))
    if size >= 32 {
        let slit = colour(0x355675)
        line(context, from: point(0, -119), to: point(0, -55), width: size >= 64 ? 7 : 14, ink: slit)
        context.setFillColor(slit)
        let radius: CGFloat = size >= 64 ? 11 : 15
        context.fillEllipse(in: CGRect(x: -radius, y: -55 - radius, width: radius * 2, height: radius * 2))
    }
    context.restoreGState()
}

private func drawMenuBarGlyph(_ context: CGContext) {
    let ink = colour(0x000000)
    let page = CGMutablePath()
    page.move(to: point(19.5, 5.25))
    page.addLine(to: point(9.5, 5.25))
    page.addQuadCurve(to: point(6.25, 8.5), control: point(6.25, 5.25))
    page.addLine(to: point(6.25, 27.5))
    page.addQuadCurve(to: point(9.5, 30.75), control: point(6.25, 30.75))
    page.addLine(to: point(26.5, 30.75))
    page.addQuadCurve(to: point(29.75, 27.5), control: point(29.75, 30.75))
    page.addLine(to: point(29.75, 13.5))
    page.closeSubpath()
    fill(context, strokeOutline(page, width: 2.5), ink)

    let fold = CGMutablePath()
    fold.move(to: point(19.75, 5.75))
    fold.addLine(to: point(19.75, 11.75))
    fold.addQuadCurve(to: point(21.75, 13.75), control: point(19.75, 13.75))
    fold.addLine(to: point(29.25, 13.75))
    fill(context, strokeOutline(fold, width: 2.2), ink)

    line(context, from: point(11.5, 18.75), to: point(24.5, 18.75), width: 2.5, ink: ink)
    line(context, from: point(11.5, 24.25), to: point(20.5, 24.25), width: 2.5, ink: ink)
}

private func writePNG(to url: URL, size: Int, dpi: Int, draw: (CGContext) -> Void) throws {
    guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: sRGB,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw CocoaError(.fileWriteUnknown)
    }
    context.translateBy(x: 0, y: CGFloat(size))
    context.scaleBy(x: 1, y: -1)
    context.setAllowsAntialiasing(true)
    context.setShouldAntialias(true)
    draw(context)

    let data = NSMutableData()
    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(destination, image, [
        kCGImagePropertyDPIWidth: dpi,
        kCGImagePropertyDPIHeight: dpi,
    ] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    try (data as Data).write(to: url, options: .atomic)
}

private let root = URL(fileURLWithPath: #filePath).standardizedFileURL.deletingLastPathComponent()
    .deletingLastPathComponent()
private let resources = root.appendingPathComponent("Sources/Resources", isDirectory: true)
private let iconSet = resources.appendingPathComponent("Assets.xcassets/AppIcon.appiconset", isDirectory: true)

for size in [16, 32, 64, 128, 256, 512, 1024] {
    let url = iconSet.appendingPathComponent("icon_\(size)x\(size).png")
    try writePNG(to: url, size: size, dpi: 72) { context in
        let scale = CGFloat(size) / 1024
        context.scaleBy(x: scale, y: scale)
        drawBase(context, size: size)
        drawPaper(context, size: size)
        drawNib(context, size: size)
    }
}

// NSImage reads the 36-pixel representation as 18 points at 144 DPI.
try writePNG(to: resources.appendingPathComponent("menuBar.png"), size: 36, dpi: 144, draw: drawMenuBarGlyph)
