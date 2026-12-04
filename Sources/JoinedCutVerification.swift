import Foundation

func verifyJoinedCuts(in root:URL)throws {
    let fm=FileManager.default
    try fm.createDirectory(at:root,withIntermediateDirectories:true)
    func path(_ name:String)->URL{root.appendingPathComponent(name)}
    func check(_ value:Bool,_ text:String)throws{if !value{throw WorkError("Joined-cut verification · "+text)}}
    func write(_ text:String,_ url:URL)throws{try Data(text.utf8).write(to:url,options:.withoutOverwriting)}
    let names=["target-full","target-final"],roles=path("patch-roles.csv"),inventory=path("SHA256SUMS")
    var manifest="sample_id,role,chart\n",tables=[URL](),raws=[URL]()
    for i in names.indices {
        let name=names[i],t=path(name+".ti2"),r=path(name+".ti3")
        var targets=[String](),observations=[String]()
        for j in 0..<24{
            let n=i*24+j
            let item=n==47 ? 0:n
            let rgb=[item%5*20,item/5%5*20,item/25*85].map(String.init).joined(separator:" ")
            let coordinates="\(j+1) A\(j+1) "+rgb
            let measured=["\(30+n)","\(10+j)","\(j%7)","\(30+n)","\(70-j)"].joined(separator:" ")
            targets.append(coordinates);observations.append(coordinates+" "+measured)
            let role=n<42 ? "build":(n==47 ? "repeat of 1":"validation")
            manifest+="\(j+1),"+role+","+name+"\n"
        }
        func data(_ raw:Bool)->String {
            let fields="SAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B"+(raw ? " LAB_L LAB_A LAB_B SPEC_380 SPEC_390":"")
            let keys=raw ? ["CTI3","DEVICE_CLASS OUTPUT","COLOR_REP iRGB_LAB","SPECTRAL_BANDS 2","DEVCALSTD XRGA","TARGET_INSTRUMENT Fixture","MEASUREMENT_CONDITION M1"]:["CTI2"]
            let header=["NUMBER_OF_FIELDS "+(raw ? "10":"5"),"BEGIN_DATA_FORMAT",fields,"END_DATA_FORMAT","NUMBER_OF_SETS 24","BEGIN_DATA"]
            let calibration=["CAL","DEVICE_CLASS OUTPUT","NUMBER_OF_FIELDS 1","BEGIN_DATA_FORMAT","RGB_I","END_DATA_FORMAT","NUMBER_OF_SETS 2","BEGIN_DATA","0","1","END_DATA"]
            return (keys+header+(raw ? observations:targets)+["END_DATA"]+(raw ? calibration:[])+[""]).joined(separator:"\n")
        }
        try write(data(false),t);try write(data(true),r);tables.append(t);raws.append(r)
    }
    try write(manifest,roles)
    let listed=try (tables+[roles]).map{(try OpenWork.stream($0).digest)+"  "+$0.lastPathComponent}.joined(separator:"\n")+"\n"
    try write(listed,inventory)
    let designs=try ChartAssets.designs(in:root,project:UUID(),index:0)
    let bundle=try JoinedCutBundle(designs[0])
    var cuts=[JoinedCuts.Cut]()
    for i in names.indices{
        let design=designs.first{$0.file.name==tables[i].lastPathComponent}!
        var work=OpenWork(record:WorkRecord(name:names[i]))
        work.record.files.append(design.file);work.urls[design.file.id]=design.url
        for (f,url) in design.companions{work.record.files.append(f);work.urls[f.id]=url}
        work.depend(design.file,on:design.companions.map{$0.0})
        let raw=work.add(raws[i])
        work.record.targets[raw.id.uuidString]=design.file.id.uuidString;work.record.requiredRoleTargets=[design.file.id]
        cuts.append(.init(name:names[i],work:work,target:design.file,raw:raw))
    }
    try check((try? JoinedCuts.assemble(Array(cuts.dropLast()),bundle:bundle,mode:"M1",evidence:"Job",folder:path("missing")))==nil,"missing cut refused")
    try check((try? JoinedCuts.assemble(cuts,bundle:bundle,mode:"M0",evidence:"Job",folder:path("mismatch")))==nil,"conflicting mode refused")
    try check((try? JoinedCuts.assemble(cuts,bundle:bundle,mode:"M1",evidence:"",folder:path("unknown")))==nil,"unknown condition requires source")
    let (assembled,joined)=try JoinedCuts.assemble(cuts,bundle:bundle,mode:"M1",evidence:"Printed condition ticket A",folder:path("assembly"))
    let combo=try WorkTable.read(assembled.url(joined)),plan=try assembled.patchPlan(joined,table:combo[0])
    try check(plan.fitCount==42 && plan.holdoutCount==5 && plan.controlCount==1 && plan.individualCutOf==1,"42 fit / 5 holdout / 1 cross-cut control")
    try check(combo.count==2 && combo[0].rows[0][1]=="target-full-A1" && combo[0].rows[24][1]=="target-final-A1" && combo[1].kind=="CAL","scoped original locations and retained calibration")
    let fit=path("fit.ti3"),hold=path("derived-holdouts.ti3")
    try PatchPlan.writeSubset(assembled.url(joined),rows:Set(plan.roles.indices.filter{plan.roles[$0] == .fit}),to:fit)
    try PatchPlan.writeSubset(assembled.url(joined),rows:Set(plan.roles.indices.filter{plan.roles[$0] == .holdout}),to:hold)
    let fitTable=try WorkTable.read(fit)[0],holdTable=try WorkTable.read(hold)[0]
    try check(fitTable.rows.count==42 && holdTable.rows.count==5 && fitTable.fields.contains("SPEC_390"),"exact fit bytes exclude controls and holdouts")
    var work=assembled
    let df=work.add(fit),dh=work.add(hold);work.depend(df,on:[joined]);work.depend(dh,on:[joined])
    let profile=URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/sRGB Profile.icc")
    let icc=work.add(profile);work.depend(icc,on:[df,dh,joined]);work.record.buildInputs[icc.id.uuidString]=df.id
    let entry=work.record.joinedCuts![joined.id.uuidString]!
    work.record.candidateFits=[icc.id.uuidString:CandidateFitRecord(source:joined.id,actual:df.id,chartSHA256:entry.inventorySHA256,
        manifestSHA256:entry.manifestSHA256,conditionSHA256:nil,precision:entry.precision,fitCount:42,holdoutCount:5,controlCount:1,chart:nil,manifest:entry.manifest)]
    let package=path("multi.lightpresswork");try work.keep(to:package,staging:path("temporary"),progress:Progress())
    let restored=try OpenWork.package(package)
    var reopened=OpenWork(record:WorkRecord(name:"Reopened"));reopened.record.files=[icc];reopened.urls[icc.id]=try restored.url(icc)
    try reopened.inheritFit(for:icc,from:restored)
    let p=try reopened.patchPlan(dh,table:holdTable)
    try check(p.holdoutCount==5 && p.fitCount==0,"reopened derived holdouts keep their membership")
    let evidence=try reopened.patchEvidence(profile:icc,icc:WorkICC(profile),evidence:dh,table:holdTable,index:0,mapping:ColumnMap.standard(holdTable)!)
    try check(evidence.populations.allSatisfy{[PatchPopulation.holdout,.familiarHoldout].contains($0)},"a saved cut holdout cannot become external independent data")
    try check(entry.members.map{$0.sampleIDs.first!}==["1","1"] && entry.members[1].roles.last == .control &&
              entry.members.map(\.rawSHA256)==(try raws.map{try OpenWork.stream($0).digest}),"source hashes and overlapping sample IDs retained")
    let settings=Dictionary(uniqueKeysWithValues:PrintJobSnapshot.compared.map{($0.0,"Fixture "+$0.1)})
    func job(_ name:String,_ chart:String)->PrintJobSnapshot{PrintJobSnapshot(id:UUID(),printed:Date(),targetSHA256:chart,name:name,condition:settings,pages:[],inspection:"")}
    func attempt(_ job:PrintJobSnapshot,_ raw:WorkFile,_ url:URL)throws->AcquisitionAttempt{
        AcquisitionAttempt(id:UUID(),date:Date(),targetSHA256:job.targetSHA256,printJobID:job.id,mode:"M1",priorReadingsSHA256:nil,rawSHA256:try OpenWork.stream(url).digest,
                           outcome:.complete,observations:24,expected:24,spectralBands:2,exitStatus:0,message:"",rawFile:raw.id)
    }
    var recorded=cuts
    for i in recorded.indices{
        var w=recorded[i].work;let j=job(names[i],bundle.targets[names[i]]!)
        w.record.printJobs=[j];w.record.acquisitionAttempts=[try attempt(j,recorded[i].raw,raws[i])]
        recorded[i] = .init(name:names[i],work:w,target:cuts[i].target,raw:cuts[i].raw)
    }
    var (joinedWork,joinedFile)=try JoinedCuts.assemble(recorded,bundle:bundle,mode:"M1",evidence:"Job",folder:path("recorded-jobs"))
    try check(joinedWork.record.joinedCuts?[joinedFile.id.uuidString]?.physicalConditionID != nil,"cuts printed under recorded jobs share a physical condition ID")
    let checkURL=path("check.ti3")
    try write(try String(contentsOf:raws[0],encoding:.utf8).replacingOccurrences(of:"1 A1 0 0 0 30 ",with:"1 A1 0 0 0 31 "),checkURL)
    let checkFile=joinedWork.add(checkURL),checkJob=job("Check print",bundle.targets[names[0]]!)
    joinedWork.record.targets[checkFile.id.uuidString]=cuts[0].target.id.uuidString
    joinedWork.record.printJobs=(joinedWork.record.printJobs ?? [])+[checkJob]
    joinedWork.record.acquisitionAttempts=(joinedWork.record.acquisitionAttempts ?? [])+[try attempt(checkJob,checkFile,checkURL)]
    let joinedEntry=joinedWork.record.joinedCuts![joinedFile.id.uuidString]!,joinedICC=joinedWork.add(profile)
    joinedWork.record.candidateFits=[joinedICC.id.uuidString:CandidateFitRecord(source:joinedFile.id,actual:joinedFile.id,chartSHA256:joinedEntry.inventorySHA256,
        manifestSHA256:joinedEntry.manifestSHA256,conditionSHA256:nil,precision:joinedEntry.precision,fitCount:42,holdoutCount:5,controlCount:1,chart:nil,manifest:joinedEntry.manifest)]
    let checkTable=try WorkTable.read(checkURL)[0]
    func source()throws->PatchOrigin.Kind?{
        try joinedWork.patchEvidence(profile:joinedICC,icc:WorkICC(profile),evidence:checkFile,table:checkTable,index:0,mapping:ColumnMap.standard(checkTable)!).origin?.kind
    }
    let undeclared=try source()
    try check(undeclared == .separate,"an undeclared check from another job under the joined condition reads Separate print run, not \(String(describing:undeclared))")
    for kind in [PatchOrigin.Kind.sameRun,.reread,.mismatch]{
        joinedWork.record.evidenceOrigins=[joinedICC.id.uuidString+"/"+checkFile.id.uuidString+"/0":PatchOrigin(kind:kind,reference:"Operator")]
        let kept=try source()
        try check(kept==kind,"a check declared \(kind.rawValue) keeps that source with a joined baseline, not \(String(describing:kept))")
    }
    joinedWork.record.evidenceOrigins=nil
    var otherInk=checkJob;otherInk.condition["inkSet"]="Fixture other ink set"
    joinedWork.record.printJobs=joinedWork.record.printJobs?.map{$0.id==checkJob.id ? otherInk:$0}
    let inkChecked=try source()
    try check(inkChecked == .mismatch,"a check printed with another recorded ink set reads Different print condition against the joined cuts, not \(String(describing:inkChecked))")
    var inks=recorded,inkWork=recorded[1].work
    inkWork.record.printJobs=inkWork.record.printJobs?.map{var j=$0;j.condition["inkSet"]="Fixture other ink set";return j}
    inks[1] = .init(name:names[1],work:inkWork,target:cuts[1].target,raw:cuts[1].raw)
    try check((try? JoinedCuts.assemble(inks,bundle:bundle,mode:"M1",evidence:"Job",folder:path("different-ink")))==nil,"cuts printed with different recorded ink sets are refused")
    var different=cuts
    var other=cuts[1].work
    let incompatible=path("different-calibration.ti3")
    let old=try String(contentsOf:raws[1],encoding:.utf8)
    try write(old.replacingOccurrences(of:"0\n1\nEND_DATA",with:"0\n0.8\nEND_DATA"),incompatible)
    let unverified=other.add(incompatible);different[1] = .init(name:cuts[1].name,work:other,target:cuts[1].target,raw:unverified)
    try check((try? JoinedCuts.assemble(different,bundle:bundle,mode:"M1",evidence:"Job",folder:path("different")))==nil,"different calibration refused")
    print("Verified two characterization cuts with overlapping IDs, 42 fitted rows, five held out, a cross-cut control, intact spectra and calibration, and reopened candidate ancestry.")
}
