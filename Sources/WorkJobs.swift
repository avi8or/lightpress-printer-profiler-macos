import AppKit

func argyllTool(_ name:String)throws->URL {
    try ArgyllInstallation.current().executable(name)
}

/// The port chosen in Settings › Measuring, kept as the text chartread and spotread list for it: their -c takes a
/// place in that list, and the list is renumbered as devices come and go.
enum InstrumentPort {
    /// The quoted entries listed under '-c listno' in a tool's usage, in order.
    static func listed(in usage:String)->[String] {
        let lines=usage.components(separatedBy:.newlines)
        guard let start=lines.firstIndex(where:{$0.contains("-c listno")}) else{return []}
        var ports=[String]()
        for line in lines[(start+1)...] {
            let entry=line.trimmingCharacters(in:.whitespaces)
            guard let equals=entry.range(of:" = '"),entry.hasSuffix("'"),Int(entry[..<equals.lowerBound]) != nil else{break}
            ports.append(String(entry[equals.upperBound..<entry.index(before:entry.endIndex)]))
        }
        return ports
    }
    /// What `tool -?` prints, stdout and stderr together.
    static func usage(of tool:String)throws->String {
        let task=Process(),pipe=Pipe()
        task.executableURL=try argyllTool(tool);task.arguments=["-?"];task.standardOutput=pipe;task.standardError=pipe
        try task.run()
        let data=pipe.fileHandleForReading.readDataToEndOfFile();task.waitUntilExit()
        return String(decoding:data,as:UTF8.self)
    }
    /// The stored port's 1-based place in the tool's list now, or nil when none is chosen.
    static func number(of stored:String?,tool:String)throws->Int? {
        guard let stored else{return nil}
        guard let index=listed(in:try usage(of:tool)).firstIndex(of:stored) else{throw WorkError("The instrument port \(stored) is not connected. Connect it, or choose another in Settings › Measuring.")}
        return index+1
    }
}

