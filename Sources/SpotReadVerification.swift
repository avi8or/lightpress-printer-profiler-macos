import AppKit

/// The reader against spotread 3.5.0's own phrases, delivered in pieces that split lines and prompts.
/// The phrases come from the program, not from a recorded session: replace `session` with a recording when one exists.
func verifySpotreadReader()throws {
    func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Spot reader verification: "+detail)}}
    let menu="\r\nPlace instrument on spot to be measured,\r\nand hit [A-Z] to read white and setup FWA compensation (keyed to letter)\r\n[a-z] to read and make FWA compensated reading from keyed reference\r\n'r' to set reference, 's' to save spectrum,\r\n'h' to toggle high res., 'k' to do a calibration\r\nHit ESC or Q to exit, instrument switch or any other key to take a reading: "
    let session="Connecting to the instrument ..\r\nInstrument Type:   X-Rite i1 Pro 3 Plus\r\nSerial Number:     0000000\r\nAperture:          8.0 mm\r\nPolarized Measurement ? : Yes\r\nInit instrument success !\r\n\r\n"
        + "Place the instrument on its reflective white reference S/N 0000000,\r\n and then hit any key to continue,\r\n or hit Esc or Q to abort: \r\nCalibration complete\r\n"+menu
        + "\r\n\r\nSpectrum from 380.000 to 730.000 nm in 4 steps\r\n0.25, 0.5, 0.75, 1\r\n\r\n Result is XYZ: 41.129953 43.066378 31.262763, D50 Lab: 71.600000 -1.199999 6.300000\r\n"+menu
        + "\r\n\r\nSpot read failed due to misread (Sample read failure)\r\nHit Esc or Q to give up, any other key to retry:\r\n"+menu
        + "\r\n\r\nSpot read failed due to the sensor being in the wrong position\r\n(Sensor should be in surface position)\r\nHit Esc or Q to give up, any other key to retry:\r\n"+menu
        + "\r\n Reference is now XYZ: 41.129953 43.066378 31.262763 Lab: 71.600000 -1.199999 6.300000\r\n"+menu
        + "\r\n\r\nSpot read stopped at user request!\r\n"
    let expected:[SpotEvent]=[.instrument(key:"Instrument Type",value:"X-Rite i1 Pro 3 Plus"),.instrument(key:"Serial Number",value:"0000000"),.instrument(key:"Aperture",value:"8.0 mm"),
        .instrument(key:"Polarized Measurement",value:"Yes"),.calibrate(instruction:"Place the instrument on its reflective white reference S/N 0000000"),.ready,
        .spectrum(start:380,end:730,values:[0.25,0.5,0.75,1]),.reading(xyz:[41.129953,43.066378,31.262763],lab:Lab(l:71.6,a:-1.199999,b:6.3)),.ready,
        .problem(.misread(reason:"Sample read failure")),.ready,.problem(.position("Sensor should be in surface position")),.ready,.ready,.stopped]
    // Whole, one character at a time, and in pieces of seven: the events must not depend on where the text breaks.
    for size in [session.count,1,7] {
        var reader=SpotreadReader(),events=[SpotEvent](),rest=Substring(session)
        while !rest.isEmpty {events += reader.feed(String(rest.prefix(size)));rest=rest.dropFirst(size)}
        try check(events==expected,"in pieces of \(size) read \(events)")
    }
    var reader=SpotreadReader()
    try check(reader.feed("\nSpot read failed because instruments needs calibration.\nHit Esc or Q to give up, any other key to retry:")==[.problem(.needsCalibration)],"calibration needed")
    try check(reader.feed("\nSpot read failed due to communication problem.\nHit Esc or Q to give up, any other key to retry:")==[.problem(.communication)],"communication problem")
    try check(reader.feed("\nSet instrument sensor to calibration position,\n and then hit any key to continue,\n or hit Esc or Q to abort: ")==[.calibrate(instruction:"Set instrument sensor to calibration position")],"another instrument's calibration request is still a calibration")
    try check(reader.feed("\nCalibrating,\n Hit any key to continue,\n or hit Esc or Q to abort: ")==[.calibrate(instruction:"Calibrating")],"a calibration that needs nothing set up first is still asked for")
    try check(reader.feed("\nThere are saved spot readings in the instrument.\nHit ESC or Q to exit, N to not read saved reading,\nany other key to use reading:")==[.unknownPrompt("any other key to use reading:")],"a question it does not know is reported, not answered")
    try check(reader.feed("\nEnter filename (ie. xxxx.sp): ").isEmpty && reader.feed("\nResult is XYZ: 1 2, D50 Lab: 3 4 5\n").isEmpty,"a filename request is not a key question, and a broken result is not a reading")
    let words=[SpotProblem.misread(reason:"Sample read failure"),.position("Sensor should be in surface position"),.needsCalibration,.communication,.other("x")].map(\.guidance)
    try check(words[0].title=="That reading failed" && words[1].advice=="Sensor should be in surface position. Then read again." && words.allSatisfy{!$0.title.isEmpty && !$0.advice.isEmpty} && Set(words.map(\.title)).count==5,"each problem has its own plain words")
    print("Verified the spot reader on spotread’s phrases split three ways: the instrument’s own description, calibration, readings with spectra, problems and unknown questions.")
}

