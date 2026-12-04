import AppKit

private func simulationCheck(_ ok:Bool,_ instrument:SimulatedInstrument?,_ detail:String)throws {
    if !ok {throw WorkError("Simulated instrument verification"+(instrument.map{" with "+$0.name} ?? "")+": "+detail)}
}

/// Each stand-in's opening words through both readers, and what Spot Read then knows of the instrument.
func verifySimulatedOpenings()throws {
    let all=SimulatedInstrument.all
    try simulationCheck(all.count==14 && Set(all.map(\.id)).count==14 && all.allSatisfy{!$0.conditions.isEmpty && !$0.calibration.isEmpty && !$0.name.isEmpty}
                        && all.filter{$0.reads == .strip}.count==9 && all.filter{!$0.spectral}.map(\.id)==["dtp51","smcube"],nil,"fourteen instruments are listed, each with a condition it accepts and a calibration request")
    func events<Reader,Event>(_ text:String,_ size:Int,_ reader:inout Reader,_ feed:(inout Reader,String)->[Event])->[Event] {
        var found=[Event](),rest=Substring(text)
        while !rest.isEmpty {found += feed(&reader,String(rest.prefix(size)));rest=rest.dropFirst(size)}
        return found
    }
    for instrument in all {
        try simulationCheck(instrument.notice.contains("marked as simulated") && !instrument.notice.contains("cannot be saved"),instrument,"the notice should say its readings are marked as simulated, got “\(instrument.notice)”")
        let request=instrument.calibration+"\r\n and then hit any key to continue,\r\n or hit Esc or Q to abort: "
        let opening="Connecting to the instrument ..\r\n"+instrument.banner.map{$0+"\r\n"}.joined()
        // What it prints about itself, read here apart from the readers under test.
        let said=instrument.banner.compactMap{line->(key:String,value:String)? in
            line.firstIndex(of:":").map{(line[..<$0].trimmingCharacters(in:CharacterSet(charactersIn:" ?")),line[line.index(after:$0)...].trimmingCharacters(in:.whitespaces))}
        }
        let instruction=instrument.calibration.trimmingCharacters(in:CharacterSet(charactersIn:", "))
        let expected=said.map{SpotEvent.instrument(key:$0.key,value:$0.value)}+[.calibrate(instruction:instruction)]
        var heard=[SpotEvent]()
        // Whole and one character at a time: a line about the instrument is never taken for a question half-arrived.
        for size in [Int.max,1] {
            var chart=ChartreadReader(),spot=SpotreadReader()
            let scanned=events(opening+"\r\n"+request,size,&chart){$0.feed($1)}
            try simulationCheck(scanned==[.calibrate(whiteReference:instrument.calibration.contains("white reference"))],instrument,"chartread's opening in pieces of \(size) read \(scanned)")
            heard=events(opening+"Init instrument success !\r\n\r\n"+request,size,&spot){$0.feed($1)}
            try simulationCheck(heard==expected,instrument,"spotread's opening in pieces of \(size) read \(heard)")
        }
        var state=SpotReadState()
        let condition=instrument.conditions[0]
        state.started(condition:condition,simulated:instrument.name)
        for event in heard {_=state.apply(event)}
        try simulationCheck(state.instrumentName==said.first{["Instrument Type","Device"].contains($0.key)}?.value && state.serial==said.first{["Serial Number","Serial No"].contains($0.key)}?.value
                            && state.polarised==said.first{$0.key=="Polarized Measurement"}.map{$0.value=="Yes"} && state.simulated==instrument.name,instrument,"it is known by what it printed, and as a stand-in")
        _=state.read();_=state.apply(.ready);_=state.read()
        try simulationCheck(state.heard && state.display(requested:condition).title != "Connecting to the instrument…",instrument,"a first reading is not shown as still connecting, though the instrument printed nothing of itself")
        _=state.apply(.reading(xyz:[41,43,31],lab:Lab(l:71.6,a:-1.2,b:6.3)))
        try simulationCheck(state.readings.last?.simulated==true && state.csv.contains(",yes,"+condition+" simulated,"),instrument,"its readings are marked, in the list and in an export")
        state.ended();state.started(condition:condition);_=state.apply(.ready);_=state.apply(.reading(xyz:[41,43,31],lab:Lab(l:71.6,a:-1.2,b:6.3)))
        try simulationCheck(state.simulated==nil && state.readings.map(\.simulated)==[true,false],instrument,"a reading from an instrument connected afterwards is not marked")
    }
    // The two ways of reading a chart the scan page has no words for are put to the person, never answered.
    let patch="Ready to read patch '1' at 'A1'\r\nhit 'f' to move forward, 'F' move forward 10,\r\n    'b' to move back,    'B; to move back 10,\r\n    'n' for next unread, 'g' to goto patch,\r\n    'd' when done,       'k' to calibrate, <esc> to abort,\r\n    Instrument switch,   <return> or <space> to read:"
    let table="Please place sheet 1 of 1 on table, then\r\nhit return to continue, Esc or 'q' to give up"
    for size in [Int.max,1] {
        var byPatch=ChartreadReader(),onTable=ChartreadReader()
        try simulationCheck(events(patch,size,&byPatch){$0.feed($1)}==[.unknownPrompt("Instrument switch,   <return> or <space> to read:")]
                            && events(table,size,&onTable){$0.feed($1)}==[.unknownPrompt("hit return to continue, Esc or 'q' to give up")],nil,"a patch-by-patch or table prompt in pieces of \(size) is reported as a question")
    }
    print("Verified fourteen stand-ins' opening words through both readers, whole and a character at a time, and readings marked as simulated.")
}

