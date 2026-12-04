import AppKit
import ColorSync
import ImageIO
import CoreImage
import CryptoKit

func step(_ profile: ColorSyncProfile,_ tag:Unmanaged<CFString>,_ intent:Unmanaged<CFString>,_ bpc:Bool=false)->[String:Any] {
    [kColorSyncProfile.takeUnretainedValue() as String:profile,
     kColorSyncTransformTag.takeUnretainedValue() as String:tag.takeUnretainedValue(),
     kColorSyncRenderingIntent.takeUnretainedValue() as String:intent.takeUnretainedValue(),
     kColorSyncBlackPointCompensation.takeUnretainedValue() as String:bpc]
}

struct WorkICC {
    let profile: ColorSyncProfile
    let digest:String, name:String, purpose:String, space:String, version:String,pcs:String
    let training:Data?
    /// The profile's tag directory in file order.
    let tags:[(signature:String,size:Int)]
    var channels:Int { ["RGB ":3,"CMYK":4,"GRAY":1][space] ?? 0 }
    init(_ url:URL)throws {
        try self.init(data:Data(contentsOf:url,options:.mappedIfSafe),fallbackName:url.lastPathComponent)
    }
    init(data:Data,fallbackName:String)throws {
        func sig(_ offset:Int)->String {String(decoding:data[offset..<offset+4],as:UTF8.self)}
        guard data.count>=132,sig(36)=="acsp",let p=ColorSyncProfileCreate(data as CFData,nil)?.takeRetainedValue() else {throw WorkError("Unrecognized ICC profile.")}
        digest=SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
        profile=p
        name=ColorSyncProfileCopyDescriptionString(p)?.takeRetainedValue() as String? ?? fallbackName
        space=sig(16)
        pcs=sig(20)
        purpose=["prtr":"Printer output","mntr":"Display / RGB reference","scnr":"Input","abst":"Abstract","link":"Device link","spac":"Color space","nmcl":"Named colors"][sig(12)] ?? sig(12)
        version="\(data[8]).\(data[9]>>4)"
        func word(_ i:Int)->Int { data[i..<i+4].reduce(0){$0*256+Int($1)} }
        var embedded:Data?,listed=[(signature:String,size:Int)]()
        let count=word(128)
        guard count <= (data.count-132)/12 else { throw WorkError("Truncated ICC tag directory.") }
        for i in 0..<count {
            let t=132+i*12
            let offset=word(t+4), size=word(t+8)
            listed.append((sig(t),size))
            guard sig(t)=="targ" else {continue}
            if size>8,offset+size<=data.count,sig(offset)=="text" {
                var bytes=data.subdata(in:offset+8..<offset+size)
                while bytes.last==0 {bytes.removeLast()}
                embedded=bytes
            }
        }
        training=embedded;tags=listed
    }
    func predict(_ values:[Float], absolute:Bool=false)throws->[Lab] {
        let usesLab=pcs=="Lab "
        let destination=usesLab ? kColorSyncGenericLabProfile:kColorSyncGenericXYZProfile
        guard channels>0,values.count.isMultiple(of:channels),!values.isEmpty,
              let target=ColorSyncProfileCreateWithName(destination!.takeUnretainedValue())?.takeRetainedValue() else {throw WorkError("No supported device-to-Lab transform.")}
        let intent=absolute ? kColorSyncRenderingIntentAbsolute:kColorSyncRenderingIntentRelative
        let steps=[step(profile,kColorSyncTransformDeviceToPCS,intent!),step(target,kColorSyncTransformPCSToDevice,intent!)]
        guard let transform=ColorSyncTransformCreate(steps as CFArray,nil)?.takeRetainedValue() else {throw WorkError("ColorSync could not construct the requested forward transform.")}
        let n=values.count/channels
        var out=[Float](repeating:0,count:n*3)
        guard ColorSyncTransformConvert(transform,n,1,&out,kColorSync32BitFloat,0,n*12,values,kColorSync32BitFloat,0,values.count*4,nil),
              out.allSatisfy(\.isFinite) else {throw WorkError("ColorSync could not evaluate the requested device recipes.")}
        // Staying in the profile's native PCS avoids ColorSync's half-unit Lab/XYZ conversion offset.
        return stride(from:0,to:out.count,by:3).map { i in
            let x=Double(out[i]),y=Double(out[i+1]),z=Double(out[i+2])
            return usesLab ? Lab(l:x*100,a:y*255-128,b:z*255-128):labFromXYZ(x,y,z)
        }
    }
}

