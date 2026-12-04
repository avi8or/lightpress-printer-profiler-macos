import Foundation
import CryptoKit

struct WorkFile: Codable, Equatable {
    let id: UUID
    let path: String
    var digest: String?
    var dependencies: [UUID]?
    var name: String { (path as NSString).lastPathComponent }
    var ext: String { (name as NSString).pathExtension.lowercased() }
    var isProfile: Bool { ["icc","icm"].contains(ext) }
    var isTable: Bool { ["ti1","ti2","ti3","ti","csv","tsv","cgats","cal","it8","cie","txt"].contains(ext) }
    var isPage: Bool { ["tif","tiff"].contains(ext) }
}

struct SavedCheck:Codable {
    let profile:UUID, readings:UUID, table:Int, relationship:String
    let mapping:ColumnMap, count:Int, median:Double?, percentile95:Double?
    let worstRow:Int?,maximum:Double?
    let transform:String
    var populations:[PatchGroupStats]?
    var origin:PatchOrigin?
    var excludedCount:Int?
}

struct WorkRecord: Codable {
    var roundMerges:[String:RoundMergeReceipt]?
    var joinedCuts:[String:JoinedCutReceipt]?
    var name: String
    var files: [WorkFile] = []
    var project: UUID?
    var projectName:String?
    var selected: UUID?
    var a: UUID?, b: UUID?, image: UUID?, evidence: UUID?
    var evidenceTable = 0
    var mode = "Overview", lightness = 50.0, zoom = 1.0
    var printJobs:[PrintJobSnapshot]?, acquisitionAttempts:[AcquisitionAttempt]?
    var perceptual = false, compensation = false, paper = true
    var proofPair:ProofPair?
    var relationships: [String:String] = [:], targets: [String:String] = [:]
    var mappings: [String:ColumnMap] = [:]
    var buildInputs: [String:UUID] = [:]
    var profileBases:[String:ProfileBasis]?
    var candidateFits:[String:CandidateFitRecord]?
    var evidenceOrigins:[String:PatchOrigin]?
    var requiredRoleTargets:[UUID]?
    var checks:[SavedCheck]?
    /// When Save Check to Library kept this record. Build packages hold computed checks too; only this date marks a check the user saved.
    var checked:Date?
    var tableIndex = 0
    var transform = "ColorSync · D50 · relative colorimetric gamut · absolute colorimetric measurement check"
}

struct OpenWork {
    var record: WorkRecord
    var urls: [UUID:URL] = [:]
    var problems: [String] = []
    mutating func add(_ url:URL, path:String? = nil) -> WorkFile {
        let item = WorkFile(id:UUID(),path:path ?? url.lastPathComponent)
        record.files.append(item); urls[item.id] = url
        return item
    }
    func url(_ file:WorkFile) throws -> URL {
        guard let url=urls[file.id] else { throw WorkError("Missing \(file.path).") }
        return url
    }
    static func open(_ inputs:[URL]) throws -> OpenWork {
        if inputs.count == 1, let url=inputs.first, url.pathExtension.lowercased()=="lightpresswork" { return try package(url) }
        let fm=FileManager.default
        var work=OpenWork(record:WorkRecord(name:inputs.map(\.lastPathComponent).joined(separator:" + ")))
        for input in inputs {
            let keys:[URLResourceKey]=[.isRegularFileKey,.isSymbolicLinkKey,.isDirectoryKey]
            let flags=try input.resourceValues(forKeys:Set(keys))
            if flags.isRegularFile == true { _=work.add(input); continue }
            guard flags.isDirectory == true else { throw WorkError("Choose a regular file or project folder.") }
            var issues:[String]=[]
            let base=input.standardizedFileURL.path+"/"
            guard let entries=fm.enumerator(at:input,includingPropertiesForKeys:keys,options:[.skipsHiddenFiles,.skipsPackageDescendants],errorHandler:{url,error in issues.append("\(url.lastPathComponent) · \(error.localizedDescription)");return true}) else { throw WorkError("Cannot list \(input.lastPathComponent).") }
            for case let file as URL in entries {
                do {
                    let flags=try file.resourceValues(forKeys:Set(keys))
                    guard flags.isSymbolicLink != true,flags.isRegularFile == true else {continue}
                    let relative=String(file.standardizedFileURL.path.dropFirst(base.count))
                    _=work.add(file,path:inputs.count==1 ? relative:input.lastPathComponent+"/"+relative)
                } catch { issues.append("\(file.lastPathComponent) · \(error.localizedDescription)") }
            }
            work.problems += issues
        }
        for target in work.record.files where target.ext=="ti2" {try work.bindChartArtifacts(target)}
        if inputs.count==2 && work.record.files.count==2 && work.record.files.allSatisfy(\.isProfile) {
            work.record.a=work.record.files[0].id;work.record.b=work.record.files[1].id;work.record.mode="Proof"
        } else if work.record.files.count==1 {
            work.record.selected=work.record.files[0].id;work.record.mode="File"
        } else { work.record.files.sort{$0.path.localizedStandardCompare($1.path) == .orderedAscending} }
        return work
    }