/// A stand-in chosen in Settings, on the scan page: the page says so, reads by strip, or hands a way of reading it
/// has no words for to the console, and a condition the instrument lacks ends the scan in ArgyllCMS's words.
func verifySimulatedScan(in folder:URL,instrument:SimulatedInstrument)throws {
    func check(_ ok:Bool,_ detail:String)throws {try simulationCheck(ok,instrument,"scan page · "+detail)}
    let target=try scanFixtureChart(in:folder)
    func run(_ name:String,mode:String,steps:(ScanPage,ScanSession,(String,@escaping()->Bool)throws->Void)throws->Void)throws->(attempt:AcquisitionAttempt,acquisition:ChartAcquisition,words:String) {
        let acquisition=try ChartAcquisition(target:target,readings:nil,mode:mode,job:nil,previous:nil,folder:folder.appendingPathComponent(name),simulating:instrument)
        let chart=ScanChart(acquisition.target,pageCount:0),page=ScanPage(chart:chart,pages:[],name:"chart.ti2",simulated:instrument)
        var result:Result<AcquisitionAttempt,Error>?
        let progress=ScanProgress(rows:chart.rows.map(\.name),patches:Dictionary(uniqueKeysWithValues:chart.rows.map{($0.name,$0.patches)}),starts:chart.starts,policy:ScanRetryPolicy())
        let session=try ScanSession(acquisition:acquisition,progress:progress){result=$0}
        page.attach(session)
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:760,height:560),styleMask:[.titled,.resizable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.contentView=page.view;window.layoutIfNeeded();page.fitChart()
        defer{page.close();session.stop();window.close()}
        func wait(_ what:String,_ done:@escaping()->Bool)throws {
            let limit=Date().addingTimeInterval(15)
            while !done() {
                guard Date()<limit else{throw WorkError("Simulated instrument verification with "+instrument.name+": waited too long for "+what+" · showing “"+page.title.stringValue+"”")}
                RunLoop.current.run(until:Date().addingTimeInterval(0.01))
            }
        }
        try steps(page,session,wait)
        try wait("chartread to exit"){result != nil}
        let finished=try result!.get()
        guard let end=session.progress.completion else{throw WorkError("The scan has no completion message")}
        try check(page.title.stringValue==end.title && page.console.string.contains(end.title) && session.progress.patchesRead==finished.observations,"finished banner, console and retained patch count agree")
        if name=="read" {try? captureWindow(window,to:folder.appendingPathComponent("Scan.png"))}
        return (try result!.get(),acquisition,page.lastWords)
    }
    let mode=instrument.conditions.contains("M1") ? "M1":instrument.conditions[0]
    let read=try run("read",mode:mode){page,session,wait in
        try wait("the calibration question"){session.progress.answersKey}
        page.view.layoutSubtreeIfNeeded()
        let tile=instrument.calibration.contains("white reference")
        try check(page.notice.text==instrument.notice && !page.notice.isHidden && page.notice.frame.height>=20 && page.view.bounds.contains(page.notice.frame) && page.notice.frame.intersection(page.scroll.frame).isEmpty,
                  "the page says plainly that its instrument is simulated, clear of the chart")
        try check(page.subtitle.hasPrefix("Simulated · chart.ti2 · 0 of 80 patches read") && page.hint.stringValue==(tile ? "Place it on its white reference.":"Get it ready as the console below describes."),"the subtitle says so too, and calibration is asked for as this instrument asks: \(page.subtitle) · \(page.hint.stringValue)")
        session.anyKey()
        switch instrument.reads {
        case .strip:
            try wait("row A"){session.progress.atStripMenu && session.progress.current=="A"}
            try check(page.title.stringValue=="Scan row A","a strip instrument asks for the first row")
            session.stop()
        case .patch:
            try wait("the patch question"){if case .unknown=session.progress.waiting {return true};return false}
            try check(page.title.stringValue=="The instrument is asking something this page doesn’t recognize" && page.instrumentConsole.isOpen && page.console.string.contains("Ready to read patch '1' at 'A1'"),"reading patch by patch is handed to the console, opened for the purpose")
            session.send("\r")
            try wait("a patch read from the console"){page.console.string.contains(" Patch read OK") && page.console.string.contains("Ready to read patch '2' at 'A2'")}
            session.stop()
        case .xy:
            for step in 1...4 {
                try wait("the table's question \(step)"){page.console.string.components(separatedBy:"to give up").count-1==step}
                try check({if case .unknown=session.progress.waiting {return true};return false}() && page.instrumentConsole.isOpen,"the table's questions are handed to the console")
                session.send("\r")
            }
        }
    }
    if instrument.reads == .xy {
        let saved=try WorkTable.read(read.acquisition.raw).first
        try check(read.attempt.outcome == .complete && read.attempt.observations==80 && saved?.simulated==true && read.attempt.spectralBands==(instrument.spectral ? 36:0),"a table reads the whole sheet, saved as never measured: \(read.attempt.outcome) \(read.attempt.observations)")
    }else{
        try check(!read.attempt.usable,"a scan stopped before a row was saved leaves nothing to use")
    }
    if let lacking=ChartAcquisition.modes.map(\.0).first(where:{!instrument.conditions.contains($0)}) {
        let refused=try run("refused",mode:lacking){_,_,_ in}
        let transcript=try String(contentsOf:refused.acquisition.log,encoding:.utf8)
        try check(!refused.attempt.usable && refused.attempt.exitStatus==1 && transcript.contains("Setting requested filter not supported by instrument") && refused.words.contains("Setting requested filter not supported by instrument"),
                  lacking+" is refused in ArgyllCMS's words, which are kept for the person: "+refused.words)
    }
}