struct GamutSamples {
    let grid:[Lab], ramp:[Lab], side:Int, channels:Int
    init(_ icc:WorkICC,absolute:Bool=false)throws {
        channels=icc.channels;side=channels==4 ? 8:17
        guard channels>0 else {throw WorkError("No sampled gamut for \(icc.space).")}
        var values:[Float]=[]
        for index in 0..<Int(pow(Double(side),Double(channels))) {
            var digits=index
            for _ in 0..<channels {values.append(Float(digits%side)/Float(side-1));digits/=side}
        }
        grid=try icc.predict(values,absolute:absolute)
        var neutral:[Float]=[]
        for i in 0...32 {
            let t=Float(i)/32
            neutral += channels==4 ? [0,0,0,1-t] : Array(repeating:t,count:channels)
        }
        ramp=try icc.predict(neutral,absolute:absolute)
    }
    func slice(_ l:Double)->[NSPoint] {
        var pts:[NSPoint]=[], jump=1
        for _ in 0..<channels {
            for i in grid.indices where (i/jump)%side<side-1 {
                let p=grid[i],q=grid[i+jump]
                guard (p.l<=l && q.l>=l)||(q.l<=l && p.l>=l),abs(q.l-p.l)>1e-8 else {continue}
                let f=(l-p.l)/(q.l-p.l)
                pts.append(NSPoint(x:p.a+f*(q.a-p.a),y:p.b+f*(q.b-p.b)))
            }
            jump*=side
        }
        let sorted=pts.sorted{$0.x==$1.x ? $0.y<$1.y : $0.x<$1.x}
        guard sorted.count>2 else{return sorted}
        func half(_ points:[NSPoint])->[NSPoint] {
            var h:[NSPoint]=[]
            for p in points {
                while h.count>=2 {
                    let a=h[h.count-2],b=h[h.count-1]
                    if (b.x-a.x)*(p.y-a.y)-(b.y-a.y)*(p.x-a.x)>0 {break}
                    h.removeLast()
                }
                h.append(p)
            }
            return Array(h.dropLast())
        }
        return half(sorted)+half(sorted.reversed())
    }
}

struct ProfileCheck {
    struct Row {
        let index:Int, measured:Lab, predicted:Lab, error:Double, variation:Double?
    }
    let rows:[Row],median:Double,p95:Double
    init(_ icc:WorkICC, table:WorkTable, mapping:ColumnMap,precision:PatchPrecision=PatchPrecision(),basis:ProfileBasis = .standard)throws {
        try table.require(basis)
        guard icc.channels==mapping.device.count else {throw WorkError("The profile and measured recipes use different channel models.")}
        let samples=try mapping.samples(table)
        guard !samples.isEmpty else {throw WorkError("There are no measured rows.")}
        let devices=samples.map{$0.rgb.map(precision.delivered)}
        let prediction=try icc.predict(devices.flatMap{$0.map(Float.init)},absolute:true)
        let repeats=Dictionary(grouping:samples.indices,by:{devices[$0]})
        rows=samples.indices.map { i in
            let group=repeats[devices[i]] ?? []
            let other=group.filter{$0 != i}.map{workDE00(samples[i].lab,samples[$0].lab)}.max()
            return Row(index:i,measured:samples[i].lab,predicted:prediction[i],error:workDE00(samples[i].lab,prediction[i]),variation:other)
        }.sorted{ $0.error==$1.error ? $0.index<$1.index : $0.error>$1.error }
        let errors=rows.reversed().map(\.error)
        median=(errors[(errors.count-1)/2]+errors[errors.count/2])/2
        p95=errors[Int(ceil(0.95*Double(errors.count)))-1]
    }
}