    func selection(_ selected:Set<UUID>,includeComparison:Bool)->OpenWork {
        var result=self,ids=selected
        if includeComparison {ids.formUnion([record.a,record.b,record.image,record.evidence].compactMap{$0})}
        else {
            result.record.a=nil;result.record.b=nil;result.record.image=nil;result.record.evidence=nil
            result.record.proofPair=nil
            result.record.relationships=[:];result.record.checks=nil
        }
        var visited=Set<UUID>()
        let index=Dictionary(uniqueKeysWithValues:record.files.map{($0.id,$0)})
        var pending=Array(ids)
        while let id=pending.popLast(){
            guard visited.insert(id).inserted else{continue}
            var deps=index[id]?.dependencies ?? []
            if let input=record.buildInputs[id.uuidString]{deps.append(input)}
            if let fit=record.candidateFits?[id.uuidString]{deps += [fit.source,fit.actual]+[fit.chart,fit.manifest].compactMap{$0}}
            if let ref=record.targets[id.uuidString],let target=UUID(uuidString:ref){deps.append(target)}
            if index[id]?.ext=="ti3",record.targets[id.uuidString]==nil {deps += record.files.filter{$0.ext=="ti2"}.map(\.id)}
            ids.formUnion(deps);pending += deps
        }
        result.record.files=record.files.filter{ids.contains($0.id)}
        result.record.acquisitionAttempts=record.acquisitionAttempts?.filter{attempt in
            [attempt.rawFile,attempt.receipt,attempt.transcript].compactMap{$0}.contains(where:ids.contains)
        }
        let jobIDs=Set((result.record.acquisitionAttempts ?? []).compactMap(\.printJobID))
        let targetHashes=Set(result.record.files.filter{$0.ext=="ti2"}.compactMap(\.digest))
        result.record.printJobs=record.printJobs?.filter{jobIDs.contains($0.id) || targetHashes.contains($0.targetSHA256)}
        result.urls=urls.filter{ids.contains($0.key)}
        let keys=Set(ids.map(\.uuidString))
        result.record.targets=record.targets.filter{keys.contains($0.key)}
        result.record.mappings=record.mappings.filter{keys.contains(String($0.key.prefix(36)))}
        result.record.buildInputs=record.buildInputs.filter{keys.contains($0.key)}
        result.record.profileBases=record.profileBases?.filter{keys.contains($0.key)}
        result.record.candidateFits=record.candidateFits?.filter{keys.contains($0.key)}
        result.record.requiredRoleTargets=record.requiredRoleTargets?.filter(ids.contains)
        result.record.joinedCuts=record.joinedCuts?.filter{keys.contains($0.key)}
        result.record.roundMerges=record.roundMerges?.filter{keys.contains($0.key)}
        result.record.evidenceOrigins=record.evidenceOrigins?.filter{ entry in
            let components=entry.key.split(separator:"/")
            return components.count==3 && keys.contains(String(components[0])) && keys.contains(String(components[1]))
        }
        if (!includeComparison && ["Compare","Gamut","Overlay","Proof","Check"].contains(record.mode)) || record.selected.map({!ids.contains($0)}) == true {
            result.record.selected=result.record.files.first?.id;result.record.tableIndex=0
            if !includeComparison || record.mode=="File"{result.record.mode=result.record.files.count==1 ? "File":"Overview"}
        }
        return result
    }
    mutating func depend(_ file:WorkFile,on dependencies:[WorkFile]){
        if let index=record.files.firstIndex(where:{$0.id==file.id}){record.files[index].dependencies=dependencies.map(\.id)}
    }
    static func package(_ directory:URL) throws -> OpenWork {
        let root=directory.resolvingSymlinksInPath().standardizedFileURL
        func safe(_ url:URL) throws -> URL {
            guard url.standardizedFileURL.path==url.resolvingSymlinksInPath().standardizedFileURL.path,
                  url.path.hasPrefix(root.path+"/"),try url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else {throw WorkError("Invalid package member \(url.lastPathComponent).")}
            return url
        }
        let manifest=try safe(root.appendingPathComponent("work.json"))
        let record=try JSONDecoder().decode(WorkRecord.self,from:Data(contentsOf:manifest))
        var work=OpenWork(record:record)
        for file in record.files {
            guard work.urls[file.id]==nil, !file.name.isEmpty, file.name != ".", file.name != "..", file.digest?.count==64 else {throw WorkError("Invalid file identity in package.")}
            let url=try safe(member(file,root))
            guard try stream(url).digest==file.digest else { throw WorkError("Hash mismatch for \(file.path).") }
            work.urls[file.id]=url
        }
        for target in record.files where target.ext=="ti2" {try work.bindChartArtifacts(target)}
        return work
    }
    static func member(_ file:WorkFile,_ directory:URL)->URL {
        directory.appendingPathComponent("Files").appendingPathComponent(file.id.uuidString).appendingPathComponent(file.name)
    }
    static func stream(_ url:URL, to output:FileHandle?=nil, progress:Progress?=nil)throws->(digest:String,size:Int) {
        let input=try FileHandle(forReadingFrom:url);defer{try? input.close()}
        var hash=SHA256(),size=0
        while true {
            if progress?.isCancelled == true { throw WorkError("Copy canceled. Completed files are ready to retry.") }
            guard let bytes=try input.read(upToCount:1024*1024),!bytes.isEmpty else{break}
            hash.update(data:bytes);try output?.write(contentsOf:bytes);size+=bytes.count
        }
        return (hash.finalize().map{String(format:"%02x",$0)}.joined(),size)
    }

