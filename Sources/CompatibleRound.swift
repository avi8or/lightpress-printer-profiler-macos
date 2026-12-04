import AppKit

struct RoundMergeReceipt:Codable {
    let inputSHA256:String,baselineSHA256:String,roundSHA256:String,profileSHA256:String
    let baselineRows:Int,addedRows:Int,controlErrors:[Double],condition:String,mode:String,decision:String
    let rowSources:[String]
    var recordedConditions:[String]?
    var printJobs:[UUID]?
    var baselinePrecision:PatchPrecision?,addedPrecision:PatchPrecision?,roundRoles:[ChartPatchRole]?
}

struct CompatibleRound {
    let base:WorkTable,round:WorkTable,plan:PatchPlan,fitRows:[Int],controls:[Double]
    /// Mean signed L*, a*, b* difference of the shared controls from their earlier readings: a one-sided value
    /// is the print or the instrument drifting, where scatter around zero is noise.
    let shift:[Double]
    let baselinePrecision:PatchPrecision

    static func checkConditions(_ records:[[String:String]])throws {
        for (key,name) in PrintJobSnapshot.fields+[("inkSet","Ink set"),("printerCalibration","Calibration")] {
            let identified=Set(records.compactMap{$0[key]}.filter{PrintJobSnapshot.known($0)}.map{$0.trimmingCharacters(in:.whitespacesAndNewlines)})
            if identified.count>1 {throw WorkError("The recorded \(name.lowercased()) differs between these print conditions.")}
        }
    }

    init(base:WorkTable,round:WorkTable,plan:PatchPlan,baselinePrecision:PatchPrecision)throws {
        // The merged fit is written under the baseline's header, so a stand-in's mark on either round would not survive the merge.
        guard !base.simulated,!round.simulated else{throw WorkError(SimulatedInstrument.refusal)}
        guard base.sourceDigest != round.sourceDigest,base.kind=="CTI3",round.kind=="CTI3",
              base.metadata["DEVICE_CLASS"]=="OUTPUT",round.metadata["DEVICE_CLASS"]=="OUTPUT",
              Set(base.fields)==Set(round.fields),Set(base.fields).count==base.fields.count,
              base.fields.contains("SAMPLE_ID"),plan.roles.count==round.rows.count,
              let first=ColumnMap.standard(base),first.device.count==3,let next=ColumnMap.standard(round),next.device.count==3
        else{throw WorkError("Choose a different RGB characterization round with matching measured and spectral columns.")}
        let keys=["COLOR_REP","SPECTRAL_BANDS","SPECTRAL_START_NM","SPECTRAL_END_NM","SPECTRAL_NORM","NORMALIZED_TO_Y_100","INSTRUMENT_TYPE_SPECTRAL","DEVCALSTD","ILLUMINANT","OBSERVER"]
        guard keys.allSatisfy({base.metadata[$0]==round.metadata[$0]}) else{throw WorkError("The spectral sampling or colorimetric interpretation differs between rounds.")}
        let a=try first.samples(base),b=try next.samples(round)
        let byRecipe=Dictionary(grouping:a,by:{baselinePrecision.recipe($0.rgb)})
        let rows=plan.roles.indices.filter{plan.roles[$0] == .fit}
        guard !rows.isEmpty else{throw WorkError("This chart has no local characterization patches. Generate and measure a local characterization chart before merging.")}
        let controlRows=plan.roles.indices.filter{plan.roles[$0] == .control}
        var shifts=[[Double]]()
        let differences=controlRows.compactMap{index->Double? in
            guard let earlier=byRecipe[plan.precision.recipe(b[index].rgb)] else{return nil}
            let now=b[index].lab,n=Double(earlier.count)
            shifts.append([now.l-earlier.map(\.lab.l).reduce(0,+)/n,now.a-earlier.map(\.lab.a).reduce(0,+)/n,now.b-earlier.map(\.lab.b).reduce(0,+)/n])
            return earlier.map{workDE00($0.lab,now)}.max()
        }
        guard !differences.isEmpty else{throw WorkError("No designated control repeats a recipe from the original fit. Include shared print controls before merging these rounds.")}
        guard rows.contains(where:{i in !(byRecipe[plan.precision.recipe(b[i].rgb)] ?? []).contains(where:{$0.lab==b[i].lab})}) else{
            throw WorkError("These characterization observations already occur in the fit input.")
        }
        self.base=base;self.round=round;self.plan=plan;self.fitRows=rows;self.controls=differences;self.baselinePrecision=baselinePrecision
        shift=(0..<3).map{axis in shifts.map{$0[axis]}.reduce(0,+)/Double(shifts.count)}
    }

