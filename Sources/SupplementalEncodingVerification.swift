import Foundation

func verifySupplementalEncoding(in folder:URL)throws {
    func check(_ valid:Bool,_ name:String)throws{if !valid{throw WorkError("Supplemental encoding verification: "+name)}}
    let eight=TargetEncoding(flags:["-t"]),sixteen=TargetEncoding(flags:["-T"])
    let nominal=[0.5,0.5,0.5],actual=Array(repeating:128.0/255,count:3)
    let prior=PriorDeviceRecipes([nominal],precision:PatchPrecision(rasterBits:8))
    let verification=try SupplementalTarget.verification(newCount:1,controls:1,fit:prior.occupied,avoiding:[],fitControls:prior.controls,encoding:sixteen,seed:1,profileSHA256:nil,fitSHA256:nil)
    try check(verification.patches.last?.rgb==actual,"16-bit shared control reproduces the fitted 8-bit midpoint")
    let high=Array(repeating:32768.0/65535,count:3)
    try check(eight.reproducible(high)==nil && sixteen.reproducible(high)==high,"high-bit step must not silently round to 8 bits")
    let textRounded=Array(repeating:50.196/100,count:3)
    try check(eight.reproducible(textRounded)==actual,"Argyll's printed decimal representation")
    let ambiguous=PriorDeviceRecipes([nominal,[0,0,0]],precision:PatchPrecision())
    try check(ambiguous.controls==[[0,0,0]] && ambiguous.occupied.contains(actual),"unknown raster cannot label a nominal midpoint an exact control")
    do{_=try SupplementalTarget.local(selected:[high],neighbors:[],training:false,fitControls:[],encoding:eight,profileSHA256:nil,fitSHA256:nil)
        throw WorkError("Accepted unrepresentable selected proof pixel.")
    }catch let e as WorkError where e.message.contains("16-bit TIFF"){}
    do{_=try SupplementalTarget.verification(newCount:1,controls:1,fit:[high],avoiding:[],encoding:eight,seed:1,profileSHA256:nil,fitSHA256:nil)
        throw WorkError("Replaced original high-bit control with an 8-bit neighbor.")
    }catch let e as WorkError where e.message.contains("reproducible as shared controls"){}
    let first=validationCandidate(799).map{Double($0)/255}
    let nearby=first.map{v in v==1 ? v-1/65535:v+1/65535}
    let allowed=try SupplementalTarget.verification(newCount:1,controls:0,fit:[],avoiding:[nearby],encoding:eight,seed:799,profileSHA256:nil,fitSHA256:nil)
    let excluded=try SupplementalTarget.verification(newCount:1,controls:0,fit:[],avoiding:[first],encoding:eight,seed:799,profileSHA256:nil,fitSHA256:nil)
    try check(allowed.patches[0].rgb==first && excluded.patches[0].rgb != first,"new-color exclusions use the previously delivered recipe")
    for flag in ["-K","-I"] {
        do{try SupplementalChartDialog.checkCalibration([],commands:[["/opt/homebrew/bin/printtarg",flag,"unchanged.cal","target"]],chartName:"target")
            throw WorkError("An externally calibrated chart reached ordinary generation.")
        }catch let e as WorkError where e.message.contains("externally") || e.message.contains("external channel calibration"){}
    }
    do{try SupplementalChartDialog.checkCalibration([WorkTable(kind:"CTI3"),WorkTable(kind:"CAL")]);throw WorkError("Embedded calibration ignored.")}
    catch let e as WorkError where e.message.contains("external channel calibration"){}
    let job=SupplementalTarget(purpose:.characterization,profileSHA256:nil,fitSHA256:nil,patches:[nominal,[0,0,0],[1,1,1]].map{.init(rgb:$0,role:"build")})
    for bits in [8,16] {
        let preset=TargetPreset(fields:["bits":"16","dpi":"45"],menus:["instrument":0,"format":bits==8 ? 1:0],rulerSpan:0,manualSpan:0,calibration:nil,plannerTotal:3,validation:0,repeats:0,boundary:0)
        let target=TargetExport(printCondition:[:],preset:preset,total:3,capacity:3,pages:1,width:210,fullLength:297,finalLength:297,scanSpan:297,
            across:false,argyll:false,flags:["-i3p",bits==8 ? "-t45":"-T45","-Q16","-M6"],supplemental:job)
        let destination=folder.appendingPathComponent("Earlier \(bits)-bit target")
        try target.write(to:destination)
        let design=try ChartAssets.designs(in:destination,project:UUID(),index:0)[0]
        let history=try SupplementalChartDialog.priorRecipes(design)
        try check(history.occupied.contains(bits==8 ? actual:high),"TI2 nominal midpoint interpreted with its own \(bits)-bit TIFF and preset")
    }
    print("Verified exact cross-depth shared controls, decimal TI2 tolerance, 8-bit diagnostic rejection, both calibrated-path flags and real 8/16-bit target rasters.")
}
