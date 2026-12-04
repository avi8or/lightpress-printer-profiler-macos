import Foundation
import ImageIO

enum ChartPatchRole:String,Codable {
    case fit, holdout, control, diagnostic
    init(manifestValue:String)throws {
        switch manifestValue.lowercased() {
        case "build","characterization","fit":self = .fit
        case "validation","verification","holdout":self = .holdout
        case "control","repeat","qc":self = .control
        case "diagnostic":self = .diagnostic
        case let name where name.hasPrefix("repeat of "):self = .control
        default:throw WorkError("Unrecognized patch role “\(manifestValue)”. Resolve the chart roles before building.")
        }
    }
}

struct PatchPrecision:Codable,Equatable {
    var requestedBits:Int?
    var rasterBits:Int?
    var dithered:Bool?
    func delivered(_ value:Double)->Double {
        [requestedBits,rasterBits].compactMap{$0}.filter{(1...16).contains($0)}.reduce(value){ v,bits in
            let levels=Double((1<<bits)-1)
            return (v*levels).rounded()/levels
        }
    }
    func recipe(_ rgb:[Double])->[Int] {rgb.map{Int((delivered($0)*1_000_000_000).rounded())}}
}

struct PatchPlan {
    var roles:[ChartPatchRole]
    var readingsSHA256:String?
    var chartSHA256:String?
    var manifestSHA256:String?
    var conditionSHA256:String?
    var condition:[String:String]?
    var precision=PatchPrecision()
    var files:[WorkFile]=[]
    var individualCutOf=1
    var refitFrom:[String:Int]?
    var fitCount:Int {roles.filter{$0 == .fit}.count}
    var holdoutCount:Int {roles.filter{$0 == .holdout}.count}
    var controlCount:Int {roles.filter{$0 == .control}.count}
    func includingAllForRevision()throws->PatchPlan {
        guard fitCount>0,!roles.contains(.diagnostic) else{throw WorkError("An all-row refit requires the original characterization chart.")}
        var result=self
        result.refitFrom=["fit":fitCount,"holdout":holdoutCount,"control":controlCount]
        result.roles=Array(repeating:.fit,count:roles.count)
        return result
    }

    static func resolve(readings:WorkTable,target:WorkTable,chartName:String,manifest:URL?) throws->PatchPlan {
        let match=ChartMatch.assess(readings,target)
        guard match.verified else{throw WorkError("Patch IDs, device recipes or locations differ from the chosen TI2.")}
        var plan=PatchPlan(roles:Array(repeating:.fit,count:readings.rows.count),readingsSHA256:readings.sourceDigest,chartSHA256:target.sourceDigest)
        guard let manifest else{return plan}
        guard let csv=try WorkTable.read(manifest).first,let col=csv.indices(["sample_id","role","chart"]),
              let tid=target.fields.firstIndex(of:"SAMPLE_ID") else {throw WorkError("The patch role manifest needs sample_id, role and chart.")}
        var byID=[String:ChartPatchRole]()
        plan.individualCutOf=Set(csv.rows.map{$0[col[2]]}).count
        for row in csv.rows where row[col[2]]==chartName {
            let id=row[col[0]]
            guard byID[id]==nil else{throw WorkError("Duplicate role for \(chartName) / \(id).")}
            byID[id]=try ChartPatchRole(manifestValue:row[col[1]])
        }
        guard Set(byID.keys)==Set(target.rows.map{$0[tid]}) else {throw WorkError("The patch role manifest does not cover every ID in \(chartName). Choose its matching manifest before fitting.")}
        plan.roles=try readings.rows.indices.map{i in
            guard let j=match.slots[i],let role=byID[target.rows[j][tid]] else{throw WorkError("Missing role in the selected TI2.")}
            return role
        }
        plan.manifestSHA256=csv.sourceDigest
        return plan
    }