struct ProofPixels {
    let width:Int,height:Int,bytes:[UInt8],source:ColorSyncProfile
    let sourceName:String,channels:Int
    init(_ url:URL,crop:ProofCrop?=nil)throws {
        let original=try OriginalProofImage(url),n=original.channels,stride=n==3 ? 4:n
        source=original.source;sourceName=original.sourceName;channels=n
        // Eight bits a channel in the original's own space; RGB keeps an unused fourth byte, as ColorSync reads it.
        let info=(n==3 ? CGImageAlphaInfo.noneSkipLast:CGImageAlphaInfo.none).rawValue,white:UInt8=n==4 ? 0:255
        func decode(_ image:CGImage,width w:Int,height h:Int)throws->[UInt8] {
            var pixels=[UInt8](repeating:white,count:w*h*stride)
            try pixels.withUnsafeMutableBytes { buf in
                guard let ctx=CGContext(data:buf.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*stride,space:original.space,bitmapInfo:info) else {throw WorkError("Cannot decode image pixels.")}
                ctx.interpolationQuality = .high;ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
            }
            return pixels
        }
        // ImageIO makes a CMYK image's thumbnail in sRGB, so a thumbnail is taken only in the original's own model.
        var thumbnail:CGImage?
        if crop==nil {
            guard let src=CGImageSourceCreateWithURL(url as CFURL,nil),
                  let made=CGImageSourceCreateThumbnailAtIndex(src,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:1600] as CFDictionary) else{throw WorkError("Cannot decode the proof preview.")}
            thumbnail=made
        }
        if let thumbnail,thumbnail.colorSpace?.model==original.space.model {
            width=thumbnail.width;height=thumbnail.height
            bytes=try decode(thumbnail,width:width,height:height)
        }else{
            let crop=crop ?? original.full
            guard crop.fits(original.width,original.height),let part=original.image.cropping(to:original.rawRect(crop)) else{throw WorkError("Proof crop is outside the original.")}
            // Core Image cannot write gray or CMYK, so the crop is scaled in its stored orientation and then turned upright.
            let scale=min(1,1600/CGFloat(max(crop.width,crop.height)))
            let w=Int(ceil(CGFloat(part.width)*scale)),h=Int(ceil(CGFloat(part.height)*scale))
            let stored=try decode(part,width:w,height:h)
            width=original.orientation>=5 ? h:w;height=original.orientation>=5 ? w:h
            var upright=[UInt8](repeating:white,count:width*height*stride)
            for y in 0..<height { for x in 0..<width {
                let p=OriginalProofImage.raw(x,y,orientation:original.orientation,width:w,height:h),from=(p.y*w+p.x)*stride,to=(y*width+x)*stride
                upright[to..<to+stride]=stored[from..<from+stride]
            }}
            bytes=upright
        }
    }
    static func reference(at url:URL)throws {
        let w=512,h=256,space=CGColorSpace(name:CGColorSpace.sRGB)!
        var bytes=[UInt8](repeating:255,count:w*h*4)
        let colors:[[Double]]=[[1,1,1],[1,0,0],[1,1,0],[0,1,0],[0,1,1],[0,0,1],[1,0,1],[1,0.73,0.58]]
        for y in 0..<h { for x in 0..<w {
            let v=Double(x)/Double(w-1),c=colors[y*colors.count/h]
            for k in 0..<3 {bytes[(y*w+x)*4+k]=UInt8(255*v*c[k])}
        }}
        guard let cg=CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,space:space,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),provider:CGDataProvider(data:Data(bytes) as CFData)!,decode:nil,shouldInterpolate:true,intent:.defaultIntent),
              let dst=CGImageDestinationCreateWithURL(url as CFURL,"public.tiff" as CFString,1,nil) else {throw WorkError("Cannot create reference image.")}
        CGImageDestinationAddImage(dst,cg,nil)
        guard CGImageDestinationFinalize(dst) else {throw WorkError("Cannot save tagged reference image.")}
    }
    /// How ColorSync reads `bytes`: RGB with a skipped fourth byte, gray and CMYK packed.
    private var sourceLayout:(alpha:UInt32,rowBytes:Int) {
        channels==3 ? (kColorSyncAlphaNoneSkipLast.rawValue,width*4):(kColorSyncAlphaNone.rawValue,width*channels)
    }
    /// Every pixel in CIELAB, three floats each in ColorSync's own scaling: as the image holds it, or as `icc` would print it.
    func lab(printedBy icc:WorkICC?=nil,perceptual:Bool=false,bpc:Bool=false)throws->[Float] {
        let intent=perceptual ? kColorSyncRenderingIntentPerceptual:kColorSyncRenderingIntentRelative,measure=kColorSyncRenderingIntentRelative
        guard let target=ColorSyncProfileCreateWithName(kColorSyncGenericLabProfile.takeUnretainedValue())?.takeRetainedValue() else {throw WorkError("No CIELAB transform.")}
        var chain=[step(source,kColorSyncTransformDeviceToPCS,icc==nil ? measure!:intent!,bpc)]
        if let icc {chain += [step(icc.profile,kColorSyncTransformPCSToDevice,intent!,bpc),step(icc.profile,kColorSyncTransformDeviceToPCS,measure!)]}
        chain.append(step(target,kColorSyncTransformPCSToDevice,measure!))
        guard let t=ColorSyncTransformCreate(chain as CFArray,nil)?.takeRetainedValue() else {throw WorkError("This profile does not support the proof transform.")}
        var out=[Float](repeating:0,count:width*height*3)
        guard ColorSyncTransformConvert(t,width,height,&out,kColorSync32BitFloat,0,width*12,bytes,kColorSync8BitInteger,sourceLayout.alpha,sourceLayout.rowBytes,nil) else {throw WorkError("Cannot measure the proof.")}
        return out
    }
    /// ΔE*ab for each pixel between two results of `lab`.
    static func difference(_ a:[Float],_ b:[Float])->[Float] {
        stride(from:0,to:min(a.count,b.count),by:3).map{i in
            let l=(a[i]-b[i])*100,u=(a[i+1]-b[i+1])*255,v=(a[i+2]-b[i+2])*255
            return (l*l+u*u+v*v).squareRoot()
        }
    }
    /// How strongly a pixel `distance` ΔE outside the gamut is painted: nothing up to the threshold, then either
    /// fully, or graded from a quarter at the threshold to fully ten ΔE beyond it, so near misses read as near misses.
    static func warningStrength(_ distance:Float,threshold:Float,graded:Bool)->Float {
        guard distance>threshold else{return 0}
        return graded ? 0.25+0.75*min(1,(distance-threshold)/10):1
    }
    /// `warning` blends its color over each pixel by `warningStrength` of that pixel's `distance`, which the caller
    /// measures; the Profiles page passes the ΔE*ab from each pixel to the profile's relative colorimetric print of it.
    /// `screen` is the space of the display the picture is seen on, so colors it can show beyond sRGB are not clipped.
    func render(_ icc:WorkICC,perceptual:Bool,bpc:Bool,paper:Bool,warning:(distance:[Float],threshold:Float,graded:Bool,color:NSColor)?=nil,in screen:NSColorSpace = .sRGB)throws->CGImage {
        let intent=perceptual ? kColorSyncRenderingIntentPerceptual:kColorSyncRenderingIntentRelative
        let view=paper ? kColorSyncRenderingIntentAbsolute:kColorSyncRenderingIntentRelative
        // A display that is not RGB, or whose space carries no ICC data for the chain, gets sRGB pixels.
        let space=screen.colorSpaceModel == .rgb && screen.cgColorSpace?.copyICCData() != nil ? screen:NSColorSpace.sRGB
        let display=ColorSyncProfileCreate(space.cgColorSpace!.copyICCData()!,nil)!.takeRetainedValue()
        let chain=[step(source,kColorSyncTransformDeviceToPCS,intent!,bpc),step(icc.profile,kColorSyncTransformPCSToDevice,intent!,bpc),step(icc.profile,kColorSyncTransformDeviceToPCS,view!),step(display,kColorSyncTransformPCSToDevice,view!)]
        guard let t=ColorSyncTransformCreate(chain as CFArray,nil)?.takeRetainedValue() else {throw WorkError("This profile does not support the proof transform.")}
        var result=[UInt8](repeating:255,count:width*height*4)
        guard ColorSyncTransformConvert(t,width,height,&result,kColorSync8BitInteger,kColorSyncAlphaNoneSkipLast.rawValue,width*4,bytes,kColorSync8BitInteger,sourceLayout.alpha,sourceLayout.rowBytes,nil) else {throw WorkError("Cannot render proof.")}
        if let warning,warning.distance.count==width*height,let paint=warning.color.usingColorSpace(space) {
            let rgb=[paint.redComponent,paint.greenComponent,paint.blueComponent].map{Float($0*255)}
            for pixel in warning.distance.indices {
                let strength=Self.warningStrength(warning.distance[pixel],threshold:warning.threshold,graded:warning.graded)
                guard strength>0 else{continue}
                for k in 0..<3 {result[pixel*4+k]=UInt8((Float(result[pixel*4+k])*(1-strength)+rgb[k]*strength).rounded())}
            }
        }
        guard let image=CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:width*4,space:space.cgColorSpace!,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),provider:CGDataProvider(data:Data(result) as CFData)!,decode:nil,shouldInterpolate:true,intent:.defaultIntent) else {throw WorkError("Cannot render proof.")}
        return image
    }
}
