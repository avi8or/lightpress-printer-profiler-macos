import AppKit
import ColorSync
import ImageIO
import UniformTypeIdentifiers

private func acquisitionCheck(_ condition:Bool,_ reason:String)throws {
    if !condition{throw WorkError("Acquisition verification failed · "+reason)}
}

/// The reader against the sequences an i1Pro 3 Plus printed in a sanitized 3,440-patch scan recording, delivered in pieces
/// that split lines and prompts, and against the warnings that scan did not meet.
func verifyChartreadReader()throws {
    func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Scan reader verification: "+detail)}}
    let menu="Press 'f' to move forward, 'b' to move back, 'n' for next unread,\r\n 'd' when done, Esc or 'q' to quit without saving.\r\nTrigger instrument switch or any other key to start:"
    let session="Serial Number:     0000000\r\n\r\nPlace the instrument on its reflective white reference S/N 0000000,\r\n and then hit any key to continue,\r\n or hit Esc or Q to abort: \r\nCalibration complete\r\n\r\nReady to read strip pass AC\r\n"+menu
        + "\r\nStrip read failed due to misread (Reading is too short)\r\nHit Esc to give up, any other key to retry:\r\nReady to read strip pass AC\r\n"+menu
        + "\r\n Strip read OK (Strip read in reverse direction)\r\nReady to read strip pass AD\r\n"+menu
        + "\r\n(Warning) Seem to have read strip pass AF rather than AD!\r\nHit Return to use it anyway, any other key to retry, Esc or 'q' to give up:\r\nReady to read strip pass AD\r\n"+menu
        + "\r\nThere is at least one patch with an very unexpected response! (DeltaE 23.400000)\r\nHit Return to use it anyway, any other key to retry, Esc or 'q' to give up:\r\n Strip read OK (Already read)\r\n"
        + "Ready to read strip pass FP (!! ALL ROWS READ !!)\r\n"+menu+"d\r\nDone ? - At least one unread patch (1829, B1), Are you sure [y/n]: "
    let expected:[ScanEvent]=[.calibrate(whiteReference:true),.calibrated,.ready(strip:"AC",allRead:false),.awaiting,.problem(.misread(reason:"Reading is too short"),useAnyway:false),
        .ready(strip:"AC",allRead:false),.awaiting,.read(reversed:true,again:false),.ready(strip:"AD",allRead:false),.awaiting,
        .problem(.wrongStrip(read:"AF",wanted:"AD"),useAnyway:true),.ready(strip:"AD",allRead:false),.awaiting,
        .problem(.unexpected(deltaE:23.4),useAnyway:true),.read(reversed:false,again:true),.ready(strip:"FP",allRead:true),.awaiting,.confirmUnread(location:"B1")]
    // Whole, one character at a time, and in pieces of seven: the events must not depend on where the text breaks.
    for size in [session.count,1,7] {
        var reader=ChartreadReader(),events=[ScanEvent](),rest=Substring(session)
        while !rest.isEmpty {events += reader.feed(String(rest.prefix(size)));rest=rest.dropFirst(size)}
        try check(events==expected,"in pieces of \(size) read \(events)")
    }
    var reader=ChartreadReader()
    try check(reader.feed("Strip read failed because instruments needs calibration\nHit Esc to give up, any other key to retry:")==[.problem(.needsCalibration,useAnyway:false)],"calibration needed")
    try check(reader.feed("\nStrip read failed due to communication problem.\nHit Esc to give up, any other key to retry:")==[.problem(.communication,useAnyway:false)],"communication problem")
    try check(reader.feed("\nSet instrument sensor to calibration position,\n and then hit any key to continue,\n or hit Esc or Q to abort: ")==[.calibrate(whiteReference:false)],"another instrument's calibration request is still a calibration")
    try check(reader.feed("\nInsert the other sheet and hit any key:")==[.unknownPrompt("Insert the other sheet and hit any key:")],"a question it does not know is reported, not answered")

    let early=ScanGuidance(.misread(reason:"Reading is too short"),strip:"AC"),fast=ScanGuidance(.misread(reason:"Not enough samples per patch - Slow Down!"),strip:"B")
    try check(early.title=="Row AC wasn’t read: the scan ended early" && fast.title=="Row B wasn’t read: scanned too fast" && fast.advice=="Drag more slowly and at an even speed across the whole row.","guidance names the row, the cause and the action")
    let uneven=ScanProblem.misread(reason:"Patch recog failed - patch 7 is inconsistent")
    try check(uneven.patch==7 && ScanGuidance(uneven,strip:"H").title=="Row H wasn’t read: patch 7 read unevenly" && ScanProblem.misread(reason:"Not enough patches").patch==nil,"a patch the instrument names is named, and none is invented")
    try check(ScanGuidance(.wrongStrip(read:"AF",wanted:"AD"),strip:"AD").title=="That looked like row AF, not row AD" && ScanGuidance(.unexpected(deltaE:23.4),strip:"AD").title=="Row AD has a patch far from its expected color (ΔE 23)","guidance for the two warnings")
    try check(!(early.title+early.advice+fast.advice).contains("misread"),"guidance does not repeat chartread's wording")

    let policy=ScanRetryPolicy(misread:2,wrongStrip:0,unexpected:5)
    var retries=ScanRetries()
    let misread=ScanProblem.misread(reason:"Not enough patches")
    let first=retries.automatic(misread,strip:"A",policy:policy),second=retries.automatic(misread,strip:"A",policy:policy),third=retries.automatic(misread,strip:"A",policy:policy)
    try check(first?.attempt==1 && first?.of==2 && second?.attempt==2 && third==nil,"two automatic answers, then the scan waits for a key")
    try check(retries.automatic(misread,strip:"B",policy:policy)?.attempt==1,"the count starts again on another strip")
    retries.stripRead()
    try check(retries.automatic(.wrongStrip(read:"C",wanted:"B"),strip:"B",policy:policy)==nil && policy.attempts(for:.unexpected(deltaE:9))==3
              && policy.attempts(for:.needsCalibration)==0 && policy.attempts(for:.other(""))==0 && policy.attempts(for:.communication)==1,"only curable problems are answered automatically, at most three times")
    let perKind=ScanRetryPolicy(misread:1,wrongStrip:1)
    var kinds=ScanRetries()
    let misreadFirst=kinds.automatic(misread,strip:"A",policy:perKind),wrongAfter=kinds.automatic(.wrongStrip(read:"B",wanted:"A"),strip:"A",policy:perKind)
    try check(misreadFirst?.attempt==1 && misreadFirst?.of==1 && wrongAfter?.attempt==1 && wrongAfter?.of==1,"a misread and then a wrong strip on one row should each be attempt 1 of 1, got \(String(describing:misreadFirst)) and \(String(describing:wrongAfter))")
    try check(kinds.automatic(misread,strip:"A",policy:perKind)==nil && kinds.automatic(.wrongStrip(read:"B",wanted:"A"),strip:"A",policy:perKind)==nil,"a second misread or wrong strip on the same row should wait for a key (nil)")
    var dropped=ScanRetries()
    for _ in 0..<3 {_=dropped.automatic(misread,strip:"A",policy:policy)}
    let connection=dropped.automatic(.communication,strip:"A",policy:policy)
    try check(connection?.attempt==1 && connection?.of==1,"after three misreads a dropped connection should still be retried as attempt 1 of 1, got \(String(describing:connection))")
    print("Verified the scan reader on a sanitized i1Pro 3 Plus sequence split three ways, plain guidance for each problem, and automatic retries that stop.")
}

