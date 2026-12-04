import Foundation

struct AcquisitionAttempt:Codable,Equatable {
    enum Outcome:String,Codable {case partial,complete,unchanged,interrupted,invalid}
    let id:UUID, date:Date, targetSHA256:String, printJobID:UUID?, mode:String
    let priorReadingsSHA256:String?, rawSHA256:String?, outcome:Outcome
    let observations:Int, expected:Int, spectralBands:Int, exitStatus:Int32, message:String
    var rawFile:UUID?, transcript:UUID?, receipt:UUID?
    var usable:Bool {outcome == .complete || outcome == .partial}
    static func unfinishedHashes(_ attempts:[Self])->Set<String> {
        let unfinished=Set(attempts.filter{$0.outcome == .partial}.compactMap(\.rawSHA256))
        return unfinished.subtracting(attempts.filter{$0.outcome == .complete}.compactMap(\.rawSHA256))
    }
}

struct ChartAcquisition {
    static let modes=[("M0","-Fn"),("M1","-F5"),("M2","-Fu"),("M3","-Fp")]
    let id=UUID(), started=Date(), target:WorkTable, mode:String, folder:URL, job:PrintJobSnapshot?
    let previousSHA:String?, arguments:[String]
    /// The stand-in that reads this attempt, or nil for an instrument. It must match what the prior readings are.
    let simulating:SimulatedInstrument?
    var raw:URL{folder.appendingPathComponent("session.ti3")}
    var log:URL{folder.appendingPathComponent("chartread.log")}
    var receipt:URL{folder.appendingPathComponent("acquisition.json")}
    static func declaredMode(_ table:WorkTable)->String? {
        for key in ["MEASUREMENT_CONDITION","INSTRUMENT_FILTER","MEASUREMENT_SOURCE"] {
            guard let value=table.metadata[key] else{continue}
            let words=value.uppercased().split{!$0.isLetter && !$0.isNumber}
            if let mode=modes.first(where:{words.contains(Substring($0.0))}){return mode.0}
            // chartread 3.5.0 writes these for -Fu and -Fp (ti3_format.html); -Fn, -F5 and -F6 leave no M label.
            if words.contains("UVCUT"){return "M2"};if words.contains("POLARIZED"){return "M3"}
        }
        return nil
    }
    init(target targetURL:URL,readings:URL?,mode:String,job:PrintJobSnapshot?,previous:AcquisitionAttempt?,folder:URL,port:Int?=nil,simulating:SimulatedInstrument?=nil)throws {
        guard let choice=Self.modes.first(where:{$0.0==mode || $0.1==mode}) else{throw WorkError("Select a supported reflective measurement condition.")}
        guard let chart=try WorkTable.read(targetURL,indexOnly:true).first,chart.fields.contains("SAMPLE_LOC") else{throw WorkError("Choose a TI2 with instrument strip locations.")}
        _=try ProjectChart(file:WorkFile(id:UUID(),path:targetURL.lastPathComponent,digest:chart.sourceDigest),chart:chart)
        guard job.map({$0.targetSHA256==chart.sourceDigest}) ?? true else{throw WorkError("This print job belongs to a different target.")}
        if let previous {
            guard previous.usable,previous.targetSHA256==chart.sourceDigest,previous.mode==choice.0,
                  previous.printJobID==job?.id else{throw WorkError("Resume the original target, printed job and measurement condition.")}
        }
        let fm=FileManager.default
        var priorSHA:String?
        if let readings {
            guard let table=try WorkTable.read(readings).first else{throw WorkError("The previous reading is empty.")}
            try ProjectChart.check(table,against:chart)
            guard ChartMatch.assess(table,chart).comparedLocations else{throw WorkError("The previous readings need matching instrument strip locations.")}
            // chartread -r rewrites ORIGINATOR, so a resume across kinds would leave made-up rows unmarked, or mark measured ones.
            guard table.simulated==(simulating != nil) else{throw WorkError(SimulatedInstrument.mismatch(table.simulated))}
            guard Self.declaredMode(table).map({$0==choice.0}) ?? true,
                  previous.map({$0.rawSHA256==table.sourceDigest}) ?? true else{throw WorkError("The previous readings or measurement condition differ from this attempt.")}
            priorSHA=table.sourceDigest
        }else if previous != nil {throw WorkError("Resume requires the previous raw TI3.")}
        self.mode=choice.0;self.job=job;self.folder=folder;target=chart;previousSHA=priorSHA;self.simulating=simulating
        arguments=["-v"]+(port.map{["-c",String($0)]} ?? [])+(readings==nil ? []:["-r"])+[choice.1,"session"]
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        let input=folder.appendingPathComponent("session.ti2");try fm.copyItem(at:targetURL,to:input)
        guard try OpenWork.stream(input).digest==chart.sourceDigest else{throw WorkError("The target changed while starting the session.")}
        if let readings {
            try fm.copyItem(at:readings,to:raw)
            guard try OpenWork.stream(raw).digest==priorSHA else{throw WorkError("The retained readings changed while resuming.")}
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:raw.path)
        }
        try Data(("chartread "+arguments.joined(separator:" ")+"\n").utf8).write(to:log,options:.withoutOverwriting)
    }
    func finish(status:Int32)throws->AcquisitionAttempt {
        var outcome=AcquisitionAttempt.Outcome.interrupted,rows=0,bands=0,digest:String?
        var explanation="The instrument saved no readings."
        if FileManager.default.fileExists(atPath:raw.path){
            digest=try OpenWork.stream(raw).digest
            if digest==previousSHA {rows=try WorkTable.read(raw).first?.rows.count ?? 0;outcome = .unchanged;explanation="The previous \(rows) patches are retained."}
            else {
                do {
                    guard let table=try WorkTable.read(raw).first else{throw WorkError("Empty result.")}
                    try ProjectChart.check(table,against:target)
                    guard ChartMatch.assess(table,target).comparedLocations else{throw WorkError("The output lacks matching strip locations.")}
                    if let measured=Self.declaredMode(table),measured != mode{throw WorkError("The output reports "+measured+" for a "+mode+" session.")}
                    rows=table.rows.count;let indices=table.fields.indices.filter{table.fields[$0].hasPrefix("SPEC_")};bands=indices.count
                    if let declared=table.metadata["SPECTRAL_BANDS"],Int(declared) != bands {throw WorkError("Spectral field count differs from the TI3 header.")}
                    if bands>0,!table.rows.allSatisfy({table.values($0,indices) != nil}){throw WorkError("Invalid spectral values in raw file.")}
                    outcome=rows==target.rows.count && status==0 ? .complete:.partial
                    explanation="\(rows) of \(target.rows.count) patches · \(bands) spectral bands."
                    if status != 0{explanation+=" chartread stopped with status \(status). Review or resume this attempt."}
                }catch{outcome = .invalid;rows=0;bands=0;explanation=error.localizedDescription}
            }
        }
        let attempt=AcquisitionAttempt(id:id,date:started,targetSHA256:target.sourceDigest!,printJobID:job?.id,mode:mode,
            priorReadingsSHA256:previousSHA,rawSHA256:digest,outcome:outcome,observations:rows,expected:target.rows.count,
            spectralBands:bands,exitStatus:status,message:explanation)
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys,.prettyPrinted]
        try encoder.encode(attempt).write(to:receipt,options:.withoutOverwriting)
        return attempt
    }
}

