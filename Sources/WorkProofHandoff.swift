import Foundation

/// One uncompressed little-endian RGB strip. Omitting an ICC tag leaves these numbers in device space.
private struct ProofDeviceTIFF {
    let handle:FileHandle
    init(_ url:URL,crop:ProofCrop)throws {
        let byteCount=UInt64(crop.width)*UInt64(crop.height)*6
        guard byteCount<UInt64(UInt32.max)-256 else{throw WorkError("Select a smaller crop for a classic TIFF handoff.")}
        var header=Data([0x49,0x49])
        func u16(_ n:UInt16){var v=n.littleEndian;withUnsafeBytes(of:&v){header.append(contentsOf:$0)}}
        func u32(_ n:UInt32){var v=n.littleEndian;withUnsafeBytes(of:&v){header.append(contentsOf:$0)}}
        func tag(_ id:UInt16,_ kind:UInt16,_ count:UInt32,_ value:UInt32){u16(id);u16(kind);u32(count);u32(value)}
        let fields:UInt16=10
        let bits=UInt32(8+2+Int(fields)*12+4)
        u16(42);u32(8);u16(fields)
        tag(256,4,1,UInt32(crop.width));tag(257,4,1,UInt32(crop.height));tag(258,3,3,bits)
        tag(259,3,1,1);tag(262,3,1,2);tag(273,4,1,bits+6);tag(277,3,1,3)
        tag(278,4,1,UInt32(crop.height));tag(279,4,1,UInt32(byteCount));tag(284,3,1,1)
        u32(0);u16(16);u16(16);u16(16)
        try header.write(to:url,options:.withoutOverwriting)
        handle=try FileHandle(forWritingTo:url);try handle.seekToEnd()
    }
    func append(_ samples:[UInt16])throws{
        try samples.withUnsafeBytes{try handle.write(contentsOf:Data($0))}
    }
}