/// What the page shows and the keys it sends, for each thing chartread can say and each command the page offers.
func verifyScanProgress()throws {
    func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Scan progress verification: "+detail)}}
    let short=ScanProblem.misread(reason:"Reading is too short")
    var scan=ScanProgress(rows:["A","B","C","D"],patches:["A":2,"B":2,"C":2,"D":2],policy:ScanRetryPolicy(misread:1))
    try check(scan.display.title=="Starting the instrument…" && !scan.takesCommands,"nothing is asked before chartread speaks")
    _=scan.apply(.calibrate(whiteReference:false))
    try check(scan.display.hint=="Get it ready as the console below describes.","an instrument that calibrates another way is not told to use a white reference")
    try check(scan.display.key=="Press Space when it is ready.","another kind of calibration names Space, expected “Press Space when it is ready.”, got “\(scan.display.key)”")
    _=scan.apply(.calibrate(whiteReference:true))
    try check(scan.display.key=="Press Space when it is in place.","a white-reference calibration names Space, expected “Press Space when it is in place.”, got “\(scan.display.key)”")
    try check(scan.display.title=="Calibrate the instrument" && scan.display.hint=="Place it on its white reference." && scan.anyKey()==[32] && scan.anyKey()==[],"one key continues a calibration, once")
    _=scan.apply(.calibrated);_=scan.apply(.ready(strip:"A",allRead:false));_=scan.apply(.awaiting)
    var shown=scan.display
    try check(shown.letter=="A" && shown.title=="Scan row A" && shown.hint=="2 patches, in either direction" && shown.key=="Next: row B" && shown.tone == .accent,"the row wanted and the one after it")
    var ordered=ScanProgress(rows:["A","B"],patches:["A":2,"B":2],starts:["A":"A1"],policy:ScanRetryPolicy())
    _=ordered.apply(.ready(strip:"A",allRead:false));_=ordered.apply(.awaiting)
    try check(ordered.display.hint=="2 patches, starting at A1","a row of a chart in input order names where it starts, expected “2 patches, starting at A1”, got “\(ordered.display.hint)”")
    var stray=ScanProgress(rows:["A"],patches:["A":2],policy:ScanRetryPolicy())
    _=stray.apply(.ready(strip:"Q",allRead:false));_=stray.apply(.awaiting)
    try check(stray.display.title=="Scan row Q" && stray.display.hint=="","a row the chart does not list has no patch hint, expected an empty hint, got “\(stray.display.hint)”")
    try check(scan.anyKey()==[] && scan.useAnyway()==[],"no key is sent at the strip menu, where it would start a reading")
    _=scan.apply(.read(reversed:false,again:false))
    try check(scan.marks["A"] == .read && scan.display.title=="Row A read" && scan.patchesRead==2 && scan.unreadRows==3,"a read row is counted")
    _=scan.apply(.ready(strip:"B",allRead:false));_=scan.apply(.awaiting)
    try check(scan.apply(.problem(short,useAnyway:false))==[32] && scan.marks["B"] == .failed,"a misread is answered within the allowance and the row marked")
    _=scan.apply(.ready(strip:"B",allRead:false));_=scan.apply(.awaiting);shown=scan.display
    try check(shown.title=="Row B wasn’t read: the scan ended early" && shown.key=="Retrying automatically, attempt 1 of 1. Scan row B again." && shown.tone == .danger && !shown.useAnyway,"the problem stays in view while the row is tried again")
    try check(scan.apply(.problem(short,useAnyway:false))==[] && scan.display.key=="One automatic attempt used. Press Space to try again." && scan.anyKey()==[32],"once the allowance is used the scan waits for a key")
    _=scan.apply(.ready(strip:"B",allRead:false));_=scan.apply(.awaiting);_=scan.apply(.read(reversed:true,again:false))
    _=scan.apply(.ready(strip:"C",allRead:false));_=scan.apply(.awaiting)
    try check(scan.apply(.problem(.wrongStrip(read:"D",wanted:"C"),useAnyway:true))==[],"a doubtful reading is never kept or retried unasked")
    shown=scan.display
    try check(shown.title=="That looked like row D, not row C" && shown.useAnyway && shown.tone == .warning && scan.useAnyway()==[13],"Use Anyway is offered where chartread offers it, and sends Return")
    var mixed=ScanProgress(rows:["A","B"],patches:["A":2,"B":2],policy:ScanRetryPolicy(misread:1,wrongStrip:1))
    _=mixed.apply(.ready(strip:"A",allRead:false));_=mixed.apply(.awaiting)
    try check(mixed.apply(.problem(short,useAnyway:false))==[32],"a misread within its allowance should send [32]")
    _=mixed.apply(.ready(strip:"A",allRead:false));_=mixed.apply(.awaiting)
    try check(mixed.apply(.problem(.wrongStrip(read:"B",wanted:"A"),useAnyway:true))==[32],"a wrong strip after a retried misread on the same row should send [32] from its own allowance")
    _=mixed.apply(.ready(strip:"A",allRead:false));_=mixed.apply(.awaiting)
    try check(mixed.apply(.problem(.wrongStrip(read:"B",wanted:"A"),useAnyway:true))==[] && mixed.display.key.hasPrefix("One automatic attempt used."),"a second wrong strip should wait with a key line beginning 'One automatic attempt used.', got “\(mixed.display.key)”")
    var doubted=ScanProgress(rows:["A","B"],patches:["A":2,"B":2],policy:ScanRetryPolicy(unexpected:3))
    _=doubted.apply(.ready(strip:"A",allRead:false));_=doubted.apply(.awaiting);_=doubted.apply(.problem(.wrongStrip(read:"B",wanted:"A"),useAnyway:true));_=doubted.useAnyway()
    try check(doubted.apply(.problem(.unexpected(deltaE:30),useAnyway:true))==[] && doubted.display.useAnyway,"a reading the person kept is not thrown away by a retry of chartread's next doubt")
    _=scan.apply(.ready(strip:"D",allRead:false))
    try check(scan.marks["C"] == .kept && scan.skipRow()==[],"a kept row is marked kept; a command waits for the strip menu")
    try check(scan.apply(.awaiting)==[110] && scan.marks["D"] == .failed,"Skip Row marks the row and asks for the next unread one")
    _=scan.apply(.ready(strip:"D",allRead:false))
    try check(scan.apply(.awaiting)==[102],"when chartread stays on the skipped row it is moved forward")
    _=scan.apply(.ready(strip:"A",allRead:false));_=scan.apply(.awaiting)
    try check(scan.display.key=="Row D skipped. It stays marked until it is read." && scan.finish()==[100] && scan.apply(.confirmUnread(location:"D1"))==[121],"Finish saves what was read, unread rows and all")
    scan.ended()
    try check(scan.waiting == .finished && !scan.takesCommands && scan.anyKey()==[],"nothing is sent once chartread has gone")

    var waiting=ScanProgress(rows:["A","B"],patches:["A":2,"B":2],read:["B"],policy:ScanRetryPolicy())
    try check(waiting.marks["B"] == .read && waiting.patchesRead==2,"rows a resumed scan already holds start as read")
    _=waiting.apply(.ready(strip:"A",allRead:false));_=waiting.apply(.awaiting)
    let uneven=ScanProblem.misread(reason:"Patch recog failed - patch 2 is inconsistent")
    try check(waiting.apply(.problem(uneven,useAnyway:false))==[] && waiting.badPatch["A"]==2,"with no allowance the scan asks, and the patch named is kept for the chart")
    try check(waiting.finish()==[32] && waiting.apply(.ready(strip:"A",allRead:false))==[] && waiting.apply(.awaiting)==[100],"Finish during a problem returns to the menu first")
    try check(waiting.apply(.read(reversed:false,again:false))==[] && waiting.badPatch["A"]==nil,"reading the row clears its marked patch")
    // chartread's own moves, and a row picked on the chart.
    var moving=ScanProgress(rows:["A","B","C","D","E"],patches:["A":2,"B":2,"C":2,"D":2,"E":2],read:["B"],policy:ScanRetryPolicy())
    _=moving.apply(.ready(strip:"A",allRead:false));_=moving.apply(.awaiting)
    try check(moving.move(.next)==[102] && moving.move(.next)==[],"a move is sent at the menu; a second press waits its turn")
    _=moving.apply(.ready(strip:"B",allRead:false))
    try check(moving.apply(.awaiting)==[102],"the waiting press moves on once chartread is back at its menu")
    _=moving.apply(.ready(strip:"C",allRead:false));_=moving.apply(.awaiting)
    try check(moving.move(.previous)==[98],"Previous is chartread's own key")
    _=moving.apply(.ready(strip:"B",allRead:false));_=moving.apply(.awaiting)
    try check(moving.display.title=="Row B is already read" && moving.display.tone == .success && moving.move(.nextUnread)==[110] && moving.fraction==0.2,"a read row says so, and Next Unread leaves it by chartread's own key")
    _=moving.apply(.ready(strip:"C",allRead:false));_=moving.apply(.awaiting)
    try check(moving.go(to:"A")==[98] && moving.focus=="A" && moving.display.title=="Moving to row A…" && !moving.takesCommands && moving.go(to:"E")==[],"a picked row is gone to the shorter way, and nothing else is taken on the way")
    _=moving.apply(.ready(strip:"B",allRead:false))
    try check(moving.apply(.awaiting)==[98],"one row at a time, each from the menu")
    _=moving.apply(.ready(strip:"A",allRead:false))
    try check(moving.apply(.awaiting)==[] && moving.takesCommands && moving.display.title=="Scan row A","the move ends on the row picked")
    try check(moving.apply(.problem(short,useAnyway:false))==[] && moving.go(to:"E")==[32] && moving.apply(.ready(strip:"A",allRead:false))==[] && moving.apply(.awaiting)==[98],"a row picked during a problem leaves the problem first, then goes back round to it")
    let covered=ScanCoverage(read:220,total:3564),nearly=ScanCoverage(read:3563,total:3564),stopped=ScanCoverage(read:80,total:80)
    try check(covered.title=="Partly scanned · 6%" && covered.detail.hasPrefix("220 of 3,564 patches read.") && nearly.percent==99 && stopped.title=="Scan not finished","an unfinished scan says how far it got and never rounds up to finished")

    var asked=ScanProgress(rows:["A","B"],patches:["A":2,"B":2],policy:ScanRetryPolicy())
    _=asked.apply(.ready(strip:"A",allRead:false));_=asked.apply(.confirmUnread(location:"A1"))
    try check(asked.waiting == .unread(location:"A1") && asked.answerUnread(false)==[110],"a finish this page did not ask for is put to the person")
    _=asked.apply(.unknownPrompt("Insert the other sheet and hit any key:"))
    try check(asked.display.tone == .warning && asked.anyKey()==[],"a question the page does not know is never answered for the person")
    _=asked.apply(.ready(strip:"B",allRead:true))
    try check(asked.display.title=="Every row is read","the end of the chart is said plainly")

    // A chart whose locations map no rows, as the app's own number-first labels did: chartread's events alone say what it holds.
    var unmapped=ScanProgress(rows:[],patches:[:],policy:ScanRetryPolicy())
    _=unmapped.apply(.ready(strip:"6",allRead:false));_=unmapped.apply(.awaiting)
    try check(!unmapped.holdsReadings,"an unmapped scan holds no readings before chartread reads a row, expected holdsReadings false")
    _=unmapped.apply(.read(reversed:false,again:false))
    try check(unmapped.holdsReadings,"a row read on an unmapped chart is held, expected holdsReadings true")
    try check(unmapped.patchesRead==0,"an unmapped chart counts no patches, expected 0, got \(unmapped.patchesRead)")
    try check(unmapped.unfinished,"an unmapped scan is unfinished until chartread says every row is read, expected unfinished true")
    try check(unmapped.unreadTitle=="Finish with rows unread?","an unmapped scan asks without a row count, expected “Finish with rows unread?”, got “\(unmapped.unreadTitle)”")
    _=unmapped.apply(.ready(strip:"7",allRead:false));_=unmapped.apply(.awaiting)
    try check(unmapped.finish()==[100],"Finish on an unmapped chart has chartread save, expected [100]")
    var keptUnmapped=ScanProgress(rows:[],patches:[:],policy:ScanRetryPolicy())
    _=keptUnmapped.apply(.ready(strip:"6",allRead:false));_=keptUnmapped.apply(.awaiting)
    _=keptUnmapped.apply(.problem(.wrongStrip(read:"7",wanted:"6"),useAnyway:true))
    try check(keptUnmapped.useAnyway()==[13] && !keptUnmapped.holdsReadings,"Use Anyway sends Return and holds nothing until chartread moves on, expected [13] and holdsReadings false")
    _=keptUnmapped.apply(.ready(strip:"7",allRead:false))
    try check(keptUnmapped.holdsReadings,"a row kept by Use Anyway on an unmapped chart is held once chartread moves on, expected holdsReadings true")
    var resuming=ScanProgress(rows:[],patches:[:],policy:ScanRetryPolicy())
    resuming.resumed()
    try check(resuming.holdsReadings,"a resumed scan holds the readings it resumed, expected holdsReadings true")
    _=resuming.apply(.ready(strip:"6",allRead:true))
    try check(!resuming.unfinished,"chartread's ALL ROWS READ finishes an unmapped scan, expected unfinished false")
    print("Verified what the scan page shows and sends for calibration, reads, retries, kept and skipped rows, finishing and unknown questions.")
}