    private static func quoted(_ value:String)->String {
        guard value.isEmpty || value.contains(where:{$0.isWhitespace || $0=="#" || $0=="\""}) else{return value}
        return "\""+value.replacingOccurrences(of:"\"",with:"\\\"")+"\""
    }

    func write(baseURL:URL,roundURL:URL,directory:URL,profileSHA:String,condition:String,mode:String,decision:String,conditionHashes:[String]=[],jobs:[UUID]=[])throws->(URL,URL,RoundMergeReceipt) {
        guard !decision.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,!condition.isEmpty,
              ChartAcquisition.modes.contains(where:{$0.0==mode}) else{throw WorkError("Record the print condition, acquisition mode and control review.")}
        for t in [base,round] {
            if let actual=ChartAcquisition.declaredMode(t),actual != mode {throw WorkError("The recorded measurement modes differ.")}
        }
        let fm=FileManager.default
        let baseTables=try WorkTable.read(baseURL),roundTables=try WorkTable.read(roundURL)
        guard baseTables.first?.sourceDigest==base.sourceDigest,roundTables.first?.sourceDigest==round.sourceDigest,
              baseTables.count==roundTables.count,
              zip(baseTables.dropFirst(),roundTables.dropFirst()).allSatisfy({left,right in
                  left.kind==right.kind && left.fields==right.fields && left.rows==right.rows &&
                  left.metadata.filter{$0.key != "CREATED"}==right.metadata.filter{$0.key != "CREATED"}
              }) else{throw WorkError("The input bytes or accompanying calibration tables differ.")}
        try fm.createDirectory(at:directory,withIntermediateDirectories:false)
        do {
            let original=try Data(contentsOf:baseURL),encoding:String.Encoding=String(data:original,encoding:.utf8)==nil ? .isoLatin1:.utf8
            guard let source=String(data:original,encoding:encoding) else{throw WorkError("Unreadable fit input.")}
            var lines=source.components(separatedBy:.newlines)
            guard let start=lines.firstIndex(where:{$0.trimmingCharacters(in:.whitespaces)=="BEGIN_DATA"}),
                  let end=lines[(start+1)...].firstIndex(where:{$0.trimmingCharacters(in:.whitespaces)=="END_DATA"}),
                  let size=lines[..<start].lastIndex(where:{$0.split(whereSeparator:\.isWhitespace).first=="NUMBER_OF_SETS"})
            else{throw WorkError("The original TI3 data section is incomplete.")}
            let total=base.rows.count+fitRows.count
            lines[size]="NUMBER_OF_SETS \(total)"
            let permutation=base.fields.map{round.fields.firstIndex(of:$0)!}
            let rows=base.rows+fitRows.map{i in permutation.map{round.rows[i][$0]}}
            let id=base.fields.firstIndex(of:"SAMPLE_ID")!,location=base.fields.firstIndex(of:"SAMPLE_LOC")
            let device=base.indices(rgbFields)!
            var sourceIDs=[String]()
            let merged=try rows.enumerated().map{i,original->String in
                var row=original
                let prefix=i<base.rows.count ? "A":"B"
                sourceIDs.append(prefix+"/"+row[id]);row[id]=String(i+1)
                if let location {row[location]=prefix+"-"+row[location]}
                let precision=i<base.rows.count ? baselinePrecision:plan.precision
                for column in device {
                    guard let nominal=Double(row[column]) else{throw WorkError("Missing device value in a fit contributor.")}
                    let delivered=precision.delivered(nominal/100)*100
                    if abs(delivered-nominal)>0.000000001{row[column]=String(format:"%.10f",delivered)}
                }
                return row.map(Self.quoted).joined(separator:" ")
            }
            lines.replaceSubrange((start+1)..<end,with:merged)
            let fit=directory.appendingPathComponent("refined-fit.ti3"),log=directory.appendingPathComponent("merge.json")
            try lines.joined(separator:"\n").write(to:fit,atomically:true,encoding:encoding)
            guard let check=try WorkTable.read(fit).first,check.rows.count==total,let hash=check.sourceDigest else{throw WorkError("The derived TI3 did not verify.")}
            var receipt=RoundMergeReceipt(inputSHA256:hash,baselineSHA256:base.sourceDigest!,roundSHA256:round.sourceDigest!,profileSHA256:profileSHA,
                baselineRows:base.rows.count,addedRows:fitRows.count,controlErrors:controls,condition:condition,mode:mode,decision:decision,rowSources:sourceIDs,recordedConditions:conditionHashes,printJobs:jobs)
            receipt.baselinePrecision=baselinePrecision;receipt.addedPrecision=plan.precision;receipt.roundRoles=plan.roles
            let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
            try encoder.encode(receipt).write(to:log,options:.withoutOverwriting)
            return (fit,log,receipt)
        }catch{try? fm.removeItem(at:directory);throw error}
    }
}