struct ProofHandoff {
    let pair:ProofPair,image:URL,profiles:[URL]
    func write(to destination:URL)throws {
        let fm=FileManager.default
        let staging=destination.deletingLastPathComponent().appendingPathComponent(".proof-"+UUID().uuidString)
        try fm.createDirectory(at:staging,withIntermediateDirectories:false)
        defer{try? fm.removeItem(at:staging)}
        guard profiles.count==2,!fm.fileExists(atPath:destination.path) else{throw WorkError("Choose a new proof handoff folder.")}
        let sourceDir=staging.appendingPathComponent("Source")
        try fm.createDirectory(at:sourceDir,withIntermediateDirectories:false)
        let original=sourceDir.appendingPathComponent(image.lastPathComponent)
        try fm.copyItem(at:image,to:original)
        guard try OpenWork.stream(original).digest==pair.imageDigest else{throw WorkError("The tagged source changed since this pair was created.")}
        let decoded=try OriginalProofImage(original)
        guard decoded.profileDigest==pair.sourceProfileDigest,pair.crop.fits(decoded.width,decoded.height) else{throw WorkError("The saved crop or source profile differs from this original.")}
        let sides=[pair.a,pair.b],names=["A","B"]
        let options=sides.indices.map{pair.options(forSide:$0)}
        let iccs=try profiles.enumerated().map{i,url->WorkICC in
            let copy=staging.appendingPathComponent("Profile "+names[i]+".icc")
            try fm.copyItem(at:url,to:copy);let icc=try WorkICC(copy)
            guard icc.digest==sides[i].digest else{throw WorkError("Printer profile "+names[i]+" changed since this pair was created.")}
            return icc
        }
        let paper=options.map{$0.simulatePaper ? "on":"off"}
        var handoff="Matched proof pair\n\nSource/\(original.lastPathComponent)\nUpright pixel crop from top left: x \(pair.crop.x), y \(pair.crop.y), width \(pair.crop.width), height \(pair.crop.height).\nSource tag: \(pair.sourceTag)\nCMM for the previews: \(pair.cmm)\nPaper simulation for the screen previews only · A \(paper[0]) · B \(paper[1])\nPrint preset: \(pair.printPreset.isEmpty ? "Record before printing":pair.printPreset)\nViewing light: \(pair.viewingLight.isEmpty ? "Record when evaluating":pair.viewingLight)\n\n"
        if pair.printPath != nil || pair.printBPC != nil || pair.printBPCForB != nil {
            handoff+="Recorded physical comparison: \(pair.printPath?.rawValue ?? "Not recorded")\nShared print CMM: \(pair.printCMM ?? "Not recorded")\n"
            for i in sides.indices {
                let actual=pair.recordedPrintBPC(forSide:i).map{$0 ? "on":"off"} ?? "Not recorded"
                handoff+="\(names[i]) recorded print BPC: \(actual)\n"
            }
            handoff+=pair.observation+"\n\n"
        }
        handoff+="Managed artwork in the external print application\nOpen the original with its embedded source profile and apply the recorded crop. \(pair.a.digest==pair.b.digest ? "Use the same output size, position, physical media, direction, quality and CMM for both prints.":"Use the same output size, position and CMM for both prints. A and B use different profiles: print each side on the physical media, direction and quality its profile was made for; these are the same only if both profiles were made for one print condition.") For each side, select its destination ICC, rendering intent and black-point compensation (BPC) below. Bypass additional driver color correction.\n"
        for i in sides.indices{
            handoff+="\(names[i]) · Profile \(names[i]).icc · \(sides[i].intent.rawValue) · BPC \(options[i].compensation ? "on":"off") · \(iccs[i].name) · print ID \(sides[i].printID.isEmpty ? "pending":sides[i].printID)\n"
        }
        var hashes=[String:String]()
        if iccs.allSatisfy({$0.space=="RGB "}) {
            let files=names.map{staging.appendingPathComponent("Device "+$0+".tif")}
            let writers=try files.map{try ProofDeviceTIFF($0,crop:pair.crop)}
            defer{for writer in writers{try? writer.handle.close()}}
            let transforms=try sides.indices.map{i in
                try ProofDeviceTransform(source:decoded.taggedProfile,printer:iccs[i],intent:sides[i].intent,bpc:options[i].compensation)
            }
            // Bound the source decode and the two ColorSync outputs even for large photographs.
            let rows=max(1,32768/pair.crop.width)
            for y in stride(from:0,to:pair.crop.height,by:rows) {
                let part=ProofCrop(x:pair.crop.x,y:pair.crop.y+y,width:pair.crop.width,height:min(rows,pair.crop.height-y))
                let data=try decoded.values(part)
                for i in writers.indices{try writers[i].append(transforms[i].recipes(data))}
            }
            for (i,url) in files.enumerated(){try writers[i].handle.synchronize();hashes[url.lastPathComponent]=try OpenWork.stream(url).digest}
            handoff+="\nControlled RGB prints\nDevice A.tif and Device B.tif already contain the two ColorSync conversions, as unsigned 16-bit RGB. Print these at the same size with the characterization bypass. Preserve device values, disable profile assignment or conversion and disable driver color correction. These are the recipes shown by the sample inspector. An external managed application or a different raster precision can produce different recipes.\n"
        }
        struct Receipt:Encodable{let pair:ProofPair,source:String,profileNames:[String],deviceFileDigests:[String:String]}
        let receipt=Receipt(pair:pair,source:"Source/"+original.lastPathComponent,profileNames:iccs.map(\.name),deviceFileDigests:hashes)
        let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
        try encoder.encode(receipt).write(to:staging.appendingPathComponent("Proof pair.json"))
        try handoff.write(to:staging.appendingPathComponent("Print instructions.txt"),atomically:true,encoding:.utf8)
        try fm.moveItem(at:staging,to:destination)
    }
}
