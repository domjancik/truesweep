// Renders the TrueSweep app icon (1024×1024 PNG) with CoreGraphics.
// Usage: swift scripts/make-icon.swift <out.png> [platter|lens|ghost]
import AppKit

let args = CommandLine.arguments
let out = args.count > 1 ? args[1] : "icon.png"
let variant = args.count > 2 ? args[2] : "lens"
let size: CGFloat = 1024

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: a)
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

// macOS icon grid: 824 pt body centred on a 1024 canvas, soft drop shadow.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: rgb(0x000000, 0.35))
ctx.addPath(shape)
ctx.setFillColor(rgb(0x101828))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(shape)
ctx.clip()
let bg = CGGradient(colorsSpace: space, colors: [rgb(0x1E2A4A), rgb(0x0B1020)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
// Faint top sheen.
let sheen = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.10), rgb(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(sheen, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 600), options: [])

let green = rgb(0x34D399)
let greenDeep = rgb(0x059669)
let ghost = rgb(0xCBD5E1, 0.28)

func roundRect(_ r: CGRect, _ radius: CGFloat, fill: CGColor) {
    ctx.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
    ctx.setFillColor(fill)
    ctx.fillPath()
}

switch variant {
case "platter":
    let c = CGPoint(x: 512, y: 512)
    ctx.setStrokeColor(ghost)
    ctx.setLineWidth(56)
    ctx.addArc(center: c, radius: 280, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()
    ctx.move(to: c)
    ctx.addArc(center: c, radius: 252, startAngle: .pi / 2, endAngle: .pi / 2 - .pi * 0.62, clockwise: true)
    ctx.closePath()
    let g = CGGradient(colorsSpace: space, colors: [green, greenDeep] as CFArray, locations: [0, 1])!
    ctx.saveGState()
    ctx.clip()
    ctx.drawLinearGradient(g, start: CGPoint(x: 512, y: 780), end: CGPoint(x: 700, y: 400), options: [])
    ctx.restoreGState()
    ctx.setFillColor(rgb(0x0B1020))
    ctx.fillEllipse(in: CGRect(x: 472, y: 472, width: 80, height: 80))

case "ghost":
    let outer = CGRect(x: 232, y: 232, width: 560, height: 560)
    ctx.setStrokeColor(rgb(0xCBD5E1, 0.55))
    ctx.setLineWidth(22)
    ctx.setLineDash(phase: 0, lengths: [54, 34])
    ctx.addPath(CGPath(roundedRect: outer, cornerWidth: 70, cornerHeight: 70, transform: nil))
    ctx.strokePath()
    ctx.setLineDash(phase: 0, lengths: [])
    let inner = CGRect(x: 232 + 40, y: 232 + 40, width: 250, height: 250)
    roundRect(inner, 44, fill: green)

default:  // lens
    // Three "reported" bars, longest first, like rows in the column browser.
    let x0: CGFloat = 268
    let bars: [(y: CGFloat, w: CGFloat, real: CGFloat)] = [(600, 520, 0.36), (476, 440, 0.62), (352, 360, 0.26)]
    for b in bars {
        roundRect(CGRect(x: x0, y: b.y, width: b.w, height: 76), 38, fill: rgb(0xCBD5E1, 0.32))
    }
    // The lens shows each bar's real share in green.
    let lensCenter = CGPoint(x: 452, y: 514)
    let lensR: CGFloat = 236
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: lensCenter.x - lensR, y: lensCenter.y - lensR, width: lensR * 2, height: lensR * 2))
    ctx.clip()
    ctx.setFillColor(rgb(0x0B1020, 0.55))
    ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
    for b in bars {
        roundRect(CGRect(x: x0, y: b.y, width: b.w, height: 76), 38, fill: rgb(0xCBD5E1, 0.12))
        let g = CGGradient(colorsSpace: space, colors: [rgb(0x6EE7B7), green] as CFArray, locations: [0, 1])!
        let bar = CGRect(x: x0, y: b.y, width: max(76, b.w * b.real), height: 76)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: bar, cornerWidth: 38, cornerHeight: 38, transform: nil))
        ctx.clip()
        ctx.drawLinearGradient(g, start: CGPoint(x: bar.midX, y: bar.maxY), end: CGPoint(x: bar.midX, y: bar.minY), options: [])
        ctx.restoreGState()
    }
    ctx.restoreGState()
    // Rim and handle, lifted off the background by a soft shadow.
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0x000000, 0.45))
    ctx.setStrokeColor(rgb(0xF8FAFC))
    ctx.setLineWidth(34)
    ctx.addEllipse(in: CGRect(x: lensCenter.x - lensR, y: lensCenter.y - lensR, width: lensR * 2, height: lensR * 2))
    ctx.strokePath()
    ctx.setLineCap(.round)
    ctx.setLineWidth(70)
    let a = CGFloat.pi * -0.25
    ctx.move(to: CGPoint(x: lensCenter.x + cos(a) * (lensR + 20), y: lensCenter.y + sin(a) * (lensR + 20)))
    ctx.addLine(to: CGPoint(x: lensCenter.x + cos(a) * (lensR + 210), y: lensCenter.y + sin(a) * (lensR + 210)))
    ctx.strokePath()
}
ctx.restoreGState()

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
