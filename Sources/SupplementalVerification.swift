import AppKit
import Foundation
import CoreGraphics

func verifySupplementalTargets(in folder:URL)throws {
    let fm=FileManager.default
    try fm.createDirectory(at:folder,withIntermediateDirectories:true)
    let flags=["-i3p","-T45","-M6"],encoding=TargetEncoding(flags:flags),eight=TargetEncoding(flags:["-t45"])
    let step=1.0/65535.0,r=[0.5,0.2,0.1],near=[0.5+step,0.2,0.1]
    func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Supplemental chart verification: "+detail)}}
    try check(encoding.key(r) != encoding.key(near) && eight.key(r)==eight.key(near),"TIFF output precision")
    let fit=[[0.0,0,0],[1.0,1,1],[0.6,0.6,0.6]],profileHash=String(repeating:"b",count:64)
    let separate=try SupplementalTarget.verification(newCount:12,controls:3,fit:fit,avoiding:[r,near],encoding:encoding,seed:799,profileSHA256:profileHash,fitSHA256:nil)
    let selected=[r,near].map(encoding.delivered),neighbors=ProofNeighborhood.neighbors(of:selected)
    let diagnostic=try SupplementalTarget.local(selected:selected,neighbors:neighbors,training:false,fitControls:fit,encoding:encoding,profileSHA256:profileHash,fitSHA256:nil)
    let local=try SupplementalTarget.local(selected:selected,neighbors:neighbors,training:true,fitControls:fit,encoding:encoding,profileSHA256:profileHash,fitSHA256:nil)
    let preset=TargetPreset(fields:["dpi":"45"],menus:["instrument":0,"format":0],rulerSpan:0,manualSpan:0,calibration:nil,plannerTotal:48,validation:0,repeats:0,boundary:12)
    func render(_ plan:SupplementalTarget)throws->(WorkTable,PatchPlan,URL) {
        let n=plan.patches.count,dir=folder.appendingPathComponent(plan.purpose.rawValue)
        let job=TargetExport(printCondition:["printerModel":"Test printer"],preset:preset,total:n,capacity:n,pages:1,width:210,fullLength:297,finalLength:297,scanSpan:297,across:false,argyll:false,flags:flags,supplemental:plan)
        try job.write(to:dir)
        let design=try ChartAssets.designs(in:dir,project:UUID(),index:0)[0]
        guard let chart=try WorkTable.read(design.url,indexOnly:true).first,let rgb=chart.indices(rgbFields),
              let id=chart.fields.firstIndex(of:"SAMPLE_ID"),let location=chart.fields.firstIndex(of:"SAMPLE_LOC") else{throw WorkError("Missing printed chart data.")}
        try check(design.pages.count==1 && chart.rows.count==n,"generated TIFF and TI2")
        if plan.purpose == .verification {try check(chart.paddingCount>0,"padding is retained in the original TI2 and excluded from measurement counts")}
        let rows=try chart.rows.map{row->String in
            let index=Int(row[id])!-1,values=chart.values(row,rgb)!.map{$0/100}
            try check(encoding.key(values)==encoding.key(plan.patches[index].rgb),"the delivered TI2 recipe differs from the planned device value")
            return ([row[id],row[location]]+rgb.map{row[$0]}+["50","1","2"]).joined(separator:" ")
        }
        let raw=dir.appendingPathComponent("test.ti3")
        try Data(("CTI3\nDEVICE_CLASS OUTPUT\nCOLOR_REP RGB_LAB\nMEASUREMENT_CONDITION M1\nNUMBER_OF_FIELDS 8\nBEGIN_DATA_FORMAT\nSAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B LAB_L LAB_A LAB_B\nEND_DATA_FORMAT\nNUMBER_OF_SETS \(n)\nBEGIN_DATA\n"+rows.joined(separator:"\n")+"\nEND_DATA\n").utf8).write(to:raw)
        let data=try WorkTable.read(raw)[0]
        let roles=try PatchPlan.resolve(readings:data,target:chart,chartName:"target",manifest:dir.appendingPathComponent("patch-roles.csv"))
        return (data,roles,raw)
    }
    var refusal=""
    do {try TargetExport(printCondition:["printerModel":"Test printer"],preset:preset,total:separate.patches.count,capacity:separate.patches.count,pages:1,width:210,fullLength:297,finalLength:297,scanSpan:297,across:false,argyll:false,flags:["-i3p","-T45","-M51"],supplemental:separate).write(to:folder.appendingPathComponent("refused-margin"))}
    catch {refusal=error.localizedDescription}
    try check(refusal.contains("Border margin 51"),"a 51 mm margin, expected printtarg's refusal “Border margin 51…”, got “\(refusal)”")
    let (v,vr,_)=try render(separate)
    try check(v.rows.count==15 && vr.holdoutCount==12 && vr.controlCount==3 && vr.fitCount==0,"separate fit and verification roles")
    let (_,dr,_)=try render(diagnostic)
    try check(dr.fitCount==0 && dr.controlCount==2,"diagnostic strip roles")
    let (round,rp,raw)=try render(local)
    let baseURL=folder.appendingPathComponent("prior-fit.ti3")
    let head="CTI3\nDEVICE_CLASS OUTPUT\nCOLOR_REP RGB_LAB\nMEASUREMENT_CONDITION M1\nNUMBER_OF_FIELDS 8\nBEGIN_DATA_FORMAT\nSAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B LAB_L LAB_A LAB_B\nEND_DATA_FORMAT\n"
    try Data((head+"NUMBER_OF_SETS 3\nBEGIN_DATA\n1 A1 0 0 0 10 1 2\n2 A2 100 100 100 91 1 2\n3 A3 60 60 60 51 1 2\nEND_DATA\n").utf8).write(to:baseURL)
    let base=try WorkTable.read(baseURL)[0],merge=try CompatibleRound(base:base,round:round,plan:rp,baselinePrecision:PatchPrecision())
    for side in ["baseline","round"] {
        var a=base,b=round,message="merged"
        if side=="baseline"{a.metadata["ORIGINATOR"]=SimulatedInstrument.originator}else{b.metadata["ORIGINATOR"]=SimulatedInstrument.originator}
        do{_=try CompatibleRound(base:a,round:b,plan:rp,baselinePrecision:PatchPrecision())}catch{message=(error as? WorkError)?.message ?? "\(error)"}
        try check(message==SimulatedInstrument.refusal,"a \(side) read by a stand-in is refused with \"\(SimulatedInstrument.refusal)\", got \"\(message)\"")
    }
    // The three shared controls read L* 50 where the fit read 10, 91 and 51.
    try check(abs(merge.shift[0]+2.0/3)<1e-9 && merge.shift[1]==0 && merge.shift[2]==0,"mean shift of the shared controls")
    try CompatibleRound.checkConditions([["paperName":"Matte","notes":"first"],["paperName":"Matte","notes":"second"]])
    do{try CompatibleRound.checkConditions([["paperName":"Matte"],["paperName":"Gloss"]]);throw WorkError("Contradictory partial print tickets were accepted.")}
    catch let e as WorkError where e.message.contains("differs"){}
    let (derived,_,receipt)=try merge.write(baseURL:baseURL,roundURL:raw,directory:folder.appendingPathComponent("derived"),profileSHA:profileHash,condition:"Fixture print jobs A and B",mode:"M1",decision:"Fixture control spread inspected")
    let derivedTable=try WorkTable.read(derived)[0]
    try check(receipt.controlErrors.count==3 && derivedTable.rows.count==base.rows.count+rp.fitCount && receipt.rowSources.count==derivedTable.rows.count,"traceable merge with controls excluded")
    try check(try OpenWork.stream(raw).digest==round.sourceDigest && OpenWork.stream(baseURL).digest==base.sourceDigest,"original TI3 preservation")
    do{_=try merge.write(baseURL:baseURL,roundURL:raw,directory:folder.appendingPathComponent("wrong-mode"),profileSHA:profileHash,condition:"A",mode:"M2",decision:"wrong mode");throw WorkError("Wrong mode accepted.")}
    catch let e as WorkError where e.message.contains("modes differ"){}
    try verifySupplementalEncoding(in:folder)
    try verifyRefinementChart()
    try verifyRoundPrecision(in:folder)
    print("Verified a printed-file layout with 12 separate verification recipes and three shared controls, 16-bit local strips and a traceable merge of \(rp.fitCount) local fit rows. Raw files were preserved and a mismatched mode was rejected.")
}


