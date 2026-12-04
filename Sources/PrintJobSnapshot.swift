import AppKit
import CryptoKit
import UniformTypeIdentifiers

struct PrintJobSnapshot:Codable,Equatable,Identifiable {
    struct Page:Codable,Equatable {let name:String,sha256:String}
    let id:UUID, printed:Date, targetSHA256:String
    var name:String, condition:[String:String], pages:[Page], inspection:String

    static let fields=[
        ("printerModel","Printer model"),("printerUnit","Printer unit"),("paperName","Paper"),("paperSide","Printable side"),
        ("baseMedium","Media setting"),("inkUsage","Ink Usage"),("inkBehavior","Black ink / clear coat"),
        ("qualitySetting","Print quality"),("printDirection","Print direction"),("scale","Scale / actual size"),
        ("colorBypass","Color correction")]
    static let details=[("printApp","Application / version"),("inkSet","Ink set"),("printerCalibration","Calibration"),
                        ("firmware","Firmware"),("driverVersion","Driver / media database")]
    static func known(_ value:String?)->Bool {
        guard let text=value?.trimmingCharacters(in:.whitespacesAndNewlines).lowercased(),!text.isEmpty else{return false}
        return !["unknown","not known","not recorded","not verified","not yet recorded","unspecified","?"].contains(text)
    }
    /// conditionID hashes `fields` only, because joined-cut and merge receipts store it; ink set is compared here instead.
    static let compared=fields+details.filter{$0.0=="inkSet"}
    static func conflict(_ a:[String:String],_ b:[String:String])->Bool {
        compared.contains{key,_ in known(a[key]) && known(b[key]) && a[key]!.trimmingCharacters(in:.whitespacesAndNewlines) != b[key]!.trimmingCharacters(in:.whitespacesAndNewlines)}
    }
    var missing:[String]{Self.fields.filter{!Self.known(condition[$0.0])}.map(\.1)}
    var conditionID:String? {
        guard missing.isEmpty else{return nil}
        let locked=Dictionary(uniqueKeysWithValues:Self.fields.map{($0.0,condition[$0.0]!.trimmingCharacters(in:.whitespacesAndNewlines))})
        let encoder=JSONEncoder();encoder.outputFormatting = [.sortedKeys]
        guard let data=try? encoder.encode(locked) else{return nil}
        return SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
    }
    func fillingMissing(_ supplied:[String:String],pages proposed:[Page],inspection note:String)throws->Self {
        var copy=self
        for (key,value) in supplied where Self.known(value) {
            if Self.known(condition[key]),condition[key] != value {throw WorkError("A changed print setting needs a new printed job.")}
            copy.condition[key]=value
        }
        if !pages.isEmpty && !proposed.isEmpty && pages != proposed {throw WorkError("The raster files differ from the recorded print.")}
        if pages.isEmpty {copy.pages=proposed}
        copy.inspection=note
        return copy
    }
}