/// What the page shows and the keys it sends, for each thing spotread can say and each command the page offers.
func verifySpotReadState()throws {
    func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Spot Read state verification: "+detail)}}
    func near(_ a:Double,_ b:Double)->Bool {abs(a-b)<0.0005}
    let space:[UInt8]=[32]
    var state=SpotReadState()
    try check(!state.connected && state.read().isEmpty && state.quit().isEmpty && state.display(requested:"M1").primary=="Connect" && state.summary=="No readings yet.","nothing is sent with no instrument connected")
    state.started(condition:"M1")
    try check(state.display(requested:"M1").title=="Connecting to the instrument…" && !state.display(requested:"M1").primaryEnabled,"connecting asks nothing of the person")
    for (key,value) in [("Instrument Type","Test Meter"),("Serial Number","42"),("Polarized Measurement","No")] {_=state.apply(.instrument(key:key,value:value))}
    try check(state.instrumentName=="Test Meter" && state.serial=="42" && state.polarised==false,"the instrument is known only by what it reported")
    _=state.apply(.calibrate(instruction:"Place the instrument on its reflective white reference S/N 42"))
    var shown=state.display(requested:"M1")
    try check(shown.title=="Place the instrument on its white tile" && shown.hint=="Tile S/N 42. Then press Continue." && shown.primary=="Continue" && state.calibrate().isEmpty,"calibration is asked for in plain words")
    try check(state.read()==space && state.apply(.ready).isEmpty && state.waiting == .ready,"Continue answers the calibration and the menu follows")
    try check(state.display(requested:"M1").title=="Read a color" && state.read()==space && state.waiting == .working,"Read takes a reading")
    let first:[Double]=[41.129953,43.066378,31.262763],firstLab=Lab(l:71.6,a:-1.199999,b:6.3)
    _=state.apply(.spectrum(start:380,end:730,values:[0.1,0.2,0.3]));_=state.apply(.reading(xyz:first,lab:firstLab));_=state.apply(.ready)
    shown=state.display(requested:"M1")
    try check(state.readings.count==1 && state.readings[0].sample=="Sample 1" && state.readings[0].condition=="M1" && state.readings[0].spectrum?.values.count==3
              && shown.title=="Sample 1" && shown.now==firstLab && shown.values.contains("71.6") && shown.values.contains("XYZ") && state.summary=="1 sample · 1 reading","a reading is shown with its values")

    // The instrument's own switch reads with no key sent: the reading is taken as it comes.
    // Sample 1 was full at one reading, so a larger count starts the next sample without being told to.
    state.perSample=3
    _=state.apply(.spectrum(start:380,end:730,values:[9,9,9]));_=state.apply(.problem(.misread(reason:"x")));_=state.apply(.ready)
    let more:[[Double]]=[[33.130745,30.402538,40.349431],[33.6,30.9,40.9],[30.1,27.6,37.0]]
    for xyz in more {_=state.apply(.reading(xyz:xyz,lab:labFromXYZ(xyz[0]/100,xyz[1]/100,xyz[2]/100)));_=state.apply(.ready)}
    var sample=state.samples[0]
    let mean=(0..<3).map{axis in more.map{$0[axis]}.reduce(0,+)/3},expected=labFromXYZ(mean[0]/100,mean[1]/100,mean[2]/100)
    try check(state.samples.map(\.name)==["Sample 2","Sample 1"] && sample.readings.count==3 && near(sample.lab!.l,expected.l) && near(sample.lab!.a,expected.a) && near(sample.lab!.b,expected.b),"three readings make one sample, averaged as XYZ")
    let away=more.map{workDE00(expected,labFromXYZ($0[0]/100,$0[1]/100,$0[2]/100))}
    try check(sample.spread.map{near($0.average,away.reduce(0,+)/3) && near($0.most,away.max()!)}==true && away.max()!>away.reduce(0,+)/3 && state.readings[1].spectrum==nil && state.display(requested:"M1").title=="Sample 2: average of 3","the spread is each reading's distance from the sample's mean, and a spectrum whose reading failed reaches no other reading")
    state.setUsed(false,reading:4);sample=state.samples[0]
    let kept=(0..<3).map{axis in (more[0][axis]+more[1][axis])/2},keptLab=labFromXYZ(kept[0]/100,kept[1]/100,kept[2]/100)
    try check(sample.readings.count==3 && sample.used.count==2 && near(sample.lab!.l,keptLab.l) && state.readings.count==4 && state.summary=="2 samples · 4 readings kept · 1 left out of averages"
              && state.display(requested:"M1").hint.hasPrefix("3 readings taken, 1 left out."),"a reading left out stays in the list and leaves the average")
    // With every reading left out the sample has no figures, and none of its readings' stand in for them.
    state.setUsed(false,reading:2);state.setUsed(false,reading:3);shown=state.display(requested:"M1")
    try check(shown.title=="Sample 2: no reading in use","a sample with every reading left out is titled \"Sample 2: no reading in use\": \(shown.title)")
    try check(shown.now==nil,"a sample with every reading left out shows no color as its own: \(String(describing:shown.now))")
    try check(shown.values.isEmpty,"a sample with every reading left out shows no figures: \(shown.values)")
    try check(shown.hint=="3 readings taken, 3 left out.","a sample with every reading left out says \"3 readings taken, 3 left out.\": \(shown.hint)")
    state.setUsed(true,reading:2);state.setUsed(true,reading:3)
    _=state.apply(.reading(xyz:first,lab:firstLab))
    try check(state.readings.last?.sample=="Sample 3","a full sample is followed by the next, however many of its readings count")
    state.newSample();_=state.apply(.reading(xyz:first,lab:firstLab))
    try check(state.readings.last?.sample=="Sample 4" && state.samples[1].readings.count==1,"New Sample starts the next sample before the present one is full")

    // Problems: the question is answered only when the person asks, and a reading follows.
    _=state.apply(.problem(.misread(reason:"Sample read failure")))
    shown=state.display(requested:"M1")
    try check(shown.tone == .danger && shown.title=="That reading failed" && shown.primary=="Read" && state.read()==space && state.apply(.ready)==space && state.apply(.ready).isEmpty,"after a misread, Read answers the question and then takes the reading, once")
    _=state.apply(.problem(.needsCalibration))
    try check(state.read()==space && state.apply(.calibrate(instruction:"Place the instrument on its reflective white reference S/N 42")).isEmpty && state.read()==space && state.apply(.ready).isEmpty,"nothing is read unasked after a calibration, when the instrument is on its tile")
    _=state.apply(.unknownPrompt("any other key to use reading:"))
    try check(!state.display(requested:"M1").primaryEnabled && state.read().isEmpty,"an unknown question is left to the console")
    _=state.apply(.ready)
    try check(state.display(requested:"M3").primary=="Reconnect" && state.display(requested:"M3").title=="Reconnect to use M3?" && state.calibrate()==[107] && state.quit()==[113],"another condition waits for a reconnection; Calibrate and Disconnect use spotread's keys")

    // Earlier readings: a patch is chosen, read, and compared.
    let chart="CTI3\nDEVICE_CLASS \"OUTPUT\"\nMEASUREMENT_CONDITION \"M1\"\nNUMBER_OF_FIELDS 8\nBEGIN_DATA_FORMAT\nSAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B LAB_L LAB_A LAB_B\nEND_DATA_FORMAT\nNUMBER_OF_SETS 5\nBEGIN_DATA\n"
        + "1 \"A1\" 0 0 0 20.0 0.0 0.0\n2 \"A2\" 50 50 50 72.6 -1.2 6.3\n3 \"B1\" 100 0 0 50.0 60.0 40.0\n4 \"B2\" 50 50 50 72.2 -1.0 6.1\n5 \"B3\" 0 0 100 30.0 20.0 -50.0\nEND_DATA\n"
    let reference=try SpotReference(name:"Chart",table:WorkTable.read(Data(chart.utf8)).first!,condition:nil)
    let twin=Lab(l:72.4,a:-1.1,b:6.2),spread=(workDE00(twin,Lab(l:72.6,a:-1.2,b:6.3))+workDE00(twin,Lab(l:72.2,a:-1.0,b:6.1)))/2
    try check(reference.patches.count==5 && reference.condition=="M1" && reference.patches[1].name=="A2" && reference.repeatSpread.map{near($0,spread)}==true && reference.closest(to:Lab(l:49,a:58,b:41))?.name=="B1","earlier readings give each patch a place, a color and their own condition")
    try check((try? SpotReference(name:"x",table:WorkTable(kind:"CTI2"),condition:nil))==nil,"a target without readings is refused")
    func refusal(_ text:String)->String {do{_=try SpotReference(name:"x",table:WorkTable.read(Data(text.utf8)).first!,condition:nil);return "accepted"}catch{return error.localizedDescription}}
    let printerOnly="Choose printer chart readings: a .ti3 with device values and measured Lab or XYZ."
    let display=refusal(chart.replacingOccurrences(of:"DEVICE_CLASS \"OUTPUT\"",with:"DEVICE_CLASS \"DISPLAY\""))
    try check(display==printerOnly,"a chart with DEVICE_CLASS DISPLAY, expected “\(printerOnly)”, got “\(display)”")
    let unclassed=refusal(chart.replacingOccurrences(of:"DEVICE_CLASS \"OUTPUT\"\n",with:""))
    try check(unclassed==printerOnly,"a chart with no DEVICE_CLASS, expected “\(printerOnly)”, got “\(unclassed)”")
    let d65=refusal(chart.replacingOccurrences(of:"CTI3\n",with:"CTI3\nILLUMINANT_WHITE_POINT_XYZ \"0.950471 1.000000 1.088828\"\n"))
    try check(d65.contains("declare a white point of 0.950471 1.000000 1.088828"),"an OUTPUT chart declaring a D65 white, expected the white-point refusal naming it, got “\(d65)”")
    let polarized=try SpotReference(name:"Polarized",table:WorkTable.read(Data(chart.replacingOccurrences(of:"MEASUREMENT_CONDITION \"M1\"",with:"INSTRUMENT_FILTER \"POLARIZED\"").utf8)).first!,condition:nil)
    try check(polarized.condition=="M3","readings chartread wrote with INSTRUMENT_FILTER POLARIZED, expected condition M3, got "+(polarized.condition ?? "nil"))
    let standIn=try SpotReference(name:"Practice",table:WorkTable.read(Data(chart.replacingOccurrences(of:"CTI3\n",with:"CTI3\nORIGINATOR \""+SimulatedInstrument.originator+"\"\n").utf8)).first!,condition:nil)
    try check(standIn.simulated && !reference.simulated,"earlier readings a stand-in made are marked simulated, and measured ones are not")
    state.reference=reference;state.target=reference.patches[1]
    shown=state.display(requested:"M1")
    try check(shown.title=="Read patch A2" && shown.earlier==reference.patches[1].lab && shown.now==nil,"the chosen patch is asked for, with its earlier color")
    _=state.apply(.reading(xyz:first,lab:firstLab));_=state.apply(.ready)
    let difference=workDE00(reference.patches[1].lab,firstLab)
    shown=state.display(requested:"M1")
    try check(state.readings.last?.sample=="A2" && near(state.samples[0].difference!,difference) && shown.title==String(format:"A2 differs by %.1f ΔE00",difference) && shown.earlier != nil && shown.now==firstLab
              && state.summary.hasPrefix(String(format:"1 patch checked · average %.1f ΔE00 · largest %.1f (A2) · the chart’s own repeat readings varied by",difference,difference)),"the new reading is compared with the earlier one by ΔE00")
    try check(!shown.values.contains("M1"),"an M1 reading of an M1 chart has no condition note: \(shown.values)")
    state.target=nil
    let red:[Double]=[30,20,5]
    _=state.apply(.reading(xyz:red,lab:Lab(l:50.5,a:59,b:41)));state.assignClosest()
    try check(state.readings.last?.patch?.name=="B1" && state.readings.last?.sample=="B1" && state.target?.name=="B1" && state.comparison?.count==2,"a reading can be put on the nearest patch")
    // An unticked latest reading moved out of an averaged sample is a sample of one reading left out, still with a Use box.
    var alone=SpotReadState();alone.reference=reference;alone.started(condition:"M1");alone.perSample=2
    _=alone.apply(.reading(xyz:first,lab:firstLab));_=alone.apply(.reading(xyz:first,lab:firstLab));alone.setUsed(false,reading:2);alone.assignClosest()
    let aloneRow=SpotReadPage.rows(alone).first{$0.reading==2}
    try check(aloneRow != nil,"reading 2 has a row of its own after it is put on its nearest patch")
    try check(aloneRow?.member==true,"a lone reading left out is listed as a member row, as an average's readings are")
    try check(aloneRow?.used==false,"a lone reading left out is listed as left out")
    try check(alone.display(requested:"M1").title.hasSuffix(": no reading in use"),"a sample of one reading left out shows no figures as its own: \(alone.display(requested:"M1").title)")

    let lines=state.csv.split(separator:"\n").map{$0.split(separator:",",omittingEmptySubsequences:false)}
    try check(lines.count==state.readings.count+1 && lines[0].prefix(4).map(String.init)==["Reading","Sample","Used","Condition"] && lines[0].dropLast(3).suffix(3).map(String.init)==["380 nm","555 nm","730 nm"]
              && lines[1].count==lines[0].count && lines[4][2]=="no" && lines.last?[1]=="\"B1\"" && lines.last?[10]=="50.0000" && lines[0][10]=="Earlier L*","every reading is exported with its sample, condition, earlier color and spectrum")
    // Each reading names the readings it was compared with, by name, SHA-256 and condition; one compared with nothing names none.
    let chartSHA=try WorkTable.read(Data(chart.utf8)).first!.sourceDigest
    try check(chartSHA != nil && reference.digest==chartSHA,"the earlier readings keep their file's SHA-256: \(reference.digest ?? "none")")
    try check(lines[0][14...16].map(String.init)==["Reference","Reference SHA-256","Reference condition"],"the export's columns 15 to 17 are Reference, Reference SHA-256 and Reference condition: \(lines[0][14...16])")
    try check(lines[7][1]=="\"A2\"","row 7 is the reading of A2: \(lines[7][1])")
    try check(lines[7][14]=="\"Chart\"","the A2 reading names the reference \"Chart\": \(lines[7][14])")
    try check(lines[7][15]==chartSHA ?? "","the A2 reading names the chart's SHA-256 \(chartSHA ?? ""): \(lines[7][15])")
    try check(lines[7][16]=="M1","the A2 reading names the chart's condition M1: \(lines[7][16])")
    try check(lines[1][14...16].allSatisfy(\.isEmpty),"a reading compared with nothing leaves the reference cells empty: \(lines[1][14...16])")
    // A reading made before a reconnection stays under its own condition when it is put on its nearest patch.
    var moved=SpotReadState();moved.started(condition:"M0");_=moved.apply(.reading(xyz:first,lab:firstLab))
    moved.reference=reference;moved.started(condition:"M1");moved.assignClosest()
    let movedLines=moved.display(requested:"M1").values.split(separator:"\n")
    try check(movedLines.count==2,"the band shows an earlier and a now line: \(movedLines)")
    try check(movedLines[0].hasSuffix("  M1"),"the chart's earlier figures end with its condition M1: \(movedLines[0])")
    try check(movedLines[1].hasSuffix("  M0"),"the M0 reading's figures end with M0: \(movedLines[1])")
    let movedPatch=moved.readings.last?.patch?.name ?? ""
    _=moved.apply(.reading(xyz:first,lab:firstLab))
    let movedSamples=moved.samples.filter{$0.name==movedPatch}
    try check(movedSamples.count==2,"an M0 reading put on \(movedPatch) and an M1 reading of it are two samples, not \(movedSamples.count)")
    try check(movedSamples.map(\.readings.count)==[1,1],"each of the two \(movedPatch) samples holds one reading: \(movedSamples.map(\.readings.count))")
    try check(movedSamples.map{$0.readings[0].condition}==["M1","M0"],"the \(movedPatch) samples, newest first, are under M1 and M0: \(movedSamples.map{$0.readings[0].condition})")
    state.ended()
    try check(!state.connected && state.readings.count==8 && state.display(requested:"M1").primary=="Connect","readings outlive the connection")
    // Another chart with a patch of the same name, and the same patch under another condition, are other samples.
    let other=try SpotReference(name:"Reprint",table:WorkTable.read(Data(chart.utf8)).first!,condition:nil)
    state.started(condition:"M1");state.reference=other;state.target=other.patches[1]
    _=state.apply(.reading(xyz:first,lab:firstLab))
    state.started(condition:"M2");_=state.apply(.spectrum(start:400,end:700,values:[5,6]));_=state.apply(.reading(xyz:first,lab:firstLab))
    let named=state.samples.filter{$0.name=="A2"}
    try check(named.count==3 && named.allSatisfy{$0.readings.count==1} && Set(named.map(\.group)).count==3 && state.comparison?.count==4 && state.readings.suffix(2).map(\.reference)==["Reprint","Reprint"],"readings of A2 on two charts and under two conditions are three samples, not one average")
    try check(!state.summary.contains("repeat readings varied"),"with Chart and Reprint both read, the line gives neither chart's repeat spread: \(state.summary)")
    // A stand-in's reading and a measured one of the same patch are two samples, and only the measured is a check.
    var mixed=SpotReadState();mixed.reference=reference;mixed.started(condition:"M1",simulated:"Stand-in");mixed.target=reference.patches[1]
    _=mixed.apply(.reading(xyz:first,lab:firstLab));mixed.ended();mixed.started(condition:"M1");_=mixed.apply(.reading(xyz:first,lab:firstLab))
    try check(mixed.samples.map(\.readings.count)==[1,1] && mixed.samples.map{$0.readings[0].simulated}==[false,true] && mixed.comparison(reference:"Chart")?.count==1
              && mixed.export(reference:"Chart").split(separator:"\n").count==2,"a stand-in's A2 and a measured A2 are two samples, and the check against the chart holds 1 patch and 1 data row: \(mixed.samples.map{($0.name,$0.readings.count)}) · \(mixed.comparison(reference:"Chart")?.count ?? 0) · \(mixed.export(reference:"Chart").split(separator:"\n").count-1) rows")
    var loose=SpotReadState();loose.perSample=2;loose.started(condition:"M1",simulated:"Stand-in");_=loose.apply(.reading(xyz:first,lab:firstLab))
    loose.ended();loose.started(condition:"M1");_=loose.apply(.reading(xyz:first,lab:firstLab))
    try check(loose.samples.map(\.name)==["Sample 2","Sample 1"],"with two readings per sample, a stand-in's reading and a measured one are Sample 1 and Sample 2: \(loose.samples.map(\.name))")
    let wide=state.csv.split(separator:"\n").map{$0.split(separator:",",omittingEmptySubsequences:false)}
    try check(wide[0].dropLast(3).suffix(5).map(String.init)==["380 nm","400 nm","555 nm","700 nm","730 nm"] && wide.allSatisfy{$0.count==wide[0].count} && wide[1].dropLast(3).suffix(5).map(String.init)==["0.1","","0.2","","0.3"] && wide.last!.dropLast(3).suffix(5).map(String.init)==["","5","","6",""],"spectra of different ranges each go under their own wavelengths")
    state.target=nil;state.started(condition:"M1");_=state.apply(.reading(xyz:first,lab:firstLab))
    try check(state.readings.last?.sample=="Sample 5","a sample is not carried across a change of condition")
    // The choice of patch can move on while the instrument is still measuring the one before.
    _=state.apply(.ready);state.target=other.patches[0]
    try check(state.read()==space,"Read asks for the chosen patch")
    state.target=other.patches[4];_=state.apply(.reading(xyz:first,lab:firstLab))
    try check(state.readings.last?.patch?.name=="A1" && state.readings.last?.sample=="A1" && state.target?.name=="B3","a reading belongs to the patch it was asked of, not the one chosen since")
    _=state.apply(.ready);_=state.apply(.reading(xyz:first,lab:firstLab))
    try check(state.readings.last?.patch?.name=="B3","a reading from the instrument's own switch is of the patch chosen when it arrives")
    let replacement=try SpotReference(name:"Chart",table:WorkTable.read(Data(chart.replacingOccurrences(of:"72.6",with:"73.6").utf8)).first!,condition:nil)
    var history=SpotReadState();history.started(condition:"M1");history.reference=reference;history.target=reference.patches[1]
    _=history.apply(.ready);_=history.read()
    history.reference=replacement;history.target=replacement.patches[1];_=history.apply(.reading(xyz:first,lab:firstLab))
    _=history.apply(.ready);_=history.read();_=history.apply(.reading(xyz:first,lab:firstLab))
    try check(history.readings.map(\.referenceDigest)==[reference.digest,replacement.digest] && history.samples.count==2 && history.comparison(reference:replacement.key)?.count==1,"replacement at one address preserves historical grouping and selected check")
    try check(history.csv.contains(reference.digest!) && history.csv.contains(replacement.digest!) && history.readings[0].patch?.id=="2" && history.readings[0].patch?.location=="A2","CSV and observations keep both versions and printed identities")
    // Two sets of earlier readings can share a name; their key tells them apart.
    let twins=try ["one","two"].map{try SpotReference(name:"Same title",table:WorkTable.read(Data(chart.utf8)).first!,condition:nil,key:$0)}
    for twin in twins {state.reference=twin;state.target=twin.patches[0];_=state.apply(.reading(xyz:first,lab:firstLab))}
    try check(state.comparison(reference:"one")?.count==1 && state.comparison(reference:"two")?.count==1 && state.export(reference:"one").split(separator:"\n").count==2
              && twins[0].key=="one" && reference.key=="Chart","readings against two sets of the same name stay apart, and each is saved alone")
    // Compare with can change while the instrument is still measuring: the reading stays on the chart and patch it was asked of.
    state.reference=other;_=state.apply(.ready);state.target=other.patches[2]
    try check(state.read()==space,"Read asks for B1 of Reprint")
    state.reference=twins[0];_=state.apply(.reading(xyz:first,lab:firstLab))
    try check(state.readings.last?.patch?.name=="B1","a reading asked of B1 before Compare with changed stays on B1: \(state.readings.last?.patch?.name ?? "no patch")")
    try check(state.readings.last?.reference=="Reprint","a reading asked of Reprint before Compare with changed is compared with Reprint: \(state.readings.last?.reference ?? "no reference")")
    try check(state.readings.last?.group.hasPrefix("Reprint")==true,"a reading asked of Reprint is grouped under Reprint: \(state.readings.last?.group ?? "")")
    try check(state.reference?.key=="one","Compare with stays on the reference chosen since: \(state.reference?.key ?? "none")")
    _=state.apply(.ready);state.reference=other;state.target=other.patches[3]
    try check(state.read()==space,"Read asks for B2 of Reprint")
    state.reference=twins[0];state.target=twins[0].patches[1];_=state.apply(.reading(xyz:first,lab:firstLab));_=state.apply(.ready)
    try check(state.readings.last?.patch?.name=="B2","a reading asked of B2 stays on B2 when a patch of the chart chosen since is clicked: \(state.readings.last?.patch?.name ?? "no patch")")
    try check(state.readings.last?.reference=="Reprint","a reading asked of Reprint stays compared with Reprint when a patch of the chart chosen since is clicked: \(state.readings.last?.reference ?? "no reference")")

    try verifyWantedColors()
    // A wanted color is read against as a patch is. The pair and its ΔE00 are from Sharma, Wu and Dalal's
    // published CIEDE2000 test data, so the figure does not come from this app's own arithmetic.
    let crimson=WantedColor(name:"Crimson",lab:Lab(l:50,a:2.6772,b:-79.7751),condition:"M2"),printed=Lab(l:50,a:0,b:-82.7485)
    let asked=SpotReference(wanted:[crimson,WantedColor(name:"Ochre",lab:Lab(l:60,a:20,b:60))])
    try check(asked.wanted && !reference.wanted && asked.name=="Wanted Colors" && asked.patches.map(\.name)==["Crimson","Ochre"] && asked.patches.allSatisfy(\.wanted) && asked.condition==nil && asked.project==nil
              && asked.closest(to:Lab(l:58,a:18,b:55))?.name=="Ochre","wanted colors stand as a reference of their own, with no condition and no project")
    try check(!asked.simulated,"wanted colors are not marked simulated")
    var unread=SpotReadState();unread.reference=asked;unread.started(condition:"M1");_=unread.apply(.ready)
    try check(unread.display(requested:"M1").title=="Click the wanted color to compare with","with wanted colors chosen and nothing read, the page asks which one")
    state.reference=asked
    state.target=asked.patches[0];_=state.apply(.ready)
    shown=state.display(requested:"M1")
    try check(shown.title=="Read the color to compare with Crimson" && shown.hint=="Wanted: L* 50.0  a* 2.7  b* -79.8." && shown.earlier==crimson.lab && shown.now==nil && shown.wanted,"the chosen wanted color is shown, and called wanted: \(shown.title) · \(shown.hint)")
    _=state.apply(.reading(xyz:first,lab:printed));_=state.apply(.ready)
    shown=state.display(requested:"M1")
    try check(state.samples[0].difference.map{abs($0-2.0425)<0.00005}==true && shown.title=="Crimson differs by 2.0 ΔE00" && shown.hint.hasPrefix("Wanted on the left, now on the right. L* 0.0, chroma ")
              && shown.values.hasPrefix("Wanted ") && !shown.values.contains("Earlier") && shown.earlier==crimson.lab && shown.now==printed && shown.wanted
              && state.comparison(reference:asked.key)?.count==1,"a reading is compared with the wanted color by ΔE00: \(state.samples[0].difference ?? -1) · \(shown.title) · \(shown.hint)")
    // Crimson was read as M2 and is read now as M1: each condition stands beside its figures. Ochre was typed.
    let stated=shown.values.split(separator:"\n")
    try check(stated.count==2 && stated[0].hasSuffix("  M2") && stated[1].hasSuffix("  M1") && asked.patches.map(\.condition)==["M2",nil],"a wanted color read under another condition is shown with both conditions: \(shown.values)")
    try check(state.summary.contains(" patches and 1 color checked · ") && state.csv.hasPrefix("Reading,Sample,Used,Condition,X,Y,Z,L*,a*,b*,Against L*,Against a*,Against b*,"),"patches and wanted colors read together are counted and exported as each: \(state.summary)")
    var only=SpotReadState();only.reference=asked;only.started(condition:"M1");_=only.apply(.ready)
    only.target=asked.patches[1];_=only.apply(.reading(xyz:first,lab:printed))
    try check(only.display(requested:"M1").values.split(separator:"\n").allSatisfy{!$0.contains("M")} && only.summary.hasPrefix("1 color checked · "),"a typed color states no condition, and wanted colors are counted as colors: \(only.summary) · \(only.display(requested:"M1").values)")
    only.target=asked.patches[0];_=only.apply(.reading(xyz:first,lab:printed))
    try check(only.summary.hasPrefix("2 colors checked · ") && only.csv.hasPrefix("Reading,Sample,Used,Condition,X,Y,Z,L*,a*,b*,Wanted L*,Wanted a*,Wanted b*,"),"with wanted colors alone the summary counts colors and the export says Wanted: \(only.summary)")
    // Renamed with its values as they were, a wanted color keeps what was read against it; the next reading joins them.
    only.renameWanted(WantedColor(name:"Crimson",lab:Lab(l:1,a:2,b:3)),to:"Other")
    try check(only.samples[0].name=="Crimson","a color of the same name and other values is not the one renamed")
    only.renameWanted(crimson,to:"Scarlet")
    let renamed=SpotReference(wanted:[WantedColor(name:"Scarlet",lab:crimson.lab,condition:"M2"),WantedColor(name:"Ochre",lab:Lab(l:60,a:20,b:60))])
    only.reference=renamed;only.target=renamed.patches[0];_=only.apply(.reading(xyz:first,lab:printed))
    try check(only.samples.map(\.name)==["Scarlet","Ochre"] && only.samples[0].readings.count==2 && only.readings.allSatisfy{$0.patch?.name != "Crimson"} && only.comparison(reference:renamed.key)?.count==2,"a renamed color keeps its readings, and new ones join them: \(only.samples.map{($0.name,$0.readings.count)})")
    // Retyping equal values without their old measurement condition starts a separate sample.
    let retyped=SpotReference(wanted:[WantedColor(name:"Scarlet",lab:crimson.lab)])
    only.reference=retyped;only.target=retyped.patches[0];_=only.apply(.reading(xyz:first,lab:printed))
    let scarlet=only.samples.filter{$0.name=="Scarlet"}
    try check(scarlet.map(\.readings.count)==[1,2] && scarlet.map(\.patch?.condition)==[nil,"M2"],"A retyped reference keeps its unknown condition apart from the two M2 comparisons")
    let retypedLines=only.display(requested:"M1").values.split(separator:"\n")
    try check(retypedLines.allSatisfy{!$0.contains("  M")},"the band states no condition the list no longer records: \(retypedLines)")
    // The same name with other values is another color: its readings are not averaged with the first one's.
    let changed=SpotReference(wanted:[WantedColor(name:"Crimson",lab:Lab(l:40,a:60,b:30))])
    state.reference=changed;state.target=changed.patches[0];_=state.apply(.reading(xyz:first,lab:printed))
    try check(state.samples.filter{$0.name=="Crimson"}.map(\.readings.count)==[1,1] && state.samples[0].patch?.lab==Lab(l:40,a:60,b:30),"a wanted color given new values under its old name starts a sample of its own")

    var surface=SpotSurface()
    try check(surface.condition=="M1" && surface.readingsPerSample==1,"an unknown paper is measured as brightened")
    surface.brighteners = .no;surface.texture = .textured
    try check(surface.condition=="M0" && surface.readingsPerSample==4 && Set(["M0","M1","M2","M3"].map(SpotSurface.explain)).count==4,"no brighteners needs no filter, and texture asks for an average")
    print("Verified Spot Read’s state: calibration, readings by key or switch, samples averaged with readings left out, problems answered once, comparison with earlier readings, and export.")
}

