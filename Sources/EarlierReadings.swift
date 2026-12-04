import Foundation

/// The patches two sets of chart readings have in common, paired by delivered RGB recipe when precision is known or by RGB rounded to 0.1%, with how far each has
/// moved. The charts need not be the same: a later target that repeats some of an earlier one's recipes is the case
/// this serves. A recipe printed more than once on a chart is taken as the mean of its readings there.
struct SharedPatches {
    struct Pair:Equatable,Codable {
        /// Where the patch is on the newer chart.
        let name:String,rgb:[Double],earlier:Lab,now:Lab,difference:Double
        let earlierMembers:[String],nowMembers:[String]
    }
    /// Largest difference first.
    let pairs:[Pair]
    let median:Double,p95:Double

    let matching:String
    init?(now:WorkTable,earlier:WorkTable,nowPrecision:PatchPrecision?=nil,earlierPrecision:PatchPrecision?=nil) {
        let exact=nowPrecision != nil && earlierPrecision != nil
        matching=exact ? "Exact delivered device codes":"Approximate RGB groups (nearest 0.1% per channel)"
        func recipes(_ table:WorkTable,_ precision:PatchPrecision?)->[[Int]:(name:String,rgb:[Double],lab:Lab,members:[String])]? {
            guard let map=ColumnMap.standard(table),map.device.count==3,let samples=try? map.samples(table) else{return nil}
            let place=table.fields.firstIndex(of:"SAMPLE_LOC") ?? table.fields.firstIndex(of:"SAMPLE_ID")
            var found=[[Int]:(name:String,rgb:[Double],labs:[Lab],members:[String])]()
            for (index,sample) in samples.enumerated() {
                let name=place.map{table.rows[index][$0]} ?? String(index+1)
                let key=exact ? precision!.recipe(sample.rgb):sample.rgb.map{Int(($0*1000).rounded())}
                found[key,default:(name,sample.rgb,[],[])].labs.append(sample.lab)
                found[key]?.members.append(name+" ("+sample.rgb.map{String(format:"%.6f",$0*100)}.joined(separator:" ")+")")
            }
            return found.mapValues{entry in
                let count=Double(entry.labs.count)
                return (entry.name,entry.rgb,Lab(l:entry.labs.map(\.l).reduce(0,+)/count,a:entry.labs.map(\.a).reduce(0,+)/count,b:entry.labs.map(\.b).reduce(0,+)/count),entry.members)
            }
        }
        guard let new=recipes(now,nowPrecision),let old=recipes(earlier,earlierPrecision) else{return nil}
        let shared=new.compactMap{key,patch in old[key].map{Pair(name:patch.name,rgb:patch.rgb,earlier:$0.lab,now:patch.lab,difference:workDE00($0.lab,patch.lab),earlierMembers:$0.members,nowMembers:patch.members)}}
        guard !shared.isEmpty else{return nil}
        pairs=shared.sorted{$0.difference==$1.difference ? $0.name.localizedStandardCompare($1.name) == .orderedAscending:$0.difference>$1.difference}
        let rising=pairs.map(\.difference).sorted(),count=rising.count
        median=count%2==1 ? rising[count/2]:(rising[count/2-1]+rising[count/2])/2
        p95=rising[min(count-1,Int((Double(count)*0.95).rounded(.up))-1)]
    }
    /// The comparison in a line. `conditions` are the two sets' measurement conditions, when each records one.
    func summary(conditions:(now:String?,earlier:String?))->String {
        let largest=pairs[0]
        var line=(pairs.count==1 ? "1 shared patch":"\(pairs.count.formatted()) shared patches")
            + String(format:" · median %.1f ΔE00 · 95%% within %.1f · largest %.1f (%@)",median,p95,largest.difference,largest.name)
        if let now=conditions.now,let earlier=conditions.earlier,now != earlier {
            line+=" · These were read as \(now) and the earlier ones as \(earlier)."
        }
        return line
    }
}

struct DriftComparisonReceipt:Codable {
    struct Input:Codable {
        let name:String,occurrence:UUID,sha256:String,condition:String?,precision:PatchPrecision?,attempt:AcquisitionAttempt?,printJob:PrintJobSnapshot?
    }
    let date:Date,inputs:[Input],matching:String,summary:String,pairs:[SharedPatches.Pair]
    var simulated:Bool
}