/// A measured round checked against the revision it would be merged into, before anything is written.
struct RoundReview {
    let round:CompatibleRound,fit:WorkFile,raw:WorkFile,plan:PatchPlan,baselineSHA256:String
    /// The mode each round's record says it was measured in, nil where nothing records one. Two known modes agree.
    let baselineMode:String?,roundMode:String?
    let jobs:[PrintJobSnapshot],conditionHashes:[String]
    /// How far the revision is from the round's new patches now: its median ΔE00 over them.
    let newError:Double
    /// The mode the merge records: the rounds' own when both say, else the person's answer, and only while it
    /// matches the one that is recorded. Nil means nothing can be merged yet.
    func mode(stated:String?)->String? {
        switch (baselineMode,roundMode) {
        case let (a?,b?):return a==b ? a:nil
        case (let known?,nil),(nil,let known?):return stated==known ? known:nil
        case (nil,nil):return stated
        }
    }
}

extension WorkInspector {
    /// Checks a project's measured round against a built revision. Both files are already in the record.
    func reviewRound(baseline:WorkFile,raw:WorkFile,target:WorkFile)throws->RoundReview {
        guard let fit=file(work.record.buildInputs[baseline.id.uuidString]),let original=try tableList(fit).first else{throw WorkError("Choose a built revision with its retained fit input.")}
        guard let chart=try WorkTable.read(work.url(target),indexOnly:true).first,let table=try tableList(raw).first,table.rows.count==chart.rows.count else{throw WorkError("The chart is not fully measured yet.")}
        try work.record.requireCompletedScan(raw,sha256:table.sourceDigest)
        try ProjectChart.check(table,against:chart)
        work.record.targets[raw.id.uuidString]=target.id.uuidString
        try collectChartArtifacts(for:raw,table:table)
        let plan=try work.patchPlan(raw,table:table,target:target)
        let prior=work.record.candidateFits?[baseline.id.uuidString]
        let round=try CompatibleRound(base:original,round:table,plan:plan,baselinePrecision:prior?.precision ?? PatchPrecision())
        let baselineHash=try OpenWork.stream(work.url(baseline)).digest
        if let f=plan.files.first(where:{$0.name=="target-purpose.json"}),
           let purpose=try? JSONDecoder().decode(SupplementalTarget.self,from:Data(contentsOf:work.url(f))),
           let parent=purpose.profileSHA256,parent != baselineHash {throw WorkError("The chart was designed for another revision.")}
        let record=work.record
        let scans=[file(prior?.source).flatMap(record.acquisition(for:)),record.acquisition(for:raw,sha256:table.sourceDigest)]
        let baselineMode=record.measurementMode(of:file(prior?.source) ?? fit,table:original),roundMode=scans[1]?.mode ?? record.measurementMode(of:raw,table:table)
        let jobs=scans.compactMap{scan in record.printJobs?.first(where:{$0.id==scan?.printJobID})}
        if let a=baselineMode,let b=roundMode,a != b {throw WorkError("These rounds used different measurement modes.")}
        var origins=jobs.map(\.condition)
        if let fields=plan.condition{origins.append(fields)}
        if let source=file(prior?.source),let t=try tableList(source).first,
           let fields=try work.patchPlan(source,table:t,target:file(prior?.chart)).condition{origins.append(fields)}
        try CompatibleRound.checkConditions(origins)
        guard let map=ColumnMap.standard(table) else{throw WorkError("Unreadable measured round.")}
        let measured=try work.measured(raw,table:table,index:0,mapping:map,for:baseline)
        let errors=try ProfileCheck(profile(baseline),table:measured.table,mapping:measured.mapping,precision:plan.precision,basis:measured.basis).rows.filter{plan.roles[$0.index] == .fit}.map(\.error).sorted()
        return RoundReview(round:round,fit:fit,raw:raw,plan:plan,baselineSHA256:baselineHash,baselineMode:baselineMode,roundMode:roundMode,jobs:jobs,
            conditionHashes:[prior?.conditionSHA256,plan.conditionSHA256].compactMap{$0},newError:(errors[(errors.count-1)/2]+errors[errors.count/2])/2)
    }
    /// Writes the merged fit input beside its receipt and opens the build for it.
    func mergeRound(_ review:RoundReview,baseline:WorkFile,mode:String,decision:String)throws {
        guard review.mode(stated:mode)==mode else{throw WorkError("Rounds measured in different modes are not merged.")}
        // The print jobs are the condition record when the project has them; the receipt says so when it does not.
        let condition=review.jobs.isEmpty ? "Print jobs not recorded":review.jobs.map(\.name).joined(separator:" / ")
        let (url,log,receipt)=try review.round.write(baseURL:work.url(review.fit),roundURL:work.url(review.raw),
            directory:scratch.appendingPathComponent(UUID().uuidString),profileSHA:review.baselineSHA256,condition:condition,
            mode:mode,decision:decision,conditionHashes:review.conditionHashes,jobs:review.jobs.map(\.id))
        let derived=include(url),document=include(log)
        work.depend(derived,on:[review.fit,review.raw,baseline,document]+review.plan.files)
        if work.record.roundMerges==nil {work.record.roundMerges=[:]}
        work.record.roundMerges?[derived.id.uuidString]=receipt
        if let t=try tableList(derived).first {buildDialog(derived,t)}
    }
}


