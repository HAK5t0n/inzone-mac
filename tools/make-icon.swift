// Renders the app icon to an .iconset folder. Run via build.sh.
// A dark tile with a mouse outline lit in a purple-to-cyan gradient, like the mouse's RGB light.
import AppKit

let outDir = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

let purple = CGColor(red: 0.55, green: 0.20, blue: 1.00, alpha: 1)
let cyan = CGColor(red: 0.00, green: 0.90, blue: 1.00, alpha: 1)
let space = CGColorSpaceCreateDeviceRGB()

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

    // macOS icon grid: 824/1024 body with ~22.5% corner radius.
    let inset = s * 100 / 1024
    let body = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let tile = CGPath(roundedRect: body, cornerWidth: body.width * 0.225, cornerHeight: body.width * 0.225, transform: nil)
    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    let tileGradient = CGGradient(colorsSpace: space, colors: [
        CGColor(red: 0.10, green: 0.07, blue: 0.16, alpha: 1), CGColor(red: 0.02, green: 0.02, blue: 0.04, alpha: 1),
    ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(tileGradient, start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: 0, y: body.minY), options: [])
    // A faint purple haze behind the mouse.
    let haze = CGGradient(colorsSpace: space, colors: [purple.copy(alpha: 0.35)!, purple.copy(alpha: 0)!] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(haze, startCenter: CGPoint(x: s / 2, y: s / 2), startRadius: 0,
                           endCenter: CGPoint(x: s / 2, y: s / 2), endRadius: s * 0.42, options: [])
    ctx.restoreGState()

    // The mouse: a pill-shaped body, the button split, and the scroll wheel.
    let w = s * 0.34, h = s * 0.50
    let mouse = CGRect(x: (s - w) / 2, y: (s - h) / 2, width: w, height: h)
    let line = max(1, s * 0.032)
    let outline = CGMutablePath()
    outline.addPath(CGPath(roundedRect: mouse, cornerWidth: w / 2, cornerHeight: w / 2, transform: nil))
    // The button split stops short of the wheel on both sides.
    outline.move(to: CGPoint(x: mouse.midX, y: mouse.maxY))
    outline.addLine(to: CGPoint(x: mouse.midX, y: mouse.maxY - h * 0.10))
    outline.move(to: CGPoint(x: mouse.midX, y: mouse.maxY - h * 0.34))
    outline.addLine(to: CGPoint(x: mouse.midX, y: mouse.maxY - h * 0.40))
    outline.move(to: CGPoint(x: mouse.minX, y: mouse.maxY - h * 0.40))
    outline.addLine(to: CGPoint(x: mouse.maxX, y: mouse.maxY - h * 0.40))
    let stroke = outline.copy(strokingWithWidth: line, lineCap: .round, lineJoin: .round, miterLimit: 10)
    let wheel = CGPath(roundedRect: CGRect(x: mouse.midX - line, y: mouse.maxY - h * 0.30, width: line * 2.0, height: h * 0.17),
                       cornerWidth: line, cornerHeight: line, transform: nil)
    let lit = CGMutablePath()
    lit.addPath(stroke)
    lit.addPath(wheel)

    // Glow: the shape drawn twice with a coloured blur, then the gradient on top.
    for (blur, color) in [(s * 0.08, purple), (s * 0.03, cyan.copy(alpha: 0.7)!)] {
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: blur, color: color)
        ctx.addPath(lit)
        ctx.setFillColor(color)
        ctx.fillPath()
        ctx.restoreGState()
    }
    ctx.saveGState()
    ctx.addPath(lit)
    ctx.clip()
    let neon = CGGradient(colorsSpace: space, colors: [cyan, purple] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(neon, start: CGPoint(x: mouse.minX, y: mouse.maxY), end: CGPoint(x: mouse.maxX, y: mouse.minY), options: [])
    ctx.restoreGState()

    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try render(base * scale).write(to: URL(fileURLWithPath: outDir).appendingPathComponent(name))
    }
}
