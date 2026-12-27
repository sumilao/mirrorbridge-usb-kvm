// swift Tools/Icon.swift .build/AppIcon.iconset
// iconutil -c icns .build/AppIcon.iconset -o Resources/AppIcon.icns
import AppKit

private func color(_ rgb: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

private func roundRect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: radius,
           cornerHeight: radius, transform: nil)
}

private func gradient(_ context: CGContext, _ colors: [CGColor], _ a: CGPoint, _ b: CGPoint) {
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                              colors: colors as CFArray, locations: nil)!
    context.drawLinearGradient(gradient, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

private func glow(_ context: CGContext, _ rgb: UInt32, _ opacity: CGFloat, _ point: CGPoint, _ radius: CGFloat) {
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                              colors: [color(rgb, opacity), color(rgb, 0)] as CFArray, locations: nil)!
    context.drawRadialGradient(gradient, startCenter: point, startRadius: 0,
                               endCenter: point, endRadius: radius, options: [])
}

// Continuous corners turn into straight edges gradually, with a 100 px inset at 1024.
private func tile() -> CGPath {
    let path = CGMutablePath()
    path.move(to: CGPoint(x: 100, y: 362))
    for i in 0..<4 {
        let t = CGAffineTransform(translationX: 512, y: 512).rotated(by: CGFloat(i) * .pi / 2)
            .translatedBy(x: -512, y: -512)
        path.addCurve(to: CGPoint(x: 161, y: 161), control1: CGPoint(x: 100, y: 245),
                      control2: CGPoint(x: 119, y: 203), transform: t)
        path.addCurve(to: CGPoint(x: 362, y: 100), control1: CGPoint(x: 203, y: 119),
                      control2: CGPoint(x: 245, y: 100), transform: t)
        path.addLine(to: CGPoint(x: 662, y: 100), transform: t)
    }
    path.closeSubpath()
    return path
}

// The cursor cuts an opening in the bezel. The gap stays visible at Dock sizes.
private func pointer() -> CGPath {
    let points = [(517, 453), (795, 553), (702, 590), (809, 697),
                  (761, 745), (654, 638), (617, 731)].map { CGPoint(x: $0 + 12, y: $1) }
    let path = CGMutablePath()
    path.move(to: CGPoint(x: (points[0].x + points.last!.x) / 2, y: (points[0].y + points.last!.y) / 2))
    for (index, p) in points.enumerated() {
        let q = points[(index + 1) % points.count]
        path.addArc(tangent1End: p, tangent2End: q, radius: [13, 10, 5, 15, 15, 5, 10][index])
    }
    path.closeSubpath()
    return path
}

private func drawIcon(_ context: CGContext) {
    let base = tile()
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -13), blur: 28, color: color(0x0D1548, 0.30))
    context.setFillColor(color(0x344DE4))
    context.addPath(base)
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(base)
    context.clip()
    gradient(context, [color(0x1CCBCB), color(0x107FF6), color(0x4237DF)],
             CGPoint(x: 865, y: 110), CGPoint(x: 260, y: 909))
    glow(context, 0x52F8D0, 0.80, CGPoint(x: 848, y: 72), 530)
    glow(context, 0x5EA7FF, 0.90, CGPoint(x: 85, y: 150), 600)
    glow(context, 0x5111C9, 0.52, CGPoint(x: 200, y: 954), 490)
    glow(context, 0x3ED8FF, 0.35, CGPoint(x: 924, y: 748), 380)
    context.setLineWidth(8)
    context.setStrokeColor(color(0xFFFFFF, 0.23))
    context.addPath(base)
    context.strokePath()
    context.restoreGState()

    let bezel = CGMutablePath()
    bezel.addPath(roundRect(216, 269, 562, 390, 68))
    bezel.addPath(roundRect(264, 317, 466, 294, 24))

    let arrow = pointer()
    context.saveGState()
    context.addRect(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    let cutout = CGMutablePath()
    cutout.move(to: CGPoint(x: 630, y: 800))
    cutout.addArc(tangent1End: CGPoint(x: 492, y: 416),
                  tangent2End: CGPoint(x: 876, y: 554), radius: 35)
    cutout.addLine(to: CGPoint(x: 876, y: 554))
    cutout.addLine(to: CGPoint(x: 876, y: 800))
    cutout.closeSubpath()
    context.addPath(cutout)
    context.clip(using: .evenOdd)
    context.setShadow(offset: CGSize(width: 0, height: -10), blur: 19, color: color(0x06165F, 0.35))
    context.setFillColor(color(0xDBEDFF))
    context.addPath(roundRect(450, 628, 94, 102, 13))
    context.fillPath()
    context.addPath(roundRect(396, 706, 202, 46, 23))
    context.fillPath()
    context.addPath(bezel)
    context.fillPath(using: .evenOdd)
    context.setShadow(offset: .zero, blur: 0, color: nil)
    context.saveGState()
    context.addPath(roundRect(396, 706, 202, 46, 23))
    context.clip()
    gradient(context, [color(0xFFFFFF), color(0xE3E8FF)], CGPoint(x: 0, y: 706), CGPoint(x: 0, y: 752))
    context.restoreGState()
    context.addPath(bezel)
    context.clip(using: .evenOdd)
    gradient(context, [color(0xFFFFFF), color(0xEDF8FF)], CGPoint(x: 0, y: 269), CGPoint(x: 0, y: 659))
    context.restoreGState()

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -14), blur: 20, color: color(0x070B56, 0.45))
    context.setFillColor(color(0xFFFFFF))
    context.addPath(arrow)
    context.fillPath()
    context.restoreGState()
}

private func bitmap(_ side: Int) -> CGContext {
    CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

guard CommandLine.arguments.count == 2 else {
    fatalError("Usage: swift Tools/Icon.swift <output.iconset>")
}
let target = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
let master = bitmap(1024)
master.translateBy(x: 0, y: 1024)
master.scaleBy(x: 1, y: -1)
drawIcon(master)
let original = master.makeImage()!
for side in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let pixels = side * factor
        let context = bitmap(pixels)
        context.interpolationQuality = .high
        context.draw(original, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        let suffix = factor == 1 ? "" : "@2x"
        let filename = "icon_\(side)x\(side)\(suffix).png"
        let image = NSBitmapImageRep(cgImage: context.makeImage()!)
        try image.representation(using: .png, properties: [:])!.write(to: target.appendingPathComponent(filename))
    }
}