/// Preferences for the checks alone, emptied first, so no wanted color comes from or reaches the person's own list.
func wantedCheckDefaults()->UserDefaults {
    try? FileManager.default.createDirectory(at:wantedCheckFile.deletingLastPathComponent(),withIntermediateDirectories:true)
    let defaults=UserDefaults(suiteName:wantedCheckSuite)!
    defaults.removePersistentDomain(forName:wantedCheckSuite);return defaults
}

/// The wanted colors as they are typed, refused, kept, changed and read back from the preferences.
/// Empties the checks' preferences and removes the file they were kept in, so a run leaves nothing behind.
func discardWantedCheckDefaults() {
    UserDefaults(suiteName:wantedCheckSuite)?.removePersistentDomain(forName:wantedCheckSuite)
    CFPreferencesAppSynchronize(wantedCheckSuite as CFString)
    try? FileManager.default.removeItem(at:wantedCheckFile)
}
/// Named by a path in the run's own folder, beside its other preferences, so two runs never share the list and none
/// writes to ~/Library/Preferences. The name is the one the checks always used; only its folder is the run's.
private let wantedCheckSuite=verificationPreferences!.deletingLastPathComponent().appendingPathComponent("LightpressPrinterProfiler.Verification.WantedColours").path
let wantedCheckFile=URL(fileURLWithPath:wantedCheckSuite+".plist")

