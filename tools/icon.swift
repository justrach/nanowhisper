// Draws nanowhisper's app icon: a voice's wave that ends in a text caret,
// on the rounded plate macOS icons sit on, in the window's own colors
// (src/palette.zig). Run by hand when the icon changes:
//
//   swift tools/icon.swift ink icon-1024.png
//   tools/icns.sh icon-1024.png assets/AppIcon.icns
//   sips -z 512 512 icon-1024.png --out assets/icon-512.png
//
// Variants: ink (the app's), paper, ochre, mono.
import AppKit
import CoreGraphics

let args = CommandLine.arguments
let variant = args.count > 1 ? args[1] : "ink"
let out = args.count > 2 ? args[2] : "icon-1024.png"
let size: CGFloat = 1024

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}

struct Look {
    var plateTop: UInt32, plateBottom: UInt32
    var barTop: UInt32, barBottom: UInt32
    var caret: UInt32
    var glow: UInt32, glowAlpha: CGFloat
    var rim: CGFloat
}

let looks: [String: Look] = [
    // Warm ink, the wave in ochre, the caret in paper.
    "ink": Look(plateTop: 0x38322a, plateBottom: 0x161411, barTop: 0xf6dcae, barBottom: 0xc0823a, caret: 0xfaf8f3, glow: 0xd3a464, glowAlpha: 0.30, rim: 0.09),
    // Paper, the wave in ink, the caret in ochre.
    "paper": Look(plateTop: 0xfffdf8, plateBottom: 0xe6dfd2, barTop: 0x3a342d, barBottom: 0x1c1a17, caret: 0xb57931, glow: 0xffffff, glowAlpha: 0.55, rim: 0.9),
    // Ochre, the wave in paper, the caret in ink.
    "ochre": Look(plateTop: 0xecc07c, plateBottom: 0x9c5f20, barTop: 0xfffdf8, barBottom: 0xf4e7cf, caret: 0x29251f, glow: 0xfff1d6, glowAlpha: 0.35, rim: 0.35),
    // Warm ink, the wave in paper, the caret in ochre.
    "mono": Look(plateTop: 0x38322a, plateBottom: 0x161411, barTop: 0xfffdf8, barBottom: 0xd9d0c0, caret: 0xd99a48, glow: 0xf2ece2, glowAlpha: 0.14, rim: 0.16),
]
guard let look = looks[variant] else { fatalError("no variant \(variant)") }

/// The plate's outline. "round": the rounded square of macOS's icon grid,
/// which macOS 26 and later takes as an icon's own shape (anything else it
/// shrinks onto a grey plate of its own). "super": a superellipse.
let shape = args.count > 3 ? args[3] : "round"
func plate(in r: CGRect) -> CGPath {
    if shape == "round" { return CGPath(roundedRect: r, cornerWidth: 185.4, cornerHeight: 185.4, transform: nil) }
    let p = CGMutablePath()
    let n: CGFloat = 5
    let a = r.width / 2, b = r.height / 2
    let steps = 720
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = r.midX + a * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n)
        let y = r.midY + b * (s < 0 ? -1 : 1) * pow(abs(s), 2 / n)
        if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
    }
    p.closeSubpath()
    return p
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.setShouldAntialias(true)
ctx.interpolationQuality = .high

// macOS's icon grid: an 824-point plate in a 1024-point square.
let box = CGRect(x: 100, y: 100, width: 824, height: 824)
let outline = plate(in: box)

// The plate's shadow, under it.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 34, color: CGColor(gray: 0, alpha: 0.34))
ctx.addPath(outline)
ctx.setFillColor(rgb(look.plateBottom))
ctx.fillPath()
ctx.restoreGState()

// The plate.
ctx.saveGState()
ctx.addPath(outline)
ctx.clip()
let plateGradient = CGGradient(colorsSpace: space, colors: [rgb(look.plateTop), rgb(look.plateBottom)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(plateGradient, start: CGPoint(x: 512, y: box.maxY), end: CGPoint(x: 512, y: box.minY), options: [])
// A light behind the wave.
let glow = CGGradient(colorsSpace: space, colors: [rgb(look.glow, look.glowAlpha), rgb(look.glow, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 470, y: 540), startRadius: 0, endCenter: CGPoint(x: 470, y: 540), endRadius: 430, options: [])
// The rim: light caught along the top edge.
ctx.addPath(outline)
ctx.setLineWidth(6)
ctx.replacePathWithStrokedPath()
ctx.clip()
let rim = CGGradient(colorsSpace: space, colors: [CGColor(gray: 1, alpha: look.rim), CGColor(gray: 1, alpha: 0)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(rim, start: CGPoint(x: 512, y: box.maxY), end: CGPoint(x: 512, y: box.midY), options: [])
ctx.restoreGState()

// The wave: six bars, then the caret the words arrive at.
let heights: [CGFloat] = [0.24, 0.52, 0.86, 1.0, 0.62, 0.34]
let tall: CGFloat = 480
let barW: CGFloat = 66, gap: CGFloat = 30
let caretW: CGFloat = 30, caretGap: CGFloat = 46, caretH: CGFloat = 0.72 * tall
let width = CGFloat(heights.count) * barW + CGFloat(heights.count - 1) * gap + caretGap + caretW
var x = 512 - width / 2
let mid: CGFloat = 512

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 22, color: CGColor(gray: 0, alpha: variant == "paper" ? 0.16 : 0.32))
ctx.beginTransparencyLayer(auxiliaryInfo: nil)
let barGradient = CGGradient(colorsSpace: space, colors: [rgb(look.barTop), rgb(look.barBottom)] as CFArray, locations: [0, 1])!
for h in heights {
    let r = CGRect(x: x, y: mid - tall * h / 2, width: barW, height: tall * h)
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: r, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil))
    ctx.clip()
    // One gradient across the whole wave's height, so the bars read as one thing.
    ctx.drawLinearGradient(barGradient, start: CGPoint(x: 0, y: mid + tall / 2), end: CGPoint(x: 0, y: mid - tall / 2), options: [])
    ctx.restoreGState()
    x += barW + gap
}
x += caretGap - gap
let caret = CGRect(x: x, y: mid - caretH / 2, width: caretW, height: caretH)
ctx.addPath(CGPath(roundedRect: caret, cornerWidth: caretW / 2, cornerHeight: caretW / 2, transform: nil))
ctx.setFillColor(rgb(look.caret))
ctx.fillPath()
ctx.endTransparencyLayer()
ctx.restoreGState()

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