/// A stand-in chosen in Settings, on Spot Read: the page says so before and after connecting, marks what it reads,
/// and keeps none of it with a project.
func verifySimulatedSpot(in folder:URL,instrument:SimulatedInstrument)throws {
    func check(_ ok:Bool,_ detail:String)throws {try simulationCheck(ok,instrument,"Spot Read · "+detail)}
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    let page=SpotReadPage(wanted:WantedColors(defaults:wantedCheckDefaults()));page.simulated=instrument
    defer{discardWantedCheckDefaults()}
    var kept=0,handed=[String]()
    page.save={_,readings,_ in kept+=1;handed.append(readings);return "Saved"}
    let window=NSWindow(contentRect:NSRect(x:0,y:0,width:760,height:640),styleMask:[.titled,.resizable],backing:.buffered,defer:false)
    window.isReleasedWhenClosed=false;window.contentView=page.view;window.layoutIfNeeded()
    defer{page.close();window.close()}
    func wait(_ what:String,_ done:@escaping()->Bool)throws {
        let limit=Date().addingTimeInterval(15)
        while !done() {
            guard Date()<limit else{throw WorkError("Simulated instrument verification with "+instrument.name+": waited too long for "+what+" · showing “"+page.title.stringValue+"”")}
            RunLoop.current.run(until:Date().addingTimeInterval(0.01))
        }
    }
    func press(_ button:NSButton) {_=button.sendAction(button.action,to:button.target)}
    let host=page.view
    try check(page.subtitle=="Simulated instrument, not connected" && page.notice.text==instrument.notice && !page.notice.isHidden && page.notice.frame.height>=20 && host.bounds.contains(page.notice.frame),"a chosen stand-in is named on the page before it is connected")
    let condition=instrument.conditions.contains("M1") ? "M1":instrument.conditions[0]
    let chart="CTI3\nDEVICE_CLASS \"OUTPUT\"\nNUMBER_OF_FIELDS 8\nBEGIN_DATA_FORMAT\nSAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B LAB_L LAB_A LAB_B\nEND_DATA_FORMAT\nNUMBER_OF_SETS 2\nBEGIN_DATA\n1 \"A1\" 0 0 0 20.0 0.0 0.0\n2 \"A2\" 50 50 50 72.6 -1.2 6.3\nEND_DATA\n"
    let table=try WorkTable.read(Data(chart.utf8)).first!
    page.compare{try SpotReference(name:"Project chart",table:table,condition:condition,project:UUID(),key:"owner/readings")}
    page.runPrimary()
    try wait("the calibration question"){if case .calibrate=page.state.waiting {return true};return false}
    page.runPrimary()
    try wait("the menu"){page.state.waiting == .ready}
    host.layoutSubtreeIfNeeded()
    try check(page.subtitle.hasPrefix("Simulated · ") && page.subtitle.hasSuffix(condition+" requested") && page.notice.text==instrument.notice
              && (instrument.banner.isEmpty ? page.instrumentNote.stringValue=="It printed nothing about itself.":page.instrumentNote.stringValue.hasSuffix("As printed by the stand-in.")),"connected, it is called simulated in the subtitle, the notice and the note of what it printed: \(page.subtitle) · \(page.instrumentNote.stringValue)")
    page.chartView.onPick?(page.state.reference!.patches[1])
    page.runPrimary()
    try wait("a reading"){page.state.readings.count==1 && page.state.waiting == .ready}
    try check(page.state.readings[0].simulated && page.state.comparison(reference:"owner/readings")==nil && !page.saveCheck.isEnabled && page.saveCheck.toolTip?.contains("simulated instrument")==true,"a check made with a stand-in cannot be saved to its project: it compares no patch for one")
    press(page.saveCheck)
    try check(kept==0 && page.state.csv.contains(",yes,"+condition+" simulated,") && (page.state.readings[0].spectrum != nil)==instrument.spectral,"nothing is kept even if the command is sent, and an export marks the reading")
    try? captureWindow(window,to:folder.appendingPathComponent("Spot Read.png"))
    page.compare(nil)
    press(page.addWanted)
    try check(page.wantedForm?.useLatest.isEnabled==false && page.wantedForm?.useLatest.toolTip?.contains("simulated instrument")==true,"a reading from a stand-in is not offered as a wanted color")
    page.wantedForm?.close()
    try wait("the wanted color sheet to close"){window.attachedSheet==nil}
    if let lacking=ChartAcquisition.modes.map(\.0).first(where:{!instrument.conditions.contains($0)}) {
        if page.conditionMenu.item(withTitle:lacking)?.isEnabled==false {
            try check(lacking=="M3" && page.state.polarised==false,"an instrument that says it cannot polarise is not offered M3")
            press(page.disconnect)
        }else{
            page.conditionMenu.selectItem(withTitle:lacking);press(page.conditionMenu);page.runPrimary()
            try wait("the refusal of "+lacking){!page.isConnected && window.attachedSheet != nil}
            try check(page.console.text.string.contains("Setting requested filter not supported by instrument"),lacking+" is refused in ArgyllCMS's words")
            window.endSheet(window.attachedSheet!)
        }
    }else{press(page.disconnect)}
    try wait("the stand-in to end"){!page.isConnected}
    try check(page.notice.text==instrument.notice && page.state.readings[0].simulated && page.state.simulated==nil,"after it ends the page still says what the next connection will be, and the reading stays marked")
    page.simulated=nil
    try check(page.notice.isHidden && page.notice.text==nil,"with the stand-in turned off the notice goes")
    // The same patch read again by an instrument, unannounced as spotread would be, is a sample of its own and the only one saved.
    setenv("LIGHTPRESS_MOCK_INSTRUMENT",instrument.id,1)
    defer{unsetenv("LIGHTPRESS_MOCK_INSTRUMENT")}
    page.instrument=try instrument.program("spotread")
    page.compare{try SpotReference(name:"Project chart",table:table,condition:condition,project:UUID(),key:"owner/readings")}
    page.runPrimary()
    try wait("the instrument's calibration question"){if case .calibrate=page.state.waiting {return true};return false}
    page.runPrimary()
    try wait("the instrument's menu"){page.state.waiting == .ready}
    page.chartView.onPick?(page.state.reference!.patches[1])
    page.runPrimary()
    try wait("a measured reading"){page.state.readings.count==2 && page.state.waiting == .ready}
    press(page.saveCheck)
    let rows=handed.first?.split(separator:"\n") ?? []
    let older=(page.table.view(atColumn:page.table.column(withIdentifier:.init("name")),row:1,makeIfNecessary:true) as? NSTableCellView)?.textField?.stringValue
    try check(page.state.samples.count==2 && kept==1 && rows.count==2 && rows[1].hasPrefix("2,\"A2\",yes,"+condition+",") && older=="A2 · simulated",
              "after a stand-in's A2 and a measured A2 the list shows two samples, the older named “A2 · simulated”, and Save hands over the measured row only: \(page.state.samples.count) samples · \(kept) kept · \(rows.count-1) rows · \(older ?? "no row")")
    press(page.disconnect)
    try wait("the instrument to end"){!page.isConnected}
}

