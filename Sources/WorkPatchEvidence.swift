import Foundation

enum PatchPopulation:String,Codable,CaseIterable {
    case fit="Build fit"
    case holdout="Same-sheet holdout · unseen recipe"
    case familiarHoldout="Same-sheet holdout · fitted recipe"
    case control="Printed control"
    case fresh="Independent check · unseen recipe"
    case familiar="Independent check · fitted recipe"
    case withinRun="Other impression · same run"
    case reread="Same-spot reread"
    case diagnostic="Diagnostic probe"
    case unknown="Relationship unknown"
    case unknownFit="Separate print · fit ancestry unknown"
    case mismatch="Different print condition"
    /// What results show. The raw values stay as stored keys in SavedCheck.populations; the holdout names say only
    /// what the app records, that the patch was printed with the characterization chart, since a cut can split a sheet.
    var label:String {
        switch self {
        case .holdout:return "Characterization-chart holdout · unseen recipe"
        case .familiarHoldout:return "Characterization-chart holdout · fitted recipe"
        default:return rawValue
        }
    }
    var isFreshCheck:Bool {self == .fresh || self == .familiar}
    var isIndependentLocalEvidence:Bool {isFreshCheck || self == .diagnostic}
}

struct PatchOrigin:Codable {
    enum Kind:String,Codable,CaseIterable {
        case unknown="Source not recorded", separate="Separate print run · same condition", sameRun="Other impression on the same run", reread="Rereading the same printed spots", mismatch="Different print condition"
    }
    let kind:Kind
    let reference:String
    var verifiedAcquisition:Bool?
}

struct PatchGroupStats:Codable {
    let population:PatchPopulation,count:Int
    let median:Double,percentile95:Double,maximum:Double,worstRow:Int
    var maxControlVariation:Double?
    var fittedRecipes:Int?,unseenRecipes:Int?,sourceCounts:[String:Int]?
}