/// The chart model and the page-image grid the scan view draws from.
func verifyScanChart(in folder:URL)throws {
    func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Scan chart verification: "+detail)}}
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    func table(_ kind:String,_ locations:[String],extra:[String]=[])throws->WorkTable {
        let url=folder.appendingPathComponent(UUID().uuidString+".cgats")
        let lines=[kind]+extra+["NUMBER_OF_FIELDS 5","BEGIN_DATA_FORMAT","SAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B","END_DATA_FORMAT","NUMBER_OF_SETS \(locations.count)","BEGIN_DATA"]
            + locations.enumerated().map{"\($0.offset+1) \"\($0.element)\" \($0.offset*10) 50 100"}+["END_DATA",""]
        try Data(lines.joined(separator:"\n").utf8).write(to:url)
        return try WorkTable.read(url).first!
    }
    let chart=ScanChart(try table("CTI2",["Z1","Z2","AA1","AA2","A2","A1","B1"],extra:["STEPS_IN_PASS \"2\"","PASSES_IN_STRIPS2 \"2,2\""]),pageCount:2)
    try check(chart.rows.map(\.name)==["A","B","Z","AA"] && chart.rows.map(\.page)==[0,0,1,1] && chart.steps==2 && chart.passes==[2,2],"rows in the order the instrument reads them, on their pages")
    try check(chart.starts==["A":"A1","B":"B1","Z":"Z1","AA":"AA1"],"a chart without RANDOM_START names each row's first location, expected A1, B1, Z1, AA1, got \(chart.starts)")
    let randomized=ScanChart(try table("CTI2",["A1","A2","B1"],extra:["RANDOM_START \"0\""]),pageCount:1)
    try check(randomized.starts.isEmpty,"a randomized chart (RANDOM_START) has no starting location, expected none, got \(randomized.starts)")
    try check(chart.rows[0].locations==["A1","A2"] && chart.rows[1].patches==1 && chart.rows[1].recipes[1]==nil && chart.rows[0].recipes[0] != nil,"patches by position, with a short row left short")
    try check(chart.rowsRead(in:try table("CTI3",["A1","A2","B1","Z1"]))==["A","B"],"only rows read in full count as read")
    let unsplit=ScanChart(try table("CTI2",["A1","B1","C1"]),pageCount:2)
    try check(unsplit.passes==[2,1] && unsplit.rows.map(\.page)==[0,0,1] && ScanChart.place("12")==nil && ScanChart.place("AB12")?.patch==12,"a chart that does not say how its rows fall on pages is shared across them")
    // Blank Row and Column labels give numbered rows and lettered patches: either order reads as row, then patch.
    for (location,row,patch) in [("6N","6",14),("1AA","1",27),("2A1","2A",1)] {
        let place=ScanChart.place(location)
        try check(place?.row==row && place?.patch==patch,"\(location) is patch \(patch) of row \(row), got \(String(describing:place))")
    }
    try check(ScanChart.place("12")==nil && ScanChart.place("A")==nil,"a location with no row or no patch has no place, expected nil for 12 and A")
    let numbered=try table("CTI2",["10A","2B","2A","1A","6N"])
    let numberedRows=ScanChart(numbered,pageCount:1).rows.map(\.name)
    try check(numberedRows==["1","2","6","10"],"numbered rows in reading order, expected 1, 2, 6, 10, got \(numberedRows)")
    let coverage=ChartCoverage(numbered,[]).positions.map{$0.map{[$0.0,$0.1]}}
    try check(coverage==[[3,0],[1,1],[1,0],[0,0],[2,13]],"the Target layout grid places numbered rows by reading order, expected (3,0) (1,1) (1,0) (0,0) (2,13), got \(coverage)")

    // A page as printtarg lays it out: passes down the sheet side by side, sparse labels above, a caption beside.
    let width=600,height=400,grid=CGRect(x:40,y:60,width:520,height:300)
    guard let context=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else{throw WorkError("No drawing context.")}
    context.setFillColor(CGColor(gray:1,alpha:1));context.fill(CGRect(x:0,y:0,width:width,height:height))
    for column in 0..<13 {
        for step in 0..<6 {
            context.setFillColor(CGColor(srgbRed:CGFloat(column)/14,green:CGFloat(step)/7,blue:0.4,alpha:1))
            context.fill(CGRect(x:40+column*40,y:height-60-(step+1)*50,width:40,height:50))
        }
        context.setFillColor(CGColor(gray:0,alpha:1));context.fill(CGRect(x:56+column*40,y:height-44,width:6,height:10))
    }
    context.fill(CGRect(x:575,y:80,width:4,height:200))
    guard let page=context.makeImage(),let found=ScanChartImage.grid(in:page) else{throw WorkError("Scan chart verification: no grid found in a page.")}
    try check(abs(found.minX-grid.minX)<=2 && abs(found.minY-grid.minY)<=2 && abs(found.width-grid.width)<=3 && abs(found.height-grid.height)<=3,"the patch grid without its labels or caption, found \(found)")
    let file=folder.appendingPathComponent("page.tif")
    guard let destination=CGImageDestinationCreateWithURL(file as CFURL,UTType.tiff.identifier as CFString,1,nil) else{throw WorkError("Cannot write the page fixture.")}
    CGImageDestinationAddImage(destination,page,nil);guard CGImageDestinationFinalize(destination) else{throw WorkError("Cannot finish the page fixture.")}
    guard let turned=ScanChartImage.rows(of:file,passes:13,steps:6),let bitmap=Optional(NSBitmapImageRep(cgImage:turned)) else{throw WorkError("Scan chart verification: the page was not turned.")}
    // The first pass (left of the sheet) becomes the top row, and its first patch (top of the sheet) the right end.
    let first=bitmap.colorAt(x:turned.width-10,y:10),last=bitmap.colorAt(x:10,y:turned.height-10)
    try check(abs(turned.width-300)<=3 && abs(turned.height-520)<=3 && (first?.redComponent ?? 1)<0.1 && (first?.greenComponent ?? 1)<0.1 && (last?.redComponent ?? 0)>0.8 && (last?.greenComponent ?? 0)>0.6,"the grid turned a quarter to the right")
    let blank=CGContext(data:nil,width:64,height:64,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
    blank.setFillColor(CGColor(gray:1,alpha:1));blank.fill(CGRect(x:0,y:0,width:64,height:64))
    try check(ScanChartImage.grid(in:blank.makeImage()!)==nil,"a page with no grid gives none, so the rows are drawn from the recipes")
    print("Verified the scan chart's rows, pages and resumed rows, and the patch grid cut from a page image and turned to rows.")
}

/// An eight-row chart of eighty patches for the stand-ins to read: rows A to H of patches 1 to 10, or, as blank Row and
/// Column labels lay it out, rows 1 to 8 of patches A to J.
func scanFixtureChart(in folder:URL,numberFirst:Bool=false)throws->URL {
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    let names=numberFirst ? (1...8).map(String.init):["A","B","C","D","E","F","G","H"],target=folder.appendingPathComponent("chart.ti2")
    let letters=["A","B","C","D","E","F","G","H","I","J"]
    var lines=["CTI2","STEPS_IN_PASS \"10\"","RANDOM_START \"0\"","NUMBER_OF_FIELDS 8","BEGIN_DATA_FORMAT","SAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B XYZ_X XYZ_Y XYZ_Z","END_DATA_FORMAT","NUMBER_OF_SETS 80","BEGIN_DATA"]
    for (row,name) in names.enumerated() {for patch in 1...10 {lines.append("\(row*10+patch) \"\(name)\(numberFirst ? letters[patch-1]:String(patch))\" \(row*12).0 \(patch*10).0 50.0 \(20+row).5 \(30+patch).5 25.0")}}
    try Data((lines+["END_DATA",""]).joined(separator:"\n").utf8).write(to:target)
    return target
}

/// A whole scan on the page, with a stand-in for one strip-reading instrument: problems, a kept row, a skipped row,
/// a partial save and the resumed scan that completes it. The stand-in runs unannounced, as chartread would, with
/// the instrument to imitate in LIGHTPRESS_MOCK_INSTRUMENT.
func verifyScanPage(in folder:URL,instrument simulated:SimulatedInstrument)throws {
    func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Scan page verification with "+simulated.name+": "+detail)}}
    let instrument=try simulated.program("chartread"),mode=simulated.conditions.contains("M1") ? "M1":simulated.conditions[0]
    let fm=FileManager.default,target=try scanFixtureChart(in:folder)

    func run(_ acquisition:ChartAcquisition,steps:(ScanPage,ScanSession,(String,@escaping()->Bool)throws->Void)throws->Void)throws->AcquisitionAttempt {
        let chart=ScanChart(acquisition.target,pageCount:0)
        var read=Set<String>()
        if fm.fileExists(atPath:acquisition.raw.path),let prior=try WorkTable.read(acquisition.raw).first {read=chart.rowsRead(in:prior)}
        let page=ScanPage(chart:chart,pages:[],name:"chart.ti2")
        var result:Result<AcquisitionAttempt,Error>?
        let progress=ScanProgress(rows:chart.rows.map(\.name),patches:Dictionary(uniqueKeysWithValues:chart.rows.map{($0.name,$0.patches)}),starts:chart.starts,read:read,policy:ScanRetryPolicy(misread:1))
        let session=try ScanSession(acquisition:acquisition,progress:progress,executable:instrument){result=$0}
        page.attach(session)
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:590,height:520),styleMask:[.titled,.resizable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.contentView=page.view;window.layoutIfNeeded();page.fitChart()
        defer{page.close();session.stop();window.close()}
        func wait(_ what:String,_ done:@escaping()->Bool)throws {
            let limit=Date().addingTimeInterval(15)
            while !done() {
                guard Date()<limit else{throw WorkError("Scan page verification: waited too long for "+what+" · showing “"+page.title.stringValue+"”")}
                RunLoop.current.run(until:Date().addingTimeInterval(0.01))
            }
        }
        try steps(page,session,wait)
        try wait("chartread to exit"){result != nil}
        return try result!.get()
    }
    func atMenu(_ session:ScanSession,_ row:String)->Bool {session.progress.atStripMenu && session.progress.current==row && session.progress.waiting == .scan}

    let first=try ChartAcquisition(target:target,readings:nil,mode:mode,job:nil,previous:nil,folder:folder.appendingPathComponent("first"))
    let partial=try run(first){page,session,wait in
        func scan(_ row:String)throws {try wait("row "+row+" to be asked for"){atMenu(session,row)};session.send(" ")}
        try wait("the calibration question"){session.progress.answersKey}
        try check(page.title.stringValue=="Calibrate the instrument" && page.letter.stringValue.isEmpty && !page.skip.isEnabled && !page.finish.isEnabled && page.stop.isEnabled,"calibration is asked for with only Stop Scan on offer")
        page.view.keyDown(with:NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:0,context:nil,characters:" ",charactersIgnoringModifiers:" ",isARepeat:false,keyCode:49)!)
        try wait("row A"){atMenu(session,"A")}
        let host=page.view
        func inside(_ view:NSView)->Bool {host.bounds.insetBy(dx:-0.5,dy:-0.5).contains(view.convert(view.bounds,to:host))}
        host.layoutSubtreeIfNeeded()
        try check(!session.progress.holdsReadings,"a new scan holds no readings before row A is read, expected holdsReadings false")
        try check(page.letter.stringValue=="A" && page.title.stringValue=="Scan row A" && page.hint.stringValue=="10 patches, in either direction" && page.key.stringValue=="Next: row B" && page.useAnyway.isHidden,"the band says which row to scan and what follows")
        try check([page.letter,page.title,page.hint,page.key,page.scroll].allSatisfy(inside) && page.scroll.frame.height>=140 && page.letter.frame.height>=90,"the band and chart fit the room the page has in the workspace's smallest window")
        try check(page.skip.isEnabled && page.calibrate.isEnabled && page.finish.isEnabled && page.commands.map(\.title)==["Skip Row","Calibrate…","Finish…","Stop Scan"],"the scan's commands, in toolbar order")
        try check(page.chartView.frames.count==8 && page.chartView.current=="A" && page.chartView.frames["A"]!.minY<page.chartView.frames["B"]!.minY,"each row has its place on the sheet, first on top")
        try scan("A");try scan("B")
        try wait("row C"){atMenu(session,"C")}
        let rowA=page.chartView.frames["A"]!,clip=page.scroll.contentView
        try wait("the sheet to bring row C to the middle"){abs(clip.bounds.midY-page.chartView.frames["C"]!.midY)<1.5}
        try check(rowA.maxY<clip.bounds.midY && page.chartView.marks["A"] == .read && page.chartView.marks["C"] == .unread,"read rows are marked and pass above the middle")
        let chartValue={page.chartView.accessibilityValue() as? String ?? ""}
        try check(page.chartView.accessibilityLabel()=="Chart" && chartValue()=="2 of 8 rows read. Current row C: not read","VoiceOver hears the chart as 'Chart' with '2 of 8 rows read. Current row C: not read', got '\(chartValue())'")
        session.send(" ")
        try wait("the retry of row C"){atMenu(session,"C") && session.progress.problem != nil}
        try check(page.title.stringValue=="Row C wasn’t read: the scan ended early" && page.key.stringValue=="Retrying automatically, attempt 1 of 1. Scan row C again." && page.chartView.marks["C"] == .failed && page.letter.textColor == .systemRed,"a misread is explained in place and retried")
        try check(!page.console.string.isEmpty && page.consoleLine.stringValue.hasSuffix("any other key to start:") && !page.title.stringValue.contains("misread"),"chartread's own words stay in the console")
        try scan("C");try scan("D")
        try scan("E")
        try wait("the wrong-row question"){session.progress.waiting == .key}
        try check(page.title.stringValue=="That looked like row G, not row E" && !page.useAnyway.isHidden && page.letter.textColor == .systemOrange && page.key.stringValue=="Press Space to try again.","a wrong row waits for the person and offers Use Anyway")
        page.useAnyway.performClick(nil)
        try wait("row F"){atMenu(session,"F")}
        try check(session.progress.marks["E"] == .kept && page.chartView.marks["E"] == .kept,"a reading kept by Use Anyway is marked kept")
        try scan("F");try scan("G")
        try wait("the retry of row G"){atMenu(session,"G") && session.progress.problem != nil}
        try check(page.title.stringValue=="Row G wasn’t read: patch 7 read unevenly" && page.chartView.badPatch["G"]==7 && page.chartView.patchFrame(page.chart.rows[6],7) != nil,"the patch chartread names is marked on the sheet")
        _=page.skip.sendAction(page.skip.action,to:page.skip.target)
        try wait("row H"){atMenu(session,"H")}
        try check(page.chartView.marks["G"] == .failed && page.key.stringValue=="Row G skipped. It stays marked until it is read.","a skipped row stays marked")
        try scan("H")
        try wait("the skipped row to come round again"){atMenu(session,"G")}
        try check(chartValue()=="7 of 8 rows read, kept: E. Not read after a problem or a skip: G. Current row G: not read after a problem or a skip, patch 7 marked","the chart's value names E as kept and G as not read after a problem or a skip with patch 7 marked, got '\(chartValue())'")
        try check(page.subtitle=="chart.ti2 · 70 of 80 patches read (87%) · "+mode && abs(page.meter.doubleValue-0.875)<0.001,"progress for the window's subtitle and the meter under the band")
        try check(page.stepper.isEnabled && page.nextUnread.isEnabled && inside(page.stepper) && inside(page.nextUnread) && page.stepper.convert(page.stepper.bounds,to:host).intersection(page.scroll.frame).isEmpty,"the row controls sit in the band, clear of the chart")
        // Pick row B on the sheet, as a click does: chartread is walked there and back by its own keys.
        let chartView=page.chartView,rowB=chartView.frames["B"]!
        try check(chartView.row(at:NSPoint(x:rowB.midX,y:rowB.midY))=="B" && chartView.row(at:NSPoint(x:rowB.midX,y:-50))==nil,"a click finds the row under it")
        chartView.onPick?("B")
        try wait("row B to be reached"){atMenu(session,"B")}
        try check(page.title.stringValue=="Row B is already read" && page.chartView.current=="B","a picked row is reached and shown as read")
        try check(chartValue().hasSuffix(". Current row B: read") && !chartValue().contains("is next"),"the chart's value ends 'Current row B: read' and never says 'is next', got '\(chartValue())'")
        page.view.keyDown(with:NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:0,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:125)!)
        try wait("the down arrow to move to row C"){atMenu(session,"C")}
        _=page.nextUnread.sendAction(page.nextUnread.action,to:page.nextUnread.target)
        try wait("Next Unread to return to row G"){atMenu(session,"G")}

        page.toggleConsole();host.layoutSubtreeIfNeeded()
        try check(inside(page.console.enclosingScrollView!) && inside(page.entry) && page.scroll.frame.height>=140,"the console opens under the chart without pushing it out")
        page.popOutConsole()
        try check(page.consoleWindow?.isVisible==true && page.console.window===page.consoleWindow && page.consoleWindow?.title=="Scan Console","the console pops out to a window of its own")
        page.consoleWindow?.performClose(nil);host.layoutSubtreeIfNeeded()
        try check(page.consoleWindow==nil && page.console.window===host.window && inside(page.console.enclosingScrollView!),"closing that window docks the console again")
        page.toggleConsole()
        try check(session.progress.holdsReadings && session.progress.unfinished,"seven rows read with one unread, expected holdsReadings and unfinished both true")
        session.finish()
    }
    try check(partial.outcome == .partial && partial.observations==70 && partial.exitStatus==0,"Finish saves the seven rows read as a partial scan, got \(partial.outcome) \(partial.observations)")
    let transcript=try String(contentsOf:first.log,encoding:.utf8)
    try check(transcript.contains("Done ? - At least one unread patch") && transcript.contains("Written session.ti3 file"),"the whole exchange is in the saved transcript")

    // A stand-in's readings are added to only by a stand-in, and refused before the attempt makes its folder.
    let unmarked=folder.appendingPathComponent("resumed unmarked")
    do{
        _=try ChartAcquisition(target:target,readings:first.raw,mode:mode,job:nil,previous:partial,folder:unmarked)
        throw WorkError("a resume of a stand-in's readings with no stand-in was started")
    }catch let error as WorkError where error.message==SimulatedInstrument.mismatch(true){}
    try check(!fm.fileExists(atPath:unmarked.path),"a refused resume, expected no folder at "+unmarked.lastPathComponent)
    let resumed=try ChartAcquisition(target:target,readings:first.raw,mode:mode,job:nil,previous:partial,folder:folder.appendingPathComponent("resumed"),simulating:simulated)
    let complete=try run(resumed){page,session,wait in
        try wait("the calibration question"){session.progress.answersKey}
        try check(session.progress.holdsReadings && session.progress.unfinished,"a resumed scan holds its earlier readings before any row is read, with row G unread, expected holdsReadings and unfinished both true")
        try check(page.chartView.marks.filter{$0.value == .read}.count==7 && page.chartView.marks["G"] == .unread,"a resumed scan opens with its saved rows marked read")
        session.anyKey()
        try wait("row G"){atMenu(session,"G")}
        session.send(" ")
        // The scripted instrument stages its row G problem afresh in each run.
        try wait("the retry of row G"){atMenu(session,"G") && session.progress.problem != nil}
        session.send(" ")
        try wait("every row read"){session.progress.allRead && session.progress.atStripMenu}
        try check(page.title.stringValue=="Every row is read" && page.letter.textColor == .systemGreen && session.progress.unreadRows==0,"the end of the chart is said plainly")
        try check(!session.progress.unfinished,"every row read, expected unfinished false")
        session.finish()
    }
    try check(complete.outcome == .complete && complete.observations==80 && complete.priorReadingsSHA256==partial.rawSHA256,"the resumed scan completes the chart")
    // What a stand-in saves is marked in the file itself, so it is known for what it is wherever it travels.
    let saved=try WorkTable.read(resumed.raw).first
    try check(saved?.simulated==true && complete.spectralBands==(simulated.spectral ? 36:0),"the saved readings are marked as never measured, with spectra only from a spectral instrument: \(complete.spectralBands) bands")
    var stage=ProjectMeasurements(target:try ProjectMeasurements.Input(WorkFile(id:UUID(),path:"chart.ti2",digest:try OpenWork.stream(target).digest),target,indexOnly:true))
    stage.selection=try ProjectMeasurements.Input(WorkFile(id:UUID(),path:"session.ti3",digest:complete.rawSHA256),resumed.raw)
    try check(stage.simulated && !stage.ready && stage.selection.map(stage.isComplete)==true,"complete readings from a stand-in are not ready to build from")
    do{
        _=try CandidateBuild(resumed.raw,reference:URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/AdobeRGB1998.icc"),matte:true,name:"Simulated",folder:folder.appendingPathComponent("build"))
        throw WorkError("a profile was built")
    }catch let error as WorkError{try check(error.message==SimulatedInstrument.refusal,"a build from a stand-in's readings is refused: "+error.message)}
    // A chart laid out with blank Row and Column labels: rows 1 to 8, patches A to J.
    let numbered=try ChartAcquisition(target:try scanFixtureChart(in:folder.appendingPathComponent("number first"),numberFirst:true),readings:nil,mode:mode,job:nil,previous:nil,
        folder:folder.appendingPathComponent("number first scan"))
    let rowOne=try run(numbered){page,session,wait in
        try wait("the calibration question"){session.progress.answersKey}
        session.anyKey()
        try wait("row 1"){atMenu(session,"1")}
        try check(page.title.stringValue=="Scan row 1" && page.chartView.frames.count==8,"a numbered chart asks for row 1 with its 8 rows drawn, expected “Scan row 1” and 8 frames, got “\(page.title.stringValue)” and \(page.chartView.frames.count)")
        session.send(" ")
        try wait("row 2"){atMenu(session,"2")}
        session.finish()
    }
    try check(rowOne.outcome == .partial && rowOne.observations==10,"Finish after row 1 of a numbered chart saves its 10 readings, got \(rowOne.outcome) \(rowOne.observations)")
    print("Verified a scan on the page with a stand-in for the "+simulated.name+": calibration by key, automatic retry, Use Anyway, a marked patch, Skip Row, the docking console, a partial save, its resumed completion and a refused build.")
}

