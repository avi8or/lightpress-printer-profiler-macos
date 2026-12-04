import Foundation

/// A rendering experiment always starts with an existing candidate's exact fitted bytes.
struct MappingExperiment {
    let name:String, baseline:WorkFile, expectedFitDigest:String
    var image:WorkFile?, imageURL:URL?

    enum WorkingSpace: String, CaseIterable {
        case sRGB = "sRGB"
        case proPhoto = "ProPhoto (ROMM RGB)"

        var installedReference: URL? {
            let paths: [String]
            switch self {
            case .sRGB:
                paths = ["/System/Library/ColorSync/Profiles/sRGB Profile.icc"]
            case .proPhoto:
                paths = ["/Library/Application Support/Adobe/Color/Profiles/Recommended/ProPhoto.icm",
                         "/System/Library/ColorSync/Profiles/ROMM RGB.icc"]
            }
            for path in paths where FileManager.default.isReadableFile(atPath: path) {
                let url = URL(fileURLWithPath: path)
                if (try? MappingExperiment.hasForwardTransform(url)) == true { return url }
            }
            return nil
        }
    }

    // Opening a profile in ColorSync does not establish that Argyll can read its mapping tables.
    static func hasForwardTransform(_ url: URL) throws -> Bool {
        let task = Process()
        task.executableURL = try argyllTool("xicclu")
        task.arguments = ["-ff", "-ir", url.path]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        return task.terminationStatus == 0
    }

    struct PreparedMapping {
        let reference:URL, extraFlags:[String], receipt:[String:Any], files:[URL]
    }

    static func embeddedReference(in image:URL, to destination:URL)throws {
        let task=Process(), errors=Pipe()
        task.executableURL=try argyllTool("extracticc")
        task.arguments=[image.path,destination.path];task.standardOutput=errors;task.standardError=errors
        try task.run()
        let message=errors.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus==0 else {throw WorkError("Choose a TIFF or JPEG with an embedded RGB profile. "+String(decoding:message,as:UTF8.self))}
    }

    static func prepare(reference:URL,experiment:MappingExperiment?,folder:URL)throws->PreparedMapping {
        let source=try WorkICC(reference)
        if let experiment {
            guard !experiment.name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  source.space=="RGB ",["Display / RGB reference","Color space","Input"].contains(source.purpose)
            else{throw WorkError("Name the experiment and choose an RGB source profile.")}
        }else if source.digest != CandidateBuild.mappingReferenceDigest {
            throw WorkError("The mapping reference must be the recorded Adobe RGB (1998) ICC.")
        }
        let ref=folder.appendingPathComponent(experiment==nil ? "AdobeRGB1998.icc":"mapping-source.icc")
        try FileManager.default.copyItem(at:reference,to:ref)
        guard try OpenWork.stream(ref).digest==source.digest else{throw WorkError("The mapping reference changed while preparing this build.")}
        guard let experiment else{return PreparedMapping(reference:ref,extraFlags:[],receipt:[:],files:[])}
        guard try hasForwardTransform(ref) else {
            let recovery = experiment.image == nil ? "Choose an Argyll-readable ICC for this color space." : "Use a copy of the image converted to and tagged with an Argyll-readable RGB profile."
            throw WorkError("ArgyllCMS could not open the RGB transform in \(source.name). " + recovery)
        }
        var receipt:[String:Any]=["mappingExperiment":experiment.name,"mappingBaselineID":experiment.baseline.id.uuidString,
                                  "expectedFitSHA256":experiment.expectedFitDigest,"mappingSource":source.name]
        guard let imageURL=experiment.imageURL,let image=experiment.image else{
            guard experiment.image==nil && experiment.imageURL==nil else{throw WorkError("The tagged image is missing.")}
            return PreparedMapping(reference:ref,extraFlags:[],receipt:receipt,files:[])
        }
        let ext=imageURL.pathExtension.lowercased()
        guard ["tif","tiff","jpg","jpeg"].contains(ext) else{throw WorkError("Choose a tagged TIFF or JPEG for image mapping.")}
        let snapshot=folder.appendingPathComponent("artwork."+ext),tag=folder.appendingPathComponent("embedded.icc")
        try FileManager.default.copyItem(at:imageURL,to:snapshot)
        let digest=try OpenWork.stream(snapshot).digest
        guard image.digest.map({$0==digest}) ?? true else{throw WorkError("The artwork changed since it was selected.")}
        try embeddedReference(in:snapshot,to:tag)
        guard try OpenWork.stream(tag).digest==source.digest else{throw WorkError("The mapping reference must match this artwork's embedded ICC.")}
        let gamut=folder.appendingPathComponent("artwork.gam"),log=folder.appendingPathComponent("tiffgamut.log")
        let tool=try argyllTool("tiffgamut"),args=["-pj","-cmt","-O",gamut.lastPathComponent,ref.lastPathComponent,snapshot.lastPathComponent]
        try Data((tool.path+" "+args.joined(separator:" ")+"\n").utf8).write(to:log,options:.withoutOverwriting)
        let handle=try FileHandle(forWritingTo:log);defer{try? handle.close()}
        try handle.seekToEnd()
        let task=Process();task.executableURL=tool;task.arguments=args;task.currentDirectoryURL=folder
        task.standardOutput=handle;task.standardError=handle;try task.run();task.waitUntilExit()
        guard task.terminationStatus==0,FileManager.default.fileExists(atPath:gamut.path) else{throw WorkError("Image gamut extraction failed. See "+log.path)}
        receipt["imageSHA256"]=digest;receipt["imageFileID"]=image.id.uuidString;receipt["imageGamutSHA256"]=try OpenWork.stream(gamut).digest
        receipt["imageGamutArguments"]=args;receipt["imageGamutExecutable"]=tool.path
        return PreparedMapping(reference:ref,extraFlags:["-g",gamut.lastPathComponent],receipt:receipt,files:[snapshot,gamut,log])
    }
}