struct PatchEvidence {
    let populations:[PatchPopulation]
    let precision:PatchPrecision
    let recipeSeen:[Bool?], physicalSources:[String]
    var independentControls=Set<Int>()
    var controlVariation:[Int:Double]=[:]
    let origin:PatchOrigin?
    var relationship:String {
        let groups=Set(populations)
        return groups.count==1 ? (groups.first?.label ?? "Relationship unknown"):"Mixed evidence"
    }
    func stats(_ check:ProfileCheck)->[PatchGroupStats] {
        let groups=Dictionary(grouping:check.rows){populations[$0.index]}
        return PatchPopulation.allCases.compactMap{ key in
            guard key != .mismatch,let rows=groups[key],let worst=rows.first else{return nil}
            let errors=Array(rows.reversed()).map(\.error)
            let sources=Dictionary(grouping:rows){physicalSources[$0.index]}.mapValues(\.count)
            return PatchGroupStats(population:key,count:rows.count,median:(errors[(errors.count-1)/2]+errors[errors.count/2])/2,percentile95:errors[Int(ceil(0.95*Double(rows.count)))-1],maximum:worst.error,worstRow:worst.index,maxControlVariation:rows.compactMap{controlVariation[$0.index]}.max(),fittedRecipes:rows.filter{recipeSeen[$0.index]==true}.count,unseenRecipes:rows.filter{recipeSeen[$0.index]==false}.count,sourceCounts:sources)
        }
    }
    private struct Observation:Hashable {
        let device:[Int],lab:[Double]
        init(_ sample:(rgb:[Double],lab:Lab),precision:PatchPrecision) {
            device=precision.recipe(sample.rgb)
            lab=[sample.lab.l,sample.lab.a,sample.lab.b].map{($0*1_000_000).rounded()}
        }
    }
    static func classify(table:WorkTable,mapping:ColumnMap,plan:PatchPlan,fit:WorkTable?,fitPlan:PatchPlan?,raw:WorkTable?,rawPlan:PatchPlan?,origin:PatchOrigin?,entireFit:Bool,contributors:WorkTable?=nil,roundInputs:[RoundFitInput]=[])throws->PatchEvidence {
        let observations=try mapping.samples(table)
        let fitSamples=try fit.flatMap{ t in try ColumnMap.standard(t)?.samples(t) } ?? []
        let fitPrecision=fitPlan?.precision ?? PatchPrecision()
        let contributorSamples=try contributors.flatMap{t in try ColumnMap.standard(t)?.samples(t)} ?? []
        let allFitted=fitSamples+contributorSamples
        var fitted=Set(allFitted.map{Observation($0,precision:fitPrecision)})
        let nominal=PatchPrecision()
        var nominalFit=Set(allFitted.map{Observation($0,precision:nominal)})
        let rawSamples=try raw.flatMap{t in try ColumnMap.standard(t)?.samples(t)} ?? []
        var oldRoles=[Observation:Set<ChartPatchRole>](),nominalRoles=[Observation:Set<ChartPatchRole>]()
        if let rawPlan,rawPlan.roles.count==rawSamples.count{
            for (s,r) in zip(rawSamples,rawPlan.roles) {
                oldRoles[Observation(s,precision:rawPlan.precision),default:[]].insert(r)
                nominalRoles[Observation(s,precision:nominal),default:[]].insert(r)
            }
        }
        var priorByRecipe=Dictionary(grouping:contributorSamples.isEmpty ? fitSamples:contributorSamples,by:{fitPrecision.recipe($0.rgb)}).mapValues{$0.map(\.lab)}
        var precisions=[fitPrecision]
        if let rawPlan,!precisions.contains(rawPlan.precision){precisions.append(rawPlan.precision)}
        for input in roundInputs {
            guard let map=ColumnMap.standard(input.table),input.roles.count==input.table.rows.count else{throw WorkError("Invalid recorded refinement contributors.")}
            if !precisions.contains(input.precision){precisions.append(input.precision)}
            for (sample,role) in zip(try map.samples(input.table),input.roles) {
                let observation=Observation(sample,precision:input.precision),original=Observation(sample,precision:nominal)
                oldRoles[observation,default:[]].insert(role);nominalRoles[original,default:[]].insert(role)
                if role == .fit {
                    fitted.insert(observation);nominalFit.insert(original)
                    priorByRecipe[observation.device,default:[]].append(sample.lab)
                }
            }
        }
        let seen=Set(fitted.map(\.device)),historical=precisions.filter{$0 != nominal}
        let knownOrigin=origin?.kind ?? .unknown
        let originalSource=raw?.sourceDigest != nil && raw?.sourceDigest==table.sourceDigest
        var groups=[PatchPopulation](),knownRecipes=[Bool?](),sources=[String](),freshControls=Set<Int>()
        for (i,s) in observations.enumerated() {
            let obs=Observation(s,precision:plan.precision)
            let original=Observation(s,precision:nominal)
            let alternatives=plan.precision==nominal ? historical.map{Observation(s,precision:$0)}:[]
            let familiar=seen.contains(obs.device) || alternatives.contains{seen.contains($0.device)}
            var priorRoles=(oldRoles[obs] ?? []).union(nominalRoles[original] ?? [])
            for alternate in alternatives{priorRoles.formUnion(oldRoles[alternate] ?? [])}
            let rawRole=priorRoles.count==1 ? priorRoles.first:nil
            let role=plan.roles[i]
            let population:PatchPopulation
            let verifiedControl=origin?.verifiedAcquisition==true && knownOrigin == .separate && role == .control && !entireFit && !originalSource
            if entireFit {population = .fit}
            else if knownOrigin == .mismatch {population = .mismatch}
            else if verifiedControl{population = .control}
            else if fitted.contains(obs) || nominalFit.contains(original) || alternatives.contains(where:fitted.contains){population = .fit}
            else if knownOrigin == .reread{population = .reread}
            else if (originalSource || rawRole != nil) && (rawRole == .holdout || originalSource && role == .holdout){
                population=familiar ? .familiarHoldout:.holdout
            }else if (originalSource || rawRole != nil) && (rawRole == .control || originalSource && role == .control){population = .control}
            else if !priorRoles.isEmpty{population = .unknown}
            else if knownOrigin == .separate || knownOrigin == .sameRun{
                switch role {
                case .control:population = .control
                case .diagnostic:population = knownOrigin == .sameRun ? .withinRun:(fitSamples.isEmpty ? .unknownFit:.diagnostic)
                default:
                    if knownOrigin == .sameRun {population = .withinRun}
                    else if fitSamples.isEmpty {population = .unknownFit}
                    else {population=familiar ? .familiar:.fresh}
                }
            }else{population = .unknown}
            groups.append(population)
            knownRecipes.append(fitSamples.isEmpty ? nil:familiar)
            let newControl=population == .control && knownOrigin == .separate && !fitSamples.isEmpty && (verifiedControl || !originalSource && priorRoles.isEmpty)
            if newControl{freshControls.insert(i);sources.append(knownOrigin.rawValue)}
            else if population == .fit {sources.append(!entireFit && origin?.verifiedAcquisition==true ? knownOrigin.rawValue+" · matches training values":"Fitted observation")}
            else if originalSource || rawRole != nil {sources.append("Original characterization sheet")}
            else{sources.append(knownOrigin.rawValue)}
        }
        var result=PatchEvidence(populations:groups,precision:plan.precision,recipeSeen:knownRecipes,physicalSources:sources,independentControls:freshControls,origin:origin)
        // A control is compared with other printed impressions at its delivered device recipe.
        let incoming=Dictionary(grouping:observations.indices,by:{plan.precision.recipe(observations[$0].rgb)})
        for i in groups.indices where groups[i] == .control {
            let s=observations[i],key=plan.precision.recipe(s.rgb)
            let current=(incoming[key] ?? []).filter{$0 != i}.map{observations[$0].lab}
            let prior=priorByRecipe[key] ?? []
            result.controlVariation[i]=(current+prior).map{workDE00(s.lab,$0)}.max()
        }
        return result
    }
}

