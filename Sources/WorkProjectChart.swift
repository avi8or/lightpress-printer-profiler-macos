import Foundation

struct ProjectChart:Codable,Equatable {
    struct Session:Codable,Equatable {
        let file:WorkFile
        let count:Int
    }
    let target:WorkFile
    let count:Int
    var sessions=[Session]()
    var complete:Bool { sessions.last?.count==count }

    init(file:WorkFile,chart:WorkTable)throws {
        guard chart.kind=="CTI2",let id=chart.fields.firstIndex(of:"SAMPLE_ID"),
              let rgb=chart.indices(rgbFields),!chart.rows.isEmpty,
              Set(chart.rows.map{$0[id]}).count==chart.rows.count,
              chart.rows.allSatisfy({chart.values($0,rgb)?.allSatisfy{(0...100).contains($0)}==true})
        else {throw WorkError("Choose an RGB .ti2 target with unique patch IDs and RGB recipes.")}
        target=file;count=chart.rows.count
    }

    mutating func importReadings(_ file:WorkFile,table:WorkTable,folder:URL)throws {
        guard let chart=try WorkTable.read(OpenWork.member(target,folder),indexOnly:true).first,
              chart.sourceDigest==target.digest else{throw WorkError("The saved target has changed.")}
        try Self.check(table,against:chart)
        sessions.append(Session(file:file,count:table.rows.count))
    }

    static func check(_ table:WorkTable,against chart:WorkTable?)throws {
        guard !table.rows.isEmpty,table.metadata["DEVICE_CLASS"]=="OUTPUT",let map=ColumnMap.standard(table),map.device.count==3 else {
            throw WorkError("Choose an RGB printer .ti3 with measured Lab or XYZ values.")
        }
        _=try map.samples(table)
        if let chart,!ChartMatch.assess(table,chart).verified {throw WorkError("These measurements do not match the selected target. Check the patch IDs, RGB recipes and chart locations.")}
    }
}

struct ProjectMeasurements {
    struct Input {
        let file:WorkFile,url:URL,table:WorkTable
        init(_ file:WorkFile,_ url:URL,indexOnly:Bool=false)throws {
            guard let table=try WorkTable.read(url,indexOnly:indexOnly).first,table.sourceDigest==file.digest else{throw WorkError(file.name+" has changed since import.")}
            self.file=file;self.url=url;self.table=table
        }
    }
    let target:Input?
    var sets=[Input](),issues=[String]()
    var selection:Input?
    var reference:(WorkFile,URL)?
    var patchFiles:[(WorkFile,URL)]=[]
    var rolesRequired=false
    var unfinishedScans=Set<String>()
    var key:String {target?.file.digest ?? "no-target"}
    /// Whether the chosen readings came from a stand-in. They can be reviewed like any others, and never built from.
    var simulated:Bool {selection?.table.simulated ?? false}
    var ready:Bool {
        selection.map{isComplete($0) && !$0.table.simulated} ?? false
    }
    func isComplete(_ input:Input)->Bool {
        if let hash=input.file.digest,unfinishedScans.contains(hash){return false}
        return target.map{$0.table.rows.count==input.table.rows.count} ?? true
    }
    mutating func include(_ file:WorkFile,_ url:URL) {
        guard !sets.contains(where:{$0.file.digest==file.digest}) else{return}
        do{
            let input=try Input(file,url)
            try ProjectChart.check(input.table,against:target?.table)
            sets.append(input)
        }catch{issues.append(file.name+" · "+error.localizedDescription)}
    }
    func work(for project:UUID)throws->OpenWork {
        guard let selection else{throw WorkError("Select a project measurement set.")}
        var work=OpenWork(record:WorkRecord(name:selection.file.name))
        for input in [target,selection].compactMap({$0}) {
            guard try OpenWork.stream(input.url).digest==input.file.digest else{throw WorkError(input.file.name+" has changed since import.")}
            work.record.files.append(input.file);work.urls[input.file.id]=input.url
        }
        if let reference {work.record.files.append(reference.0);work.urls[reference.0.id]=reference.1}
        if let target {
            for (file,url) in patchFiles where work.urls[file.id]==nil {
                work.record.files.append(file);work.urls[file.id]=url
            }
            work.depend(target.file,on:patchFiles.map{$0.0})
            if rolesRequired{work.record.requiredRoleTargets=[target.file.id]}
        }
        work.record.project=project;work.record.targets[selection.file.id.uuidString]=target?.file.id.uuidString
        work.record.selected=selection.file.id;work.record.mode="File"
        return work
    }
}
