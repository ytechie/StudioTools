import AppKit

// Run from the project root, then use iconutil as described in README.md.
let folder = URL(fileURLWithPath: ".build/StudioTools.iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func artwork(_ c: CGContext, small: Bool) {
    func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
        CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h),
               cornerWidth: r, cornerHeight: r, transform: nil)
    }
    func fill(_ path: CGPath, _ ink: CGColor) {
        c.addPath(path)
        c.setFillColor(ink)
        c.fillPath()
    }
    func shade(_ path: CGPath, _ colors: [Int], horizontal: Bool = false) {
        let b = path.boundingBox
        let gradient = CGGradient(colorsSpace: rgb, colors: colors.map { color($0) } as CFArray, locations: nil)!
        c.saveGState()
        c.addPath(path)
        c.clip()
        c.drawLinearGradient(gradient, start: b.origin,
            end: horizontal ? CGPoint(x: b.maxX, y: b.minY) : CGPoint(x: b.minX, y: b.maxY), options: [])
        c.restoreGState()
    }
    func glow(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ hue: Int, _ opacity: CGFloat) {
        let center = CGPoint(x: x, y: y)
        let g = CGGradient(colorsSpace: rgb, colors: [color(hue, opacity), color(hue, 0)] as CFArray, locations: nil)!
        c.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    }

    let tile = rect(100, 100, 824, 824, 186)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12), blur: 20, color: color(0x030a23, 0.36))
    fill(tile, color(0x0b1133))
    c.restoreGState()
    shade(tile, [0x354997, 0x141d50, 0x090e28])
    c.saveGState()
    c.addPath(tile)
    c.clip()
    glow(132, 100, 645, 0x00dfff, 0.58)
    glow(900, 205, 600, 0xb54cff, 0.68)
    glow(512, 835, 490, 0x315eef, 0.32)
    c.addPath(tile)
    c.setStrokeColor(color(0xffffff, 0.28))
    c.setLineWidth(7)
    c.strokePath()
    c.restoreGState()

    for right in [false, true] {
        c.saveGState()
        if right { c.translateBy(x: 1024, y: 0); c.scaleBy(x: -1, y: 1) }
        let center: CGFloat = 324
        let neck: CGFloat = small ? 80 : 58
        shade(rect(center - neck / 2, 555, neck, 152, 8), [0x19233e, 0x687ba4, 0xe3efff])
        let base = rect(218, 686, 212, small ? 43 : 28, 14)
        shade(base, [0xf9ffff, 0xafc2e0, 0x647fae])
        c.translateBy(x: center, y: 456)
        if !small { c.concatenate(CGAffineTransform(a: 1, b: 0.063, c: 0, d: 1, tx: 0, ty: 0)) }
        let frame = rect(-172, -147, 344, 294, 34)
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -14), blur: 22, color: color(0x020419, 0.7))
        fill(frame, color(0x101837))
        c.restoreGState()
        shade(frame, [0xffffff, 0xa5bedb, 0xf7ffff, 0x9aafd1])
        let inset: CGFloat = small ? 27 : 13
        let screen = rect(-172 + inset, -147 + inset, 344 - inset * 2, 294 - inset * 2, 23)
        shade(screen, [0x070d24, 0x122353, 0x080d24])
        c.addPath(screen)
        c.clip()
        let accent = right ? 0xff56bc : 0x00e7ff
        glow(-95, 26, 226, accent, 0.35)
        glow(148, 0, 175, 0x6850ff, 0.55)
        let heights: [CGFloat] = small ? [72, 188, 98] : [38, 94, 186, 114, 60, 140, 80]
        let width: CGFloat = small ? 54 : 24
        let spacing: CGFloat = small ? 85 : 40
        for (i, height) in heights.enumerated() {
            let x = (CGFloat(i) - CGFloat(heights.count - 1) / 2) * spacing
            let bar = rect(x - width / 2, -height / 2, width, height, width / 2)
            c.saveGState()
            c.setShadow(offset: .zero, blur: 18, color: color(accent, 0.92))
            fill(bar, color(accent))
            c.restoreGState()
            shade(bar, [0xffffff, right ? 0xffbbe6 : 0xabffff, accent])
        }
        c.restoreGState()
    }
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = points * scale
        let pixels = max(1024, size * 2)
        func canvas(_ n: Int) -> CGContext {
            CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0,
                      space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        }
        let c = canvas(pixels)
        c.translateBy(x: 0, y: CGFloat(pixels))
        c.scaleBy(x: CGFloat(pixels) / 1024, y: -CGFloat(pixels) / 1024)
        artwork(c, small: size <= 32)
        let output = canvas(size)
        output.interpolationQuality = .high
        output.draw(c.makeImage()!, in: CGRect(x: 0, y: 0, width: size, height: size))
        let bitmap = NSBitmapImageRep(cgImage: output.makeImage()!)
        let file = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(file))
    }
}