func verifyAcquisitionWorkflow(in root:URL)throws {
    try verifyChartreadReader()
    try verifyScanProgress()
    try verifyScanChart(in:root.appendingPathComponent("Scan chart"))
    let fm=FileManager.default
    try fm.createDirectory(at:root,withIntermediateDirectories:true)
    func path(_ name:String)->URL{root.appendingPathComponent(name)}
    let fields="SAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B"
    func chart(_ measured:Bool,_ count:Int,mode:String="M1",filter:String?=nil)->String {
        let coords=["1 A1 0 0 0","2 A2 100 100 100"]
        let values=[" 2 3 1 4 3"," 91 95 78 87 88"]
        let headers=measured ? ["CTI3","DEVICE_CLASS OUTPUT",filter.map{"INSTRUMENT_FILTER \""+$0+"\""} ?? "MEASUREMENT_CONDITION "+mode,"SPECTRAL_BANDS 2"]:["CTI2"]
        let names=fields+(measured ? " XYZ_X XYZ_Y XYZ_Z SPEC_380 SPEC_390":"")
        let format=["NUMBER_OF_FIELDS "+(measured ? "10":"5"),"BEGIN_DATA_FORMAT",names,"END_DATA_FORMAT","NUMBER_OF_SETS "+String(count),"BEGIN_DATA"]
        let lines=(0..<count).map{coords[$0]+(measured ? values[$0]:"")}
        return (headers+format+lines+["END_DATA",""]).joined(separator:"\n")
    }
    let targetURL=path("chart.ti2"),mock=path("instrument")
    try Data(chart(false,2).utf8).write(to:targetURL)
    let target=WorkFile(id:UUID(),path:"chart.ti2",digest:try OpenWork.stream(targetURL).digest)
    func declared(_ text:String)throws->String?{ChartAcquisition.declaredMode(try WorkTable.read(Data(text.utf8)).first!)}
    for (filter,expected) in [("UVCUT","M2"),("POLARIZED","M3")] {
        let mode=try declared(chart(true,2,filter:filter))
        try acquisitionCheck(mode==expected,"INSTRUMENT_FILTER "+filter+", expected "+expected+", got "+(mode ?? "nil"))
    }
    let d65=try declared(chart(true,2,filter:"D65"))
    try acquisitionCheck(d65==nil,"INSTRUMENT_FILTER D65, expected no condition, got "+(d65 ?? "nil"))
    let unlabeled=try declared(chart(true,2).replacingOccurrences(of:"MEASUREMENT_CONDITION M1\n",with:""))
    try acquisitionCheck(unlabeled==nil,"no condition keyword, expected no condition, got "+(unlabeled ?? "nil"))
    let labeled=try declared(chart(true,2))
    try acquisitionCheck(labeled=="M1","MEASUREMENT_CONDITION M1, expected M1, got "+(labeled ?? "nil"))
    let uvURL=path("uvcut.ti3");try Data(chart(true,2,filter:"UVCUT").utf8).write(to:uvURL)
    try acquisitionCheck((try? ChartAcquisition(target:targetURL,readings:uvURL,mode:"M1",job:nil,previous:nil,folder:path("uvcut-as-M1")))==nil,"resuming UVCUT readings as M1, expected a refusal")
    let uvResume=try ChartAcquisition(target:targetURL,readings:uvURL,mode:"M2",job:nil,previous:nil,folder:path("uvcut-as-M2"))
    try acquisitionCheck(uvResume.mode=="M2","resuming UVCUT readings as M2, expected mode M2, got "+uvResume.mode)
    let condition=Dictionary(uniqueKeysWithValues:PrintJobSnapshot.fields.map{($0.0,"Recorded "+$0.1)})
    var job=PrintJobSnapshot(id:UUID(),printed:Date(),targetSHA256:target.digest!,name:"Synthetic sheet",condition:condition,pages:[],inspection:"Test")
    job.condition["inkUsage"]=nil;try acquisitionCheck(job.conditionID==nil && job.missing==["Ink Usage"],"unknown lock setting")
    job=try job.fillingMissing(["inkUsage":"Recorded Ink Usage"],pages:[],inspection:"Test")
    try acquisitionCheck(job.conditionID?.count==64,"resolved condition")
    try acquisitionCheck((try? job.fillingMissing(["inkUsage":"changed"],pages:[],inspection:""))==nil,"immutable printed setting")
    func recordPrintJob(_ choice:String?)throws->PrintJobSnapshot {
        var saved=[PrintJobSnapshot](),saves=0
        let view=PrintJobEditor.makeView(target:try ProjectMeasurements.Input(target,targetURL),condition:condition,jobs:[],rasterURLs:[targetURL]){job in
            saves+=1;if let index=saved.firstIndex(where:{$0.id==job.id}) {saved[index]=job}else{saved.append(job)}
        }
        guard let raster=descendants(view,NSPopUpButton.self).first(where:{$0.accessibilityLabel()=="Printed raster"}) else{throw WorkError("A new print job has no Printed raster pop-up.")}
        try acquisitionCheck(raster.itemTitles==["Target’s pages (1)","Other Files…","Not recorded"],"Printed raster choices for a target with one page, expected Target’s pages (1), Other Files… and Not recorded, got \(raster.itemTitles)")
        try acquisitionCheck(raster.titleOfSelectedItem=="Target’s pages (1)","Printed raster on a new job, expected Target’s pages (1), got "+(raster.titleOfSelectedItem ?? "nil"))
        if let choice {
            raster.selectItem(withTitle:choice);_=raster.sendAction(raster.action,to:raster.target)
            try acquisitionCheck(descendants(view,NSTextField.self).contains{$0.stringValue=="Printed raster not recorded."},"after choosing Not recorded, expected the line Printed raster not recorded.")
        }
        descendants(view,NSTextField.self).first{$0.placeholderString=="Name or print-job ticket"}?.stringValue="Raster sheet"
        guard let record=descendants(view,NSButton.self).first(where:{$0.title=="Record printed job"}) else{throw WorkError("A new print job has no Record printed job button.")}
        _=record.sendAction(record.action,to:record.target)
        func waitForSave(_ count:Int){
            let until=Date().addingTimeInterval(5)
            while saves<count && Date()<until {RunLoop.current.run(until:Date().addingTimeInterval(0.02))}
        }
        waitForSave(1)
        try acquisitionCheck(saves==1,"Record printed job, expected one save within 5 s, got \(saves)")
        guard let selector=descendants(view,NSPopUpButton.self).first(where:{$0.accessibilityLabel()=="Recorded print job"}) else{throw WorkError("A print job page has no Recorded print job pop-up.")}
        try acquisitionCheck(selector.numberOfItems==2,"job menu after Record printed job, expected two items, got \(selector.itemTitles)")
        try acquisitionCheck(selector.indexOfSelectedItem==1,"job menu after Record printed job, expected the recorded job (item 2) selected, got item \(selector.indexOfSelectedItem+1)")
        guard let again=descendants(view,NSButton.self).first(where:{$0.title=="Save job evidence"}) else{throw WorkError("After Record printed job, expected the button to read Save job evidence.")}
        _=again.sendAction(again.action,to:again.target)
        waitForSave(2)
        try acquisitionCheck(saves==2,"a second click on the recorded job, expected a second save within 5 s, got \(saves) saves")
        try acquisitionCheck(saved.count==1,"two clicks on Record printed job, expected one job, got \(saved.count)")
        return saved[0]
    }
    let rasterless=try recordPrintJob("Not recorded")
    try acquisitionCheck(rasterless.pages.isEmpty,"a job recorded with Printed raster Not recorded, expected no pages, got \(rasterless.pages)")
    let targetRaster=try recordPrintJob(nil)
    try acquisitionCheck(targetRaster.pages.count==1,"a job recorded on the default Printed raster, expected one page, got \(targetRaster.pages.count)")
    try acquisitionCheck(targetRaster.pages.first?.sha256==target.digest,"the default Printed raster's page, expected the target's digest, got "+(targetRaster.pages.first?.sha256 ?? "nil"))
    var unfilled=job;unfilled.condition["inkUsage"]=nil
    let unfilledView=PrintJobEditor.makeView(target:try ProjectMeasurements.Input(target,targetURL),condition:condition,jobs:[unfilled],rasterURLs:[targetURL]){_ in}
    guard let unfilledSelector=descendants(unfilledView,NSPopUpButton.self).first(where:{$0.accessibilityLabel()=="Recorded print job"}) else{throw WorkError("A print job page has no Recorded print job pop-up.")}
    unfilledSelector.selectItem(at:1);_=unfilledSelector.sendAction(unfilledSelector.action,to:unfilledSelector.target)
    let unfilledText=descendants(unfilledView,NSTextField.self).map(\.stringValue)
    try acquisitionCheck(unfilledText.contains{$0.hasPrefix("Not yet recorded: Ink Usage.")},"a saved job with no Ink Usage, expected a line beginning Not yet recorded: Ink Usage., got \(unfilledText.filter{!$0.isEmpty})")
    try acquisitionCheck(!unfilledText.contains{$0.contains("Release")},"a saved job with no Ink Usage, expected no text containing Release, got \(unfilledText.filter{$0.contains("Release")})")
    try acquisitionCheck(descendants(unfilledView,NSButton.self).contains{$0.accessibilityLabel()=="About Printed at"},"a print job page, expected a button labeled About Printed at beside Printed at")
    let executable="""
    #!/bin/sh
    [ -t 0 ] && [ -t 1 ] || exit 71
    case "$*" in
      "-v -F5 session") [ ! -e session.ti3 ] || exit 72 ;;
      "-v -r -F5 session") [ -s session.ti3 ] || exit 73 ;;
      *) exit 74 ;;
    esac
    echo "Synthetic calibration and strip check"
    if [ -f response.ti3 ]; then /bin/cp response.ti3 session.ti3 || exit 75; fi
    echo "Synthetic instrument finished"
    if [ -f interrupted ]; then exit 7; fi
    exit 0
    """
    try Data(executable.utf8).write(to:mock);try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:mock.path)
    func simulate(_ prepared:ChartAcquisition,output:String?,interrupt:Bool=false)throws->AcquisitionAttempt {
        if let output {try Data(output.utf8).write(to:prepared.folder.appendingPathComponent("response.ti3"))}
        if interrupt{try Data().write(to:prepared.folder.appendingPathComponent("interrupted"))}
        var result:Result<AcquisitionAttempt,Error>?
        let session=try ScanSession(acquisition:prepared,progress:ScanProgress(rows:[],patches:[:],policy:ScanRetryPolicy()),executable:mock){result=$0}
        let until=Date().addingTimeInterval(15)
        while result==nil && Date()<until {RunLoop.current.run(until:Date().addingTimeInterval(0.02))}
        guard let result else{session.stop();throw WorkError("The simulated instrument did not exit.")}
        let text=try String(contentsOf:prepared.log,encoding:.utf8)
        try acquisitionCheck(text.contains("Synthetic calibration and strip check") && text.contains("Synthetic instrument finished"),"complete pseudo-terminal transcript")
        return try result.get()
    }
    let usage=" -v              Verbose mode\n -c listno       Set communication port from the following list (default 1)\n    1 = '/dev/cu.Bluetooth-Incoming-Port'\n    2 = 'usb:/bus0/dev1/ (X-Rite i1 Pro 3)'\n -t               Use transmission measurement mode\n"
    let ports=InstrumentPort.listed(in:usage),none=InstrumentPort.listed(in:usage.replacingOccurrences(of:"    1 = '/dev/cu.Bluetooth-Incoming-Port'\n    2 = 'usb:/bus0/dev1/ (X-Rite i1 Pro 3)'\n",with:""))
    try acquisitionCheck(ports==["/dev/cu.Bluetooth-Incoming-Port","usb:/bus0/dev1/ (X-Rite i1 Pro 3)"],"the port list under -c listno, expected its two quoted entries in order, got \(ports)")
    try acquisitionCheck(none.isEmpty,"a -c listno line with no entries under it, expected no ports, got \(none)")
    let ported=try ChartAcquisition(target:targetURL,readings:nil,mode:"M1",job:job,previous:nil,folder:path("ported"),port:2)
    try acquisitionCheck(ported.arguments==["-v","-c","2","-F5","session"],"a chosen port, expected chartread -v -c 2 -F5 session, got \(ported.arguments)")
    let portedLog=try String(contentsOf:ported.log,encoding:.utf8)
    try acquisitionCheck(portedLog.hasPrefix("chartread -v -c 2 -F5 session\n"),"chartread.log's first line, expected chartread -v -c 2 -F5 session, got \(portedLog)")
    let first=try ChartAcquisition(target:targetURL,readings:nil,mode:"M1",job:job,previous:nil,folder:path("first"))
    try acquisitionCheck(first.arguments==["-v","-F5","session"],"no port chosen, expected chartread -v -F5 session as the scripted instrument takes it, got \(first.arguments)")
    let partial=try simulate(first,output:chart(true,1),interrupt:true)
    try acquisitionCheck(partial.outcome == .partial && partial.observations==1 && partial.spectralBands==2 && partial.exitStatus==7,"interrupted first scan with spectra")
    let project=ProfileProject(id:UUID())
    var work=OpenWork(record:WorkRecord(name:"Instrument test",files:[target],project:project.id,printJobs:[job]),urls:[target.id:targetURL])
    let raw=try work.retain(partial,acquisition:first,target:target,prior:nil)
    let package=path(UUID().uuidString+".lightpresswork")
    try work.keep(to:package,staging:path("copy-one"),progress:Progress())
    work=try OpenWork.package(package)
    let previous=work.record.acquisition(for:raw),priorURL=try work.url(raw),priorHash=try OpenWork.stream(priorURL).digest
    try acquisitionCheck(previous?.printJobID==job.id && previous?.rawSHA256==priorHash,"reopened sheet, session and raw identity")
    try acquisitionCheck((try? ChartAcquisition(target:targetURL,readings:priorURL,mode:"M0",job:job,previous:previous,folder:path("wrong-mode")))==nil,"wrong measurement condition")
    let altered=path("different.ti2");try Data((chart(false,2)+"\n").utf8).write(to:altered)
    try acquisitionCheck((try? ChartAcquisition(target:altered,readings:priorURL,mode:"M1",job:job,previous:previous,folder:path("wrong-chart")))==nil,"wrong chart identity")
    var standIn:String?
    do{_=try ChartAcquisition(target:targetURL,readings:priorURL,mode:"M1",job:job,previous:previous,folder:path("stand-in"),simulating:SimulatedInstrument.all.first)}catch{standIn=error.localizedDescription}
    try acquisitionCheck(standIn==SimulatedInstrument.mismatch(false) && !fm.fileExists(atPath:path("stand-in").path),"a stand-in resuming measured readings, expected “"+SimulatedInstrument.mismatch(false)+"” and no folder, got “"+(standIn ?? "no error")+"”")
    let retry=try ChartAcquisition(target:targetURL,readings:priorURL,mode:"M1",job:job,previous:previous,folder:path("retry"))
    let unchanged=try simulate(retry,output:nil,interrupt:true)
    try acquisitionCheck(unchanged.outcome == .unchanged,"unchanged partial cannot become a new observation")
    _=try work.retain(unchanged,acquisition:retry,target:target,prior:raw)
    let resume=try ChartAcquisition(target:targetURL,readings:priorURL,mode:"M1",job:job,previous:previous,folder:path("resume"))
    let completed=try simulate(resume,output:chart(true,2))
    try acquisitionCheck(completed.outcome == .complete && completed.observations==2 && completed.priorReadingsSHA256==priorHash,"completed resume including original partial")
    try acquisitionCheck(try OpenWork.stream(priorURL).digest==priorHash,"immutable partial after retry")
    let final=try work.retain(completed,acquisition:resume,target:target,prior:raw)
    let scanned=completed.date.formatted(date:.abbreviated,time:.shortened)
    let titled=WorkRecord.readingsTitle(final,among:[work.record]),wanted="Scanned "+scanned+" · Synthetic sheet, printed "+job.printed.formatted(date:.abbreviated,time:.shortened)
    try acquisitionCheck(titled==wanted,"a scan's readings named by date and print, expected “\(wanted)”, got “\(titled)”")
    var unrecorded=work.record;unrecorded.printJobs=nil
    let unknown=WorkRecord.readingsTitle(final,among:[unrecorded])
    try acquisitionCheck(unknown=="Scanned "+scanned+" · print job unknown","a scan whose print job is not recorded, expected “Scanned \(scanned) · print job unknown”, got “\(unknown)”")
    let plain=WorkRecord.readingsTitle(target,among:[work.record])
    try acquisitionCheck(plain=="chart.ti2","a file no scan made keeps its name, expected “chart.ti2”, got “\(plain)”")
    let wrong=try ChartAcquisition(target:targetURL,readings:nil,mode:"M1",job:job,previous:nil,folder:path("bad-result"))
    let invalid=try simulate(wrong,output:chart(true,1,mode:"M0"))
    let quarantine=try work.retain(invalid,acquisition:wrong,target:target,prior:nil)
    try acquisitionCheck(invalid.outcome == .invalid && quarantine.ext=="bin","retain wrong-mode bytes outside accepted readings")
    let failedFull=try ChartAcquisition(target:targetURL,readings:nil,mode:"M1",job:job,previous:nil,folder:path("failed-full"))
    var failedFile=chart(true,2);failedFile=failedFile.replacingOccurrences(of:"91 95 78",with:"90 95 78")
    let observed=try simulate(failedFull,output:failedFile,interrupt:true)
    let fullButInterrupted=try work.retain(observed,acquisition:failedFull,target:target,prior:nil)
    var stage=ProjectMeasurements(target:try ProjectMeasurements.Input(target,targetURL,indexOnly:true))
    stage.selection=try ProjectMeasurements.Input(fullButInterrupted,work.url(fullButInterrupted))
    stage.unfinishedScans=AcquisitionAttempt.unfinishedHashes(work.record.acquisitionAttempts ?? [])
    try acquisitionCheck(observed.observations==2 && observed.outcome == .partial && !stage.ready,"a failed exit with every row remains resumable and blocks Build")
    do{try work.record.requireCompletedScan(fullButInterrupted,sha256:observed.rawSHA256);throw WorkError("A failed full scan could be built.")}catch let e as WorkError{try acquisitionCheck(e.message.contains("Resume the saved scan"),"direct build rejects failed full scan")}
    let newPackage=path(UUID().uuidString+".lightpresswork")
    try work.keep(to:newPackage,staging:path("copy-two"),progress:Progress())
    let retained=try OpenWork.package(newPackage),origin=path("project"),exports=path("exports"),emptyLibrary=path("library")
    for dir in [origin,exports,emptyLibrary]{try fm.createDirectory(at:dir,withIntermediateDirectories:false)}
    let export=ProjectFolderExport(source:origin,name:"Synthetic print",imports:[(newPackage,retained.record)],targets:[],revisions:[],projectRecord:{_,_ in try JSONEncoder().encode(project)})
    let portable=try export.write(in:exports)
    _=try ProjectFolderExport.restore(portable,in:emptyLibrary)
    let restored=try OpenWork.package(emptyLibrary.appendingPathComponent("Kept/"+newPackage.lastPathComponent))
    try acquisitionCheck(restored.record.acquisitionAttempts?.count==5 && restored.record.acquisition(for:final)?.printJobID==job.id && restored.record.printJobs?.first?.conditionID==job.conditionID,"project export, restore and accepted scan lineage")
    try verifyImageMapping(root:root)
    print("Verified first scan, interrupted spectral save, durable retry, recovery, chart/mode rejection, completion and portable print-job links using a scripted instrument.")
}

