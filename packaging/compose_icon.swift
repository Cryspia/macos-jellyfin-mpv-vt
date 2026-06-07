// compose_icon <out.png> <bgHex|none> <overlay.png> <overlayScale>
// 1024px icon: optional macOS squircle background + centered overlay logo.
import AppKit
import Foundation
func hex(_ s:String)->NSColor{var v:UInt64=0;Scanner(string:s).scanHexInt64(&v);return NSColor(srgbRed:CGFloat((v>>16)&0xff)/255,green:CGFloat((v>>8)&0xff)/255,blue:CGFloat(v&0xff)/255,alpha:1)}
let a=CommandLine.arguments
let out=a[1], bg=a[2], overlay=a[3], scale=Double(a[4]) ?? 0.7
let S=1024
let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:S,pixelsHigh:S,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:rep)
let ctx=NSGraphicsContext.current!.cgContext
let f=CGFloat(S)
if bg != "none" {
    let inset=f*0.094
    let r=CGRect(x:inset,y:inset,width:f-2*inset,height:f-2*inset)
    let sq=CGPath(roundedRect:r,cornerWidth:r.width*0.225,cornerHeight:r.height*0.225,transform:nil)
    ctx.addPath(sq); ctx.setFillColor(hex(bg).cgColor); ctx.fillPath()
}
if let img=NSImage(contentsOfFile:overlay){
    let w=f*CGFloat(scale)
    img.draw(in:NSRect(x:(f-w)/2,y:(f-w)/2,width:w,height:w))
}
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:out))
print("wrote",out)
