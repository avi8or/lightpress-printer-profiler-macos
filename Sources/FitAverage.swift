import Foundation

struct FitAverage {
    let contributors:URL,log:URL,receipt:URL,deviceInput:URL
    let count:Int
    init(contributors:URL,precision:PatchPrecision,output:URL)throws {
        self.contributors=contributors
        let folder=output.deletingLastPathComponent()
        guard let table=try WorkTable.read(contributors).first,let map=ColumnMap.standard(table),map.device.count==3 else{throw WorkError("Averaging requires an RGB printer TI3.")}
        let samples=try map.samples(table)
        let groups=Dictionary(grouping:samples.indices){precision.recipe(samples[$0].rgb)}
        guard groups.count<samples.count else{throw WorkError("There are no repeated fit-eligible recipes to average.")}
        let input:URL
        if precision != PatchPrecision(){
            input=folder.appendingPathComponent("average-device-input.ti3")
            try PatchPlan.writeSubset(contributors,rows:Set(samples.indices),to:input,devicePrecision:precision)
        }else{input=contributors}
        deviceInput=input
        log=folder.appendingPathComponent("average.log");receipt=folder.appendingPathComponent("average.json")
        let tool=try argyllTool("average"),task=Process(),args=["-v",input.lastPathComponent,output.lastPathComponent]
        try Data((tool.path+" "+args.joined(separator:" ")+"\n").utf8).write(to:log,options:.withoutOverwriting)
        let handle=try FileHandle(forWritingTo:log);defer{try? handle.close()};try handle.seekToEnd()
        task.executableURL=tool;task.arguments=args;task.standardOutput=handle;task.standardError=handle;task.currentDirectoryURL=folder
        try task.run();task.waitUntilExit()
        guard task.terminationStatus==0,let averaged=try WorkTable.read(output).first,averaged.rows.count==groups.count,
              averaged.fields.filter({$0.hasPrefix("SPEC_")})==table.fields.filter({$0.hasPrefix("SPEC_")}) else{throw WorkError("The averaged output differs from the expected recipes or spectral fields. See "+log.path)}
        count=averaged.rows.count
        let ids=table.fields.firstIndex(of:"SAMPLE_ID")
        let repeats=groups.values.filter{$0.count>1}.sorted{$0[0]<$1[0]}.map{ indices->[String:Any] in
            ["deviceRGB":samples[indices[0]].rgb.map(precision.delivered),"inputRows":indices.map{$0+1},"sampleIDs":indices.map{i in ids.map{table.rows[i][$0]} ?? String(i+1)}]
        }
        let info:[String:Any]=["inputSHA256":try OpenWork.stream(input).digest,"contributorsSHA256":try OpenWork.stream(contributors).digest,"averagedSHA256":try OpenWork.stream(output).digest,"observations":samples.count,"recipes":count,"repeatedRecipes":repeats,"executable":tool.path,"arguments":args]
        try JSONSerialization.data(withJSONObject:info,options:[.prettyPrinted,.sortedKeys]).write(to:receipt,options:.atomic)
    }
}
