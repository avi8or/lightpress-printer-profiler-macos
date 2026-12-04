import AppKit

func verifyWindowForms(_ owner:WorkInspector)throws {
    let parent=owner.window
    func dismiss(_ sheet:NSWindow) {
        parent.endSheet(sheet,returnCode:.cancel)
        let deadline=Date().addingTimeInterval(2)
        while parent.attachedSheet != nil,Date()<deadline{RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
    }
    func visible(_ view:NSView,in host:NSView)->Bool {
        view.window===host.window && !view.isHiddenOrHasHiddenAncestor && !view.bounds.isEmpty &&
            host.bounds.insetBy(dx:-1,dy:-1).contains(view.convert(view.bounds,to:host))
    }
    func checkTable(fields:[String],rows:[[String]])throws->NSSize {
        owner.gridSheet("Table metadata",fields,rows)
        guard let sheet=parent.attachedSheet else{throw WorkError("Missing table detail window.")}
        defer{dismiss(sheet)}
        sheet.layoutIfNeeded()
        guard let host=sheet.contentView,let grid=descendants(host,WorkGrid.self).first,
              let done=descendants(host,NSButton.self).first(where:{$0.title=="Done"}),visible(done,in:host)
        else{throw WorkError("The table sheet hides its Done button.")}
        let last=grid.table.frameOfCell(atColumn:fields.count-1,row:rows.count-1)
        if rows.count>1{
            guard !grid.documentVisibleRect.contains(last),sheet.frame.width<=parent.frame.width+1,sheet.frame.height<=parent.contentLayoutRect.height+1 else{
                throw WorkError("The long table did not open within its window: sheet \(sheet.frame.size), window content \(parent.contentLayoutRect.size).")
            }
            grid.table.scrollRowToVisible(rows.count-1);grid.table.scrollColumnToVisible(fields.count-1)
        }
        guard !last.isEmpty,grid.table.visibleRect.insetBy(dx:-1,dy:-1).contains(last) else{
            throw WorkError("The final table cell is unreachable in the sheet: \(last) vs \(grid.table.visibleRect).")
        }
        return host.bounds.size
    }
    let short=try checkTable(fields:["Field","Value"],rows:[["Instrument","i1Pro"]])
    let fields=(1...16).map{"Measurement \($0)"}
    let long=try checkTable(fields:fields,rows:Array(repeating:fields,count:180))
    guard short.height<long.height,short.width<long.width else{throw WorkError("The two table sheets opened at the same size.")}

    let alert=NSAlert();alert.messageText="Choose completed scans";alert.informativeText="One completed scan per cut."
    alert.addButton(withTitle:"Continue");alert.addButton(withTitle:"Cancel")
    let entries=(1...60).map{NSTextField(string:"Scan \($0)")}
    let form=NSGridView(views:entries.enumerated().map{[NSTextField(labelWithString:"Cut \($0.offset+1)"),$0.element]})
    alert.fitAccessory(form,relativeTo:parent,preferredWidth:420);alert.beginSheetModal(for:parent)
    let sheet=alert.window
    do{
        defer{dismiss(sheet)}
        guard let scroll=alert.accessoryView as? NSScrollView,let document=scroll.documentView,let host=sheet.contentView,
              let first=entries.first,let last=entries.last else{throw WorkError("Missing scrollable form, fields or sheet content.")}
        func checkField(_ field:NSTextField)throws {
            let deadline=Date().addingTimeInterval(2)
            repeat{
                sheet.layoutIfNeeded()
                let rect=field.convert(field.bounds,to:document)
                if parent.attachedSheet===sheet,sheet.isVisible,!rect.isEmpty,field.window===sheet,
                   alert.buttons.allSatisfy({visible($0,in:host)}),scroll.documentVisibleRect.insetBy(dx:-1,dy:-1).contains(rect){return}
                RunLoop.current.run(until:Date().addingTimeInterval(0.01))
            }while Date()<deadline
            let frames=alert.buttons.map{$0.convert($0.bounds,to:host)}
            throw WorkError("Field \(field.stringValue) at \(field.convert(field.bounds,to:document)) exceeds viewport \(scroll.documentVisibleRect), or buttons \(frames) exceed sheet \(host.bounds).")
        }
        try checkField(first)
        guard sheet.makeFirstResponder(last) else{throw WorkError("The last long-form entry cannot receive keyboard focus.")}
        last.scrollToVisible(last.bounds);try checkField(last)
    }

    try verifyFileInspectorTables(owner)

    let original=owner.work
    defer{owner.work=original}
    // Interpret columns and Record source keep Use mapping and Record source off while a required choice is missing.
    func gatedSheet(_ confirmTitle:String)throws->(sheet:NSWindow,confirm:NSButton,note:NSTextField) {
        guard let sheet=parent.attachedSheet,let host=sheet.contentView,
              let confirm=descendants(host,NSButton.self).first(where:{$0.title==confirmTitle}),
              let note=descendants(host,NSTextField.self).first(where:{$0.accessibilityLabel()=="Problem with this form"})
        else{throw WorkError("The \(confirmTitle) sheet should open with its button and a problem line.")}
        sheet.layoutIfNeeded();return (sheet,confirm,note)
    }
    func choose(_ popUp:NSPopUpButton,_ index:Int){popUp.selectItem(at:index);popUp.sendAction(popUp.action,to:popUp.target)}
    let csv=owner.scratch.appendingPathComponent("Six columns.csv")
    try "Red,Green,Blue,Lightness,Redness,Yellowness\n200,100,50,50,10,-10\n".write(to:csv,atomically:true,encoding:.utf8)
    let columns=owner.include(csv)
    guard let six=try owner.tableList(columns).first else{throw WorkError("The six-column CSV did not read as a table.")}
    owner.mapDialog(columns,six,index:0)
    do{
        let (sheet,confirm,note)=try gatedSheet("Use mapping")
        defer{if parent.attachedSheet===sheet{dismiss(sheet)}}
        guard !confirm.isEnabled else{throw WorkError("Interpret columns with no column chosen, expected Use mapping off at opening, got it on.")}
        let popUps=descendants(sheet.contentView!,LivePopUpButton.self)
        let picks=popUps.filter{$0.itemTitles.first=="Choose column"}.sorted{$0.convert($0.bounds,to:nil).minY>$1.convert($1.bounds,to:nil).minY}
        guard picks.count==6,let units=popUps.first(where:{$0.itemTitles.first=="Choose RGB range"}),
              let kind=popUps.first(where:{$0.itemTitles.first=="Choose measured values"}) else{
            throw WorkError("Interpret columns, expected six column pop-ups and the two unit pop-ups, got \(popUps.map(\.itemTitles)).")
        }
        for (i,p) in picks.enumerated() {choose(p,i+1)}
        choose(kind,1);choose(units,1)
        guard !confirm.isEnabled else{throw WorkError("Interpret columns with a 0–1 range for device values up to 200, expected Use mapping off, got it on.")}
        guard note.stringValue=="Invalid numeric input at data row 1." else{throw WorkError("Interpret columns with a 0–1 range for device values up to 200, expected “Invalid numeric input at data row 1.”, got “\(note.stringValue)”.")}
        choose(units,3)
        guard confirm.isEnabled else{throw WorkError("Interpret columns with a 0–255 range, expected Use mapping on, got it off with “\(note.stringValue)”.")}
        confirm.performClick(nil)
        let deadline=Date().addingTimeInterval(2)
        while owner.work.record.mappings[columns.id.uuidString+"/0"]==nil,Date()<deadline{RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
        let expected=ColumnMap(device:[0,1,2],measured:[3,4,5],xyz:false,maximum:255),stored=owner.work.record.mappings[columns.id.uuidString+"/0"]
        guard stored==expected else{throw WorkError("Confirming Interpret columns, expected the mapping \(expected) stored, got \(String(describing:stored)).")}
    }
    owner.identifyEvidence(for:columns,reading:columns,index:0)
    do{
        let (sheet,confirm,note)=try gatedSheet("Record source")
        defer{dismiss(sheet)}
        guard let origin=descendants(sheet.contentView!,LivePopUpButton.self).first,
              let reference=descendants(sheet.contentView!,LiveTextField.self).first(where:{$0.placeholderString=="Print or session identifier and condition record"})
        else{throw WorkError("Record source should hold a Source pop-up and a Job reference field.")}
        guard origin.titleOfSelectedItem==PatchOrigin.Kind.unknown.rawValue else{throw WorkError("Record source with nothing recorded, expected Source to open on “\(PatchOrigin.Kind.unknown.rawValue)”, got “\(origin.titleOfSelectedItem ?? "")”.")}
        guard confirm.isEnabled else{throw WorkError("Record source on “Source not recorded” with no reference, expected Record source on, got it off.")}
        choose(origin,1)
        guard !confirm.isEnabled else{throw WorkError("Record source on “\(origin.titleOfSelectedItem ?? "")” with no reference, expected Record source off, got it on.")}
        guard note.stringValue=="Include a job, scan or condition reference for this source." else{throw WorkError("Record source with no reference, expected “Include a job, scan or condition reference for this source.”, got “\(note.stringValue)”.")}
        reference.stringValue="Run 12";reference.changed?(reference.stringValue)
        guard confirm.isEnabled else{throw WorkError("Record source with a reference typed, expected Record source on, got it off with “\(note.stringValue)”.")}
    }
    guard let bytes=CGColorSpace(name:CGColorSpace.sRGB)?.copyICCData() else{throw WorkError("Missing RGB reference for the proof geometry check.")}
    let file=owner.scratch.appendingPathComponent("Geometry reference.icc")
    try (bytes as Data).write(to:file);owner.work.record.a=owner.include(file).id
    try owner.configureProofPair(sameProfile:true)
    owner.work.record.proofPair?.points=(0..<6).map{ProofPoint(x:$0,y:0)}
    owner.inspectTransition()
    guard let proof=parent.attachedSheet else{throw WorkError("Missing transition sheet.")}
    defer{dismiss(proof)}
    proof.layoutIfNeeded()
    guard let host=proof.contentView,let chart=descendants(host,ProofSlice.self).first,
          let scroll=chart.enclosingScrollView,let grid=descendants(host,WorkGrid.self).first,
          let done=descendants(host,NSButton.self).first(where:{$0.title=="Done"}),done.enclosingScrollView==nil,
          visible(done,in:host),grid.table.visibleRect.maxY>=grid.table.rect(ofRow:5).maxY-1
    else{throw WorkError("The opening proof sheet clips its sample table or Done button.")}
    proof.setContentSize(NSSize(width:host.bounds.width,height:proof.contentMinSize.height));proof.layoutIfNeeded()
    guard visible(done,in:host),let document=scroll.documentView,document.bounds.height>scroll.documentVisibleRect.height else{
        throw WorkError("The compact proof sheet cannot scroll while Done stays visible.")
    }
    print("Verified table sheets from \(short) to \(long), all 60 form rows, and the proof sheet at its opening and minimum heights.")
}

private func verifyFileInspectorTables(_ parent:WorkInspector)throws {
    let files=try (1...8).map{i in
        let url=parent.scratch.appendingPathComponent("Viewport \(i).csv")
        let data=(1...(i==8 ? 1200:1)).map{"\($0),patch"}.joined(separator:"\n")
        try ("Index,Label\n"+data+"\n").write(to:url,atomically:true,encoding:.utf8)
        return url
    }
    let work=try OpenWork.open(files)
    let owner=try WorkInspector(work:work,library:parent.library,projects:{[]},didKeep:{_,_,_ in})
    owner.start();defer{owner.window.close()}
    owner.go("Overview")
    guard let browse=descendants(owner.body,NSButton.self).first(where:{$0.title.hasPrefix("Browse files")}) else{
        throw WorkError("The overview is missing its file browser.")
    }
    browse.performClick(nil)
    guard let sheet=owner.window.attachedSheet,let content=sheet.contentView,
          let grid=descendants(content,WorkGrid.self).first,
          let inspect=descendants(content,NSButton.self).first(where:{$0.title=="Inspect file"}),
          let last=work.record.files.firstIndex(where:{$0.name=="Viewport 8.csv"}) else{throw WorkError("Missing sortable file chooser.")}
    grid.table.sortDescriptors=[NSSortDescriptor(key:"0",ascending:false)]
    grid.table.selectSourceRow(last)
    _=try owner.tableList(work.record.files[last])
    inspect.performClick(nil);owner.window.layoutIfNeeded()
    guard owner.work.record.selected==work.record.files[last].id,let rows=descendants(owner.body,WorkGrid.self).first else{throw WorkError("The sorted file selection opened the wrong table.")}
    for size in [NSSize(width:1180,height:780),NSSize(width:740,height:520)] {
        owner.window.setContentSize(size);owner.window.layoutIfNeeded()
        guard let doc=owner.outer.documentView,doc.bounds.height<=owner.outer.documentVisibleRect.height+1,
              rows.table.numberOfRows==1200,rows.documentVisibleRect.height<rows.table.bounds.height else{
            throw WorkError("The large file has competing vertical scroll areas at \(size): page \(owner.outer.documentView!.bounds.height), viewport \(owner.outer.documentVisibleRect.height), table \(rows.frame.height).")
        }
        rows.table.selectSourceRow(1199)
        guard rows.table.selectedSourceRow==1199,rows.table.visibleRect.intersects(rows.table.rect(ofRow:1199)) else{throw WorkError("The last source row is unreachable.")}
    }
    print("Verified a sorted Overview selection and a 1,200-row file with one vertical scroll range at two window sizes.")
}
