import Foundation

/// A Finder-readable copy of the project. Every path it records is relative to its root, and files the project refers to elsewhere are copied in.
struct ProjectFolderExport {
    let source:URL
    let name:String
    let imports:[(URL,WorkRecord)]
    let targets:[URL]
    let revisions:[(name:String,url:URL)]
    /// Files the record names by absolute path; projectRecord gets each one's path in the export, in this order.
    var referenced:[URL]=[]
    let projectRecord:([URL],[String])throws->Data
    var missingReferences:[URL] {referenced.filter{!Self.regularMember($0,in:source)}}

    static func regularMember(_ url:URL,in folder:URL)->Bool {
        let base=folder.standardizedFileURL.path+"/",path=url.standardizedFileURL.path
        guard path.hasPrefix(base),!url.pathComponents.contains("..") else{return false}
        let root=folder.resolvingSymlinksInPath().standardizedFileURL
        let member=root.appendingPathComponent(String(path.dropFirst(base.count)))
        guard url.resolvingSymlinksInPath().standardizedFileURL.path==member.path,member.resolvingSymlinksInPath().standardizedFileURL.path==member.path else{return false}
        let flags=try? member.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
        return flags?.isRegularFile==true && flags?.isSymbolicLink==false
    }

    static func keepCurve(_ selected:URL,in folder:URL)throws->URL {
        let source=selected.resolvingSymlinksInPath()
        guard try source.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile==true else{throw WorkError("Choose a regular calibration file.")}
        let destination=folder.appendingPathComponent("Referenced files/"+UUID().uuidString+"/"+source.lastPathComponent)
        try copyTree(source,to:destination)
        return destination
    }

    private struct ImportedFiles:Codable {
        let libraryID:String
        let record:WorkRecord
        let paths:[String:String]
    }
    private struct Inventory:Codable {
        let imports:[ImportedFiles]
        let revisions:[String]
    }
    private func folderName(_ name:String)->String{
        let clean=name.replacingOccurrences(of:"/",with:"-").replacingOccurrences(of:":",with:"-").trimmingCharacters(in:.whitespacesAndNewlines)
        return clean.isEmpty || clean.hasPrefix(".") ? "Project":String(clean.prefix(120))
    }
    static func copyTree(_ original:URL,to destination:URL)throws {
        let fm=FileManager.default
        let keys:Set<URLResourceKey>=[.isDirectoryKey,.isSymbolicLinkKey,.isRegularFileKey]
        let flags=try original.resourceValues(forKeys:keys)
        guard flags.isSymbolicLink != true else{throw WorkError("Cannot export a symbolic link: "+original.lastPathComponent)}
        if flags.isDirectory==true{
            try fm.createDirectory(at:destination,withIntermediateDirectories:true)
            for child in try fm.contentsOfDirectory(at:original,includingPropertiesForKeys:Array(keys)){
                try copyTree(child,to:destination.appendingPathComponent(child.lastPathComponent))
            }
        }else if flags.isRegularFile==true{
            try fm.createDirectory(at:destination.deletingLastPathComponent(),withIntermediateDirectories:true)
            try fm.copyItem(at:original,to:destination)
        }else{throw WorkError("Cannot copy "+original.lastPathComponent)}
    }
    func write(in parent:URL)throws->URL {
        let fm=FileManager.default
        let parent=parent.resolvingSymlinksInPath().standardizedFileURL
        for source in [source]+targets+imports.map({$0.0}){
            let path=source.resolvingSymlinksInPath().standardizedFileURL.path
            guard parent.path != path && !parent.path.hasPrefix(path+"/") else{throw WorkError("Choose a destination outside the folders being exported.")}
        }
        let staging=parent.appendingPathComponent(".lightpress-export-"+UUID().uuidString)
        try fm.createDirectory(at:staging,withIntermediateDirectories:false)
        defer{try? fm.removeItem(at:staging)}
        for file in try fm.contentsOfDirectory(at:source,includingPropertiesForKeys:nil) where !["project.json",".restored-targets","Referenced files"].contains(file.lastPathComponent) {
            try Self.copyTree(file,to:staging.appendingPathComponent(file.lastPathComponent))
        }
        var copies=[URL:URL](),linked=[ImportedFiles]()
        for (index,entry) in imports.enumerated(){
            let (package,record)=entry,work=try OpenWork.package(package)
            var paths=[String:String]()
            let prefix="Imports/"+String(index+1)+" - "+folderName(record.name)+"/"
            for file in work.record.files{
                let parts=file.path.components(separatedBy:"/")
                guard parts.allSatisfy({!$0.isEmpty && $0 != "." && $0 != ".."}) else{throw WorkError("Invalid imported path: "+file.path)}
                var path=prefix+file.path
                if fm.fileExists(atPath:staging.appendingPathComponent(path).path){path="Additional copies/"+file.id.uuidString+"/"+file.name}
                let original=try work.url(file),destination=staging.appendingPathComponent(path)
                try Self.copyTree(original,to:destination)
                copies[original.standardizedFileURL]=destination
                paths[file.id.uuidString]=path
            }
            linked.append(ImportedFiles(libraryID:package.deletingPathExtension().lastPathComponent,record:work.record,paths:paths))
        }
        var targetPaths=[URL]()
        for (index,target) in targets.enumerated(){
            let relative="Generated targets/"+String(index+1)+" - "+folderName(target.lastPathComponent)
            try Self.copyTree(target,to:staging.appendingPathComponent(relative))
            targetPaths.append(URL(string:relative.addingPercentEncoding(withAllowedCharacters:.urlPathAllowed)!)!)
        }
        var profilePaths=[String]()
        for (index,revision) in revisions.enumerated(){
            guard revision.name==(revision.name as NSString).lastPathComponent else{throw WorkError("Invalid ICC revision filename.")}
            let path="ICC profiles/r"+String(index+1)+"/"+revision.name,destination=staging.appendingPathComponent(path)
            try fm.createDirectory(at:destination.deletingLastPathComponent(),withIntermediateDirectories:true)
            let original=copies[revision.url.standardizedFileURL] ?? revision.url
            try Self.copyTree(original,to:destination)
            profilePaths.append(path)
        }
        var referencedPaths=[String]()
        for url in referenced {
            let relative="Referenced files/"+UUID().uuidString+"/"+url.lastPathComponent
            if Self.regularMember(url,in:source) {try Self.copyTree(url,to:staging.appendingPathComponent(relative))}
            referencedPaths.append(relative)
        }
        let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        try encoder.encode(Inventory(imports:linked,revisions:profilePaths)).write(to:staging.appendingPathComponent("Project files.json"))
        try projectRecord(targetPaths,referencedPaths).write(to:staging.appendingPathComponent("project.json"))
        let base=folderName(name)
        var suffix=1
        while true{
            let dest=parent.appendingPathComponent(suffix==1 ? base:base+" ("+String(suffix)+")")
            do{try fm.moveItem(at:staging,to:dest);return dest}
            catch{guard fm.fileExists(atPath:dest.path) else{throw error};suffix+=1}
        }
    }
}