    // Keep instrument headers, spectral precision, extra CGATS tables and calibration data verbatim.
    static func writeSubset(_ source:URL,rows:Set<Int>,to output:URL,devicePrecision:PatchPrecision?=nil)throws {
        guard !rows.isEmpty else{throw WorkError("The requested subset has no observations.")}
        let data=try Data(contentsOf:source)
        let encoding:String.Encoding=String(data:data,encoding:.utf8)==nil ? .isoLatin1:.utf8
        guard let text=String(data:data,encoding:encoding) else{throw WorkError("Unreadable TI3.")}
        var normalized=[Int:[(Int,String)]]()
        if let p=devicePrecision,let t=try WorkTable.read(data).first,let rgb=t.indices(rgbFields){
            for i in rows {
                let raw=t.rows[i]
                normalized[i]=try rgb.compactMap{ col in
                    guard let n=Double(raw[col]),n.isFinite else{throw WorkError("Invalid RGB recipe while preparing an average.")}
                    let value=p.delivered(n/100)*100
                    return abs(value-n)>0.00000001 ? (col,String(format:"%.10f",value)):nil
                }
            }
        }
        let tokens=try NSRegularExpression(pattern:"\"[^\"]*\"|[^\\s#]+")
        var active=false,finished=false,number=0,result=""
        text.enumerateSubstrings(in:text.startIndex..<text.endIndex,options:[.byLines,.substringNotRequired]){_,range,whole,_ in
            let line=text[range]
            let tag=line.split(whereSeparator:\.isWhitespace).first
            var copy=true,replacement:String?
            if !finished {
                if !active && tag=="NUMBER_OF_SETS"{replacement="NUMBER_OF_SETS \(rows.count)"}
                if active && tag=="END_DATA"{active=false;finished=true}
                else if active,let tag,!tag.hasPrefix("#"){
                    copy=rows.contains(number)
                    if let changes=normalized[number],!changes.isEmpty {
                        let original=String(line),updated=NSMutableString(string:original)
                        let spans=tokens.matches(in:original,range:NSRange(original.startIndex..<original.endIndex,in:original))
                        for (col,value) in changes.sorted(by:{$0.0>$1.0}) where col<spans.count{updated.replaceCharacters(in:spans[col].range,with:value)}
                        replacement=updated as String
                    }
                    number+=1
                }
                else if tag=="BEGIN_DATA"{active=true}
            }
            if copy{result += replacement.map{$0+text[range.upperBound..<whole.upperBound]} ?? String(text[whole])}
        }
        guard finished,rows.allSatisfy({(0..<number).contains($0)}),let resultData=result.data(using:encoding) else{throw WorkError("Could not preserve the selected TI3 rows.")}
        try resultData.write(to:output,options:.atomic)
    }
}

struct CandidateFitRecord:Codable {
    let source:UUID, actual:UUID
    let chartSHA256:String?, manifestSHA256:String?, conditionSHA256:String?
    let precision:PatchPrecision
    let fitCount:Int, holdoutCount:Int,controlCount:Int
    let chart:UUID?,manifest:UUID?
    var unaveraged:UUID?,fittedRecipes:Int?
    /// Nil for a revision built before the light and observer were recorded, which was D50 · 2°.
    var basis:ProfileBasis?
}

extension OpenWork {
    mutating func bindChartArtifacts(_ target:WorkFile)throws {
        let parent=try url(target).deletingLastPathComponent(),fm=FileManager.default
        let keys=["patch-roles.csv","preset.json","target-purpose.json","print-condition.json","SHA256SUMS","commands.json","calibration.cal"]
        let linked=Set(target.dependencies ?? [])
        if (record.requiredRoleTargets ?? []).contains(target.id) || record.files.contains(where:{linked.contains($0.id) && keys.prefix(3).contains($0.name)}){return}
        let stem=(target.name as NSString).deletingPathExtension
        var files=record.files.filter{linked.contains($0.id)}
        let list=parent.appendingPathComponent("SHA256SUMS")
        let declaresRoles=ProjectFolderExport.regularMember(list,in:parent) && ((try? String(contentsOf:list,encoding:.utf8).split(whereSeparator:\.isNewline).contains{$0.hasSuffix("  patch-roles.csv")}) ?? false)
        let marked=declaresRoles || keys.prefix(3).contains{fm.fileExists(atPath:parent.appendingPathComponent($0).path)}
        if !marked {
            // Old flat Library packages put each named occurrence in its own UUID directory.
            let filesFolder=parent.deletingLastPathComponent(),root=filesFolder.deletingLastPathComponent()
            guard filesFolder.lastPathComponent=="Files",parent.lastPathComponent==target.id.uuidString else{return}
            let relative=(target.path as NSString).deletingLastPathComponent
            let saved=record.files.filter{ f in
                (f.path as NSString).deletingLastPathComponent==relative &&
                urls[f.id]?.standardizedFileURL==Self.member(f,root).standardizedFileURL
            }
            let manifests=saved.filter{$0.name=="patch-roles.csv"},charts=saved.filter{$0.ext=="ti2"}
            let matching=manifests.filter{ f in
                guard let csv=try? WorkTable.read(try url(f)).first,let c=csv.fields.firstIndex(of:"chart") else{return false}
                return csv.rows.contains{$0[c]==stem}
            }
            let declared=matching.count>0 || charts.count==1 && (!manifests.isEmpty || saved.contains(where:{keys[1...2].contains($0.name)}))
            guard declared else{return}
            record.requiredRoleTargets=Array(Set((record.requiredRoleTargets ?? [])+[target.id]))
            guard matching.count==1,charts.filter({$0.name==target.name}).count==1 else{return}
            let names=keys.dropFirst()+[stem+".tif",stem+"_01.tif",stem+".tiff"]
            let companions=saved.filter{names.contains($0.name)}
            depend(target,on:files+matching+companions)
            return
        }
        for name in keys+[stem+".tif",stem+"_01.tif",stem+".tiff"] {
            let path=parent.appendingPathComponent(name)
            guard ProjectFolderExport.regularMember(path,in:parent) else{continue}
            let f=record.files.first{urls[$0.id]?.standardizedFileURL==path.standardizedFileURL} ?? add(path,path:parent.lastPathComponent+"/"+name)
            if !files.contains(where:{$0.id==f.id}){files.append(f)}
        }
        depend(target,on:files)
        record.requiredRoleTargets=Array(Set((record.requiredRoleTargets ?? [])+[target.id]))
    }

