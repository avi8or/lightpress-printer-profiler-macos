import AppKit

enum SupplementalChartDialog {
    private static let instruments=[("3p","i1Pro 3 Plus"),("i1","i1Pro"),("CM","ColorMunki"),("SS","SpectroScan"),("20","DTP20"),("22","DTP22"),("41","DTP41"),("51","DTP51")]

    static func checkCalibration(_ tables:[WorkTable],preset:TargetPreset?=nil,commands:[[String]]=[],chartName:String?=nil)throws {
        let flags=commands.filter{line in
            (line.first as NSString?)?.lastPathComponent=="printtarg" && (chartName == nil || line.last==chartName)
        }.flatMap{$0.dropFirst()}
        guard (preset?.menus["cal"] ?? 0)==0,!tables.contains(where:{$0.kind=="CAL"}),
              !flags.contains(where:{$0.hasPrefix("-K") || $0.hasPrefix("-I")}) else{
            throw WorkError("This condition uses external channel calibration. Prepare the supplemental target with the original verified calibration file and its apply/embed or embed-only mode. Print through the recorded path and import that target and its readings.")
        }
    }
    static func priorRecipes(_ design:ImportedTargetDesign)throws->PriorDeviceRecipes {
        let tables=try WorkTable.read(design.url)
        guard let chart=tables.first,design.file.digest.map({$0==chart.sourceDigest}) ?? true,let rgb=chart.indices(rgbFields) else{throw WorkError("A registered RGB target differs from its saved record.")}
        var work=OpenWork(record:WorkRecord(name:design.file.name,files:[design.file]),urls:[design.file.id:design.url])
        for (file,url) in design.companions where work.urls[file.id]==nil{work.record.files.append(file);work.urls[file.id]=url}
        var companions=design.companions.map{$0.0}
        for url in design.pages where !work.urls.values.contains(url){companions.append(work.add(url))}
        work.depend(design.file,on:companions)
        if design.requiresRoles{work.record.requiredRoleTargets=[design.file.id]}
        let preset=try design.companions.first(where:{$0.0.name=="preset.json"}).map{try JSONDecoder().decode(TargetPreset.self,from:Data(contentsOf:$0.1))}
        let commands=try design.companions.first(where:{$0.0.name=="commands.json"}).map{try JSONDecoder().decode([[String]].self,from:Data(contentsOf:$0.1))} ?? []
        try checkCalibration(tables,preset:preset,commands:commands,chartName:design.url.deletingPathExtension().lastPathComponent)
        let precision=try work.patchPlan(design.file,table:chart,target:design.file).precision
        let nominal=try chart.rows.map{row->[Double] in
            guard let values=chart.values(row,rgb),values.allSatisfy({(0...100).contains($0)}) else{throw WorkError("Invalid device recipe in "+design.file.name)}
            return values.map{$0/100}
        }
        return PriorDeviceRecipes(nominal,precision:precision)
    }

    /// What a chart's recipes are chosen from: the fit's recipes, everything printed since, the raster's precision,
    /// and the hashes that tie the chart to its profile and fit.
    typealias Design=(_ fit:PriorDeviceRecipes,_ printed:[[Double]],_ encoding:TargetEncoding,_ profileSHA256:String,_ fitSHA256:String?)throws->SupplementalTarget