func verifyRefinementChart()throws {
    func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Refinement chart verification: "+detail)}}
    // A printer whose color follows its recipe: lightness from the mean, a* and b* from the channel differences.
    let predict:([[Double]])->[Lab]={$0.map{v in Lab(l:8+92*(v[0]+v[1]+v[2])/3,a:90*(v[0]-v[1]),b:90*(v[1]-v[2]))}}
    let black=predict([[0,0,0]])[0].l
    func region(_ v:[Double])->RefineRegion {RefineRegion(rgb:v,lab:predict([v])[0],black:black)}
    let expected:[([Double],RefineRegion)]=[([0,0,0],.shadows),([0.3,0,0],.shadows),([1,1,1],.highlights),([0.5,0.5,0.5],.neutrals),([0.55,0.5,0.45],.nearNeutrals),
        ([1,0,0],.reds),([1,1,0],.yellows),([0,1,0],.greens),([0,1,1],.cyans),([0,0,1],.blues),([1,0,1],.magentas)]
    for (recipe,place) in expected {try check(region(recipe)==place,"\(recipe) is in \(region(recipe).rawValue), expected \(place.rawValue)")}

    let fitted=(0..<30).map{(RefineRegion.neutrals,Double($0)/10)}+[(RefineRegion.reds,9.0)]
    let own=RefineEvidence(fitted:fitted,unseen:[],repeats:[0.2,0.4])
    let neutrals=own.rows.first{$0.region == .neutrals}!,reds=own.rows.first{$0.region == .reds}!
    try check(!own.unseen && neutrals.fitted==30 && abs(neutrals.median!-1.45)<1e-9 && neutrals.p95==2.8 && reds.count==1 && reds.median==nil && abs(own.spread!-0.3)<1e-9,
              "fitted errors are a diagnostic, and figures from too few readings are hidden")
    let seen=RefineEvidence(fitted:fitted,unseen:(0..<6).map{_ in (RefineRegion.shadows,3.0)}+(0..<6).map{_ in (RefineRegion.blues,1.0)},repeats:[])
    try check(seen.unseen && seen.rows.first{$0.region == .neutrals}!.count==0 && seen.spread==nil && abs(seen.fitted-1.5)<1e-9,
              "unseen readings replace the fitted ones as the figures shown")
    try check(own.heldBack==0,"heldBack defaults to 0, got \(own.heldBack)")
    for (floor,figure,name) in [(RefineEvidence.medianFloor,\RefineEvidence.Row.median,"median"),(RefineEvidence.percentileFloor,\RefineEvidence.Row.p95,"95th percentile")] {
        let at=RefineEvidence(fitted:(0..<floor).map{(RefineRegion.greens,Double($0))},unseen:[],repeats:[]).rows.first{$0.region == .greens}!
        let below=RefineEvidence(fitted:(0..<floor-1).map{(RefineRegion.greens,Double($0))},unseen:[],repeats:[]).rows.first{$0.region == .greens}!
        try check(at[keyPath:figure] != nil,"a region with \(floor) readings, expected a \(name)")
        try check(below[keyPath:figure]==nil,"a region with \(floor-1) readings, expected no \(name)")
    }
    let dashes=descendants(RefineRegionGrid(own,adding:[:],controls:3,checks:0),NSTextField.self).filter{$0.stringValue=="–"}
    for text in ["Fewer than 5 readings","Fewer than 20 readings"] {
        let marked=dashes.filter{$0.toolTip==text && $0.accessibilityLabel()==text}.count
        try check(marked==9,"nine regions have too few readings, expected 9 dashes with the toolTip and label “\(text)”, got \(marked)")
    }
    try check(dashes.count==18,"expected 18 dashes in the table, got \(dashes.count)")

    // Fifths and 255ths are exact 16-bit levels, so every one of these recipes can be repeated as a control.
    let encoding=TargetEncoding(flags:["-T45"]),avoided=[1.0/255,2.0/255,3.0/255]
    let fit=(0..<216).map{i in [i%6,(i/6)%6,i/36].map{Double($0)/5}}
    let counts:[RefineRegion:Int]=[.shadows:5,.neutrals:4,.blues:3]
    let plan=try SupplementalTarget.regional(counts:counts,controls:4,checks:2,fit:fit,avoiding:[avoided],fitControls:fit,encoding:encoding,seed:5,profileSHA256:nil,fitSHA256:nil,predict:predict)
    let new=plan.patches.filter{$0.role=="build"},controls=plan.patches.filter{$0.role=="control"}.map{encoding.key($0.rgb)}
    try check(plan.purpose == .characterization && Dictionary(grouping:new,by:{region($0.rgb)}).mapValues(\.count)==counts,"exact counts inside the regions asked for")
    let printed=Set((fit+[avoided]).map(encoding.key)),fresh=plan.patches.filter{$0.role != "control"}.map{encoding.key($0.rgb)}
    try check(Set(fresh).count==14 && printed.isDisjoint(with:fresh) && plan.patches.filter{$0.role=="validation"}.count==2,"new and fresh-check recipes are unprinted and distinct")
    try check(controls.count==4 && Set(controls).count==4 && [[1.0,1,1],[0.0,0,0],[0.4,0.4,0.4]].allSatisfy{controls.contains(encoding.key($0))},"shared controls repeat fitted recipes, with white, black and the nearest to mid-gray first")
    let shadows=new.filter{region($0.rgb) == .shadows}.map{predict([$0.rgb])[0]}
    let closest=shadows.indices.flatMap{i in shadows.indices.filter{$0>i}.map{shadows[i].distance(shadows[$0])}}.min() ?? 0
    try check(closest>3,"patches are spread through their region, closest pair \(closest)")
    do{_=try SupplementalTarget.regional(counts:[.highlights:2000],controls:3,checks:0,fit:fit,avoiding:[],fitControls:fit,encoding:encoding,seed:5,profileSHA256:nil,fitSHA256:nil,predict:predict)
        throw WorkError("A region was asked for more recipes than it holds.")
    }catch let e as WorkError where e.message.contains("Highlights"){}
    do{_=try SupplementalTarget.regional(counts:counts,controls:0,checks:0,fit:fit,avoiding:[],fitControls:fit,encoding:encoding,seed:5,profileSHA256:nil,fitSHA256:nil,predict:predict)
        throw WorkError("A refinement chart was designed without a shared control.")
    }catch let e as WorkError where e.message.contains("shared controls"){}
    print("Verified refinement regions, evidence that proposes patches only from unseen readings, and a chart of \(new.count) unprinted recipes spread through three regions with four shared controls.")
}