func verifyImageMapping(root:URL)throws {
    let source=URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/AdobeRGB1998.icc")
    let folder=root.appendingPathComponent("image-mapping");try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
    let image=folder.appendingPathComponent("test.tif"),ref=folder.appendingPathComponent("tag.icc")
    var pixels=[UInt8]();for r in 0..<16{for g in 0..<16{for b in 0..<16{pixels += [UInt8(r*17),UInt8(g*17),UInt8(b*17),255]}}}
    guard let space=CGColorSpace(iccData:try Data(contentsOf:source) as CFData),let provider=CGDataProvider(data:Data(pixels) as CFData),
          let cg=CGImage(width:64,height:64,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:256,space:space,
                         bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent),
          let destination=CGImageDestinationCreateWithURL(image as CFURL,UTType.tiff.identifier as CFString,1,nil) else{throw WorkError("Cannot create tagged mapping fixture.")}
    CGImageDestinationAddImage(destination,cg,nil);guard CGImageDestinationFinalize(destination) else{throw WorkError("Cannot finish fixture TIFF.")}
    try MappingExperiment.embeddedReference(in:image,to:ref)
    let item=WorkFile(id:UUID(),path:image.lastPathComponent,digest:try OpenWork.stream(image).digest),baseline=WorkFile(id:UUID(),path:"Baseline.icc")
    let experiment=MappingExperiment(name:"Artwork gamut",baseline:baseline,expectedFitDigest:"fixture",image:item,imageURL:image)
    let prepared=try MappingExperiment.prepare(reference:ref,experiment:experiment,folder:folder)
    try acquisitionCheck(prepared.extraFlags==["-g","artwork.gam"] && prepared.receipt["imageSHA256"] as? String==item.digest && prepared.receipt["imageGamutSHA256"] as? String != nil,"tagged source to Jab image gamut")
    print("Verified embedded RGB extraction and ArgyllCMS image-specific gamut generation with matched input viewing conditions.")
}