final class PrintJobEditor:NSObject {
    static func makeView(target:ProjectMeasurements.Input,condition:[String:String],jobs:[PrintJobSnapshot],
                         rasterURLs:[URL],save:@escaping(PrintJobSnapshot)throws->Void)->NSView {
        let editor=PrintJobEditor(target:target,condition:condition,jobs:jobs,rasterURLs:rasterURLs,save:save)
        let view=PrintJobPage();view.owner=editor;editor.populate(view);return view
    }
    private final class PrintJobPage:NSView {var owner:PrintJobEditor?}
    private let target:ProjectMeasurements.Input,planned:[String:String],save:(PrintJobSnapshot)throws->Void
    private var jobs:[PrintJobSnapshot],pages:[URL], fields=[String:NSTextField]()
    private let selector=NSPopUpButton(),name=NSTextField(),printed=NSDatePicker(),raster=NSPopUpButton(),inspection=NSTextField(),message=NSTextField(wrappingLabelWithString:"")
    private var submit:NSButton!,rasterChoice=0
    private var selected:PrintJobSnapshot? {jobs.indices.contains(selector.indexOfSelectedItem-1) ? jobs[selector.indexOfSelectedItem-1]:nil}
    private let targetPages:[URL]
    private init(target:ProjectMeasurements.Input,condition:[String:String],jobs:[PrintJobSnapshot],rasterURLs:[URL],save:@escaping(PrintJobSnapshot)throws->Void){
        self.target=target;planned=condition;self.jobs=jobs.filter{$0.targetSHA256==target.file.digest};pages=rasterURLs;targetPages=rasterURLs;self.save=save
    }
    private func populate(_ page:NSView){
        let scroll=NSScrollView()
        scroll.hasVerticalScroller=true;scroll.drawsBackground=false
        scroll.translatesAutoresizingMaskIntoConstraints=false;page.addSubview(scroll)
        NSLayoutConstraint.activate([scroll.topAnchor.constraint(equalTo:page.topAnchor),scroll.leadingAnchor.constraint(equalTo:page.leadingAnchor),scroll.trailingAnchor.constraint(equalTo:page.trailingAnchor)])
        let body=workStack([],vertical:true),doc=WorkFlippedView()
        scroll.documentView=doc;doc.addSubview(body);body.alignment = .leading;body.spacing=12;body.edgeInsets = .init(top:4,left:20,bottom:20,right:20)
        doc.translatesAutoresizingMaskIntoConstraints=false;body.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([doc.leadingAnchor.constraint(equalTo:scroll.contentView.leadingAnchor),doc.topAnchor.constraint(equalTo:scroll.contentView.topAnchor),
                                     doc.widthAnchor.constraint(equalTo:scroll.contentView.widthAnchor),body.leadingAnchor.constraint(equalTo:doc.leadingAnchor),
                                     body.topAnchor.constraint(equalTo:doc.topAnchor),body.widthAnchor.constraint(equalTo:doc.widthAnchor),body.bottomAnchor.constraint(equalTo:doc.bottomAnchor)])
        let instructions=NSTextField(wrappingLabelWithString:WorkflowHelp.printSheet.text)
        instructions.preferredMaxLayoutWidth=560
        body.addArrangedSubview(instructions)
        instructions.widthAnchor.constraint(lessThanOrEqualTo:body.widthAnchor,constant:-40).isActive=true
        let source=NSTextField(labelWithString:"Target · "+target.file.name+" · "+String((target.file.digest ?? "").prefix(12)))
        source.textColor = .secondaryLabelColor;source.lineBreakMode = .byTruncatingMiddle;body.addArrangedSubview(source)
        selector.addItem(withTitle:"New printed job")
        for j in jobs{selector.menu?.addItem(withTitle:j.name+" · "+String(j.id.uuidString.prefix(8)),action:nil,keyEquivalent:"")}
        selector.target=self;selector.action=#selector(chooseJob);selector.setAccessibilityLabel("Recorded print job")
        body.addArrangedSubview(selector)
        printed.datePickerStyle = .textFieldAndStepper;printed.datePickerElements = [.yearMonthDay,.hourMinute];printed.setAccessibilityLabel("Printed at")
        raster.target=self;raster.action=#selector(chooseRaster);raster.setAccessibilityLabel("Printed raster")
        // One grid keeps every section's labels and fields on the same two columns.
        var rows=[[NSView]](),headings=[Int]()
        func section(_ title:String){headings.append(rows.count);rows.append([inspectorHeading(title),NSGridCell.emptyContentView])}
        func row(_ title:String,_ control:NSView){
            let caption=NSTextField(labelWithString:title);caption.textColor = .secondaryLabelColor;rows.append([caption,control])
        }
        func settings(_ list:[(String,String)]){
            for (key,title) in list {
                let f=NSTextField();f.placeholderString="Not recorded";f.setAccessibilityLabel(title);fields[key]=f;row(title,f)
            }
        }
        section("Print job");row("Job / sheet identifier",name);row("Printed at",workStack([printed,printedAtInfo()]));row("Printed raster",raster)
        section("Print condition");settings(PrintJobSnapshot.fields)
        section("Software and hardware");settings(PrintJobSnapshot.details)
        section("Inspection");inspection.placeholderString="Print defects, usable sheets, job evidence";row("Notes",inspection)
        inspection.setAccessibilityLabel("Inspection")
        let grid=NSGridView(views:rows);grid.rowAlignment = .firstBaseline;grid.rowSpacing=8;grid.columnSpacing=10
        grid.column(at:0).xPlacement = .trailing;grid.column(at:1).xPlacement = .fill;grid.column(at:1).width=340
        for index in headings {
            grid.mergeCells(inHorizontalRange:NSRange(location:0,length:2),verticalRange:NSRange(location:index,length:1))
            grid.cell(atColumnIndex:0,rowIndex:index).xPlacement = .leading
            if index>0 {grid.row(at:index).topPadding=14}
        }
        // Without this the stack stretches the grid and pushes the right-aligned labels across the page.
        grid.setContentHuggingPriority(.required,for:.horizontal)
        body.addArrangedSubview(grid)
        message.isSelectable=true;message.textColor = .secondaryLabelColor;body.addArrangedSubview(message)
        submit=WorkButton("Record printed job"){[weak self] in self?.commit()}
        // The commands stay in a footer below the scrolling form, so they are reachable at any scroll position.
        submit.keyEquivalent="\r"
        let footer=workStack([NSView(),submit]),divider=NSBox();divider.boxType = .separator
        for view in [divider,footer] as [NSView] {view.translatesAutoresizingMaskIntoConstraints=false;page.addSubview(view)}
        NSLayoutConstraint.activate([scroll.bottomAnchor.constraint(equalTo:divider.topAnchor),
            divider.leadingAnchor.constraint(equalTo:page.leadingAnchor),divider.trailingAnchor.constraint(equalTo:page.trailingAnchor),
            footer.topAnchor.constraint(equalTo:divider.bottomAnchor,constant:10),footer.leadingAnchor.constraint(equalTo:page.leadingAnchor,constant:20),
            footer.trailingAnchor.constraint(equalTo:page.trailingAnchor,constant:-20),footer.bottomAnchor.constraint(equalTo:page.bottomAnchor,constant:-12)])
        chooseJob()
    }
    @objc private func chooseJob(){
        let current=selected;name.stringValue=current?.name ?? "";name.placeholderString="Name or print-job ticket";name.isEnabled=current==nil
        printed.dateValue=current?.printed ?? Date();printed.isEnabled=current==nil
        inspection.stringValue=current?.inspection ?? "";pages=current==nil ? targetPages:[]
        for (key,field) in fields{field.stringValue=(current?.condition ?? planned)[key] ?? "";field.isEnabled=current==nil || !PrintJobSnapshot.known(current?.condition[key])}
        // Tags: 0 the target's pages, 1 other files, 2 not recorded. A saved job's pages never change, so it shows them as fixed.
        raster.removeAllItems();raster.isEnabled=current?.pages.isEmpty ?? true
        if !raster.isEnabled {raster.addItem(withTitle:"Recorded with the job")}
        else{
            if !targetPages.isEmpty {raster.addItem(withTitle:"Target’s pages (\(targetPages.count))");raster.lastItem?.tag=0}
            raster.addItem(withTitle:"Other Files…");raster.lastItem?.tag=1;raster.addItem(withTitle:"Not recorded");raster.lastItem?.tag=2
            raster.selectItem(withTag:pages.isEmpty ? 2:0)
        }
        rasterChoice=raster.indexOfSelectedItem
        submit.title=current==nil ? "Record printed job":"Save job evidence"
        message.stringValue=current.map{j in
            let recorded=j.missing.isEmpty ? "Print condition recorded.":"Not yet recorded: "+j.missing.joined(separator:", ")+"."
            return recorded+"\n"+(j.pages.isEmpty ? "Printed raster not recorded.":j.pages.map{$0.name+" · "+$0.sha256.prefix(12)}.joined(separator:"\n"))
        } ?? "Confirm the settings actually used for this print. "+(pages.isEmpty ? "Printed raster not yet recorded.":pages.map(\.lastPathComponent).joined(separator:" · "))
    }
    @objc private func chooseRaster(){
        guard raster.selectedTag()==1 else{pages=raster.selectedTag()==0 ? targetPages:[];rasterChoice=raster.indexOfSelectedItem;showPages();return}
        guard let window=raster.window else{raster.selectItem(at:rasterChoice);return}
        let p=NSOpenPanel();p.title="Choose the raster files actually printed";p.allowsMultipleSelection=true;p.canChooseDirectories=false
        p.allowedContentTypes=[.tiff];p.beginSheetModal(for:window){[weak self] result in
            guard let self else{return}
            if result == .OK {pages=p.urls;rasterChoice=raster.indexOfSelectedItem;showPages()}else{raster.selectItem(at:rasterChoice)}
        }
    }
    private func showPages(){message.stringValue=pages.isEmpty ? "Printed raster not recorded.":pages.map(\.lastPathComponent).joined(separator:" · ")}
    private func commit(){
        guard let hash=target.file.digest else{return}
        let title=name.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !title.isEmpty else{message.stringValue="Enter a job or sheet identifier.";return}
        let previous=selected,values=fields.mapValues{ $0.stringValue.trimmingCharacters(in:.whitespacesAndNewlines) },note=inspection.stringValue,urls=pages,date=printed.dateValue
        submit.isEnabled=false;message.stringValue="Recording print evidence…"
        DispatchQueue.global(qos:.userInitiated).async{[self] in
            let result=Result{()->PrintJobSnapshot in
                guard try OpenWork.stream(target.url).digest==hash else{throw WorkError("The printed target has changed since import.")}
                let rasters=try urls.map{PrintJobSnapshot.Page(name:$0.lastPathComponent,sha256:try OpenWork.stream($0).digest)}
                if let previous{return try previous.fillingMissing(values,pages:rasters,inspection:note)}
                return PrintJobSnapshot(id:UUID(),printed:date,targetSHA256:hash,name:title,condition:values,pages:rasters,inspection:note)
            }
            DispatchQueue.main.async{self.submit.isEnabled=true
                do{let job=try result.get();try self.save(job)
                    // The form moves to the saved job, so a second click fills in that job instead of recording another.
                    let index=self.jobs.firstIndex{$0.id==job.id} ?? self.jobs.count
                    if index==self.jobs.count {self.jobs.append(job);self.selector.menu?.addItem(withTitle:job.name+" · "+String(job.id.uuidString.prefix(8)),action:nil,keyEquivalent:"")}
                    else{self.jobs[index]=job}
                    self.selector.selectItem(at:index+1);self.chooseJob()
                    self.message.stringValue="Recorded "+job.name+" · "+String(job.id.uuidString.prefix(8))+"\n"+self.message.stringValue}
                catch{self.message.stringValue=error.localizedDescription}
            }
        }
    }
}