struct CandidateBuild {
    static let mappingReferenceDigest="304f569a83c1e5eddaddac54e99ed03339333db013738bb499ab64f049887e28"
    let folder:URL, settings:URL, log:URL, profile:URL
    let fittedReadings:URL,heldOut:URL?,controls:URL?,plan:PatchPlan,mapping:MappingExperiment?,mappingFiles:[URL]
    let average:FitAverage?
    /// `light` is the measured light's spectrum as colprof read it, beside the readings; nil for a named light.
    let basis:ProfileBasis, light:URL?
    /// colprof's -i and -o apply only to spectral readings, and it refuses them on a TI3 that lacks SPECTRAL_BANDS or SPEC_ columns.
    static func spectral(_ table:WorkTable)->Bool {table.metadata["SPECTRAL_BANDS"] != nil && table.fields.contains{$0.hasPrefix("SPEC_")}}
    init(_ readings:URL,reference:URL,matte:Bool,name:String,folder:URL,patches:PatchPlan?=nil,mapping:MappingExperiment?=nil,averageRepeats:Bool=false,basis:ProfileBasis = .standard)throws {
        self.folder=folder
        self.mapping=mapping
        self.basis=basis
        let fm=FileManager.default
        let table=try WorkTable.read(readings).first
        guard let table,table.kind=="CTI3",table.metadata["DEVICE_CLASS"]=="OUTPUT",let columns=ColumnMap.standard(table),columns.device.count==3 else {throw WorkError("Choose an RGB printer TI3 with measured Lab or XYZ.")}
        // Every build passes through here, so this is where readings that were never measured are turned away.
        guard !table.simulated else{throw WorkError(SimulatedInstrument.refusal)}
        if !CandidateBuild.spectral(table) {
            guard basis == .standard else{throw WorkError("These readings hold no spectra, so they can only be built from their values as recorded.")}
            try table.require(basis)
        }
        let recipes=try columns.samples(table)
        guard !recipes.isEmpty else{throw WorkError("The TI3 has no measured device recipes.")}
        let partition=patches ?? PatchPlan(roles:Array(repeating:.fit,count:recipes.count))
        guard partition.individualCutOf<=1 else{throw WorkError("Use Build from all cuts in the project to fit the complete characterization target.")}
        guard partition.readingsSHA256.map({$0==table.sourceDigest}) ?? true else{throw WorkError("The measured TI3 changed since its patch membership was checked.")}
        guard partition.roles.count==recipes.count,partition.fitCount>0 else{throw WorkError("No fit-eligible observations. Use a characterization chart to build.")}
        self.plan=partition
        let tool=try argyllTool("colprof")
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        let input=folder.appendingPathComponent("readings.ti3")
        light=try basis.light.map{data in let url=folder.appendingPathComponent("viewing-light.sp");try data.write(to:url);return url}
        fittedReadings=input
        let prepared=try MappingExperiment.prepare(reference:reference,experiment:mapping,folder:folder)
        let ref=prepared.reference
        mappingFiles=prepared.files
        func subset(_ role:ChartPatchRole,to dest:URL)throws->URL? {
            let rows=Set(partition.roles.indices.filter{partition.roles[$0]==role})
            guard !rows.isEmpty else{return nil}
            try PatchPlan.writeSubset(readings,rows:rows,to:dest);return dest
        }
        let contributors=averageRepeats ? folder.appendingPathComponent("unaveraged-fit.ti3"):input
        if partition.fitCount==recipes.count{try fm.copyItem(at:readings,to:contributors)}
        else{_=try subset(.fit,to:contributors)}
        average=averageRepeats ? try FitAverage(contributors:contributors,precision:partition.precision,output:input):nil
        heldOut=try subset(.holdout,to:folder.appendingPathComponent("same-sheet-holdouts.ti3"))
        controls=try subset(.control,to:folder.appendingPathComponent("printed-controls.ti3"))
        guard try OpenWork.stream(readings).digest==table.sourceDigest else{throw WorkError("The raw readings changed while preparing this revision.")}
        profile=folder.appendingPathComponent("Candidate.icc");settings=folder.appendingPathComponent("build.json");log=folder.appendingPathComponent("colprof.log")
        let flags=["-v","-qh","-al"]+(matte ? ["-Zm"]:[])+["-Zp","-D",name,"-s",ref.lastPathComponent]+prepared.extraFlags+["-tp","-cmt","-dpp"]+(CandidateBuild.spectral(table) ? ["-i",light == nil ? basis.illuminant:"viewing-light.sp","-o",basis.observer]:[])+["-O",profile.lastPathComponent,"readings"]
        var receipt:[String:Any]=["executable":tool.path,"arguments":flags,"readings":readings.lastPathComponent,"inputSHA256":try OpenWork.stream(input).digest,"referenceSHA256":try OpenWork.stream(ref).digest]
        if let mapping,receipt["inputSHA256"] as? String != mapping.expectedFitDigest {throw WorkError("The fitted TI3 differs from the baseline revision.")}
        receipt.merge(prepared.receipt){_,new in new}
        if CandidateBuild.spectral(table) {receipt["viewingLight"]=basis.illuminant}
        if let light{receipt["viewingLightSHA256"]=try OpenWork.stream(light).digest}
        receipt["rawSHA256"]=table.sourceDigest;receipt["targetSHA256"]=partition.chartSHA256;receipt["roleManifestSHA256"]=partition.manifestSHA256
        receipt["fitCount"]=partition.fitCount;receipt["sameSheetHoldoutCount"]=partition.holdoutCount;receipt["controlCount"]=partition.controlCount
        receipt["refitFromOriginalRoles"]=partition.refitFrom
        receipt["fitRecipesAfterAveraging"]=average?.count
        if let average{receipt["unaveragedFitSHA256"]=try OpenWork.stream(average.contributors).digest}
        func save()throws {try JSONSerialization.data(withJSONObject:receipt,options:[.prettyPrinted,.sortedKeys]).write(to:settings,options:.atomic)}
        try save()
        fm.createFile(atPath:log.path,contents:nil)
        let handle=try FileHandle(forWritingTo:log);defer{try? handle.close()}
        let task=Process();task.executableURL=tool;task.arguments=flags;task.currentDirectoryURL=folder
        task.standardOutput=handle;task.standardError=handle
        try task.run();task.waitUntilExit()
        receipt["exitStatus"]=task.terminationStatus
        if task.terminationStatus==0 { receipt["profileSHA256"]=try OpenWork.stream(profile).digest }
        try save()
        guard task.terminationStatus==0 else {
            let reason=(try? String(contentsOf:log,encoding:.utf8))?.components(separatedBy:.newlines).first(where:{$0.contains("Error")})
            throw WorkError((reason ?? "colprof exited with status \(task.terminationStatus).")+" See \(log.path).")
        }
        _=try WorkICC(profile)
    }
}