extension OpenWork {
    func patchEvidence(profile:WorkFile,icc:WorkICC,evidence:WorkFile,table:WorkTable,index:Int,mapping:ColumnMap,savedOrigin:PatchOrigin?=nil)throws->PatchEvidence {
        // The evidence is read from the file as recorded; readings with spectra are computed under the profile's basis where they are compared.
        if !CandidateBuild.spectral(table) {try table.require(basis(of:profile))}
        func file(_ id:UUID?)->WorkFile? {record.files.first{$0.id==id}}
        let receipt=record.candidateFits?[profile.id.uuidString]
        let fitted=file(receipt?.actual ?? record.buildInputs[profile.id.uuidString])
        let rawFile=file(receipt?.source)
        let fit:WorkTable?
        if let fitted {fit=try WorkTable.read(try url(fitted)).first}
        else if let bytes=icc.training {fit=try? WorkTable.read(bytes).first}
        else{fit=nil}
        let raw:WorkTable?
        if let rawFile {raw=rawFile.id==fitted?.id ? fit:try WorkTable.read(try url(rawFile)).first}
        else{raw=nil}
        let plain=PatchPlan(roles:Array(repeating:.fit,count:table.rows.count))
        let plan:PatchPlan
        if index==0,table.kind=="CTI3",mapping.device.count==3,ColumnMap.standard(table)==mapping{
            if fitted?.id==evidence.id {var result=plain;result.precision=receipt?.precision ?? PatchPrecision();plan=result}
            else{plan=try patchPlan(evidence,table:table)}
        }else{plan=plain}
        var fitPlan=PatchPlan(roles:Array(repeating:.fit,count:fit?.rows.count ?? 0))
        fitPlan.precision=receipt?.precision ?? PatchPrecision()
        let rawPlan:PatchPlan?
        let joined=rawFile.flatMap{record.joinedCuts?[$0.id.uuidString]}
        if let rawFile,let raw,receipt?.chart != nil || joined != nil{rawPlan=try patchPlan(rawFile,table:raw,target:file(receipt?.chart))}
        else{rawPlan=nil}
        var origin=savedOrigin ?? record.evidenceOrigins?[profile.id.uuidString+"/"+evidence.id.uuidString+"/\(index)"]
        // What the operator recorded in Identify stands unless the recorded jobs or modes contradict it.
        let declared=[PatchOrigin.Kind.reread,.mismatch,.sameRun].contains(origin?.kind)
        let trainingAttempt=(rawFile ?? fitted).flatMap{record.acquisition(for:$0)},checkAttempt=record.acquisition(for:evidence,sha256:table.sourceDigest)
        let baselineJob=trainingAttempt.flatMap{a in record.printJobs?.first{$0.id==a.printJobID}}
        let observedJob=checkAttempt.flatMap{a in record.printJobs?.first{$0.id==a.printJobID}}
        let baselineMode=record.measurementMode(of:rawFile ?? fitted,table:raw ?? fit)
        let observedMode=checkAttempt?.mode ?? ChartAcquisition.declaredMode(table)
        if let a=baselineMode,let b=observedMode,a != b {
            origin=PatchOrigin(kind:.mismatch,reference:"Measurement conditions \(a) and \(b) differ.")
        }else if let joined,let observedJob,let a=joined.physicalConditionID,let b=observedJob.conditionID{
            let memberJobs=joined.members.compactMap{m in record.printJobs?.first{$0.id==m.printJobID}}
            if a != b || memberJobs.contains(where:{PrintJobSnapshot.conflict($0.condition,observedJob.condition)}){origin=PatchOrigin(kind:.mismatch,reference:"The joined target and check were printed under different conditions.")}
            else if !declared,!joined.members.contains(where:{$0.printJobID==observedJob.id}),baselineMode==observedMode{origin=PatchOrigin(kind:.separate,reference:"Joined characterization and "+observedJob.name)}
            else if joined.members.contains(where:{$0.printJobID==observedJob.id}){origin=PatchOrigin(kind:.reread,reference:"The same printed cut and "+observedJob.name)}
        }else if let a=baselineJob,let b=observedJob {
            let different=PrintJobSnapshot.conflict(a.condition,b.condition)
            if different{origin=PatchOrigin(kind:.mismatch,reference:a.name+" / "+b.name)}
            else if a.id==b.id,raw?.sourceDigest != table.sourceDigest {
                origin=PatchOrigin(kind:.reread,reference:b.name+" · same printed chart")
            }else if a.id != b.id,let ac=a.conditionID,ac==b.conditionID,baselineMode != nil,baselineMode==observedMode,!declared {
                origin=PatchOrigin(kind:.separate,reference:a.name+" / "+b.name,verifiedAcquisition:true)
            }
        }else if let ac=rawPlan?.condition,let bc=plan.condition,PrintJobSnapshot.conflict(ac,bc){
            origin=PatchOrigin(kind:.mismatch,reference:"The saved chart conditions differ.")
        }
        let same=index==0 && (fitted?.id==evidence.id || (origin?.verifiedAcquisition != true && fit?.sourceDigest != nil && fit?.sourceDigest==table.sourceDigest))
        let contributors=try file(receipt?.unaveraged).flatMap{try WorkTable.read(try url($0)).first}
        let roundInputs=try rawFile.map(mergedFitInputs) ?? []
        return try PatchEvidence.classify(table:table,mapping:mapping,plan:plan,fit:fit,fitPlan:fitPlan,raw:index==0 ? raw:nil,rawPlan:index==0 ? rawPlan:nil,origin:origin,entireFit:same,contributors:contributors,roundInputs:roundInputs)
    }
}
