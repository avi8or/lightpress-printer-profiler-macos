import Foundation

/// Exercises the same fit partition, file hashes and evidence classifier used by both build entry points.
func verifyPatchHandling(at folder:URL)throws {
    let root=folder.appendingPathComponent("Patch handling "+UUID().uuidString)
    let fm=FileManager.default
    try fm.createDirectory(at:root,withIntermediateDirectories:true)
    func assert(_ ok:Bool,_ message:String)throws{if !ok{throw WorkError("Patch verification · "+message)}}
    func save(_ text:String,_ name:String)throws->URL{
        let url=root.appendingPathComponent(name);try Data(text.utf8).write(to:url);return url
    }
    let fields=["SAMPLE_ID","SAMPLE_LOC"]+rgbFields+labFields+["SPEC_400","SPEC_410"]
    var rows=[[String]]()
    for i in 0..<48 {
        let id=String(i+1),red=String(Double(i)/2),lightness=String(12+i)
        rows.append([id,"A"+id,red,"15","80",lightness,"4","6","18.000","16.750"])
    }
    rows[47].replaceSubrange(2..<5,with:rows[0][2..<5]);rows[47][5]="14.5"
    let rawText=["CTI3","DEVICE_CLASS OUTPUT","SPECTRAL_BANDS 2","KEYWORD \"kept intact\"","NUMBER_OF_FIELDS \(fields.count)","BEGIN_DATA_FORMAT",fields.joined(separator:" "),"END_DATA_FORMAT","NUMBER_OF_SETS 48","BEGIN_DATA",rows.map{$0.joined(separator:" ")}.joined(separator:"\n"),"END_DATA",""].joined(separator:"\n")
    let suffix="\nCAL\nNUMBER_OF_FIELDS 1\nBEGIN_DATA_FORMAT\nRGB_I\nEND_DATA_FORMAT\nNUMBER_OF_SETS 1\nBEGIN_DATA\n0\nEND_DATA\n"
    let input=try save(rawText+suffix,"raw.ti3"),initial=try OpenWork.stream(input).digest
    let raw=try WorkTable.read(input)[0]
    let converted=root.appendingPathComponent("converted.ti3")
    let outputs=try ["conversion-a.ti3","conversion-b.ti3"].map{try save(rawText,$0)}
    let lock=NSLock();var errors=[String]()
    DispatchQueue.concurrentPerform(iterations:outputs.count){i in
        do {try raw.publishConversion(outputs[i],to:converted)} catch {lock.lock();errors.append(error.localizedDescription);lock.unlock()}
    }
    let published=try WorkTable.read(converted).first
    try assert(errors.isEmpty && published?.rows==raw.rows,"two completed conversions must publish and read the same rows")
    var chart=raw;chart.kind="CTI2";chart.sourceDigest="ti2-test-identity"
    try assert(CandidateBuild.spectral(raw),"readings with SPECTRAL_BANDS and SPEC_ fields should be spectral")
    var noColumns=raw;noColumns.fields=raw.fields.map{$0.hasPrefix("SPEC_") ? "X"+$0:$0}
    try assert(!CandidateBuild.spectral(noColumns),"readings without SPEC_ fields should not be spectral")
    var noHeader=raw;noHeader.metadata["SPECTRAL_BANDS"]=nil
    try assert(!CandidateBuild.spectral(noHeader),"readings without SPECTRAL_BANDS should not be spectral")
    let recordedCondition=Dictionary(uniqueKeysWithValues:PrintJobSnapshot.fields.map{($0.0,"Recorded "+$0.1)})
    var inkA=recordedCondition,inkB=recordedCondition;inkA["inkSet"]="LUCIA PRO II";inkB["inkSet"]="LUCIA PRO"
    try assert(!PrintJobSnapshot.conflict(recordedCondition,recordedCondition),"equal 11-setting conditions should not conflict")
    try assert(PrintJobSnapshot.conflict(inkA,inkB),"conditions whose recorded Ink set differs should conflict")
    var blank=recordedCondition;blank["inkSet"]=""
    try assert(!PrintJobSnapshot.conflict(inkA,blank),"an Ink set left blank on one side should not conflict")
    var spaced=inkA;spaced["inkSet"]="  LUCIA PRO II "
    try assert(!PrintJobSnapshot.conflict(inkA,spaced),"Ink set values differing only in surrounding spaces should not conflict")
    let header="sample_id,role,chart\n"
    let roles=rows.indices.map{i in "\(i+1),\(i<42 ? "build":i<47 ? "validation":"repeat of 1"),target"}.joined(separator:"\n")
    let other="1,validation,target-final\n"
    let manifest=try save(header+roles+"\n"+other,"patch-roles.csv")
    let plan=try PatchPlan.resolve(readings:raw,target:chart,chartName:"target",manifest:manifest)
    try assert(plan.fitCount==42 && plan.holdoutCount==5 && plan.controlCount==1,"42 fitting, five held out, one QC control")
    try assert(try PatchPlan.resolve(readings:raw,target:chart,chartName:"target",manifest:nil).fitCount==48,"new and legacy unmarked charts fit all observations")
    let fitURL=root.appendingPathComponent("derived-fit.ti3")
    try PatchPlan.writeSubset(input,rows:Set(plan.roles.indices.filter{plan.roles[$0] == .fit}),to:fitURL)
    let fitted=try WorkTable.read(fitURL),fit=fitted[0]
    try assert(fit.rows==Array(rows.prefix(42)) && fit.fields==raw.fields && fit.metadata["SPECTRAL_BANDS"]=="2" && fitted.count==2,"spectral observations, row order and calibration table")
    let fitBytes=try String(contentsOf:fitURL,encoding:.utf8)
    try assert(fitBytes.hasSuffix(suffix) && fitBytes.contains("KEYWORD \"kept intact\"") && (try OpenWork.stream(input).digest)==initial,"raw TI3 and instrument metadata")
    let origin=PatchOrigin(kind:.separate,reference:"fixture print run B")
    let map=ColumnMap.standard(raw)!
    func classify(_ t:WorkTable,roles:[ChartPatchRole]?=nil,origin o:PatchOrigin?=origin,existing f:WorkTable?=fit,precision:PatchPrecision=PatchPrecision())throws->PatchEvidence {
        let grouping=PatchPlan(roles:roles ?? Array(repeating:.fit,count:t.rows.count),precision:precision)
        return try PatchEvidence.classify(table:t,mapping:map,plan:grouping,fit:f,fitPlan:PatchPlan(roles:[],precision:precision),raw:raw,rawPlan:plan,origin:o,entireFit:false)
    }
    let same=try classify(raw,roles:plan.roles,origin:nil)
    try assert(same.populations.filter{$0 == .fit}.count==42 && same.populations.filter{$0 == .holdout}.count==5 && same.populations.last == .control,"actual mixed chart evidence")
    var reordered=raw;reordered.sourceDigest="renamed and reordered";reordered.rows=Array(raw.rows.prefix(20).reversed());reordered.rows[0][0]="renamed sample"
    try assert(try classify(reordered).populations.allSatisfy{$0 == .fit},"renamed/reordered training subset resists relabeling")
    var check=raw;check.sourceDigest="fresh fixture";check.rows=Array(rows.prefix(15))
    for i in check.rows.indices{check.rows[i][0]=String(80+i);check.rows[i][2]=i<12 ? String(62+i):rows[i-12][2];check.rows[i][5]=String(80+i)}
    let mixed=try classify(check,roles:Array(repeating:.holdout,count:12)+Array(repeating:.control,count:3))
    try assert(mixed.populations.filter{$0 == .fresh}.count==12 && mixed.populations.filter{$0 == .control}.count==3 && mixed.controlVariation.count==3 && mixed.independentControls==Set(12..<15),"12 unseen recipes with three cross-run controls")
    let seen=try classify(check)
    try assert(seen.populations.suffix(3).allSatisfy{$0 == .familiar},"ordinary familiar recipes remain separate from printed controls")
    try assert(try classify(check,origin:nil).populations.allSatisfy{$0 == .unknown},"unattested file provenance")
    try assert(try classify(check,origin:PatchOrigin(kind:.mismatch,reference:"other condition")).populations.allSatisfy{$0 == .mismatch},"mismatched print condition")
    try assert(try classify(check,origin:PatchOrigin(kind:.reread,reference:"same spots")).populations.allSatisfy{$0 == .reread},"same-spot reread")
    try assert(try classify(check,existing:nil).populations.allSatisfy{$0 == .unknownFit},"legacy ICC missing fit ancestry")
    let uncertainStrip=try classify(check,roles:Array(repeating:.diagnostic,count:12)+Array(repeating:.control,count:3),existing:nil)
    try assert(!uncertainStrip.populations.contains(where:\.isIndependentLocalEvidence) && uncertainStrip.independentControls.isEmpty,"unknown model ancestry stays visible on a diagnostic strip")
    var close=raw;close.sourceDigest="new";close.rows=[rows[1]];close.rows[0][2]="0.507";close.rows[0][5]="93"
    try assert(try classify(close,precision:PatchPrecision(rasterBits:8)).populations==[.familiar],"duplicate delivered 8-bit recipe")
    try assert(try classify(close,precision:PatchPrecision(rasterBits:16)).populations==[.fresh],"16-bit RGB distinctions")
    let unknown=PatchPlan(roles:[.holdout]),quantized=PatchPlan(roles:[],precision:PatchPrecision(rasterBits:8))
    var copied=close;copied.rows[0]=rows[1];copied.rows[0][0]="new identity"
    let copyResult=try PatchEvidence.classify(table:copied,mapping:map,plan:unknown,fit:fit,fitPlan:quantized,raw:nil,rawPlan:nil,origin:origin,entireFit:false)
    try assert(copyResult.populations==[.fit],"unmarked copied nominal coordinates from a quantized target")
    let uncertain=try PatchEvidence.classify(table:close,mapping:map,plan:unknown,fit:fit,fitPlan:quantized,raw:nil,rawPlan:nil,origin:origin,entireFit:false)
    try assert(uncertain.populations==[.familiar],"uncertain raster precision cannot turn a delivered duplicate into a novel recipe")
    let bad=try save(header+roles.replacingOccurrences(of:"42,build,target\n",with:"")+"\n","incomplete.csv")
    try assert((try? PatchPlan.resolve(readings:raw,target:chart,chartName:"target",manifest:bad))==nil,"missing role blocks fitting")
    let duplicates=try save(header+roles+"\n1,build,target\n","duplicate.csv")
    try assert((try? PatchPlan.resolve(readings:raw,target:chart,chartName:"target",manifest:duplicates))==nil,"duplicate chart role blocks fitting")
    let oldFit=try classify(raw,roles:plan.roles,existing:raw)
    try assert(oldFit.populations.allSatisfy{$0 == .fit},"later split cannot validate an old all-data revision")
    let refit=try plan.includingAllForRevision()
    try assert(refit.fitCount==48 && plan.fitCount==42 && refit.refitFrom?["holdout"]==5,"all-row revision preserves original memberships")
    var copiedCheck=raw;copiedCheck.sourceDigest="reimported rows";copiedCheck.rows=[rows[42],rows[47]]
    var rawPlan=plan;rawPlan.precision=PatchPrecision(rasterBits:8)
    let copiedRoles=try PatchEvidence.classify(table:copiedCheck,mapping:map,plan:PatchPlan(roles:[.holdout,.holdout]),fit:fit,fitPlan:quantized,raw:raw,rawPlan:rawPlan,origin:origin,entireFit:false)
    try assert([PatchPopulation.holdout,.familiarHoldout].contains(copiedRoles.populations[0]) && copiedRoles.populations[1] == .control && copiedRoles.independentControls.isEmpty,"copied reserved rows preserve original observation sources")
    try assert(PatchPopulation.holdout.label.hasPrefix("Characterization-chart holdout"),"held-out unseen patches should be shown as Characterization-chart holdout, found “\(PatchPopulation.holdout.label)”")
    try assert(PatchPopulation.familiarHoldout.label.hasPrefix("Characterization-chart holdout"),"held-out fitted-recipe patches should be shown as Characterization-chart holdout, found “\(PatchPopulation.familiarHoldout.label)”")
    try assert(PatchPopulation.holdout.rawValue=="Same-sheet holdout · unseen recipe","the stored holdout key should stay “Same-sheet holdout · unseen recipe”, found “\(PatchPopulation.holdout.rawValue)”")
    try assert(PatchPopulation.familiarHoldout.rawValue=="Same-sheet holdout · fitted recipe","the stored fitted holdout key should stay “Same-sheet holdout · fitted recipe”, found “\(PatchPopulation.familiarHoldout.rawValue)”")
    let legacy=try JSONDecoder().decode(WorkRecord.self,from:JSONEncoder().encode(WorkRecord(name:"Legacy")))
    try assert(legacy.candidateFits==nil && legacy.evidenceOrigins==nil,"older records without optional evidence fields")
    try assert(ProfileBasis.standard.label=="D50 · 2°","the standard basis should read “D50 · 2°”, found “\(ProfileBasis.standard.label)”")
    let d65Wide=ProfileBasis(illuminant:"D65",observer:"1964_10")
    try assert(d65Wide.label=="D65 · 10°","D65 with the 1964 observer should read “D65 · 10°”, found “\(d65Wide.label)”")
    let measuredLight=ProfileBasis(illuminant:"booth.sp",observer:"1931_2",light:Data("380 0.5\n".utf8))
    let decodedLight=try JSONDecoder().decode(ProfileBasis.self,from:JSONEncoder().encode(measuredLight))
    try assert(decodedLight==measuredLight,"a basis holding a measured light should survive JSON encoding, found \(decodedLight)")
    try assert(measuredLight.label=="booth.sp · 2°","a measured light should read by its file name, found “\(measuredLight.label)”")
    var basisWork=OpenWork(record:WorkRecord(name:"Recorded bases"))
    let unrecorded=WorkFile(id:UUID(),path:"Unrecorded.icc",digest:"unrecorded"),recorded=WorkFile(id:UUID(),path:"Recorded.icc",digest:"recorded")
    basisWork.record.candidateFits=[recorded.id.uuidString:CandidateFitRecord(source:UUID(),actual:UUID(),chartSHA256:nil,manifestSHA256:nil,conditionSHA256:nil,precision:PatchPrecision(),fitCount:1,holdoutCount:0,controlCount:0,chart:nil,manifest:nil,basis:d65Wide)]
    try assert(basisWork.basis(of:unrecorded) == .standard,"a profile with no fit record should be read as D50 · 2°, found \(basisWork.basis(of:unrecorded).label)")
    try assert(basisWork.basis(of:recorded)==d65Wide,"a profile's recorded basis should be returned, found \(basisWork.basis(of:recorded).label)")
    var designs=[URL]()
    for name in ["Characterization","Verification"] {
        let directory=root.appendingPathComponent(name)
        try fm.createDirectory(at:directory,withIntermediateDirectories:true)
        let target=directory.appendingPathComponent("target.ti2"),csv=directory.appendingPathComponent("patch-roles.csv")
        try rawText.replacingOccurrences(of:"CTI3",with:"CTI2").write(to:target,atomically:true,encoding:.utf8)
        let contents=name=="Characterization" ? roles:rows.indices.map{"\($0+1),validation,target"}.joined(separator:"\n")
        try (header+contents).write(to:csv,atomically:true,encoding:.utf8)
        let checksums=try [target,csv].map{try OpenWork.stream($0).digest+"  "+$0.lastPathComponent}.joined(separator:"\n")
        try checksums.write(to:directory.appendingPathComponent("SHA256SUMS"),atomically:true,encoding:.utf8)
        designs.append(target)
    }
    let loose=root.appendingPathComponent("Loose chart")
    try fm.createDirectory(at:loose,withIntermediateDirectories:true)
    let looseTarget=loose.appendingPathComponent("target.ti2")
    try fm.copyItem(at:designs[0],to:looseTarget)
    try fm.copyItem(at:designs[0].deletingLastPathComponent().appendingPathComponent("patch-roles.csv"),to:loose.appendingPathComponent("patch-roles.csv"))
    try fm.createSymbolicLink(at:loose.appendingPathComponent("SHA256SUMS"),withDestinationURL:manifest)
    try fm.createSymbolicLink(at:loose.appendingPathComponent("calibration.cal"),withDestinationURL:input)
    let looseWork=try OpenWork.open([looseTarget])
    let looseArchive=root.appendingPathComponent("Loose.lightpresswork")
    try looseWork.keep(to:looseArchive,staging:root.appendingPathComponent(".loose-stage"),progress:Progress())
    try fm.moveItem(at:loose,to:root.appendingPathComponent("Moved loose sources"))
    let looseCopy=try OpenWork.package(looseArchive)
    try assert(Set(looseCopy.record.files.map(\.name))==["target.ti2","patch-roles.csv"] && looseCopy.record.files.first{$0.name=="patch-roles.csv"}?.digest==(try OpenWork.stream(designs[0].deletingLastPathComponent().appendingPathComponent("patch-roles.csv")).digest),"loose chart retains its own regular members after its source moves")
    var work=try OpenWork.open(designs+[input])
    let targets=work.record.files.filter{$0.ext=="ti2"},measured=work.record.files.first{$0.ext=="ti3"}!
    work.record.targets[measured.id.uuidString]=targets[0].id.uuidString
    try assert(try work.patchPlan(measured,table:raw).fitCount==42,"same-named chart uses its bound role manifest")
    work.record.targets[measured.id.uuidString]=targets[1].id.uuidString
    try assert(try work.patchPlan(measured,table:raw).holdoutCount==48,"second independent chart keeps its own roles")
    let subset=work.selection([measured.id],includeComparison:false),archive=root.appendingPathComponent("Isolated.lightpresswork")
    try subset.keep(to:archive,staging:root.appendingPathComponent("staging"),progress:Progress())
    let reopened=try OpenWork.package(archive)
    try assert(reopened.record.files.filter{$0.name=="patch-roles.csv"}.count==1 && (try reopened.patchPlan(measured,table:raw).holdoutCount)==48,"retained transitive role binding")
    let srgb=URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/sRGB Profile.icc"),icc=try WorkICC(srgb)
    func refusal(_ body:()throws->Void)->String{do{try body();return ""}catch{return error.localizedDescription}}
    try assert(refusal{_=try ProfileCheck(icc,table:raw,mapping:map)}=="","readings without ILLUMINANT_WHITE_POINT_XYZ count as D50 and are checked")
    let d65Value="0.950471 1.000000 1.088828"
    // Dropping SPECTRAL_BANDS keeps this the readings-without-spectra case.
    var d65=raw;d65.metadata["ILLUMINANT_WHITE_POINT_XYZ"]=d65Value;d65.metadata["SPECTRAL_BANDS"]=nil
    let d65Check=refusal{_=try ProfileCheck(icc,table:d65,mapping:map)}
    try assert(d65Check.contains(d65Value),"ProfileCheck on readings declaring a D65 white should refuse naming \(d65Value), found: \(d65Check)")
    let iccFile=work.add(srgb)
    let d65Evidence=refusal{_=try work.patchEvidence(profile:iccFile,icc:icc,evidence:measured,table:d65,index:0,mapping:map)}
    try assert(d65Evidence==d65Check,"patchEvidence on D65 readings should refuse with ProfileCheck's message, found: \(d65Evidence)")
    var d50=raw;d50.metadata["ILLUMINANT_WHITE_POINT_XYZ"]="0.964212 1.000000 0.825188"
    try assert(refusal{_=try ProfileCheck(icc,table:d50,mapping:map)}=="","readings declaring the D50 white should be checked")
    var d65Work=OpenWork(record:WorkRecord(name:"Declared D65 readings"))
    let d65File=d65Work.add(try save(rawText.replacingOccurrences(of:"SPECTRAL_BANDS 2",with:"ILLUMINANT_WHITE_POINT_XYZ \"\(d65Value)\"")+suffix,"d65.ti3"))
    let rejected=root.appendingPathComponent("Rejected D65 build")
    let buildRefusal=refusal{_=try CandidateBuild(d65Work.url(d65File),reference:srgb,matte:true,name:"D65",folder:rejected)}
    try assert(buildRefusal.contains(d65Value) && !fm.fileExists(atPath:rejected.path),"Build identifies the declared white before creating a revision")
    d65Work.record.a=d65Work.add(srgb).id;d65Work.record.evidence=d65File.id
    let d65Archive=root.appendingPathComponent("Declared D65.lightpresswork")
    try d65Work.keep(to:d65Archive,staging:root.appendingPathComponent("d65-staging"),progress:Progress())
    let d65Kept=try OpenWork.package(d65Archive).record.checks
    try assert(d65Kept?.isEmpty != false,"keeping D65 readings should save no check, found \(d65Kept?.count ?? 0)")
    let rawBytes=try Data(contentsOf:input)
    let basisCache=fm.temporaryDirectory.appendingPathComponent("Lightpress Printer Profiler readings basis").appendingPathComponent(raw.sourceDigest!+"-D50-1931_2.ti3")
    let d65Under=refusal{_=try d65.under(.standard,bytes:rawBytes)}
    try assert(d65Under==d65Check,"D65 readings without spectra should be refused under D50 · 2° with the white-point sentence, found: \(d65Under)")
    try assert(!fm.fileExists(atPath:basisCache.path),"refusing readings without spectra should launch no spec2cie, found "+basisCache.path)
    let rawUnder=try raw.under(.standard,bytes:rawBytes)
    try assert(rawUnder.basis==nil,"readings already D50 · 2° should come back as recorded, found basis \(rawUnder.basis?.label ?? "")")
    try assert(rawUnder.rows==raw.rows,"readings already D50 · 2° should keep their rows")
    try assert(rawUnder.fields==raw.fields,"readings already D50 · 2° should keep their columns")
    try assert(rawUnder.metadata==raw.metadata,"readings already D50 · 2° should keep their header")
    try assert(!fm.fileExists(atPath:basisCache.path),"readings already D50 · 2° should launch no spec2cie, found "+basisCache.path)
    var standardWork=OpenWork(record:WorkRecord(name:"Standard readings"))
    let standardFile=standardWork.add(input)
    standardWork.record.a=standardWork.add(srgb).id;standardWork.record.evidence=standardFile.id
    let standardArchive=root.appendingPathComponent("Standard readings.lightpresswork")
    try standardWork.keep(to:standardArchive,staging:root.appendingPathComponent("standard-staging"),progress:Progress())
    let standardTransform=try OpenWork.package(standardArchive).record.checks?.first?.transform ?? ""
    try assert(standardTransform.contains("D50 · 2°"),"a check kept from D50 readings should name “D50 · 2°” in its transform, found “\(standardTransform)”")
    var oldPackage=OpenWork(record:WorkRecord(name:"Old flat Library package"))
    let oldTarget=oldPackage.add(designs[0]),oldRaw=oldPackage.add(input)
    for name in ["patch-roles.csv","SHA256SUMS"]{_=oldPackage.add(designs[0].deletingLastPathComponent().appendingPathComponent(name))}
    oldPackage.record.targets[oldRaw.id.uuidString]=oldTarget.id.uuidString
    let oldURL=root.appendingPathComponent("Legacy.lightpresswork")
    try oldPackage.keep(to:oldURL,staging:root.appendingPathComponent("legacy-stage"),progress:Progress())
    let migrated=try OpenWork.package(oldURL)
    try assert(try migrated.patchPlan(oldRaw,table:raw).fitCount==42 && migrated.selection([oldRaw.id],includeComparison:false).record.files.contains{$0.name=="patch-roles.csv"},"older flat packages recover roles before selecting fit inputs")
    let checkRoles=designs[1].deletingLastPathComponent().appendingPathComponent("patch-roles.csv")
    try (header+roles+"\n").write(to:checkRoles,atomically:true,encoding:.utf8)
    try assert((try? work.patchPlan(measured,table:raw))==nil,"original generated manifest checksum mismatch blocks fitting")
    try fm.removeItem(at:checkRoles)
    let missing=try OpenWork.open([designs[1],input])
    let missingRaw=missing.record.files.first{$0.ext=="ti3"}!
    try assert((try? missing.patchPlan(missingRaw,table:raw))==nil,"missing roles declared in generated checksums block fitting")
    print("Verified 48 full-fit observations, 42/5/1 mixed roles, 12 novel recipes plus 3 controls, RGB precision, immutable spectral TI3 and copied training subsets.")
}
