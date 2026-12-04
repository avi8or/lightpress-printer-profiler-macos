import Foundation

func verifyRefinedAndImageCandidates(baseline:CandidateBuild,reference:URL,in root:URL)throws {
    let raw=baseline.folder.deletingLastPathComponent().appendingPathComponent("sampled-raw.ti3")
    let measured=try WorkTable.read(raw)[0],original=try WorkTable.read(baseline.fittedReadings)[0]
    let held=baseline.plan.roles.indices.filter{baseline.plan.roles[$0] == .holdout}
    let shared=Array(baseline.plan.roles.indices.filter{baseline.plan.roles[$0] == .fit}.prefix(3))
    let indices=(held+shared).sorted(),roundInput=root.appendingPathComponent("refinement-test.ti3")
    try PatchPlan.writeSubset(raw,rows:Set(indices),to:roundInput)
    let next=try WorkTable.read(roundInput)[0],roles=indices.map{shared.contains($0) ? ChartPatchRole.control:.fit}
    let joined=try CompatibleRound(base:original,round:next,plan:PatchPlan(roles:roles),baselinePrecision:baseline.plan.precision)
    let sha=try OpenWork.stream(baseline.profile).digest,fitHash=try OpenWork.stream(baseline.fittedReadings).digest
    let (newFit,_,receipt)=try joined.write(baseURL:baseline.fittedReadings,roundURL:roundInput,directory:root.appendingPathComponent("Merged round"),
        profileSHA:sha,condition:"Disposable same-condition fixture",mode:ChartAcquisition.declaredMode(measured) ?? "M1",decision:"Three copied fixture controls have zero spread.")
    let refined=try CandidateBuild(newFit,reference:reference,matte:true,name:"Disposable refined printer model",folder:root.appendingPathComponent("Refinement candidate"))
    guard let embedded=try WorkICC(refined.profile).training,let target=try WorkTable.read(embedded).first,
          target.rows.count==original.rows.count+held.count,receipt.addedRows==held.count,
          try OpenWork.stream(refined.fittedReadings).digest==receipt.inputSHA256,
          try OpenWork.stream(baseline.profile).digest==sha else{throw WorkError("Refinement did not preserve the original and fit the recorded additional rows.")}
    try verifyImageMapping(root:root)
    let assets=root.appendingPathComponent("image-mapping"),image=assets.appendingPathComponent("test.tif"),tag=assets.appendingPathComponent("tag.icc")
    let baselineFile=WorkFile(id:UUID(),path:"Candidate.icc",digest:sha),imageFile=WorkFile(id:UUID(),path:image.lastPathComponent,digest:try OpenWork.stream(image).digest)
    let experiment=MappingExperiment(name:"Tagged image gamut verification",baseline:baselineFile,expectedFitDigest:fitHash,image:imageFile,imageURL:image)
    let rendered=try CandidateBuild(baseline.fittedReadings,reference:tag,matte:true,name:experiment.name,folder:root.appendingPathComponent("Image-specific ICC"),mapping:experiment)
    guard try OpenWork.stream(rendered.fittedReadings).digest==fitHash,rendered.mappingFiles.contains(where:{$0.pathExtension=="gam"}) else{throw WorkError("Image gamut candidate did not preserve fit identity.")}
    print("Verified a new high-quality local-refinement ICC with \(held.count) fixture additions and three shared controls, and a same-fit image-gamut ICC. The original \(original.rows.count)-patch fit and ICC hashes were preserved.")
}