    func patchPlan(_ reading:WorkFile,table:WorkTable,target supplied:WorkFile?=nil)throws->PatchPlan {
        if let joined=try joinedCutPlan(reading,table:table){return joined}
        if let merge=record.roundMerges?[reading.id.uuidString] {
            guard merge.inputSHA256==table.sourceDigest,merge.baselineRows+merge.addedRows==table.rows.count else{throw WorkError("The merged fit input differs from its receipt.")}
            return PatchPlan(roles:Array(repeating:.fit,count:table.rows.count))
        }
        let assignment=record.targets[reading.id.uuidString]
        let target:WorkFile?
        if let supplied {target=record.files.first(where:{$0.id==supplied.id}) ?? supplied}
        else if let assignment,assignment != "none" {
            guard let assigned=record.files.first(where:{$0.id.uuidString==assignment}) else{throw WorkError("Missing assigned target \(assignment).")}
            target=assigned
        }else {
            let matches=record.files.filter{$0.ext=="ti2"}.compactMap{ f->WorkFile? in
                guard let c=try? WorkTable.read(try url(f),indexOnly:true).first,ChartMatch.assess(table,c).verified else{return nil};return f
            }
            if matches.count>1 {throw WorkError("Several TI2 charts match. Associate the readings with one chart before resolving the roles.")}
            target=matches.first
        }
        guard let target else {
            let deps=Set(reading.dependencies ?? []),parent=try url(reading).deletingLastPathComponent()
            let known=record.files.filter{$0.name=="patch-roles.csv"}.contains{deps.contains($0.id) || (try? url($0).deletingLastPathComponent())==parent}
            guard !known else{throw WorkError("Choose the TI2 that belongs to this patch role manifest.")}
            return PatchPlan(roles:Array(repeating:.fit,count:table.rows.count),readingsSHA256:table.sourceDigest)
        }
        guard let chart=try WorkTable.read(try url(target),indexOnly:true).first else{throw WorkError("Unreadable TI2.")}
        let folder=(target.path as NSString).deletingLastPathComponent
        let chartName=(target.name as NSString).deletingPathExtension
        let dependencies=Set(target.dependencies ?? [])
        let required=(record.requiredRoleTargets ?? []).contains(target.id)
        let linked=record.files.filter{dependencies.contains($0.id)}
        let parent=try url(target).deletingLastPathComponent()
        let siblings=required || linked.contains(where:{["patch-roles.csv","preset.json","target-purpose.json"].contains($0.name)}) ? linked:record.files.filter{f in
            (try? url(f).deletingLastPathComponent())==parent || !folder.isEmpty && (f.path as NSString).deletingLastPathComponent==folder
        }
        func artifact(_ name:String)throws->WorkFile? {
            let files=siblings.filter{$0.name==name}
            guard files.count<2 else{throw WorkError("Ambiguous \(name) for \(target.name).")}
            return files.first
        }
        let manifest=try artifact("patch-roles.csv"),preset=try artifact("preset.json"),purpose=try artifact("target-purpose.json")
        let known=required || preset != nil || purpose != nil
        guard manifest != nil || !known else {throw WorkError("The app target's patch-roles.csv is missing. Restore its original chart folder before building.")}
        var plan=try PatchPlan.resolve(readings:table,target:chart,chartName:chartName,manifest:try manifest.map(url))
        let condition=try artifact("print-condition.json")
        plan.files=[target,manifest,preset,purpose,condition].compactMap{$0}
        if let condition{
            plan.conditionSHA256=try Self.stream(url(condition)).digest
            plan.condition=try JSONDecoder().decode([String:String].self,from:Data(contentsOf:try url(condition)))
        }
        let input=try preset.map{try JSONDecoder().decode(TargetPreset.self,from:Data(contentsOf:try url($0)))}
        if let b=Int(input?.fields["bits"] ?? ""),(1...16).contains(b){plan.precision.requestedBits=b}
        let page=siblings.first{f in
            guard f.isPage else{return false}
            let stem=(f.name as NSString).deletingPathExtension
            return stem==chartName || stem.hasPrefix(chartName+"_") && Int(stem.dropFirst(chartName.count+1)) != nil
        }
        if let page,let src=CGImageSourceCreateWithURL(try url(page) as CFURL,nil),
           let props=CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [CFString:Any],let b=props[kCGImagePropertyDepth] as? Int,(1...16).contains(b) {
            let dithered=b==8 && input?.menus["dither"]==1 && input?.menus["format"]==1
            plan.precision.dithered=dithered ? true:nil
            plan.precision.rasterBits=dithered ? 16:b
            plan.files.append(page)
        }
        if let checksum=try artifact("SHA256SUMS"){
            let expected=try String(contentsOf:url(checksum),encoding:.utf8).split(whereSeparator:\.isNewline)
            for f in plan.files {
                let row=expected.first{line in line.count>66 && String(line.dropFirst(66))==f.name}
                guard let row,String(row.prefix(64)) == (try Self.stream(url(f)).digest) else{throw WorkError("Target checksum mismatch for "+f.name+". Restore the original chart files.")}
            }
            plan.files.append(checksum)
        }
        return plan
    }