func verifyWantedColors()throws {
    func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Wanted color verification: "+detail)}}
    func refusal(_ make:()throws->Void)->String? {do{try make();return nil}catch{return error.localizedDescription}}
    let typed=try WantedColor(name:"Crimson",l:" 40.5",a:"-60",b:"30.25 ")
    try check(typed==WantedColor(name:"Crimson",lab:Lab(l:40.5,a:-60,b:30.25)),"a color is made from the name and values typed")
    for (l,a,b,words) in [("100.1","0","0","L* is a number from 0 to 100."),("-1","0","0","L* is a number from 0 to 100."),("","0","0","L* is a number from 0 to 100."),("50","151","0","a* is a number from -150 to 150."),
                          ("50","red","0","a* is a number from -150 to 150."),("50","0","nan","b* is a number from -150 to 150."),("50","0","-inf","b* is a number from -150 to 150."),("50","0","4,0,5","b* is a number from -150 to 150."),("50","0","4,0.5","b* is a number from -150 to 150.")] {
        try check(refusal{_=try WantedColor(name:"x",l:l,a:a,b:b)}==words,"L* \(l), a* \(a), b* \(b) is refused with the reason")
    }
    try check((try? WantedColor(name:"x",l:"40,5",a:"-60,25",b:"30.5"))?.lab==Lab(l:40.5,a:-60.25,b:30.5) && (try? WantedColor(name:"x",l:"1,000",a:"0",b:"0"))?.lab.l==1,"a single comma is read as the decimal mark on every Mac")
    try check((try? WantedColor(name:"x",l:"0",a:"-150",b:"150"))?.lab==Lab(l:0,a:-150,b:150) && (try? WantedColor(name:"x",l:"100",a:"0",b:"0")) != nil,"the ends of each range are allowed")
    let defaults=wantedCheckDefaults()
    defer{discardWantedCheckDefaults()}
    let runFolder=verificationPreferences!.deletingLastPathComponent().path
    try check(wantedCheckFile.deletingLastPathComponent().path==runFolder,"the checks' preferences are kept in the run's folder: expected \(runFolder), got \(wantedCheckFile.deletingLastPathComponent().path)")
    var colors=WantedColors(defaults:defaults)
    try check(colors.all.isEmpty,"the list starts empty")
    try check(try colors.add(WantedColor(name:"  Crimson ",lab:typed.lab))==typed && colors.all==[typed],"a color is added under its name, trimmed")
    try check(refusal{try colors.add(WantedColor(name:"Crimson",lab:Lab(l:1,a:2,b:3)))}=="There is already a wanted color named “Crimson”." && refusal{try colors.add(WantedColor(name:" \n",lab:typed.lab))}=="Give the color a name." && colors.all==[typed],"a second color of the same name, and one with no name, are refused")
    let ochre=WantedColor(name:"Ochre",lab:Lab(l:60.123456789,a:20,b:60))
    try colors.add(ochre)
    CFPreferencesAppSynchronize(wantedCheckSuite as CFString)
    try check(FileManager.default.fileExists(atPath:wantedCheckFile.path),"two colors added are written to \(wantedCheckFile.path)")
    try check((NSDictionary(contentsOf:wantedCheckFile) as? [String:Any])?["spotRead.wantedColours.v1"] != nil,"the file in the run's folder holds the list under spotRead.wantedColours.v1")
    try check(WantedColors(defaults:defaults).all==[typed,ochre],"the colors are read back from the preferences as they were kept, values in full")
    try check(refusal{try colors.replace("Ochre",with:WantedColor(name:"Crimson",lab:ochre.lab))} != nil && colors.all==[typed,ochre],"a color cannot take another's name")
    try check(try colors.replace("Ochre",with:WantedColor(name:"Yellow ochre",lab:ochre.lab)).name=="Yellow ochre" && colors.all.map(\.name)==["Crimson","Yellow ochre"] && colors.all[1].lab==ochre.lab
              && WantedColors(defaults:defaults).all==colors.all,"a renamed color keeps its place and values, and is kept under its new name")
    try check(try colors.replace("Crimson",with:WantedColor(name:"Crimson",lab:Lab(l:41,a:-60,b:30))).lab.l==41 && colors.all.map(\.name)==["Crimson","Yellow ochre"],"a color keeps its own name and its place when its values change")
    try colors.delete("Crimson")
    try check(colors.all.map(\.name)==["Yellow ochre"] && WantedColors(defaults:defaults).all==colors.all,"a deleted color is gone from the list and from the preferences")
    try check(WantedColors(defaults:wantedCheckDefaults()).all.isEmpty,"emptied preferences hold no colors")
    // A color read by the instrument keeps the condition of that reading; one typed, or changed by hand, has none.
    let stored=wantedCheckDefaults()
    stored.set(Data(#"[{"name":"Old","lab":{"l":1,"a":2,"b":3}}]"#.utf8),forKey:"spotRead.wantedColours.v1")
    var conditioned=WantedColors(defaults:stored)
    try check(conditioned.all==[WantedColor(name:"Old",lab:Lab(l:1,a:2,b:3))] && conditioned.all[0].condition==nil,"colors kept before conditions were recorded are read back with none")
    try conditioned.add(WantedColor(name:"Read",lab:typed.lab,condition:"M1"))
    try check(try conditioned.replace("Read",with:WantedColor(name:"Read again",lab:typed.lab,condition:"M1")).condition=="M1" && WantedColors(defaults:stored).all.map(\.condition)==[nil,"M1"],"a color's condition is kept with it, through a rename and the preferences")
    func submitted(editing:WantedColor?=nil,_ change:(WantedColorForm)->Void)->WantedColor? {
        var got:WantedColor?
        let form=WantedColorForm(editing:editing,latest:(Lab(l:50,a:10,b:-10),"M2")){got=$0}
        change(form);_=form.done.sendAction(form.done.action,to:form.done.target);return got
    }
    func latest(_ form:WantedColorForm) {form.name.stringValue="x";_=form.useLatest.sendAction(form.useLatest.action,to:form.useLatest.target)}
    let kept=WantedColor(name:"Read",lab:typed.lab,condition:"M1")
    try check(submitted{latest($0)}?.condition=="M2" && submitted{latest($0);$0.values[0].stringValue="51"}==WantedColor(name:"x",lab:Lab(l:51,a:10,b:-10))
              && submitted(editing:kept){$0.name.stringValue="Renamed"}==WantedColor(name:"Renamed",lab:typed.lab,condition:"M1") && submitted(editing:kept){$0.values[2].stringValue="31"}?.condition==nil
              && submitted{$0.name.stringValue="x";for field in $0.values {field.stringValue="5"}}?.condition==nil,"the sheet records a reading's condition with its values, and none with values typed or changed by hand")
    guard let artist=submitted({form in
        form.name.stringValue="Artist sample";for field in form.values {field.stringValue="5"};form.supplied.stringValue="M2"
    }) else{throw WorkError("The typed Lab form did not save the supplied condition")}
    try colors.add(artist)
    guard let again=WantedColors(defaults:defaults).all.first(where:{$0.name==artist.name}),again.condition=="M2",again.suppliedByArtist==true else{throw WorkError("Artist’s condition did not survive reopen")}
    var state=SpotReadState();let reference=SpotReference(wanted:[again,kept])
    state.reference=reference;state.started(condition:"M1")
    for patch in reference.patches{state.target=patch;_=state.apply(.ready);_=state.apply(.reading(xyz:[10,10,10],lab:again.lab))}
    try check(state.csv.contains("Supplied by artist") && state.csv.contains("Recorded measurement"),"exports distinguish declared and measured conditions")
    discardWantedCheckDefaults()
    try check(!FileManager.default.fileExists(atPath:wantedCheckFile.path),"the checks leave no preferences file behind")
    print("Verified wanted colors: values typed and refused, names kept apart, and the list added to, renamed, deleted from and read back from the preferences.")
}

/// A whole session on the page, with a stand-in for one instrument: connect, calibrate by key, read, average, a
/// staged misread, comparison with earlier readings, a change of condition and disconnection. The stand-in runs
/// unannounced, as spotread would, with the instrument to imitate in LIGHTPRESS_MOCK_INSTRUMENT.
func verifySpotReadPage(in folder:URL,instrument simulated:SimulatedInstrument)throws {
    func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Spot Read page verification with "+simulated.name+": "+detail)}}
    let instrument=try simulated.program("spotread")
    // The condition to connect under, and another it accepts to change to, when it has one.
    let first=simulated.conditions.contains("M1") ? "M1":simulated.conditions[0],second=simulated.conditions.contains("M2") && first != "M2" ? "M2":simulated.conditions.first{$0 != first}
    // What it prints about itself, read here apart from the reader under test.
    let said=simulated.banner.compactMap{line->(key:String,value:String)? in
        line.firstIndex(of:":").map{(line[..<$0].trimmingCharacters(in:CharacterSet(charactersIn:" ?")),line[line.index(after:$0)...].trimmingCharacters(in:.whitespaces))}
    }
    let model=said.first{["Instrument Type","Device"].contains($0.key)}?.value,serial=said.first{["Serial Number","Serial No"].contains($0.key)}?.value
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    let wantedDefaults=wantedCheckDefaults()
    let page=SpotReadPage(wanted:WantedColors(defaults:wantedDefaults));page.instrument=instrument
    var renamed=[String]()
    page.onCommands={renamed.append(page.primary.title)}
    let window=NSWindow(contentRect:NSRect(x:0,y:0,width:760,height:640),styleMask:[.titled,.resizable],backing:.buffered,defer:false)
    window.isReleasedWhenClosed=false;window.contentView=page.view;window.layoutIfNeeded()
    defer{page.close();window.close();discardWantedCheckDefaults()}
    func wait(_ what:String,_ done:@escaping()->Bool)throws {
        let limit=Date().addingTimeInterval(15)
        while !done() {
            guard Date()<limit else{throw WorkError("Spot Read page verification: waited too long for "+what+" · showing “"+page.title.stringValue+"”")}
            RunLoop.current.run(until:Date().addingTimeInterval(0.01))
        }
    }
    func ready()->Bool {page.state.waiting == .ready}
    func picture(_ name:String) {try? captureWindow(window,to:folder.appendingPathComponent(name+".png"))}
    func read(_ count:Int)throws {page.runPrimary();try wait("reading \(count)"){page.state.readings.count==count && ready()}}
    func press(_ button:NSButton) {_=button.sendAction(button.action,to:button.target)}
    let host=page.view
    func inside(_ view:NSView)->Bool {host.bounds.insetBy(dx:-0.5,dy:-0.5).contains(view.convert(view.bounds,to:host))}

    try check(page.title.stringValue=="Connect an instrument" && page.primary.title=="Connect" && !page.disconnect.isEnabled && !page.calibrate.isEnabled && !page.export.isEnabled && page.conditionMenu.titleOfSelectedItem=="M1"
              && page.menuCommands.map(\.title)==["Add Wanted Color…","Edit Wanted Color…","New Chart from Wanted Colors…"] && page.commands.map(\.title)==["Calibrate","New Sample","Export…","Save to Project","Disconnect","Connect"] && page.addWanted.isEnabled && !page.editWanted.isEnabled && !page.saveCheck.isEnabled && page.commands.filter(\.primary).count==1 && page.subtitle=="No instrument connected","the page opens ready to connect, with one primary command")
    picture("1 Connect")
    page.conditionMenu.selectItem(withTitle:first);press(page.conditionMenu)
    page.runPrimary()
    try wait("the calibration question"){if case .calibrate=page.state.waiting {return true};return false}
    let request=simulated.calibration.trimmingCharacters(in:CharacterSet(charactersIn:", ")),tile=request.contains("white reference")
    try check(page.title.stringValue==(tile ? "Place the instrument on its white tile":"Calibrate the instrument")
              && page.hint.stringValue==(tile ? (request.contains("S/N ") ? "Tile S/N 0000000. ":"")+"Then press Continue.":request+". Then press Continue.") && page.primary.title=="Continue" && page.disconnect.isEnabled,"calibration is asked for on the page, as this instrument asks: \(page.title.stringValue) · \(page.hint.stringValue)")
    // A letter is a command to spotread, so only Space is passed on.
    func key(_ characters:String,_ code:UInt16) {
        page.view.keyDown(with:NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:0,context:nil,characters:characters,charactersIgnoringModifiers:characters,isARepeat:false,keyCode:code)!)
    }
    key("k",40)
    RunLoop.current.run(until:Date().addingTimeInterval(0.2))
    try check({if case .calibrate=page.state.waiting {return true};return false}(),"a letter key is not sent to the instrument")
    key(" ",49)
    try wait("the menu"){ready()}
    host.layoutSubtreeIfNeeded()
    try check(page.title.stringValue=="Read a color" && page.primary.title=="Read" && page.calibrate.isEnabled && page.notice.isHidden
              && (said.isEmpty ? page.instrumentNote.stringValue=="It printed nothing about itself.":page.instrumentNote.stringValue.hasPrefix(said[0].key+": "+said[0].value) && page.instrumentNote.stringValue.hasSuffix("As reported by the instrument."))
              && page.subtitle==([model,serial.map{"S/N "+$0}].compactMap{$0}+[first+" requested"]).joined(separator:" · ") && page.chartBox.isHidden,"the instrument is described in its own words and no others: \(page.subtitle) · \(page.instrumentNote.stringValue)")
    try check([page.swatch,page.title,page.hint,page.table.enclosingScrollView!,page.conditionMenu,page.perSampleMenu,page.instrumentNote,page.result,page.console.bar].allSatisfy(inside) && page.table.enclosingScrollView!.frame.height>=96,"the band, the list, the settings and the bars fit the page's smallest window")
    try read(1)
    try check((page.state.readings[0].spectrum != nil)==simulated.spectral && !page.state.readings[0].simulated,"a spectrum comes with a reading only from a spectral instrument")
    try check(page.title.stringValue=="Sample 1" && page.values.stringValue.contains("71.6") && page.table.numberOfRows==1 && page.result.stringValue=="1 sample · 1 reading" && page.export.isEnabled
              && page.table.tableColumn(withIdentifier:.init("use"))?.isHidden==true && page.table.tableColumn(withIdentifier:.init("difference"))?.isHidden==true,"one reading is one sample, with nothing to compare or average")

    page.texture.selectItem(at:1);press(page.texture)
    try check(page.state.perSample==4 && page.perSampleMenu.titleOfSelectedItem=="4" && page.averagingNote.stringValue.hasPrefix("Move and turn the instrument"),"a textured surface asks for four readings of each sample")
    page.texture.selectItem(at:0);press(page.texture)
    page.perSampleMenu.selectItem(withTitle:"2");press(page.perSampleMenu)
    try check(page.averagingNote.stringValue=="Move the instrument between readings.","a smooth surface read twice is not told about weave: \(page.averagingNote.stringValue)")
    press(page.newSample)
    try read(2)
    page.runPrimary()
    try wait("the staged misread"){if case .problem=page.state.waiting {return true};return false}
    try check(page.title.stringValue=="That reading failed" && page.title.textColor == .systemRed && page.primary.title=="Read" && page.console.line.stringValue.contains("to retry") && !page.title.stringValue.contains("misread"),"a failed reading is explained in place, with spotread's words in the console")
    try read(3)
    try check(page.title.stringValue=="Sample 2: average of 2" && page.table.numberOfRows==4 && page.table.tableColumn(withIdentifier:.init("use"))?.isHidden==false && page.hint.stringValue.contains("Spread:"),"two readings make an averaged sample, each still listed")
    guard let box=page.table.view(atColumn:page.table.column(withIdentifier:.init("use")),row:2,makeIfNecessary:true) as? NSButton,box.tag==3,
          page.table.view(atColumn:page.table.column(withIdentifier:.init("use")),row:0,makeIfNecessary:true)==nil else{throw WorkError("Spot Read page verification: each reading of an averaged sample has a Use box, and the average has none")}
    box.performClick(nil)
    picture("2 Average")
    try check(page.state.readings[2].used==false && page.title.stringValue=="Sample 2" && page.result.stringValue=="2 samples · 3 readings kept · 1 left out of averages","unticking a reading leaves it out of its average and in the list")
    guard let secondBox=page.table.view(atColumn:page.table.column(withIdentifier:.init("use")),row:1,makeIfNecessary:true) as? NSButton,secondBox.tag==2 else{throw WorkError("Spot Read page verification: row 1 has the Use box of reading 2")}
    secondBox.performClick(nil)
    try check(page.title.stringValue=="Sample 2: no reading in use","with both readings unticked the band says \"Sample 2: no reading in use\": \(page.title.stringValue)")
    secondBox.performClick(nil)
    try check(page.title.stringValue=="Sample 2","ticking reading 2 again shows Sample 2: \(page.title.stringValue)")

    let chart="CTI3\nDEVICE_CLASS \"OUTPUT\"\nNUMBER_OF_FIELDS 8\nBEGIN_DATA_FORMAT\nSAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B LAB_L LAB_A LAB_B\nEND_DATA_FORMAT\nNUMBER_OF_SETS 4\nBEGIN_DATA\n"
        + "4 \"B2\" 0 0 100 30.0 20.0 -50.0\n1 \"A1\" 0 0 0 20.0 0.0 0.0\n3 \"B1\" 100 0 0 50.0 60.0 40.0\n2 \"A2\" 50 50 50 72.6 -1.2 6.3\nEND_DATA\n"
    let file=folder.appendingPathComponent("earlier.ti3");try Data(chart.utf8).write(to:file)
    let table=try WorkTable.read(file).first!
    // Earlier readings are offered by name and loaded when chosen from the menu, as a click chooses them.
    let owner=UUID()
    var kept=[(reference:String,project:UUID?,readings:String,patches:Int)]()
    page.save={reference,readings,found in kept.append((reference.name,reference.project,readings,found.count));return "“"+reference.name+"”"}
    let sets:[SpotReadPage.Source]=["one.ti3 · aaaaaaaa","two.ti3 · bbbbbbbb"].map{name in (name,{try SpotReference(name:"Two sets",table:table,condition:first,project:owner,key:"two/"+name)})}
    page.sources={[("Project chart",{try SpotReference(name:"Project chart",table:table,condition:first,project:owner,key:"owner/readings")}),("Broken",{throw WorkError("unreadable")}),
                   ("Two sets",{throw SpotReadPage.Undecided(message:"“Two sets” has several sets of chart readings and none is chosen.",sets:sets)})]}
    page.listSources()
    try check(page.referenceMenu.itemTitles==["Nothing","Wanted Colors","","Project chart","Broken","Two sets","","Other Readings…","Wanted Colors Chart…"],"the menu lists nothing, the wanted colors, the projects' readings and a file of the person's choosing: \(page.referenceMenu.itemTitles)")
    // A project with several sets of readings and none chosen is compared with a set picked on this page.
    func askedForSet()throws->(alert:NSAlert,sets:NSPopUpButton) {
        page.referenceMenu.selectItem(withTitle:"Two sets");press(page.referenceMenu)
        guard let asking=page.choosing else{throw WorkError("Spot Read page verification with "+simulated.name+": choosing a project with several unchosen sets asks which to compare with, got no question")}
        try check(window.attachedSheet===asking.alert.window,"the question about which set is a sheet on the page's window, got \(String(describing:window.attachedSheet))")
        try check(asking.sets.itemTitles==sets.map(\.name),"the question lists both sets, expected \(sets.map(\.name)), got \(asking.sets.itemTitles)")
        return asking
    }
    let cancelled=try askedForSet()
    window.endSheet(cancelled.alert.window,returnCode:.alertSecondButtonReturn)
    try wait("the question about which set to close"){window.attachedSheet==nil}
    try check(page.state.reference==nil,"Cancel leaves nothing compared with, got \(page.state.reference?.key ?? "")")
    try check(page.choosing==nil,"Cancel puts the question away")
    let picked=try askedForSet()
    picked.sets.selectItem(at:1);window.endSheet(picked.alert.window,returnCode:.alertFirstButtonReturn)
    try wait("the second set to be compared with"){page.state.reference != nil}
    try check(page.state.reference?.key=="two/"+sets[1].name,"Compare compares with the set picked, expected key two/\(sets[1].name), got \(page.state.reference?.key ?? "none")")
    try check(page.choosing==nil && window.attachedSheet==nil,"Compare puts the question away: question \(page.choosing==nil ? "gone":"still held"), sheet \(String(describing:window.attachedSheet))")
    try check(page.referenceMenu.titleOfSelectedItem=="Two sets","the menu shows the project compared with, got \(page.referenceMenu.titleOfSelectedItem ?? "none")")
    page.referenceMenu.selectItem(withTitle:"Project chart");press(page.referenceMenu)
    host.layoutSubtreeIfNeeded()
    try check(!page.chartBox.isHidden && page.chartView.rows.map(\.name)==["A","B"] && page.chartView.rows[0].patches.map(\.name)==["A1","A2"] && page.chartView.frames["A1"]!.minX<page.chartView.frames["A2"]!.minX
              && page.chartView.frames.count==4 && !page.conditionMenu.isEnabled && page.referenceMenu.titleOfSelectedItem=="Project chart" && page.closest.title=="Find Closest Patch"
              && page.referenceNote.stringValue=="4 patches · "+first && page.conditionNote.stringValue.contains("Set by the readings you are comparing with.") && inside(page.chartScroll) && page.table.enclosingScrollView!.frame.height>=96,"earlier readings bring their chart and fix the condition")
    // Numbered rows with lettered patches, as blank Row and Column labels give, sit in rows as the instrument reads them.
    func reference(_ locations:[String])throws->SpotReference {
        let lines=["CTI3","DEVICE_CLASS \"OUTPUT\"","NUMBER_OF_FIELDS 8","BEGIN_DATA_FORMAT","SAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B LAB_L LAB_A LAB_B","END_DATA_FORMAT","NUMBER_OF_SETS \(locations.count)","BEGIN_DATA"]
            + locations.enumerated().map{"\($0.offset+1) \"\($0.element)\" 50 50 50 50.0 0.0 0.0"}+["END_DATA",""]
        let url=folder.appendingPathComponent(UUID().uuidString+".ti3");try Data(lines.joined(separator:"\n").utf8).write(to:url)
        return try SpotReference(name:"Numbered",table:try WorkTable.read(url).first!,condition:first)
    }
    let numbered=SpotChartView()
    numbered.show(try reference(["10A","2B","1B","2A","1A"]))
    try check(numbered.rows.map(\.name)==["1","2","10"] && numbered.rows[0].patches.map(\.name)==["1A","1B"],"numbered rows in reading order, expected 1, 2, 10 with row 1 holding 1A then 1B, got \(numbered.rows.map(\.name))")
    let alphabet=Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ").map(String.init),letters=(0..<100).map{(n:Int)->String in (n>=26 ? alphabet[n/26-1]:"")+alphabet[n%26]}
    numbered.show(try reference(letters.map{"1"+$0}));numbered.layout(width:300)
    try check(numbered.rows.count==1 && numbered.rows[0].patches.count==100 && numbered.frame.width>300 && numbered.frame.width>=numbered.frames["1CV"]!.maxX,"a 100-patch strip widens the chart past a 300-point view so the last patch can be scrolled to, got width \(numbered.frame.width)")
    numbered.show(try reference((1...25).map{"A\($0)"}+["??"]))
    try check(numbered.rows.map(\.patches.count)==[20,6],"one location that does not decode wraps the readings 20 to a row, expected 20 and 6, got \(numbered.rows.map(\.patches.count))")
    let spot=page.chartView.frames["A2"]!
    try check(page.chartView.patch(at:NSPoint(x:spot.midX,y:spot.midY))?.name=="A2" && page.chartView.patch(at:NSPoint(x:-5,y:-5))==nil,"a click finds the patch under it")
    // The arrow keys choose a patch as the patches lie on the chart, stopping at its edges.
    func arrow(_ code:UInt16) {key("",code)}
    try check(page.chartNote.stringValue=="Click the patch you are about to read, or choose it with the arrow keys.","the chart says how a patch is chosen")
    arrow(124)
    try check(page.state.target?.name=="A1","with no patch chosen, an arrow chooses the first")
    arrow(125);arrow(124);arrow(124)
    try check(page.state.target?.name=="B2" && page.chartView.selected=="B2","down and right move to the next strip and along it, and stop at the end")
    arrow(126);arrow(123);arrow(123);arrow(126)
    try check(page.state.target?.name=="A1","up and left move back, and stop at the first patch")
    let spoken=page.chartView.accessibilityChildren() as? [NSAccessibilityElement] ?? []
    try check(page.chartView.accessibilityRole() == .group && spoken.count==4 && spoken.map{$0.accessibilityLabel() ?? ""}.contains("Patch A2, earlier L* 72.6, a* -1.2, b* 6.3") && spoken.allSatisfy{$0.accessibilityRole() == .button},"each patch is a button VoiceOver can name")
    try check(spoken.first{$0.accessibilityLabel()?.hasPrefix("Patch B1,")==true}?.accessibilityPerformPress()==true && page.state.target?.name=="B1","pressing a patch through accessibility chooses it")
    page.chartView.onPick?(page.chartView.patch(at:NSPoint(x:spot.midX,y:spot.midY))!)
    try check(page.title.stringValue=="Read patch A2" && page.chartView.selected=="A2" && page.chartNote.stringValue=="Patch A2 selected." && !page.newSample.isEnabled,"the picked patch is the one asked for")
    try read(4)
    // The scripted instrument returns its first color again: L* 71.6, one below the earlier 72.6.
    let difference=workDE00(Lab(l:72.6,a:-1.2,b:6.3),page.state.readings[3].lab)
    // The check is kept with the project its earlier readings came from: only the readings made against them.
    try check(page.saveCheck.isEnabled,"a check against a project's readings can be saved to it")
    press(page.saveCheck)
    let rowsKept=kept.first?.readings.split(separator:"\n") ?? []
    try check(kept.count==1 && kept[0].reference=="Project chart" && kept[0].project==owner && kept[0].patches==1 && rowsKept.count==2 && rowsKept[1].hasPrefix("4,\"A2\",yes,"+first+",")
              && page.result.stringValue.hasSuffix(" · Saved 1 patch to “Project chart”"),"Save to Project hands over the check's readings and says where they went: \(page.result.stringValue)")
    let keptCells=rowsKept.count>1 ? rowsKept[1].split(separator:",",omittingEmptySubsequences:false):[]
    try check(keptCells.count>16 && keptCells[14]=="\"Project chart\"","the saved row names the readings \"Project chart\": \(rowsKept.dropFirst().first ?? "")")
    try check(keptCells.count>16 && keptCells[15]==table.sourceDigest ?? "-","the saved row names the readings' SHA-256 \(table.sourceDigest ?? "none"): \(rowsKept.dropFirst().first ?? "")")
    // Leaving a reading out changes the check on the page, so the page no longer claims it is the one saved.
    guard let use=page.table.view(atColumn:page.table.column(withIdentifier:.init("use")),row:2,makeIfNecessary:true) as? NSButton,use.tag==2 else{throw WorkError("Spot Read page verification: no Use box for reading 2")}
    use.performClick(nil)
    try check(!page.result.stringValue.contains(" · Saved ") && page.state.readings[1].used==false,"a change to the readings ends the saved note")
    (page.table.view(atColumn:page.table.column(withIdentifier:.init("use")),row:2,makeIfNecessary:true) as? NSButton)?.performClick(nil)
    try check(page.state.readings[1].used && kept.last?.reference=="Project chart","the reading counts again")
    let heard=(page.chartView.accessibilityChildren() as? [NSAccessibilityElement] ?? []).first{$0.accessibilityLabel()?.hasPrefix("Patch A2,")==true}
    try check(heard?.accessibilityLabel()=="Patch A2, earlier L* 72.6, a* -1.2, b* 6.3, read" && heard?.isAccessibilitySelected()==true && spoken.filter{$0.isAccessibilitySelected()}.count==1 && !page.table.acceptsFirstResponder,"VoiceOver hears which patch is chosen and that it has been read, and the list takes no keys from the chart")
    try check(page.title.stringValue==String(format:"A2 differs by %.1f ΔE00",difference) && page.hint.stringValue.hasPrefix("Earlier on the left, now on the right. L* -1.0") && page.chartView.done==["A2"]
              && page.result.stringValue.hasPrefix("1 patch checked") && page.table.frame.width<=page.table.enclosingScrollView!.contentSize.width+1 && page.table.tableColumns.filter{!$0.isHidden}.count==8 && page.table.tableColumn(withIdentifier:.init("difference"))?.isHidden==false && page.table.tableColumns[0].title=="Patch","the reading is compared with the patch's earlier color · list \(page.table.frame.width) in \(page.table.enclosingScrollView!.contentSize.width) · columns \(page.table.tableColumns.map{$0.isHidden ? 0:$0.width}) · \(page.title.stringValue) · \(page.hint.stringValue)")

    picture("3 Compared")
    page.referenceMenu.selectItem(withTitle:"Nothing");press(page.referenceMenu)
    try check(page.chartBox.isHidden && page.conditionMenu.isEnabled && page.state.reference==nil && page.state.readings[3].patch?.name=="A2","dropping the earlier readings keeps what was compared")
    // Replacing the reference with simulated readings cannot reuse the earlier physical comparison.
    let practice=try WorkTable.read(Data(chart.replacingOccurrences(of:"CTI3\n",with:"CTI3\nORIGINATOR \""+SimulatedInstrument.originator+"\"\n").utf8)).first!
    page.compare{try SpotReference(name:"Project chart",table:practice,condition:first,project:owner,key:"owner/readings")}
    try check(page.state.reference?.simulated==true && page.state.comparison(reference:"owner/readings")==nil && !page.saveCheck.isEnabled
              && page.saveCheck.toolTip=="The earlier readings came from a simulated instrument: a check against them is not kept with a project" && page.referenceNote.stringValue=="4 patches · "+first+" · simulated",
              "with a stand-in's earlier readings, Save to Project is off, says why, and the note says simulated: \(page.saveCheck.isEnabled) · \(page.saveCheck.toolTip ?? "") · \(page.referenceNote.stringValue)")
    press(page.saveCheck)
    try check(kept.count==1,"a check against a stand-in's earlier readings is not kept: \(kept.count) kept")
    page.referenceMenu.selectItem(withTitle:"Nothing");press(page.referenceMenu)
    try check(page.state.reference==nil && page.referenceMenu.titleOfSelectedItem=="Nothing","the earlier readings are dropped again")

    // Wanted colors. With none yet, choosing them asks for the first in a sheet on this page.
    func form()throws->WantedColorForm {
        guard let form=page.wantedForm,window.attachedSheet===form.sheet else{throw WorkError("Spot Read page verification with "+simulated.name+": no sheet asks for a wanted color")}
        return form
    }
    func closed()throws {try wait("the wanted color sheet to close"){window.attachedSheet==nil && page.wantedForm==nil}}
    page.referenceMenu.selectItem(withTitle:"Wanted Colors");press(page.referenceMenu)
    var asking=try form()
    try check(page.wanted.all.isEmpty && page.state.reference==nil && page.referenceMenu.titleOfSelectedItem=="Nothing" && asking.done.title=="Add" && (asking.done.keyEquivalent=="\r" || asking.sheet.defaultButtonCell===asking.done.cell) && asking.delete.isHidden && asking.problem.isHidden
              && asking.useLatest.isEnabled && asking.sheet.contentView.map{descendants($0,NSScrollView.self).isEmpty}==true,"with no wanted colors, choosing them asks for one here and compares with nothing yet")
    asking.sheet.layoutIfNeeded()
    try check(asking.sheet.contentView.map{asking.useLatest.convert(asking.useLatest.bounds,to:$0).maxX<=$0.bounds.width-19}==true,"the sheet is wide enough for the three values and Use Latest Reading")
    asking.name.stringValue="Crimson";asking.values[0].stringValue="140";asking.values[1].stringValue="60";asking.values[2].stringValue="30"
    press(asking.done)
    try check(window.attachedSheet===asking.sheet && !asking.problem.isHidden && asking.problem.stringValue=="L* is a number from 0 to 100." && asking.values.map(\.stringValue)==["140","60","30"] && asking.name.stringValue=="Crimson"
              && page.wanted.all.isEmpty && page.state.reference==nil,"a value out of range is refused in the sheet, which keeps what was typed: \(asking.problem.stringValue)")
    asking.values[0].stringValue="40";press(asking.done)
    try closed()
    host.layoutSubtreeIfNeeded()
    let crimson=WantedColor(name:"Crimson",lab:Lab(l:40,a:60,b:30))
    try check(page.wanted.all==[crimson] && page.state.reference?.wanted==true && page.referenceMenu.titleOfSelectedItem=="Wanted Colors" && page.state.target?.name=="Crimson" && page.title.stringValue=="Read the color to compare with Crimson"
              && page.hint.stringValue=="Wanted: L* 40.0  a* 60.0  b* 30.0." && !page.chartBox.isHidden && page.chartView.rows.count==1 && page.chartView.selected=="Crimson" && page.referenceNote.stringValue=="1 color"
              && page.conditionMenu.isEnabled && !page.conditionNote.stringValue.contains("do not record") && page.editWanted.isEnabled && page.chartNote.stringValue=="Crimson selected." && page.closest.title=="Find Closest Wanted Color","a color added by its values is kept, listed and chosen to read against: \(page.title.stringValue) · \(page.hint.stringValue) · \(page.referenceNote.stringValue)")
    try read(5)
    // The scripted instrument's second color, a dull red, against the crimson asked for.
    let printed=page.state.readings[4].lab,apart=workDE00(crimson.lab,printed)
    try check(page.state.samples[0].difference==apart && page.title.stringValue==String(format:"Crimson differs by %.1f ΔE00",apart) && page.hint.stringValue.hasPrefix("Wanted on the left, now on the right. L* -2.4, chroma ")
              && page.values.stringValue.hasPrefix("Wanted ") && page.swatch.accessibilityLabel()=="Wanted color and color read" && page.chartView.done==["Crimson"] && !page.saveCheck.isEnabled
              && page.table.tableColumn(withIdentifier:.init("earlier"))?.title=="Against" && page.table.tableColumn(withIdentifier:.init("earlier"))?.isHidden==false && page.result.stringValue.hasPrefix("1 patch and 1 color checked · "),"the reading is shown beside the wanted color with their ΔE00: \(page.title.stringValue) · \(page.hint.stringValue)")
    picture("3a Wanted")
    // The latest reading becomes a wanted color under a name.
    press(page.addWanted);asking=try form()
    try check(asking.useLatest.isEnabled && asking.values.allSatisfy{$0.stringValue.isEmpty},"the sheet offers the latest reading")
    press(asking.useLatest)
    try check(asking.values.map(\.stringValue)==[printed.l,printed.a,printed.b].map{String(format:"%.4f",$0)},"Use Latest Reading fills in the color last read: \(asking.values.map(\.stringValue))")
    asking.name.stringValue="Crimson";press(asking.done)
    try check(window.attachedSheet===asking.sheet && asking.problem.stringValue=="There is already a wanted color named “Crimson”." && page.wanted.all==[crimson],"a name already used is refused in the sheet")
    asking.name.stringValue="As printed";press(asking.done)
    try closed()
    try check(page.wanted.all.map(\.name)==["Crimson","As printed"] && page.wanted.all.map(\.condition)==[nil,first] && page.wanted.all[1].lab.distance(printed)<0.0002 && page.state.target?.name=="As printed" && page.referenceNote.stringValue=="2 colors"
              && page.title.stringValue=="Read the color to compare with As printed","the latest reading is kept as a wanted color and chosen: \(page.wanted.all) · \(page.title.stringValue)")
    // A click anywhere along a color's row chooses it, and the arrow keys move between rows.
    let line=page.chartView.frames["Crimson"]!
    try check(page.chartView.patch(at:NSPoint(x:line.maxX+60,y:line.midY))?.name=="Crimson" && (page.chartView.accessibilityChildren() as? [NSAccessibilityElement])?.first?.accessibilityLabel()=="Crimson, wanted L* 40.0, a* 60.0, b* 30.0, read","a wanted color is chosen along its row and named to VoiceOver")
    try check((page.chartView.accessibilityChildren() as? [NSAccessibilityElement])?.last?.accessibilityLabel()?.hasSuffix(", read as "+first)==true,"a color taken from a reading is listed with the condition it was read under")
    key("",126)
    try check(page.state.target?.name=="Crimson" && page.chartView.rows.count==2,"the colors are listed one to a row, and the up arrow chooses the one above")
    // Renamed with its values untouched, Crimson keeps its tick and the reading made against it.
    for (from,to) in [("Crimson","Carmine"),("Carmine","Crimson")] {
        press(page.editWanted);asking=try form()
        asking.name.stringValue=to;press(asking.done)
        try closed()
        try check(page.wanted.all.map(\.name)==[to,"As printed"] && page.chartView.done==[to] && page.state.readings[4].patch?.name==to && page.state.readings[4].sample==to && page.state.samples[0].difference==apart && page.state.target?.name==to
                  && !page.state.readings.contains{$0.sample==from},"\(from) renamed \(to) keeps its tick and its reading: \(page.chartView.done) · \(page.state.readings[4].sample)")
    }
    key("",125)
    // Renamed in the sheet that edits it, keeping its values.
    press(page.editWanted);asking=try form()
    let before=page.wanted.all[1].lab
    try check(asking.name.stringValue=="As printed" && asking.done.title=="Save" && !asking.delete.isHidden && asking.values.compactMap{Double($0.stringValue)}==[before.l,before.a,before.b],"the chosen color is edited with its name and values filled in")
    asking.name.stringValue="Paper red";press(asking.done)
    try closed()
    try check(page.wanted.all==[crimson,WantedColor(name:"Paper red",lab:before,condition:first)] && page.state.target?.name=="Paper red" && page.chartView.rows.map{$0.patches[0].name}==["Crimson","Paper red"]
              && WantedColors(defaults:wantedDefaults).all==page.wanted.all,"a renamed color keeps its values and its place, and the stored list reads back the same")
    press(page.editWanted);asking=try form()
    press(asking.cancel)
    try closed()
    try check(page.wanted.all.count==2,"Cancel changes nothing")
    // Delete asks first, in a sheet on the sheet, and does nothing when the answer is Cancel.
    func delete(_ form:WantedColorForm,_ answer:NSApplication.ModalResponse)throws {
        press(form.delete)
        guard let alert=form.deleting,form.sheet.attachedSheet===alert.window,alert.buttons.map(\.title)==["Cancel","Delete"],alert.buttons[1].hasDestructiveAction else{
            throw WorkError("Spot Read page verification with "+simulated.name+": Delete does not ask before deleting a wanted color")
        }
        form.sheet.endSheet(alert.window,returnCode:answer)
        try wait("the delete question to close"){form.deleting==nil}
    }
    press(page.editWanted);asking=try form()
    try delete(asking,.alertFirstButtonReturn)
    try check(page.wanted.all.count==2 && window.attachedSheet===asking.sheet,"Cancel at the question keeps the color and the sheet")
    try delete(asking,.alertSecondButtonReturn)
    try closed()
    try check(page.wanted.all==[crimson] && page.state.reference?.wanted==true && page.chartView.rows.count==1 && page.state.target==nil && !page.editWanted.isEnabled && page.title.stringValue==String(format:"Crimson differs by %.1f ΔE00",apart)
              && WantedColors(defaults:wantedDefaults).all==[crimson],"a deleted color leaves the list and the preferences; the reading against the other stays")
    page.chartView.onPick?(page.state.reference!.patches[0])
    press(page.editWanted);asking=try form()
    try delete(asking,.alertSecondButtonReturn)
    try closed()
    try check(page.wanted.all.isEmpty && page.state.reference==nil && page.chartBox.isHidden && page.referenceMenu.titleOfSelectedItem=="Nothing" && page.state.readings.count==5 && page.state.readings[4].patch?.name=="Crimson"
              && WantedColors(defaults:wantedDefaults).all.isEmpty,"deleting the last wanted color leaves nothing to compare with, and keeps what was read")
    page.compare{try SpotReference(name:"Polarised chart",table:table,condition:"M3")}
    try check(!page.saveCheck.isEnabled && !page.result.stringValue.contains(" · Saved "),"readings from a file belong to no project, so there is nowhere to save a check")
    try check(page.conditionMenu.titleOfSelectedItem=="M3" && !page.conditionMenu.isEnabled && page.title.stringValue=="Reconnect to use M3?" && page.primary.title=="Reconnect" && page.chartView.done.isEmpty
              && !page.conditionMenu.autoenablesItems && page.conditionMenu.item(withTitle:"M3")?.isEnabled==(page.state.polarised != false),"earlier readings of another condition bring it with them, and another chart's patches are not marked read")
    page.compare(nil)
    // An instrument with one condition has none to change to: asked for another, it refuses and the page says why.
    let other=second ?? ChartAcquisition.modes.map(\.0).first{!simulated.conditions.contains($0)}!
    page.conditionMenu.selectItem(withTitle:other);press(page.conditionMenu)
    try check(page.title.stringValue=="Reconnect to use \(other)?" && page.primary.title=="Reconnect" && page.conditionNote.stringValue.contains("Takes effect when the instrument reconnects."),"another condition needs a reconnection, and the page says so")
    picture("4 Reconnect")
    page.runPrimary()
    if second != nil {
        try wait("the reconnected instrument's calibration"){if case .calibrate=page.state.waiting {return page.state.condition==other};return false}
        try check(window.attachedSheet==nil && page.state.readings.count==5 && page.state.readings.allSatisfy{$0.condition==first},"reconnecting keeps the readings, each marked with its condition")
        page.runPrimary();try wait("the menu"){ready()}
        try read(6)
        try check(page.state.readings[5].condition==other && page.subtitle.contains(other+" requested"),"readings after the change carry the new condition")
    }else{
        try wait("the refusal of "+other){!page.isConnected && window.attachedSheet != nil}
        try check(page.console.text.string.contains("Setting requested filter not supported by instrument") && page.state.readings.count==5,"a condition the instrument lacks is refused in ArgyllCMS's words, and the readings stay")
        window.endSheet(window.attachedSheet!)
    }

    page.console.toggle();host.layoutSubtreeIfNeeded()
    try check(page.console.isOpen && inside(page.console.text.enclosingScrollView!) && page.console.text.string.contains("Result is XYZ:") && page.table.enclosingScrollView!.frame.height>=96,"the console opens under the page without pushing the list out")
    page.console.togglePopOut()
    try check(page.console.window?.isVisible==true && page.console.window?.title=="Spot Read Console","the console pops out to a window of its own")
    page.console.window?.performClose(nil);page.console.toggle()
    press(page.disconnect)
    try wait("the instrument to be released"){!page.isConnected}
    try check(window.attachedSheet==nil && page.primary.title=="Connect" && page.state.readings.count==(second==nil ? 5:6) && page.export.isEnabled && page.console.text.string.contains("Spot read stopped at user request!"),"Disconnect ends spotread by its own key and keeps the readings")
    try check(Set(renamed)==["Continue","Read","Reconnect","Connect"] && renamed.last=="Connect","the toolbar is told when its primary command is renamed: \(renamed)")
    print("Verified a spot-reading session on the page with a stand-in for the "+simulated.name+": calibration by Space, a failed reading tried again, an averaged sample with a reading left out, comparison with earlier readings and with wanted colors, a change of condition and disconnection.")
}

/// Two charts that share some printer RGB recipes, compared patch for patch on Measure & review.
func verifySharedPatches()throws {
    func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Shared patch verification: "+detail)}}
    func chart(_ rows:[String])->WorkTable {
        let text="CTI3\nDEVICE_CLASS \"OUTPUT\"\nNUMBER_OF_FIELDS 8\nBEGIN_DATA_FORMAT\nSAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B LAB_L LAB_A LAB_B\nEND_DATA_FORMAT\nNUMBER_OF_SETS \(rows.count)\nBEGIN_DATA\n"+rows.joined(separator:"\n")+"\nEND_DATA\n"
        return try! WorkTable.read(Data(text.utf8)).first!
    }
    let earlier=chart(["1 \"A1\" 0 0 0 20 0 0","2 \"A2\" 50 50 50 60 0 0","3 \"A3\" 50 50 50 62 0 0","4 \"A4\" 100 0 0 50 60 40","5 \"A5\" 0 100 0 80 -60 60"])
    let now=chart(["1 \"K1\" 100 0 0 50 60 40","2 \"K2\" 50 50 50 64 0 0","3 \"K3\" 0 0 0 21 0 0","4 \"K4\" 12 34 56 40 5 5"])
    guard let shared=SharedPatches(now:now,earlier:earlier) else{throw WorkError("Shared patch verification: three shared recipes were not found")}
    let adjacent=chart(["1 A1 50.001 50 50 60 0 0","2 A2 50.003 50 50 62 0 0","3 A3 50.003 50 50 60 0 0"])
    let precision=PatchPrecision(rasterBits:16)
    let exact=SharedPatches(now:adjacent,earlier:adjacent,nowPrecision:precision,earlierPrecision:precision)
    try check(exact?.pairs.count==2 && exact?.pairs.map{$0.nowMembers.count}.sorted()==[1,2],"two distinct 16-bit codes remain separate while identical codes average")
    try check(SharedPatches(now:adjacent,earlier:adjacent)?.pairs.first?.earlierMembers.count==3,"approximate groups disclose all three patches")
    let grey=workDE00(Lab(l:61,a:0,b:0),Lab(l:64,a:0,b:0)),black=workDE00(Lab(l:20,a:0,b:0),Lab(l:21,a:0,b:0))
    try check(shared.pairs.map(\.name)==["K2","K3","K1"] && abs(shared.pairs[0].difference-grey)<1e-9 && shared.pairs[0].earlier==Lab(l:61,a:0,b:0) && shared.pairs[2].difference==0,"patches are paired by recipe, repeats are averaged, and the largest difference comes first")
    try check(abs(shared.median-black)<1e-9 && abs(shared.p95-grey)<1e-9,"the median and the 95th percentile of the differences")
    let line=shared.summary(conditions:(now:"M1",earlier:"M1")),expectedLine=String(format:"3 shared patches · median %.1f ΔE00 · 95%% within %.1f · largest %.1f (K2)",black,grey,grey)
    try check(line==expectedLine,"the summary gives the figures and names no set, expected “\(expectedLine)”, got “\(line)”")
    let differing=shared.summary(conditions:(now:"M1",earlier:"M2"))
    try check(differing.hasSuffix("· These were read as M1 and the earlier ones as M2."),"differing conditions are stated and no cause is claimed, expected the line to end “· These were read as M1 and the earlier ones as M2.”, got “\(differing)”")
    try check(!shared.summary(conditions:(now:"M1",earlier:nil)).contains("read as"),"a missing condition prints no note")
    try check(SharedPatches(now:chart(["1 \"K1\" 1 2 3 40 5 5"]),earlier:earlier)==nil,"charts with no recipe in common have nothing to compare")
    try check(SharedPatches(now:chart(["1 \"K1\" 18.82353 18.82353 18.82353 40 5 5"]),earlier:chart(["1 \"K1\" 18.75029 18.75029 18.75029 41 5 5"]))?.pairs.count==1,"recipes that round to the same 0.1% in every channel are one pair")
    try check(SharedPatches(now:chart(["1 \"K1\" 18.76 50 50 40 5 5"]),earlier:chart(["1 \"K1\" 18.74 50 50 41 5 5"]))==nil,"recipes that round to different 0.1% steps in one channel are not paired")
    // Twenty-two grays that each moved by a different amount: the 95% figure is not the largest, and the median lies between two.
    var before=[String](),after=[String](),moved=[Double]()
    for index in 0..<22 {
        let was=Double(20+index*2),isNow:Double=was+Double(index+1)*0.25
        before.append("\(index+1) \"A\(index+1)\" \(index) \(index) \(index) \(was) 0 0")
        after.append("\(index+1) \"K\(index+1)\" \(index) \(index) \(index) \(isNow) 0 0")
        moved.append(workDE00(Lab(l:was,a:0,b:0),Lab(l:isNow,a:0,b:0)))
    }
    moved.sort()
    let old=chart(before),new=chart(after)
    guard let many=SharedPatches(now:new,earlier:old) else{throw WorkError("Shared patch verification: twenty-two shared recipes were not found")}
    try check(many.pairs.count==22 && abs(many.median-(moved[10]+moved[11])/2)<1e-9 && abs(many.p95-moved[20])<1e-9 && moved[20]<moved[21] && abs(many.pairs[0].difference-moved[21])<1e-9,"an even count's median and a 95% figure below the largest")
    let none=MeasurementDifferencesView(readings:chart(["1 \"K1\" 1 2 3 40 5 5"]),target:nil,earlier:(shown:"Chart R2",name:"Chart R1",table:earlier,conditions:(now:nil,earlier:nil)))
    try check(descendants(none,WorkGrid.self).first?.rows.isEmpty==true,"charts with nothing in common list no rows")
    try check(descendants(none,NSTextField.self).contains{$0.stringValue=="Now: Chart R2\nEarlier: Chart R1\nThese readings share no printer RGB recipe with the earlier ones, so there is nothing to compare."},"charts with nothing in common name both sets and say so: \(descendants(none,NSTextField.self).map(\.stringValue))")
    let view=MeasurementDifferencesView(readings:now,target:nil,earlier:(shown:"Chart R2",name:"Chart R1",table:earlier,conditions:(now:nil,earlier:nil)))
    try check(descendants(view,NSTextField.self).contains{$0.stringValue.hasPrefix("Now: Chart R2\nEarlier: Chart R1\n3 shared patches · median ")},"the comparison names both sets above its figures: \(descendants(view,NSTextField.self).map(\.stringValue))")
    try check(descendants(view,NSTextField.self).contains{$0.stringValue.hasSuffix(")\nApproximate RGB groups (nearest 0.1% per channel).")},"the comparison states recipes are paired after rounding each channel to 0.1%, on a line of its own: \(descendants(view,NSTextField.self).map(\.stringValue))")
    let grid=descendants(view,WorkGrid.self).first
    try check(grid?.rows.count==3 && grid?.rows.first?.first=="K2" && grid?.table.accessibilityLabel()=="Earlier readings" && descendants(view,NSSegmentedControl.self).first?.selectedSegment==1,"the review opens on the comparison when earlier readings are chosen")
    try check(descendants(MeasurementDifferencesView(readings:now,target:nil),WorkGrid.self).first?.rows.count==4,"without earlier readings the review is as it was")
    // The readings on show chosen as their own earlier set: one file, so nothing is scored.
    let itself=MeasurementDifferencesView(readings:now,target:nil,earlier:(shown:"Chart R2",name:"Chart R1",table:now,conditions:(now:nil,earlier:nil)))
    let itselfGrid=descendants(itself,WorkGrid.self).first,itselfText=descendants(itself,NSTextField.self).map(\.stringValue)
    try check(itselfGrid?.table.accessibilityLabel()=="Earlier readings","readings compared with the same file open on Earlier readings, got \(String(describing:itselfGrid?.table.accessibilityLabel()))")
    try check(itselfGrid?.rows.isEmpty==true,"readings compared with the same file list no rows, got \(itselfGrid?.rows.count ?? -1)")
    try check(itselfText.contains("The earlier readings chosen are the same file as the readings on show, so there is nothing to compare."),"readings compared with the same file say so: \(itselfText)")
    try check(!itselfText.contains{$0.contains("median")},"readings compared with the same file give no median: \(itselfText)")
    var undigested=now;undigested.sourceDigest=nil
    try check(descendants(MeasurementDifferencesView(readings:undigested,target:nil,earlier:(shown:"Chart R2",name:"Chart R1",table:undigested,conditions:(now:nil,earlier:nil))),WorkGrid.self).first?.rows.count==4,"readings with no digest are compared like any other, listing 4 shared rows")
    print("Verified shared patches between two charts: pairing by recipe, averaged repeats, summary figures and the review's Earlier readings view.")
}

/// A chart made from wanted colors: its patches carry each color's name and values, the printed chart is read
/// in Spot Read color by color, and the page shows the colors through a profile before the chart is made.
func verifyWantedChart(in folder:URL)throws {
    func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Wanted chart verification: "+detail)}}
    let fm=FileManager.default
    try fm.createDirectory(at:folder,withIntermediateDirectories:true)
    let colors=[WantedColor(name:"Crimson",lab:Lab(l:40,a:60,b:30),condition:"M1"),WantedColor(name:"Ochre",lab:Lab(l:60,a:20,b:60)),WantedColor(name:"Slate",lab:Lab(l:45,a:-2,b:-8))]
    let rows=zip(colors,[[0.8,0.1,0.2],[0.7,0.5,0.1],[0.4,0.42,0.47]]).map{WantedChartRow(color:$0,rgb:$1,printable:$0.lab,difference:0)}
    let flags=["-i3p","-T45","-M6"],encoding=TargetEncoding(flags:flags)
    let plan=WantedChart.target(rows,encoding:encoding,profileSHA256:"abc")
    try check(plan.purpose == .verification && plan.description=="Wanted colors chart" && plan.patches.map(\.name)==["Crimson","Ochre","Slate"] && plan.patches.map(\.wanted)==colors.map(\.lab) && plan.patches.map(\.condition)==["M1",nil,nil]
              && plan.patches.allSatisfy{$0.role=="validation"} && plan.patches[0].rgb==encoding.delivered([0.8,0.1,0.2]) && plan.fitSHA256==nil,"the chart is a verification chart whose patches carry each color's name, values and condition")
    let plain=try JSONDecoder().decode(SupplementalTarget.self,from:Data(#"{"purpose":"verification","patches":[{"rgb":[0,0,0],"role":"validation"}]}"#.utf8))
    try check(plain.description=="Separate verification chart" && plain.patches[0].name==nil,"a verification chart made before wanted colors existed loads, and is named as it was")
    let chartFolder=folder.appendingPathComponent("Wanted colors chart 1"),count=plan.patches.count
    let preset=TargetPreset(fields:["dpi":"45"],menus:["instrument":0,"format":0],rulerSpan:0,manualSpan:0,calibration:nil,plannerTotal:count,validation:0,repeats:0,boundary:0)
    try TargetExport(printCondition:["printerModel":"Test printer"],preset:preset,total:count,capacity:count,pages:1,width:210,fullLength:297,finalLength:297,scanSpan:297,across:false,argyll:false,flags:flags,supplemental:plan).write(to:chartFolder)
    let printed=try SpotReference(wantedChart:chartFolder)
    guard let ti2=try fm.contentsOfDirectory(at:chartFolder,includingPropertiesForKeys:nil).first(where:{$0.pathExtension=="ti2"}),let table=try WorkTable.read(ti2).first,
          let id=table.fields.firstIndex(of:"SAMPLE_ID"),let place=table.fields.firstIndex(of:"SAMPLE_LOC"),let device=table.indices(rgbFields) else{throw WorkError("Wanted chart verification: the chart has a TI2")}
    // Read apart from the reference under test: where each planned patch was placed, and the recipe printed there.
    let placed=Dictionary(uniqueKeysWithValues:table.rows.map{(Int($0[id])!-1,(place:$0[place],rgb:table.values($0,device)!.map{$0/100}))})
    try check(printed.wanted && !printed.wantedList && printed.name=="Wanted Colors · Wanted colors chart 1" && printed.key != SpotReference.wantedKey && SpotReference.wantedKey=="Wanted Colours" && SpotReference.wantedName=="Wanted Colors" && printed.condition==nil && printed.project==nil
              && Set(printed.patches.map(\.name))==["Crimson","Ochre","Slate"] && printed.patches.allSatisfy{patch in
                  guard let index=colors.firstIndex(where:{$0.name==patch.name}),let spot=placed[index] else{return false}
                  return patch.lab==colors[index].lab && patch.condition==colors[index].condition && patch.place==spot.place && encoding.key(spot.rgb)==encoding.key(rows[index].rgb)
              },"the printed chart is read back as wanted colors, each named, with its values, its condition and its place on the sheet: \(printed.patches.map{($0.name,$0.place ?? "")})")
    let owner=UUID()
    try check(try SpotReference(wantedChart:chartFolder,owner:{$0==printed.digest ? owner:nil}).project==owner,"a printed chart a project holds, asked of by the chart's digest \(printed.digest ?? "none"), belongs to that project")
    try check(try SpotReference(wantedChart:chartFolder,owner:{_ in nil}).project==nil,"a printed chart no project holds belongs to none")
    try check((try? SpotReference(wantedChart:folder))==nil,"a folder that holds no chart of wanted colors is refused")
    var state=SpotReadState();state.reference=printed;state.started(condition:"M1");_=state.apply(.ready)
    state.target=printed.patches.first{$0.name=="Ochre"};_=state.apply(.reading(xyz:[30,30,10],lab:Lab(l:61,a:20,b:60)))
    try check(state.display(requested:"M1").title==String(format:"Ochre differs by %.1f ΔE00",workDE00(Lab(l:60,a:20,b:60),Lab(l:61,a:20,b:60))) && state.summary.hasPrefix("1 color checked · ") && state.readings[0].reference==printed.key,"a patch of the chart is compared with the color wanted there, by name")
    // A rename in the list is of the list's color: what was read against the printed chart keeps its patch.
    let original=try Data(contentsOf:ti2)
    let rowsWithBounds=[["1","A1"],[String(count),"A2"],[String(Int.min),"A3"],["99999999999999999999999999","A4"],["0","A5"]]
    let ids="CTI2\nNUMBER_OF_FIELDS 2\nBEGIN_DATA_FORMAT\nSAMPLE_ID SAMPLE_LOC\nEND_DATA_FORMAT\nNUMBER_OF_SETS 5\nBEGIN_DATA\n"+rowsWithBounds.map{$0.joined(separator:" ")}.joined(separator:"\n")+"\nEND_DATA\n"
    try Data(ids.utf8).write(to:ti2)
    let safe=try SpotReference(wantedChart:chartFolder)
    try check(safe.patches.map(\.printedID)==["1",String(count)],"only representable one-based patch identifiers in the manifest resolve")
    try original.write(to:ti2)
    let onChart=state.readings[0],listed=SpotReference(wanted:colors)
    state.reference=listed;state.target=listed.patches.first{$0.name=="Ochre"};_=state.apply(.reading(xyz:[30,30,10],lab:Lab(l:61,a:20,b:60)))
    state.renameWanted(colors[1],to:"Sand")
    try check(state.readings[0].patch?.name=="Ochre" && state.readings[0].sample=="Ochre","a reading of the printed chart keeps its patch's name Ochre after the list's Ochre is renamed: patch \(state.readings[0].patch?.name ?? "none"), sample \(state.readings[0].sample)")
    try check(state.readings[0].patch?.place != nil && state.readings[0].patch?.place==onChart.patch?.place,"a reading of the printed chart keeps its place on the sheet \(onChart.patch?.place ?? "none"): \(state.readings[0].patch?.place ?? "none")")
    try check(state.readings[0].group==onChart.group,"a reading of the printed chart stays in its sample, so the chart keeps its tick")
    try check(state.readings[0].reference==printed.key,"a reading of the printed chart is still against the chart")
    try check(state.readings[1].patch?.name=="Sand" && state.readings[1].sample=="Sand" && state.readings[1].reference==SpotReference.wantedKey,"the reading against the list is renamed Sand: patch \(state.readings[1].patch?.name ?? "none"), sample \(state.readings[1].sample), reference \(state.readings[1].reference ?? "none")")

    // The page: the command is offered with the list chosen, and its sheet shows the colors through a profile.
    guard let bytes=CGColorSpace(name:CGColorSpace.sRGB)?.copyICCData() else{throw WorkError("Wanted chart verification: no RGB profile to look colors up in")}
    let profile=folder.appendingPathComponent("Reference RGB.icc");try (bytes as Data).write(to:profile)
    var list=WantedColors(defaults:wantedCheckDefaults());defer{discardWantedCheckDefaults()}
    for color in colors {try list.add(color)}
    let page=SpotReadPage(wanted:list)
    let window=NSWindow(contentRect:NSRect(x:0,y:0,width:960,height:680),styleMask:[.titled,.resizable],backing:.buffered,defer:false)
    window.isReleasedWhenClosed=false;window.contentView=page.view;window.layoutIfNeeded()
    defer{page.close();window.close()}
    func press(_ button:NSButton) {_=button.sendAction(button.action,to:button.target)}
    try check(page.menuCommands.map(\.title).contains("New Chart from Wanted Colors…") && !page.newChart.isEnabled && page.newChart.enclosingScrollView==nil,"the chart command is in the page's commands, and waits for the wanted colors to be chosen")
    page.referenceMenu.selectItem(withTitle:"Wanted Colors");press(page.referenceMenu)
    try check(page.state.reference?.wantedList==true && page.newChart.isEnabled && page.referenceMenu.itemTitles.contains("Wanted Colors Chart…"),"with the wanted colors chosen a chart of them can be made")
    var asked:(profile:URL,rows:[WantedChartRow])?
    page.layOutChart={profile,rows,saved in asked=(profile,rows);saved(chartFolder)}
    page.chartOwner={_ in owner}
    page.chartProfiles={[CatalogProfile(url:profile,name:"Reference RGB",source:.imported,origin:"Check",purpose:"Display / RGB reference",space:"RGB ",version:"2.1"),
                         CatalogProfile(url:profile,name:"Press",source:.imported,origin:"Check",purpose:"Printer output",space:"CMYK",version:"2.1")]}
    press(page.newChart)
    guard let form=page.chartForm,window.attachedSheet===form.sheet else{throw WorkError("Wanted chart verification: no sheet shows the colors through a profile")}
    try check(form.profileMenu.itemTitles==["No profile chosen","","Other Profile…"],"Print through lists no display RGB or CMYK printer profile, only one to choose from a file: \(form.profileMenu.itemTitles)")
    try check(form.profileMenu.indexOfSelectedItem==0 && form.rows.isEmpty && !form.done.isEnabled && form.done.title=="Lay Out Chart…"
              && form.done.enclosingScrollView==nil && form.problem.isHidden,"the sheet makes no chart until a profile is chosen: selected \(form.profileMenu.indexOfSelectedItem), \(form.rows.count) rows")
    form.offer(folder.appendingPathComponent("Missing.icc"))
    try check(form.rows.isEmpty && !form.done.isEnabled && !form.problem.isHidden && !form.problem.stringValue.isEmpty,"a profile that cannot be read is said so in the sheet")
    form.offer(profile)
    let shown=form.grid?.rows ?? []
    try check(form.rows.map(\.color)==colors && form.done.isEnabled && form.problem.isHidden && shown.count==3 && shown[0][0]=="Crimson" && shown[0][1]=="40.0  60.0  30.0"
              && shown.allSatisfy{$0.count==WantedChartForm.columns.count} && zip(shown,form.rows).allSatisfy{$0[3]==String(format:"%.1f",$1.difference) && $1.difference==workDE00($1.color.lab,$1.printable)},
              "each color is listed with the values wanted, the color the profile's absolute colorimetric table gives and the ΔE00 between them: \(shown)")
    let printer=WantedChartForm(colors:colors,profiles:[CatalogProfile(url:profile,name:"Reference RGB",source:.imported,origin:"Check",purpose:"Printer output",space:"RGB ",version:"2.1")]){_,_ in}
    try check(printer.profileMenu.itemTitles==["No profile chosen","Reference RGB","","Other Profile…"],"an RGB printer profile in Profiles is listed under Print through: \(printer.profileMenu.itemTitles)")
    try check(printer.profileMenu.indexOfSelectedItem==1,"the sheet opens with the RGB printer profile chosen: selected \(printer.profileMenu.indexOfSelectedItem)")
    try check(printer.rows.count==3,"the colors are shown through the RGB printer profile it opens with: \(printer.rows.count) rows")
    try check(WantedChartForm.columns[2]=="Absolute colorimetric L* a* b*","the profile's result is headed Absolute colorimetric L* a* b*: \(WantedChartForm.columns)")
    let claims=descendants(form.sheet.contentView!,NSTextField.self).map(\.stringValue).filter{$0.contains("earest printable")}
    try check(claims.isEmpty,"no text in the sheet calls the profile's result the nearest printable color: \(claims)")
    form.sheet.layoutIfNeeded()
    try check([form.grid,form.fileGrid].allSatisfy{$0?.showsEveryColumn==true && $0?.table.effectiveStyle == .fullWidth},"both tables of the sheet show every column, ΔE00 included, without scrolling sideways: sheet \(form.sheet.frame.width)")
    // The same colors as file values: the value that prints nearest each, and the predicted print of a value entered.
    func fileRows()->[[String]] {form.fileGrid?.rows ?? []}
    func figures(_ lab:Lab)->String {String(format:"%.1f  %.1f  %.1f",lab.l,lab.a,lab.b)}
    let icc=try WorkICC(profile)
    var through=try FilePrint(space:CGColorSpace.sRGB,printer:icc,intent:.perceptual,bpc:true)
    try check(form.spaceMenu.itemTitles==["sRGB","Adobe RGB (1998)","Display P3","ProPhoto RGB"] && form.intentMenu.itemTitles==["Perceptual","Relative colorimetric"] && form.compensation.state == .on && form.colorMenu.itemTitles==colors.map(\.name)
              && form.nearest.count==3 && fileRows().count==3 && fileRows().allSatisfy{$0.count==WantedChartForm.fileColumns.count && $0[4...6].allSatisfy(\.isEmpty)} && fileRows()[0][0]=="Crimson"
              && zip(fileRows(),zip(form.nearest,colors)).allSatisfy{$0[1]==$1.0.rgb.map{String(format:"%.1f",$0*255)}.joined(separator:"  ") && $0[2]==figures($1.0.printed) && $0[3]==String(format:"%.1f",workDE00($1.1.lab,$1.0.printed))}
              && form.nearest.map(\.printed)==(try through.printed(form.nearest.map(\.rgb))),"each color is listed with the file RGB found to print nearest it, what that prints as, and the ΔE00: \(fileRows())")
    form.colorMenu.selectItem(withTitle:"Ochre");press(form.colorMenu)
    for (field,value) in zip(form.now,["200","150,5","50"]) {field.stringValue=value}
    _=form.now[2].sendAction(form.now[2].action,to:form.now[2].target)
    let entered=[200/255.0,150.5/255,50/255.0],predicted=try through.printed([entered])[0]
    try check(form.held==["Ochre":entered] && fileRows()[1][4]=="200.0  150.5  50.0" && fileRows()[1][5]==figures(predicted) && fileRows()[1][6]==String(format:"%.1f",workDE00(colors[1].lab,predicted))
              && fileRows()[0][4].isEmpty && fileRows()[2][4].isEmpty,"a file value entered for one color is listed with its predicted print and ΔE00 from the color wanted: \(fileRows()[1])")
    form.intentMenu.selectItem(at:1);press(form.intentMenu);form.spaceMenu.selectItem(at:1);press(form.spaceMenu);form.compensation.state = .off;press(form.compensation)
    through=try FilePrint(space:CGColorSpace.adobeRGB1998,printer:icc,intent:.relative,bpc:false)
    let again=try through.printed([entered])[0]
    try check(form.held==["Ochre":entered] && fileRows()[1][5]==figures(again) && again != predicted && form.now.map(\.stringValue)==["200","150.5","50"] && form.nearest.map(\.printed)==(try through.printed(form.nearest.map(\.rgb))),
              "another working space, intent or compensation gives the figures for it, and keeps the value entered: \(fileRows()[1])")
    form.now[0].stringValue="";_=form.now[0].sendAction(form.now[0].action,to:form.now[0].target)
    try check(form.held.isEmpty && fileRows()[1][4...6].allSatisfy(\.isEmpty),"an entry with a channel missing is no value")
    press(form.done)
    let limit=Date().addingTimeInterval(5)
    while window.attachedSheet != nil,Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
    try check(asked?.profile==profile && asked?.rows==form.rows && page.chartForm==nil,"Lay Out Chart hands on the profile chosen and each color's printer RGB")
    try check(page.state.reference?.key==printed.key && page.state.reference?.wantedList==false && !page.newChart.isEnabled && !page.editWanted.isEnabled && page.referenceMenu.titleOfSelectedItem==printed.name
              && page.chartView.rows.count==3 && page.referenceNote.stringValue=="3 colors" && page.closest.title=="Find Closest Wanted Color",
              "the chart just made is what the next readings are compared with, listed by color: \(page.referenceMenu.titleOfSelectedItem ?? "")")
    try check(page.state.reference?.project==owner,"the chart just made belongs to the project that holds it, so a check against it can be saved there")
    try check(page.saveCheck.toolTip=="Keep this check with the project that holds the chart","Save to Project says it keeps the check with the project that holds the chart: \(page.saveCheck.toolTip ?? "")")
    let spoken=(page.chartView.accessibilityChildren() as? [NSAccessibilityElement] ?? []).compactMap{$0.accessibilityLabel()}
    try check(spoken.contains{$0.hasPrefix("Crimson, wanted L* 40.0, a* 60.0, b* 30.0, read as M1, patch ")},"each color of a chart is listed with its place on the sheet: \(spoken)")
    print("Verified a chart from wanted colors: patches that carry each color's name and values, the printed chart read back by color, and the sheet that shows the colors through a profile.")
}

func verifySpotRead()throws {
    try verifySharedPatches()
    try verifySpotreadReader()
    try verifySpotReadState()
}