extension ProjectFolderExport {
    static func isExport(_ folder:URL)->Bool {
        FileManager.default.fileExists(atPath:folder.appendingPathComponent("Project files.json").path)
    }

    struct IncompleteChecks:LocalizedError {
        let files:[String]
        var errorDescription:String? {"Missing spot-check evidence: "+files.joined(separator:", ")}
    }
    static func restore(_ folder:URL,in library:URL,recoverIncompleteChecks:Bool=false)throws->UUID {
        let fm=FileManager.default,root=folder.resolvingSymlinksInPath().standardizedFileURL
        func validName(_ name:String)->Bool {
            !name.isEmpty && name != "." && name != ".." && !name.contains("/")
        }
        func member(_ path:String)throws->URL {
            guard path.components(separatedBy:"/").allSatisfy(validName) else{throw WorkError("Invalid project path: "+path)}
            let url=root.appendingPathComponent(path)
            guard url.path==url.resolvingSymlinksInPath().standardizedFileURL.path else{throw WorkError("Project files must be inside the exported folder: "+path)}
            return url
        }
        let decoder=JSONDecoder()
        var project=try decoder.decode(ProfileProject.self,from:Data(contentsOf:member("project.json")))
        let inventory=try decoder.decode(Inventory.self,from:Data(contentsOf:member("Project files.json")))
        guard (0..<10).contains(project.stage),[5,6].contains(project.baseline.count),project.selected>=0,
              inventory.revisions.count==project.revisions.count,(project.spotChecks ?? []).allSatisfy({validName($0.file)}) else{throw WorkError("The exported project record is incomplete.")}
        let destination=library.appendingPathComponent(project.id.uuidString),kept=library.appendingPathComponent("Kept")
        guard !fm.fileExists(atPath:destination.path) else{throw WorkError("This project is already in the Library. Open it from the Projects page.")}
        let stage=library.appendingPathComponent(".restore-"+UUID().uuidString),local=stage.appendingPathComponent("Project")
        try fm.createDirectory(at:local,withIntermediateDirectories:true)
        defer{try? fm.removeItem(at:stage)}
        for name in ["Files","scan.json","Spot checks"] where fm.fileExists(atPath:root.appendingPathComponent(name).path){
            try copyTree(member(name),to:local.appendingPathComponent(name))
        }
        let missing=(project.spotChecks ?? []).map(\.file).filter{!regularMember(local.appendingPathComponent("Spot checks/"+$0),in:local)}
        if !missing.isEmpty && !recoverIncompleteChecks {throw IncompleteChecks(files:missing)}
        if fm.fileExists(atPath:local.appendingPathComponent("scan.json").path){
            _=try decoder.decode(ProjectScan.self,from:Data(contentsOf:local.appendingPathComponent("scan.json")))
        }
        let direct=(project.chart.map{[$0.target]+$0.sessions.map(\.file)} ?? [])+(project.extraReadings ?? [])+(project.chartCompanions ?? [])
        for file in direct {
            guard validName(file.name),try OpenWork.stream(OpenWork.member(file,local)).digest==file.digest else{throw WorkError("Invalid project measurement or target: "+file.path)}
        }
        var packages=[URL]()
        for entry in inventory.imports {
            guard validName(entry.libraryID),entry.record.project==project.id else{throw WorkError("Invalid linked import in the project inventory.")}
            let package=stage.appendingPathComponent(entry.libraryID+".lightpresswork")
            try fm.createDirectory(at:package,withIntermediateDirectories:false)
            for file in entry.record.files {
                guard validName(file.name),let path=entry.paths[file.id.uuidString] else{throw WorkError("Missing imported file: "+file.path)}
                let source=try member(path),dest=OpenWork.member(file,package)
                guard try source.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile==true else{throw WorkError("Missing exported file: "+path)}
                try fm.createDirectory(at:dest.deletingLastPathComponent(),withIntermediateDirectories:true)
                try fm.copyItem(at:source,to:dest)
            }
            try JSONEncoder().encode(entry.record).write(to:package.appendingPathComponent("work.json"))
            _=try OpenWork.package(package)
            packages.append(package)
        }
        for (revision,path) in zip(project.revisions,inventory.revisions){
            guard validName(revision.name) else{throw WorkError("Invalid ICC revision filename.")}
            let profile=try member(path)
            if let id=revision.keptWork,let occurrence=revision.occurrence {
                let linked=stage.appendingPathComponent(id.uuidString+".lightpresswork/Files/"+occurrence.uuidString+"/"+revision.name)
                guard try OpenWork.stream(linked).digest==OpenWork.stream(profile).digest else{throw WorkError("Linked ICC revision differs from "+path)}
            }else{
                let dir=local.appendingPathComponent("Revisions/"+revision.id.uuidString)
                try fm.createDirectory(at:dir,withIntermediateDirectories:true)
                try fm.copyItem(at:profile,to:dir.appendingPathComponent(revision.name))
            }
        }
        project.targets=try project.targets.enumerated().map{index,url in
            let source=try member(url.path),prefix=String(index+1)+" - "
            let name=source.lastPathComponent
            let original=name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)):name
            guard validName(original) else{throw WorkError("Invalid generated target name.")}
            let relative=".restored-targets/"+String(index)+"/"+original
            try copyTree(source,to:local.appendingPathComponent(relative))
            return destination.appendingPathComponent(relative)
        }
        if let cal=project.layout?.calibration {
            let name=(cal as NSString).lastPathComponent
            guard validName(name) else{throw WorkError("Invalid calibration filename.")}
            let portable=cal.hasPrefix("Referenced files/") && cal.components(separatedBy:"/").allSatisfy(validName)
            let relative=portable ? cal:"Referenced files/"+UUID().uuidString+"/"+name
            if !cal.hasPrefix("/"),let original=try? member(cal),regularMember(original,in:root) {
                try copyTree(original,to:local.appendingPathComponent(relative))
                guard regularMember(local.appendingPathComponent(relative),in:local) else{throw WorkError("Could not restore "+name)}
            }
            project.layout?.calibration=destination.appendingPathComponent(relative).path
        }
        try JSONEncoder().encode(project).write(to:local.appendingPathComponent("project.json"))
        try fm.createDirectory(at:kept,withIntermediateDirectories:true)
        var installed=[URL]()
        do {
            for package in packages {
                let target=kept.appendingPathComponent(package.lastPathComponent)
                try fm.moveItem(at:package,to:target);installed.append(target)
            }
            try fm.moveItem(at:local,to:destination)
        }catch{
            for url in installed{try? fm.removeItem(at:url)}
            throw error
        }
        return project.id
    }
}
