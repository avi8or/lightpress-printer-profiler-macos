import Foundation

/// Argyll quantizes reference values first. An undithered TIFF can impose a second rounding.
struct TargetEncoding {
    let referenceLevels:Int,outputLevels:Int
    init(flags:[String]) {
        let eight=flags.contains{$0.hasPrefix("-t")}
        let bits=flags.first(where:{$0.hasPrefix("-Q")}).flatMap{Int($0.dropFirst(2))} ?? (eight && !flags.contains("-D") ? 8:16)
        referenceLevels=(1<<min(16,max(1,bits)))-1
        outputLevels=eight && !flags.contains("-D") ? 255:65535
    }
    var distinctLevels:Int {min(referenceLevels,outputLevels)+1}
    func code(_ value:Double)->Int {
        let reference=(min(1,max(0,value))*Double(referenceLevels)).rounded()/Double(referenceLevels)
        return Int((reference*Double(outputLevels)).rounded())
    }
    func key(_ rgb:[Double])->Int {
        rgb.reduce(0){$0*(outputLevels+1)+code($1)}
    }
    func delivered(_ rgb:[Double])->[Double] {rgb.map{Double(code($0))/Double(outputLevels)}}
    func reproducible(_ rgb:[Double])->[Double]? {
        guard rgb.count==3,rgb.allSatisfy({$0.isFinite && (0...1).contains($0)}) else{return nil}
        let actual=delivered(rgb)
        // Argyll's text is rounded in percent units. This is below half a 16-bit device step.
        return zip(rgb,actual).allSatisfy{abs($0-$1)<=0.00051/100} ? actual:nil
    }
}

struct PriorDeviceRecipes {
    let occupied:[[Double]],controls:[[Double]]
    init(_ nominal:[[Double]],precision:PatchPrecision) {
        let values=nominal.map{$0.map(precision.delivered)}
        let eight=TargetEncoding(flags:["-t"]),sixteen=TargetEncoding(flags:["-T"])
        if precision.rasterBits==nil {
            // When a raster is unavailable both common output encodings remain possible.
            occupied=values+values.map(eight.delivered)+values.map(sixteen.delivered)
            controls=values.compactMap(eight.reproducible)
        }else{
            occupied=values
            controls=precision.dithered==true ? values.compactMap(eight.reproducible):values
        }
    }
}

struct SupplementalTarget:Codable {
    enum Purpose:String,Codable {case verification, diagnostic, characterization}
    struct Impression:Codable {
        let rgb:[Double],role:String
        /// On a chart made from wanted colors: the color's name, the values wanted, and the condition it was read
        /// under if it was read. Optional so that charts made before these existed still load.
        var name:String?,wanted:Lab?,condition:String?,suppliedByArtist:Bool?
    }
    let purpose:Purpose,profileSHA256:String?,fitSHA256:String?,patches:[Impression]
    var description:String {
        switch purpose {
        case .verification:return patches.contains{$0.wanted != nil} ? "Wanted colors chart":"Separate verification chart"
        case .diagnostic:return "Local diagnostic strip"
        case .characterization:return "Refinement chart"
        }
    }

    static func verification(newCount:Int,controls:Int,fit:[[Double]],avoiding:[[Double]],fitControls:[[Double]]?=nil,encoding:TargetEncoding,
                             seed:Int,profileSHA256:String?,fitSHA256:String?)throws->Self {
        guard (1...10000).contains(newCount),(0...1000).contains(controls) else{throw WorkError("Choose 1–10,000 new recipes and 0–1,000 shared controls.")}
        let levels=encoding.distinctLevels
        var occupied=Set((fit+avoiding).compactMap(encoding.reproducible).map(encoding.key))
        guard occupied.count+newCount<=levels*levels*levels else{throw WorkError("There are too few distinct device recipes at this precision.")}
        var unique=Set<Int>()
        let familiar=(fitControls ?? fit).compactMap(encoding.reproducible).filter{unique.insert(encoding.key($0)).inserted}
        guard controls<=familiar.count else{throw WorkError("Only \(familiar.count) distinct fit recipes are reproducible as shared controls at this output precision. Choose fewer controls or a higher-precision raster.")}
        var patches=[Impression](),cursor=0
        // Traverse a permutation of the 24-bit cube. The offset changes on each generated check.
        while patches.count<newCount && cursor<1<<24 {
            let v=validationCandidate((seed+cursor)&0xFFFFFF).map{Double($0)/255}
            cursor+=1
            if occupied.insert(encoding.key(v)).inserted {patches.append(Impression(rgb:encoding.delivered(v),role:"validation"))}
        }
        guard patches.count==newCount else{throw WorkError("Cannot find more unseen check colors at this precision.")}
        for index in 0..<controls {
            let v=familiar[index*familiar.count/controls]
            patches.append(Impression(rgb:encoding.delivered(v),role:"control"))
        }
        return Self(purpose:.verification,profileSHA256:profileSHA256,fitSHA256:fitSHA256,patches:patches)
    }

    static func local(selected:[[Double]],neighbors:[[Double]],training:Bool,fitControls:[[Double]],encoding:TargetEncoding,
                      profileSHA256:String?,fitSHA256:String?)throws->Self {
        guard !selected.isEmpty,(selected+neighbors+fitControls).allSatisfy({$0.count==3 && $0.allSatisfy{$0.isFinite && (0...1).contains($0)}}) else{
            throw WorkError("Select an RGB transition in the tagged image first.")
        }
        guard selected.allSatisfy({encoding.reproducible($0) != nil}) else{
            throw WorkError("Use a 16-bit TIFF to preserve the selected printer RGB recipes exactly.")
        }
        var seen=Set<Int>()
        let probes=(selected+neighbors).filter{seen.insert(encoding.key($0)).inserted}.map(encoding.delivered)
        var patches=probes.map{Impression(rgb:$0,role:training ? "build":"diagnostic")}
        // Repeat the selected transition on the strip so a local error can be compared with actual spread.
        var repeated=Set<Int>()
        for rgb in selected where repeated.insert(encoding.key(rgb)).inserted {patches.append(Impression(rgb:encoding.delivered(rgb),role:"control"))}
        if training {
            var shared=Set<Int>()
            let distinct=fitControls.compactMap(encoding.reproducible).filter{shared.insert(encoding.key($0)).inserted}
            guard !distinct.isEmpty else{throw WorkError("A local characterization round needs a reproducible shared control from the fitted data. Choose a higher-precision raster or a diagnostic strip.")}
            for i in 0..<min(3,distinct.count) {
                patches.append(Impression(rgb:encoding.delivered(distinct[i*distinct.count/min(3,distinct.count)]),role:"control"))
            }
        }
        return Self(purpose:training ? .characterization:.diagnostic,profileSHA256:profileSHA256,fitSHA256:fitSHA256,patches:patches)
    }
}