func verifyRoundPrecision(in output:URL)throws {
    let root=output.appendingPathComponent("Mixed precision "+UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    let columns=["SAMPLE_ID"]+rgbFields+labFields+["SPEC_410","SPEC_420"]
    func write(_ name:String,_ values:[[String]])throws->URL{
        let text=["CTI3","DEVICE_CLASS OUTPUT","COLOR_REP RGB_LAB","NUMBER_OF_FIELDS \(columns.count)","BEGIN_DATA_FORMAT",columns.joined(separator:" "),"END_DATA_FORMAT","NUMBER_OF_SETS \(values.count)","BEGIN_DATA"]+values.map{$0.joined(separator:" ")}+["END_DATA",""]
        let url=root.appendingPathComponent(name);try text.joined(separator:"\n").write(to:url,atomically:true,encoding:.utf8);return url
    }
    let a=["A1","50","0","0","40","12","4","0.0100","0.2000"],black=["A2","0","0","0","6","0","0","0.0040","0.0050"]
    let b=["B1","40.9","0","0","32","10","3","0.0090","0.1800"],control=["B2","50.1960784314","0","0","42","11","5","0.0180","0.2100"]
    var contributor=a;contributor[4]="39"
    let before=try write("old-fit.ti3",[a,black]),round=try write("new-round.ti3",[b,control]),unaveraged=try write("old-repeat.ti3",[contributor])
    let old=try WorkTable.read(before)[0],add=try WorkTable.read(round)[0],eight=PatchPrecision(rasterBits:8),sixteen=PatchPrecision(rasterBits:16)
    let plan=PatchPlan(roles:[.fit,.control],precision:sixteen),added=try CompatibleRound(base:old,round:add,plan:plan,baselinePrecision:eight)
    let icc=root.appendingPathComponent("test.icc")
    guard let data=CGColorSpace(name:CGColorSpace.sRGB)?.copyICCData() else{throw WorkError("Missing ICC test fixture.")}
    try (data as Data).write(to:icc)
    let digest=try OpenWork.stream(icc).digest
    let (fitURL,receiptURL,receipt)=try added.write(baseURL:before,roundURL:round,directory:root.appendingPathComponent("Merged"),profileSHA:digest,condition:"Test jobs",mode:"M1",decision:"Matching test control")
    let final=try WorkTable.read(fitURL)[0],map=ColumnMap.standard(final)!,samples=try map.samples(final)
    guard abs(samples[0].rgb[0]-128.0/255)<1e-11,abs(samples[2].rgb[0]-sixteen.delivered(0.409))<1e-11,
          final.rows[0].suffix(2)==a.suffix(2),final.rows[2].suffix(2)==b.suffix(2),receipt.baselinePrecision==eight,receipt.addedPrecision==sixteen,receipt.roundRoles==[.fit,.control],
          (try OpenWork.stream(before).digest)==old.sourceDigest,(try OpenWork.stream(round).digest)==add.sourceDigest else{throw WorkError("Mixed-depth refinement changed a source or lost the physical RGB coordinates.")}
    var work=OpenWork(record:WorkRecord(name:"Mixed-depth refinement fixture"))
    let baseline=work.add(before),raw=work.add(round),repeats=work.add(unaveraged),prior=work.add(icc),refined=work.add(icc),fit=work.add(fitURL),log=work.add(receiptURL)
    work.record.roundMerges=[fit.id.uuidString:receipt]
    work.record.candidateFits=[
        prior.id.uuidString:CandidateFitRecord(source:repeats.id,actual:baseline.id,chartSHA256:nil,manifestSHA256:nil,conditionSHA256:nil,precision:eight,fitCount:2,holdoutCount:0,controlCount:0,chart:nil,manifest:nil,unaveraged:repeats.id),
        refined.id.uuidString:CandidateFitRecord(source:fit.id,actual:fit.id,chartSHA256:nil,manifestSHA256:nil,conditionSHA256:nil,precision:PatchPrecision(),fitCount:3,holdoutCount:0,controlCount:0,chart:nil,manifest:nil)]
    work.depend(fit,on:[baseline,raw,prior,log]);work.depend(prior,on:[baseline,repeats]);work.depend(refined,on:[fit])
    let package=root.appendingPathComponent("Test.lightpresswork")
    try work.selection([refined.id],includeComparison:false).keep(to:package,staging:root.appendingPathComponent(".stage"),progress:Progress())
    var restored=try OpenWork.package(package)
    var different=control;different[4]="44"
    let check=try write("new-labels.ti3",[a,b,control,contributor,different])
    let evidence=restored.add(check),table=try WorkTable.read(check)[0]
    let origin=PatchOrigin(kind:.separate,reference:"Fixture later job")
    restored.record.evidenceOrigins=[refined.id.uuidString+"/"+evidence.id.uuidString+"/0":origin]
    let classification=try restored.patchEvidence(profile:refined,icc:WorkICC(icc),evidence:evidence,table:table,index:0,mapping:map)
    guard classification.populations==[.fit,.fit,.control,.fit,.familiar],classification.independentControls.isEmpty else{
        throw WorkError("A restored refinement mislabeled an original fitting observation, averaged contributor, shared control or fresh familiar recipe: "+classification.populations.map(\.rawValue).joined(separator:", "))
    }
    // The merged fit's header records no mode; its merge receipt does.
    let merged=restored.record.measurementMode(of:restored.record.files.first{$0.id==fit.id},table:nil)
    guard merged=="M1" else{throw WorkError("The restored refinement's mode, expected M1 from its merge record, got \(merged ?? "none").")}
    let other=root.appendingPathComponent("new-labels-M2.ti3")
    try (try String(contentsOf:check,encoding:.utf8)).replacingOccurrences(of:"COLOR_REP RGB_LAB\n",with:"COLOR_REP RGB_LAB\nMEASUREMENT_CONDITION M2\n").write(to:other,atomically:true,encoding:.utf8)
    let otherTable=try WorkTable.read(other)[0]
    guard ChartAcquisition.declaredMode(otherTable)=="M2" else{throw WorkError("The M2 copy of the check readings declares \(ChartAcquisition.declaredMode(otherTable) ?? "no mode"), expected M2.")}
    let otherFile=restored.add(other),m2=try restored.patchEvidence(profile:refined,icc:WorkICC(icc),evidence:otherFile,table:otherTable,index:0,mapping:map)
    guard m2.populations==Array(repeating:.mismatch,count:otherTable.rows.count) else{
        throw WorkError("Readings in M2 checked against a refinement merged in M1, expected every row \(PatchPopulation.mismatch.rawValue), got "+m2.populations.map(\.rawValue).joined(separator:", "))
    }
    different[1]="50"
    var new=table;new.rows=[different]
    let precise=try PatchEvidence.classify(table:new,mapping:map,plan:PatchPlan(roles:[.holdout],precision:sixteen),fit:final,fitPlan:nil,raw:nil,rawPlan:nil,origin:origin,entireFit:false,roundInputs:restored.mergedFitInputs(fit))
    guard precise.populations==[.fresh] else{throw WorkError("A 16-bit mid-code was conflated with a previously printed 8-bit recipe.")}
    print("Verified mixed-depth refinement RGB, immutable spectra, restored pre-average contributors, reserved controls and 16-bit recipe novelty.")
}
