import AppKit
import CoreGraphics

let S: CGFloat = 1024
let cs = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8,
                          bytesPerRow: 0, space: cs,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: a)
}

let inset: CGFloat = 70
let rect = CGRect(x: inset, y: inset, width: S - inset * 2, height: S - inset * 2)
let radius: CGFloat = 190
let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

// soft drop shadow under plate
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 34, color: color(0x000000, 0.5))
ctx.addPath(bgPath)
ctx.setFillColor(color(0x0B0A10))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(bgPath)
ctx.clip()

// background gradient
let bgGrad = CGGradient(colorsSpace: cs,
                        colors: [color(0x211C3A), color(0x0D0C14)] as CFArray,
                        locations: [0, 1])!
ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 512, y: 954), end: CGPoint(x: 512, y: 70), options: [])

// purple glow top-right
let glow = CGGradient(colorsSpace: cs,
                      colors: [color(0x7C6AF0, 0.55), color(0x7C6AF0, 0.0)] as CFArray,
                      locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 760, y: 800), startRadius: 0,
                       endCenter: CGPoint(x: 760, y: 800), endRadius: 520, options: [])

// yellow glow bottom-left
let yGlow = CGGradient(colorsSpace: cs,
                       colors: [color(0xF2C94C, 0.13), color(0xF2C94C, 0.0)] as CFArray,
                       locations: [0, 1])!
ctx.drawRadialGradient(yGlow, startCenter: CGPoint(x: 250, y: 250), startRadius: 0,
                       endCenter: CGPoint(x: 250, y: 250), endRadius: 380, options: [])

let center = CGPoint(x: 512, y: 512)

func arcPath(radius: CGFloat, startDeg: CGFloat, endDeg: CGFloat) -> CGPath {
    let p = CGMutablePath()
    p.addArc(center: center, radius: radius,
             startAngle: startDeg * .pi / 180, endAngle: endDeg * .pi / 180, clockwise: true)
    return p
}

// outer track
ctx.setLineWidth(66)
ctx.setLineCap(.round)
ctx.addArc(center: center, radius: 300, startAngle: 0, endAngle: .pi * 2, clockwise: false)
ctx.setStrokeColor(color(0xFFFFFF, 0.08))
ctx.strokePath()

// outer purple arc: 100deg -> -150deg (250deg sweep, clockwise)
let outerPath = arcPath(radius: 300, startDeg: 100, endDeg: -150)
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 48, color: color(0x7C6AF0, 0.8))
ctx.addPath(outerPath)
ctx.setLineWidth(66)
ctx.setLineCap(.round)
ctx.setStrokeColor(color(0x7C6AF0))
ctx.strokePath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(outerPath)
ctx.setLineWidth(66)
ctx.setLineCap(.round)
ctx.replacePathWithStrokedPath()
ctx.clip()
let arcGrad = CGGradient(colorsSpace: cs,
                         colors: [color(0xB9ADFF), color(0x7C6AF0), color(0x5B4BD6)] as CFArray,
                         locations: [0, 0.5, 1])!
ctx.drawLinearGradient(arcGrad, start: CGPoint(x: 820, y: 820), end: CGPoint(x: 200, y: 220), options: [])
ctx.restoreGState()

// inner track
ctx.setLineWidth(38)
ctx.addArc(center: center, radius: 196, startAngle: 0, endAngle: .pi * 2, clockwise: false)
ctx.setStrokeColor(color(0xFFFFFF, 0.06))
ctx.strokePath()

// inner yellow arc: 75deg -> -20deg
let innerPath = arcPath(radius: 196, startDeg: 75, endDeg: -20)
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 30, color: color(0xF2C94C, 0.65))
ctx.addPath(innerPath)
ctx.setLineWidth(38)
ctx.setLineCap(.round)
ctx.setStrokeColor(color(0xF2C94C))
ctx.strokePath()
ctx.restoreGState()

// white pulse
let pulse = CGMutablePath()
let pts: [CGPoint] = [
    CGPoint(x: 512 - 150, y: 512),
    CGPoint(x: 512 - 66, y: 512),
    CGPoint(x: 512 - 34, y: 512 + 88),
    CGPoint(x: 512 + 8, y: 512 - 100),
    CGPoint(x: 512 + 48, y: 512 + 58),
    CGPoint(x: 512 + 74, y: 512),
    CGPoint(x: 512 + 150, y: 512)
]
pulse.move(to: pts[0])
for p in pts.dropFirst() { pulse.addLine(to: p) }

ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 26, color: color(0xFFFFFF, 0.6))
ctx.addPath(pulse)
ctx.setLineWidth(42)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.setStrokeColor(color(0xFFFFFF))
ctx.strokePath()
ctx.restoreGState()

ctx.restoreGState() // end plate clip

// plate inner border
ctx.saveGState()
ctx.addPath(bgPath)
ctx.clip()
ctx.addPath(bgPath)
ctx.setLineWidth(4)
ctx.setStrokeColor(color(0xFFFFFF, 0.12))
ctx.strokePath()
ctx.restoreGState()

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
let data = rep.representation(using: .png, properties: [:])!
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/icon_1024.png"
try! data.write(to: URL(fileURLWithPath: outPath))
print("icon written to \(outPath)")