extension WorkRecord {
    func requireCompletedScan(_ file:WorkFile,sha256:String?)throws {
        let partial:Bool
        if let linked=acquisition(for:file){partial=linked.outcome == .partial}
        else {partial=sha256.map{AcquisitionAttempt.unfinishedHashes(acquisitionAttempts ?? []).contains($0)} ?? false}
        if partial{throw WorkError("This acquisition stopped before completion. Resume the saved scan before building a candidate.")}
    }
    func acquisition(for file:WorkFile)->AcquisitionAttempt? {
        acquisition(for:file,sha256:file.digest)
    }
    /// How a project's own readings are named: a scan by its date and the print it read, since every scan is saved
    /// as Acquisitions/<attempt>/raw.ti3; anything else by its file.
    static func readingsTitle(_ file:WorkFile,among records:[WorkRecord])->String {
        for record in records {
            guard let attempt=record.acquisition(for:file) else{continue}
            let job=attempt.printJobID.flatMap{id in record.printJobs?.first{$0.id==id}}
            return "Scanned "+attempt.date.formatted(date:.abbreviated,time:.shortened)+" · "
                + (job.map{$0.name+", printed "+$0.printed.formatted(date:.abbreviated,time:.shortened)} ?? "print job unknown")
        }
        return file.path
    }
    func acquisition(for file:WorkFile,sha256:String?)->AcquisitionAttempt? {
        if let hit=acquisitionAttempts?.last(where:{$0.rawFile==file.id && $0.usable}) {return hit}
        guard let hash=sha256 else{return nil}
        let matches=(acquisitionAttempts ?? []).filter{$0.rawSHA256==hash && $0.usable}
        return matches.count==1 ? matches[0]:nil
    }
    /// The mode a file's readings were measured in, from its scan, the cut join or round merge that made it, or
    /// its own header; nil when none of them says.
    func measurementMode(of f:WorkFile?,table:WorkTable?)->String? {
        f.flatMap{acquisition(for:$0)?.mode ?? joinedCuts?[$0.id.uuidString]?.mode ?? roundMerges?[$0.id.uuidString]?.mode} ?? table.flatMap(ChartAcquisition.declaredMode)
    }
}

extension OpenWork {
    mutating func retain(_ attempt:AcquisitionAttempt,acquisition:ChartAcquisition,target:WorkFile,prior:WorkFile?)throws->WorkFile {
        let prefix="Acquisitions/"+attempt.id.uuidString+"/"
        var saved=attempt
        let transcript=add(acquisition.log,path:prefix+"chartread.log"),receipt=add(acquisition.receipt,path:prefix+"acquisition.json")
        saved.transcript=transcript.id;saved.receipt=receipt.id
        let dependencies=[target,prior,transcript,receipt].compactMap{$0}
        var selected=receipt
        if attempt.outcome == .unchanged {saved.rawFile=prior?.id}
        else if let hash=attempt.rawSHA256 {
            let path=prefix+(attempt.usable ? "raw.ti3":"unaccepted-raw.bin")
            var raw=add(acquisition.raw,path:path);raw.digest=hash
            if let index=record.files.firstIndex(where:{$0.id==raw.id}){record.files[index].digest=hash}
            saved.rawFile=raw.id;depend(raw,on:dependencies);selected=raw
            if attempt.usable {record.targets[raw.id.uuidString]=target.id.uuidString}
        }
        depend(receipt,on:[target,prior,transcript].compactMap{$0})
        record.acquisitionAttempts=(record.acquisitionAttempts ?? [])+[saved]
        if let job=acquisition.job,record.printJobs?.contains(where:{$0.id==job.id}) != true {record.printJobs=(record.printJobs ?? [])+[job]}
        struct Receipt:Codable {let attempt:AcquisitionAttempt,printedJob:PrintJobSnapshot?}
        let enc=JSONEncoder();enc.outputFormatting=[.sortedKeys,.prettyPrinted]
        try enc.encode(Receipt(attempt:saved,printedJob:acquisition.job)).write(to:acquisition.receipt,options:.atomic)
        return selected
    }
}
