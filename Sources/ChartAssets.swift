import Foundation
import CryptoKit

enum ChartAssets {
    static let sidecars:Set<String>=["patch-roles.csv","preset.json","print-condition.json","target-purpose.json","SHA256SUMS","Target.txt","commands.json","calibration.cal"]

    static func requiresRoles(_ names:[String])->Bool {
        names.contains("patch-roles.csv") || names.contains("target-purpose.json") ||
            names.contains("preset.json") && (names.contains("Target.txt") || names.contains("commands.json"))
    }

    static func printedPage(_ page:URL,for chart:URL)->Bool {
        guard ["tif","tiff","ps","eps"].contains(page.pathExtension.lowercased()) else{return false}
        let base=chart.deletingPathExtension().lastPathComponent,name=page.deletingPathExtension().lastPathComponent
        return name==base || (name.hasPrefix(base+"_") && Int(name.dropFirst(base.count+1)) != nil)
    }

    // The export location can change on restore. Bind occurrence IDs to the saved target index and contents.
    private static func occurrence(_ key:String)->UUID {
        let b=Array(SHA256.hash(data:Data(key.utf8)).prefix(16))
        return UUID(uuid:(b[0],b[1],b[2],b[3],b[4],b[5],b[6],b[7],b[8],b[9],b[10],b[11],b[12],b[13],b[14],b[15]))
    }

    static func designs(in folder:URL,project:UUID,index:Int)throws->[ImportedTargetDesign] {
        let fm=FileManager.default,sums=folder.appendingPathComponent("SHA256SUMS")
        let paths=try fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:[.isRegularFileKey],options:[.skipsHiddenFiles])
            .sorted{$0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending}
        var hashes=[String:String]()
        if ProjectFolderExport.regularMember(sums,in:folder) {
            for line in try String(contentsOf:sums,encoding:.utf8).split(whereSeparator:\.isNewline) {
                let fields=line.split(separator:" ",maxSplits:1,omittingEmptySubsequences:true)
                if fields.count==2 {hashes[String(fields[1]).trimmingCharacters(in:.whitespaces)]=String(fields[0])}
            }
        }
        func file(_ url:URL)throws->WorkFile {
            guard ProjectFolderExport.regularMember(url,in:folder) else{throw WorkError("Invalid chart attachment "+url.lastPathComponent)}
            let name=url.lastPathComponent
            let digest=try hashes[name] ?? OpenWork.stream(url).digest
            return WorkFile(id:occurrence("\(project)/\(index)/\(name)/\(digest)"),path:name,digest:digest)
        }
        let charts=paths.filter{$0.pathExtension.lowercased()=="ti2"}.sorted{left,right in
            if left.lastPathComponent=="target-full.ti2" {return right.lastPathComponent != left.lastPathComponent}
            if right.lastPathComponent=="target-full.ti2" {return false}
            return left.lastPathComponent.localizedStandardCompare(right.lastPathComponent) == .orderedAscending
        }
        return try charts.map{chart in
            let pages=paths.filter{printedPage($0,for:chart)}
            let assets=try (paths.filter{sidecars.contains($0.lastPathComponent)}+pages).map{(try file($0),$0)}
            return ImportedTargetDesign(file:try file(chart),url:chart,pages:pages,companions:assets,requiresRoles:true)
        }
    }

    static func copyCompanions(from chart:URL,to projectFolder:URL)throws->[WorkFile] {
        let fm=FileManager.default
        let urls=try fm.contentsOfDirectory(at:chart.deletingLastPathComponent(),includingPropertiesForKeys:[.isRegularFileKey],options:[.skipsHiddenFiles])
        guard requiresRoles(urls.map(\.lastPathComponent)) else{return []}
        var files=[WorkFile]()
        do {
            for url in urls where sidecars.contains(url.lastPathComponent) || printedPage(url,for:chart) {
                guard ProjectFolderExport.regularMember(url,in:chart.deletingLastPathComponent()) else{throw WorkError("Invalid chart attachment "+url.lastPathComponent)}
                var file=WorkFile(id:UUID(),path:url.lastPathComponent)
                let dest=OpenWork.member(file,projectFolder)
                try fm.createDirectory(at:dest.deletingLastPathComponent(),withIntermediateDirectories:true)
                files.append(file)
                try fm.copyItem(at:url,to:dest)
                file.digest=try OpenWork.stream(dest).digest;files[files.count-1]=file
            }
            return files
        }catch{remove(files,from:projectFolder);throw error}
    }

    static func remove(_ files:[WorkFile],from folder:URL) {
        for file in files {try? FileManager.default.removeItem(at:OpenWork.member(file,folder).deletingLastPathComponent())}
    }
}