    mutating func inheritFit(for profile:WorkFile,from package:OpenWork)throws {
        guard let original=package.record.files.first(where:{$0.id==profile.id}) else{return}
        if let digest=original.digest,try Self.stream(url(profile)).digest != digest {throw WorkError("The revision differs from its retained fit record.")}
        let selected=package.selection([original.id],includeComparison:false)
        var joined=record.joinedCuts ?? [:];joined.merge(selected.record.joinedCuts ?? [:]){old,_ in old};record.joinedCuts=joined
        for file in selected.record.files where record.files.allSatisfy({$0.id != file.id}) {
            record.files.append(file);urls[file.id]=try selected.url(file)
        }
        if let i=record.files.firstIndex(where:{$0.id==profile.id}){record.files[i].dependencies=original.dependencies}
        var jobs=record.printJobs ?? [];for j in selected.record.printJobs ?? [] where !jobs.contains(where:{$0.id==j.id}){jobs.append(j)}
        record.printJobs=jobs
        var attempts=record.acquisitionAttempts ?? [];for a in selected.record.acquisitionAttempts ?? [] where !attempts.contains(where:{$0.id==a.id}){attempts.append(a)}
        record.acquisitionAttempts=attempts
        record.buildInputs.merge(selected.record.buildInputs){old,_ in old}
        if let merges=selected.record.roundMerges {
            var current=record.roundMerges ?? [:];current.merge(merges){old,_ in old};record.roundMerges=current
        }
        var fits=record.candidateFits ?? [:];fits.merge(selected.record.candidateFits ?? [:]){old,_ in old};record.candidateFits=fits
        if let bases=selected.record.profileBases {
            record.profileBases=(record.profileBases ?? [:]).merging(bases){old,_ in old}
        }
        record.targets.merge(selected.record.targets){old,_ in old}
        var origins=record.evidenceOrigins ?? [:];origins.merge(selected.record.evidenceOrigins ?? [:]){old,_ in old};record.evidenceOrigins=origins
        record.requiredRoleTargets=Array(Set((record.requiredRoleTargets ?? [])+(selected.record.requiredRoleTargets ?? [])))
    }
}
