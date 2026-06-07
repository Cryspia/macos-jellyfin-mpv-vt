// make_icon <out.png> <bgHex1> <bgHex2> <fgHex>  — renders a 1024px macOS-style squircle icon
// with a vertical gradient background and a centered play triangle.
import AppKit
import Foundation

func hex(_ s: String) -> NSColor {
    var v: UInt64 = 0; Scanner(string: s).scanHexInt64(&v)
    return NSColor(srgbRed: CGFloat((v>>16)&0xff)/255, green: CGFloat((v>>8)&0xff)/255,
                   blue: CGFloat(v&0xff)/255, alpha: 1)
}
let a = CommandLine.arguments
let out = a[1], bg1 = hex(a[2]), bg2 = hex(a[3]), fg = hex(a[4])
let S = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: S, pixelsHigh: S, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
    bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext
let f = CGFloat(S)
let inset = f * 0.094                     // macOS icon content inset
let rect = CGRect(x: inset, y: inset, width: f - 2*inset, height: f - 2*inset)
let squircle = CGPath(roundedRect: rect, cornerWidth: rect.width*0.225, cornerHeight: rect.height*0.225, transform: nil)
ctx.saveGState(); ctx.addPath(squircle); ctx.clip()
let cs = CGColorSpaceCreateDeviceRGB()
let grad = CGGradient(colorsSpace: cs, colors: [bg1.cgColor, bg2.cgColor] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(grad, start: CGPoint(x: rect.midX, y: rect.maxY),
                       end: CGPoint(x: rect.midX, y: rect.minY), options: [])
ctx.restoreGState()
// centered play triangle
let cx = f/2, cy = f/2, r = f*0.21
ctx.beginPath()
ctx.move(to: CGPoint(x: cx - r*0.62, y: cy + r))
ctx.addLine(to: CGPoint(x: cx - r*0.62, y: cy - r))
ctx.addLine(to: CGPoint(x: cx + r*1.05, y: cy))
ctx.closePath()
ctx.setShadow(offset: CGSize(width: 0, height: -f*0.012), blur: f*0.03, color: NSColor(white: 0, alpha: 0.25).cgColor)
ctx.setFillColor(fg.cgColor)
ctx.fillPath()
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