    /// `refinement` is given by a page that has already settled which recipes to print. The sheet then asks only
    /// how to lay the chart out, and the chart goes to `saved` without a place in Finder being asked for.
    /// `wanted` is the same for a chart of wanted colors, which is saved where the person chooses.
    static func present(inspector w:WorkInspector,profile:WorkFile,selected:[[Double]]?,preset:TargetPreset?,condition:[String:String],
                        earlier:[ImportedTargetDesign],refinement:(summary:String,design:Design)?=nil,wanted:(summary:String,design:Design)?=nil,saved:@escaping(URL)->Void)throws {
        let settled=refinement ?? wanted
        let profileHash=try OpenWork.stream(w.work.url(profile)).digest
        let input=w.file(w.work.record.buildInputs[profile.id.uuidString])
        let fitTables:[WorkTable]
        if let input{fitTables=try WorkTable.read(w.work.url(input))}
        else if let embedded=try w.profile(profile).training{fitTables=(try? WorkTable.read(embedded)) ?? []}
        else{fitTables=[]}
        try checkCalibration(fitTables,preset:preset)
        var nominal=[[Double]](),fitHash:String?
        if let table=fitTables.first,table.metadata["DEVICE_CLASS"]=="OUTPUT",let mapping=ColumnMap.standard(table),mapping.device.count==3{
            nominal=try mapping.samples(table).map(\.rgb);fitHash=table.sourceDigest
        }else if input != nil{throw WorkError("The candidate fit input is unreadable.")}
        let provenance=w.work.record.candidateFits?[profile.id.uuidString]
        let fit=PriorDeviceRecipes(nominal,precision:provenance?.precision ?? PatchPrecision())
        var previouslyPrinted=[[Double]]()
        var charts=earlier
        let rawID=provenance?.source ?? input?.id
        let joined=rawID.flatMap{w.work.record.joinedCuts?[$0.uuidString]}
        let assigned=rawID.flatMap{w.work.record.targets[$0.uuidString]}.flatMap(UUID.init(uuidString:))
        let associated=Set(([provenance?.chart,assigned]+(joined?.members.map{Optional($0.chart)} ?? [])).compactMap{$0})
        for id in associated {
            guard let chart=w.file(id),!charts.contains(where:{$0.file.digest != nil && $0.file.digest==chart.digest}) else{continue}
            try w.work.bindChartArtifacts(chart)
            let current=w.file(id) ?? chart
            let companions=try (current.dependencies ?? []).compactMap(w.file).map{($0,try w.work.url($0))}
            charts.append(ImportedTargetDesign(file:current,url:try w.work.url(current),pages:companions.filter{$0.0.isPage}.map{$0.1},companions:companions,
                requiresRoles:(w.work.record.requiredRoleTargets ?? []).contains(id)))
        }
        for design in charts {previouslyPrinted += try priorRecipes(design).occupied}
        let a=NSAlert(),device=NSPopUpButton(),depth=NSPopUpButton(),purpose=NSPopUpButton()
        a.messageText=refinement != nil ? "New refinement chart":wanted != nil ? "New chart from wanted colors":selected==nil ? "Generate a separate verification chart":"Generate a local patch strip"
        a.informativeText=settled?.summary ?? (selected==nil
            ? (nominal.isEmpty ? "This ICC has unknown fit ancestry. The chart can test a fresh print. Recipe novelty against the fit will remain unknown.":"New recipes avoid fitted and earlier target values at their recorded precision. Shared controls use fit recipes reproducible at the selected raster depth.")
            : "Prints the selected device recipes and nearby steps through the characterization bypass. Purpose sets what the readings are for. Diagnostic strip: they are compared with the profile’s predictions and join no fit. Local characterization: the strip also repeats fitted recipes as shared controls. For a profile built in a project it becomes the chart Print & inspect and Measure & review act on, and Refine can merge its readings into the profile’s measurements.")
        device.addItems(withTitles:instruments.map{$0.1})
        if let i=preset?.menus["instrument"],instruments.indices.contains(i){device.selectItem(at:i)}
        depth.addItems(withTitles:["16-bit TIFF","8-bit TIFF"]);depth.selectItem(at:selected==nil && preset?.menus["format"]==1 ? 1:0)
        let width=LiveTextField(string:preset?.fields["width"] ?? "210"),height=LiveTextField(string:preset?.fields["height"] ?? "297")
        let dpi=LiveTextField(string:preset?.fields["dpi"] ?? "100"),margin=LiveTextField(string:preset?.fields["margin"] ?? "6")
        let initialEncoding=TargetEncoding(flags:[depth.indexOfSelectedItem==0 ? "-T":"-t"])
        let available=Set(fit.controls.compactMap(initialEncoding.reproducible).map(initialEncoding.key)).count
        let newCount=LiveTextField(string:"12"),controls=LiveTextField(string:String(min(3,available)))
        purpose.addItems(withTitles:["Diagnostic strip","Local characterization"])
        var rows=[[NSView]]()
        if settled==nil {
            rows += selected==nil ? [[label("New recipes"),newCount],[label("Shared controls"),controls]]
                                  : [[label("Purpose"),purpose],[label("Selected positions"),label(String(selected!.count))]]
        }
        rows += [[label("Instrument"),device],[label("Paper width (mm)"),width],[label("Paper length (mm)"),height],
                 [label("Margins (mm)"),margin],[label("Raster"),depth],[label("Resolution (dpi)"),dpi]]
        let grid=NSGridView(views:rows);grid.column(at:0).xPlacement = .trailing
        let confirm=a.addButton(withTitle:refinement==nil ? "Make Chart…":"Make Chart");a.addButton(withTitle:"Cancel")
        // What is typed is read here once, for the button and for the chart alike.
        // The margin and dpi bounds are the ones printtarg 3.5.0 accepts, as Target layout's form states them.
        func sheetSize()throws->(width:Double,height:Double,margin:Double,dpi:Int) {
            func number(_ field:NSTextField)->Double? {Double(field.stringValue.trimmingCharacters(in:.whitespaces)).flatMap{$0.isFinite ? $0:nil}}
            guard let widthMM=number(width),let heightMM=number(height) else{throw WorkError("Paper width and length are numbers of millimeters.")}
            guard let m=number(margin),(0...50).contains(m) else{throw WorkError("Margins are 0 to 50 mm.")}
            guard let resolution=Int(dpi.stringValue.trimmingCharacters(in:.whitespaces)),(2...9600).contains(resolution) else{throw WorkError("Resolution is a whole number from 2 to 9,600 dpi.")}
            guard min(widthMM,heightMM)>2*m+20 else{throw WorkError("Each side must be over \((2*m+20).formatted()) mm: twice the margin plus 20 mm.")}
            return (widthMM,heightMM,m,resolution)
        }
        let countsAsked=settled==nil && selected==nil
        func counts()->(new:Int,controls:Int)? {
            guard let n=Int(newCount.stringValue.trimmingCharacters(in:.whitespaces)),let c=Int(controls.stringValue.trimmingCharacters(in:.whitespaces)) else{return nil}
            return (n,c)
        }
        let gated=formGate(grid,confirm:confirm,watching:[width,height,margin,dpi,newCount,controls]){
            do {_=try sheetSize()}catch{return error.localizedDescription}
            return countsAsked && counts()==nil ? "Patch counts are whole numbers.":nil
        }
        a.fitAccessory(gated.view,relativeTo:w.window,preferredWidth:400)
        a.beginSheetModal(for:w.window){response in
            guard response == .alertFirstButtonReturn,let size=try? sheetSize() else{return}
            do {
                let widthMM=size.width,heightMM=size.height,m=size.margin,resolution=size.dpi
                let flags=["-i"+instruments[device.indexOfSelectedItem].0,(depth.indexOfSelectedItem==0 ? "-T":"-t")+String(resolution),"-M"+String(m)]
                let encoding=TargetEncoding(flags:flags),target:SupplementalTarget
                if let settled {
                    target=try settled.design(fit,previouslyPrinted,encoding,profileHash,fitHash)
                }else if let selected {
                    target=try .local(selected:selected,neighbors:ProofNeighborhood.neighbors(of:selected),
                        training:purpose.indexOfSelectedItem==1,fitControls:fit.controls,encoding:encoding,profileSHA256:profileHash,fitSHA256:fitHash)
                }else{
                    guard let (n,c)=counts() else{return}
                    target=try .verification(newCount:n,controls:c,fit:fit.occupied,avoiding:previouslyPrinted,fitControls:fit.controls,encoding:encoding,
                        seed:Int.random(in:0..<1<<24),profileSHA256:profileHash,fitSHA256:fitHash)
                }
                let n=target.patches.count
                let savedPreset=TargetPreset(fields:["width":width.stringValue,"height":height.stringValue,"dpi":dpi.stringValue,"margin":margin.stringValue],
                    menus:["instrument":device.indexOfSelectedItem,"format":depth.indexOfSelectedItem],rulerSpan:0,manualSpan:0,calibration:nil,
                    plannerTotal:n,validation:0,repeats:0,boundary:0)
                let job=TargetExport(printCondition:condition,preset:savedPreset,total:n,capacity:n,pages:1,width:widthMM,fullLength:heightMM,
                    finalLength:heightMM,scanSpan:heightMM,across:false,argyll:false,flags:flags,supplemental:target)
                func write(in parent:URL,reveal:Bool) {
                    let folder=parent.appendingPathComponent(target.description+" "+String(UUID().uuidString.prefix(8)))
                    DispatchQueue.global(qos:.userInitiated).async {
                        let result=Result{try job.write(to:folder)}
                        DispatchQueue.main.async {
                            switch result{case .success:saved(folder);if reveal {NSWorkspace.shared.activateFileViewerSelecting([folder])}
                            case .failure(let error):w.error(error)}
                        }
                    }
                }
                // A refinement chart belongs to its project, which takes its own copy from the scratch folder.
                if refinement != nil {write(in:w.scratch,reveal:false);return}
                let panel=NSOpenPanel();panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.canCreateDirectories=true
                panel.title=target.description;panel.prompt="Generate";panel.message="Create \(n) printable impressions and their measurement reference."
                panel.beginSheetModal(for:w.window){response in
                    guard response == .OK,let parent=panel.url else{return}
                    write(in:parent,reveal:true)
                }
            }catch{w.error(error)}
        }
    }
}