func verifyMappingBuild(_ baseline:CandidateBuild,in folder:URL)throws {
    struct BuildSettings:Decodable {let arguments:[String],inputSHA256:String,referenceSHA256:String,profileSHA256:String}
    func settings(_ b:CandidateBuild)throws->BuildSettings{try JSONDecoder().decode(BuildSettings.self,from:Data(contentsOf:b.settings))}
    func checkIntentTables(_ url:URL)throws {
        let icc=try WorkICC(url)
        try acquisitionCheck(["A2B0","A2B1","B2A0","B2A1"].allSatisfy{ColorSyncProfileContainsTag(icc.profile,$0 as CFString)},"forward and reverse tables for both intents")
    }
    let original=try settings(baseline),base=WorkFile(id:UUID(),path:baseline.profile.lastPathComponent,digest:original.profileSHA256)
    try checkIntentTables(baseline.profile)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
    for space in MappingExperiment.WorkingSpace.allCases {
        guard let reference=space.installedReference else {
            if space == .sRGB {throw WorkError("Missing the sRGB reference used by this verification.")}
            print("Skipped the ProPhoto build because no compatible installed reference is available. The operator can import a reference.")
            continue
        }
        let experiment=MappingExperiment(name:"Verification "+space.rawValue,baseline:base,expectedFitDigest:original.inputSHA256)
        let variant=try CandidateBuild(baseline.fittedReadings,reference:reference,matte:original.arguments.contains("-Zm"),name:experiment.name,
            folder:folder.appendingPathComponent(space.rawValue),mapping:experiment)
        let result=try settings(variant),expectedReference=try OpenWork.stream(reference).digest
        try acquisitionCheck(result.inputSHA256==original.inputSHA256 && result.referenceSHA256==expectedReference && result.referenceSHA256 != original.referenceSHA256 && result.profileSHA256 != original.profileSHA256,"separate candidate using the selected source and identical fit bytes")
        try checkIntentTables(variant.profile)
        print("Verified a high-quality "+space.rawValue+" ICC using the baseline's exact fitted TI3, "+reference.lastPathComponent+", and both rendering intents.")
    }
    try acquisitionCheck(try OpenWork.stream(baseline.profile).digest==original.profileSHA256,"existing candidate preserved")
}
