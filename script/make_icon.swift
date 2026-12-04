// Run `xcrun swift script/make_icon.swift` from the repository root after editing Resources/AppIcon.svg.
import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

func render(_ svg:Data, at pixels:Int) throws -> CGImage {
    var artwork=svg
    if pixels < 128 {
        let document=try XMLDocument(data:svg)
        func layer(_ id:String) throws -> XMLElement {
            guard let element=try document.nodes(forXPath:"//*[@id='\(id)']").first as? XMLElement else {
                fatalError("AppIcon.svg is missing the \(id) layer")
            }
            return element
        }

        if pixels == 16 {
            try layer("labels").detach()
            try layer("patch-grid").detach()
            try layer("registration").attribute(forName:"stroke-width")?.stringValue="42"
        } else {
            // The inset highlight is too fine to separate from the fill at small sizes.
            try layer("bevel").detach()
            try layer("patch-grid").attribute(forName:"opacity")?.stringValue=".60"
            if pixels == 32 {
                try layer("registration").detach()
            }
        }
        artwork=document.xmlData
    }

    let space=CGColorSpace(name:CGColorSpace.sRGB)!
    guard let image=NSImage(data:artwork),
          let context=CGContext(data:nil,width:pixels,height:pixels,bitsPerComponent:8,bytesPerRow:0,
                                space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else {
        fatalError("Cannot render AppIcon.svg at \(pixels) pixels")
    }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current=NSGraphicsContext(cgContext:context,flipped:false)
    image.draw(in:CGRect(x:0,y:0,width:pixels,height:pixels))
    return context.makeImage()!
}

let root=URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
let svg=try Data(contentsOf:root.appendingPathComponent("Resources/AppIcon.svg"))
let set=FileManager.default.temporaryDirectory.appendingPathComponent("LightpressPrinterProfiler-"+UUID().uuidString+".iconset")
try FileManager.default.createDirectory(at:set,withIntermediateDirectories:true)
defer{try? FileManager.default.removeItem(at:set)}
for (points,factor) in [(16,1),(16,2),(32,1),(32,2),(128,1),(128,2),(256,1),(256,2),(512,1),(512,2)] {
    let file=set.appendingPathComponent("icon_\(points)x\(points)"+(factor==2 ? "@2x":"")+".png")
    guard let destination=CGImageDestinationCreateWithURL(file as CFURL,UTType.png.identifier as CFString,1,nil) else{fatalError("Cannot write "+file.path)}
    CGImageDestinationAddImage(destination,try render(svg,at:points*factor),nil)
    guard CGImageDestinationFinalize(destination) else{fatalError("Cannot finish "+file.path)}
}
let tool=Process();tool.executableURL=URL(fileURLWithPath:"/usr/bin/iconutil")
tool.arguments=["-c","icns",set.path,"-o",root.appendingPathComponent("Resources/AppIcon.icns").path]
try tool.run();tool.waitUntilExit()
guard tool.terminationStatus==0 else{fatalError("iconutil failed")}
print("Wrote Resources/AppIcon.icns")