struct RoundFitInput {
    let table:WorkTable,roles:[ChartPatchRole],precision:PatchPrecision
}

extension OpenWork {
    /// Follow only the merge's pinned inputs. The source TI3 may include controls that never entered a fit.
    func mergedFitInputs(_ source:WorkFile)throws->[RoundFitInput] {
        var inputs=[RoundFitInput](),visited=Set<UUID>()
        let index=Dictionary(uniqueKeysWithValues:record.files.map{($0.id,$0)})
        func read(_ f:WorkFile)throws->WorkTable{
            guard let table=try WorkTable.read(url(f)).first,table.kind=="CTI3" else{throw WorkError("Unreadable refinement contributor "+f.path)}
            guard f.digest==nil || f.digest==table.sourceDigest else{throw WorkError("A recorded refinement contributor changed: "+f.path)}
            return table
        }
        func collect(_ file:WorkFile)throws {
            guard let merge=record.roundMerges?[file.id.uuidString],visited.insert(file.id).inserted else{return}
            let deps=(file.dependencies ?? []).compactMap{index[$0]}
            func member(_ digest:String,matching matches:(WorkFile)->Bool)throws->WorkFile {
                for f in deps where matches(f) {
                    if try (f.digest ?? OpenWork.stream(url(f)).digest)==digest{return f}
                }
                throw WorkError("The refinement is missing a retained contributor with SHA-256 "+String(digest.prefix(12))+".")
            }
            let baseline=try member(merge.baselineSHA256){$0.ext=="ti3"},added=try member(merge.roundSHA256){$0.ext=="ti3"}
            let profile=try member(merge.profileSHA256){$0.isProfile},parent=record.candidateFits?[profile.id.uuidString]
            let base=try read(baseline),round=try read(added)
            guard base.sourceDigest==merge.baselineSHA256,round.sourceDigest==merge.roundSHA256,base.rows.count==merge.baselineRows else{throw WorkError("The refinement's original measurements changed.")}
            let basePrecision=merge.baselinePrecision ?? parent?.precision ?? PatchPrecision()
            inputs.append(RoundFitInput(table:base,roles:Array(repeating:.fit,count:base.rows.count),precision:basePrecision))
            if let unaveraged=parent?.unaveraged.flatMap({index[$0]}){
                let table=try read(unaveraged)
                inputs.append(RoundFitInput(table:table,roles:Array(repeating:.fit,count:table.rows.count),precision:basePrecision))
            }
            if let parentSource=parent.flatMap({index[$0.source]}) {
                if let chart=parent?.chart.flatMap({index[$0]}),parentSource.id != baseline.id {
                    let table=try read(parentSource),plan=try patchPlan(parentSource,table:table,target:chart)
                    inputs.append(RoundFitInput(table:table,roles:plan.roles,precision:plan.precision))
                }
                try collect(parentSource)
            }
            try collect(baseline)
            var roles:[ChartPatchRole],precision:PatchPrecision
            if let known=merge.roundRoles,let actual=merge.addedPrecision {roles=known;precision=actual}
            else {
                // Older merge receipts identify each admitted observation by its original SAMPLE_ID.
                guard let id=round.fields.firstIndex(of:"SAMPLE_ID") else{throw WorkError("The earlier refinement has no sample identifiers.")}
                let ids=merge.rowSources.dropFirst(merge.baselineRows).map{String($0.dropFirst(2))}
                let accepted=Set(ids),plan=try patchPlan(added,table:round)
                roles=zip(round.rows,plan.roles).map{row,role in accepted.contains(row[id]) ? .fit:(role == .fit ? .diagnostic:role)}
                precision=plan.precision
            }
            guard roles.count==round.rows.count,roles.filter({$0 == .fit}).count==merge.addedRows else{throw WorkError("The refinement row roles differ from its saved fit membership.")}
            inputs.append(RoundFitInput(table:round,roles:roles,precision:precision))
        }
        try collect(index[source.id] ?? source)
        return inputs
    }
}