    // A receipt is advanced only after the complete occurrence was written and closed.
    // Staging is private to this copy job. Publishing the directory is one rename.
    func keep(to destination:URL, staging:URL, progress:Progress)throws {
        let fm=FileManager.default, receipt=staging.appendingPathComponent("receipt.json")
        try fm.createDirectory(at:staging,withIntermediateDirectories:true)
        var saved=(try? JSONDecoder().decode([String:String].self,from:Data(contentsOf:receipt))) ?? [:]
        var manifest=record
        // Record numbers from the same immutable bytes being published below.
        manifest.checks=nil
        for (index,file) in record.files.enumerated() {
            guard !progress.isCancelled else {throw WorkError("Copy canceled. Completed files are ready to retry.")}
            let source=try url(file), target=Self.member(file,staging)
            let key=file.id.uuidString
            var digest:String
            if let prior=saved[key], (try? Self.stream(source,progress:progress).digest)==prior,
               (try? Self.stream(target,progress:progress).digest)==prior {digest=prior}
            else {
                try fm.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
                let temp=target.deletingLastPathComponent().appendingPathComponent(".copy-"+UUID().uuidString)
                defer {try? fm.removeItem(at:temp)}
                guard fm.createFile(atPath:temp.path,contents:nil) else {throw WorkError("Cannot create \(file.name).")}
                let handle=try FileHandle(forWritingTo:temp)
                do {digest=try Self.stream(source,to:handle,progress:progress).digest;try handle.close()} catch {try? handle.close();throw error}
                guard file.digest.map({$0==digest}) ?? true else {throw WorkError("\(file.path) changed after inspection.")}
                if fm.fileExists(atPath:target.path){try fm.removeItem(at:target)}
                try fm.moveItem(at:temp,to:target)
                try fm.setAttributes([.posixPermissions:0o444],ofItemAtPath:target.path)
                saved[key]=digest;try JSONEncoder().encode(saved).write(to:receipt,options:.atomic)
            }
            manifest.files[index].digest=digest;progress.completedUnitCount=Int64(index+1)
        }
        if let evidence=manifest.files.first(where:{$0.id==record.evidence}),
           let tables=try? WorkTable.read(Self.member(evidence,staging)),tables.indices.contains(record.evidenceTable) {
            let idx=record.evidenceTable,t=tables[idx],key=evidence.id.uuidString+"/\(idx)"
            // Generic retention may keep files alone. An explicit check must publish every selected profile’s result.
            if !t.simulated,let map=record.mappings[key] ?? ColumnMap.standard(t){
                let snapshot=OpenWork(record:manifest,urls:Dictionary(uniqueKeysWithValues:manifest.files.map{($0.id,Self.member($0,staging))}))
                manifest.checks=try [record.a,record.b].compactMap{ id in
                    guard let f=manifest.files.first(where:{$0.id==id}),let p=try? WorkICC(Self.member(f,staging)),p.channels==map.device.count,
                          !t.explicitlyEmissive else{return nil}
                    let m:(table:WorkTable,mapping:ColumnMap,basis:ProfileBasis)
                    do{m=try snapshot.measured(evidence,table:t,index:idx,mapping:map,for:f)}
                    catch{if record.checked != nil {throw error};return nil}
                    let evidenceGroups=try snapshot.patchEvidence(profile:f,icc:p,evidence:evidence,table:t,index:idx,mapping:map)
                    let c=try ProfileCheck(p,table:m.table,mapping:m.mapping,precision:evidenceGroups.precision,basis:m.basis)
                    let stats=evidenceGroups.stats(c)
                    let summary=stats.count==1 ? stats.first:nil
                    let excluded=evidenceGroups.populations.filter{$0 == .mismatch}.count
                    return SavedCheck(profile:f.id,readings:evidence.id,table:idx,relationship:evidenceGroups.relationship,mapping:map,count:c.rows.count-excluded,median:summary?.median,percentile95:summary?.percentile95,worstRow:summary?.worstRow,maximum:summary?.maximum,transform:"Apple ColorSync · absolute colorimetric · ICC Lab · "+m.basis.label+" · CIEDE2000",populations:stats,origin:evidenceGroups.origin,excludedCount:excluded)
                }
            }
        }
        if record.checked != nil {
            let expected=[record.a,record.b].compactMap{$0}
            guard !expected.isEmpty,manifest.checks?.map(\.profile)==expected else{throw WorkError("The selected profiles and readings could not produce a complete check. Choose compatible measured printer readings and retry.")}
        }
        try JSONEncoder().encode(manifest).write(to:staging.appendingPathComponent("work.json"),options:.atomic)
        if fm.fileExists(atPath:receipt.path){try fm.removeItem(at:receipt)}
        guard !progress.isCancelled else {throw WorkError("Copy canceled before publication.")}
        try fm.moveItem(at:staging,to:destination)
    }
}