/// The scan and Spot Read checks once for each instrument the stand-ins imitate, then each as chosen in Settings.
func verifySimulatedInstruments(in root:URL)throws {
    try verifySimulatedOpenings()
    for instrument in SimulatedInstrument.all {
        let folder=root.appendingPathComponent(instrument.id)
        // Unannounced, as ArgyllCMS's own programs run: the pages are checked on what they do with real readings.
        setenv("LIGHTPRESS_MOCK_INSTRUMENT",instrument.id,1)
        if instrument.reads == .strip {try verifyScanPage(in:folder.appendingPathComponent("Scan page"),instrument:instrument)}
        try verifySpotReadPage(in:folder.appendingPathComponent("Spot Read"),instrument:instrument)
        unsetenv("LIGHTPRESS_MOCK_INSTRUMENT")
        try verifySimulatedScan(in:folder.appendingPathComponent("Simulated scan"),instrument:instrument)
        try verifySimulatedSpot(in:folder.appendingPathComponent("Simulated Spot Read"),instrument:instrument)
        print("Verified the "+instrument.name+" stand-in on both pages, unannounced and as chosen in Settings.")
    }
    print("Verified fourteen simulated instruments: strip, patch-by-patch and table reading, refused conditions, pages that say what they are reading, and nothing simulated built from or saved as a check.")
}
