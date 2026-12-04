import AppKit
import ColorSync
import ImageIO

private func checkProof(_ condition:Bool,_ description:String)throws {
    guard condition else{throw WorkError("Proof verification failed · "+description)}
}
private func writeProofFixture(_ url:URL,orientation:Int=1,spaceName:CFString=CGColorSpace.sRGB,
                               pixels:[UInt16]=[26800,12000,4000, 26804,12000,4000, 64000,0,5000, 65535,0,5000,
                                                1000,2000,3000, 10000,40000,50000, 5000,54000,36000, 0,6500,60000])throws {
    let data=pixels.withUnsafeBytes{Data($0)}
    let flags=CGBitmapInfo(rawValue:CGImageAlphaInfo.none.rawValue).union(.byteOrder16Little)
    guard let cs=CGColorSpace(name:spaceName),let provider=CGDataProvider(data:data as CFData),
          let image=CGImage(width:4,height:2,bitsPerComponent:16,bitsPerPixel:16*cs.numberOfComponents,bytesPerRow:8*cs.numberOfComponents,space:cs,bitmapInfo:flags,provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent),
          let dest=CGImageDestinationCreateWithURL(url as CFURL,"public.tiff" as CFString,1,nil) else{throw WorkError("Cannot construct the high-depth proof fixture.")}
    CGImageDestinationAddImage(dest,image,[kCGImagePropertyOrientation:orientation] as CFDictionary)
    try checkProof(CGImageDestinationFinalize(dest),"tagged source written")
}

/// A saved proof holds one profile with a rendering intent per side; this opens that state without a saved file.
private func openIntentPair(_ owner:WorkInspector)throws {
    try owner.configureProofPair(sameProfile:true)
    try checkProof(owner.work.record.proofPair != nil,"one profile opens as a pair with an intent per side")
}

/// Runs one of the proof's commands as its pull-down does.
private func runProofCommand(_ title:String,on page:ProofPageFixture)throws {
    guard let item=page.browser.proofMenu.menu?.items.first(where:{$0.title==title}),page.browser.canRun(proofCommand:item.tag) else{throw WorkError("The proof cannot run "+title)}
    page.browser.runProofCommand(item)
}

private func verifyPaintedProofs(_ images:[NSImage],pair:ProofPair,pixels:ProofPixels,profile:WorkICC,screen:NSColorSpace)throws {
    func bytes(_ image:CGImage)throws->Data {
        let w=image.width,h=image.height
        var bytes=Data(repeating:255,count:w*h*4)
        try bytes.withUnsafeMutableBytes{buffer in
            guard let context=CGContext(data:buffer.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else{throw WorkError("Cannot read the displayed proof.")}
            context.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        }
        return bytes
    }
    try checkProof(images.count==2,"both proof sides are painted")
    for (place,image) in images.enumerated(){
        let index=pair.presentation.swapped ? 1-place:place,side=index==0 ? pair.a:pair.b
        let options=pair.options(forSide:index)
        guard let shown=image.cgImage(forProposedRect:nil,context:nil,hints:nil) else{throw WorkError("Missing displayed proof representation.")}
        let reference=try pixels.render(profile,perceptual:side.intent.perceptual,bpc:options.compensation,paper:options.simulatePaper,in:screen)
        try checkProof(shown.colorSpace==reference.colorSpace,"each visible side is tagged with the display's space \(reference.colorSpace?.name.map{$0 as String} ?? "none"), not \(shown.colorSpace?.name.map{$0 as String} ?? "none")")
        try checkProof(try bytes(shown)==bytes(reference),"each visible side matches its own ColorSync intent, BPC and paper settings")
    }
}

private func verifyDeviceHandoff(_ pair:ProofPair,source:URL,printer:URL,to folder:URL)throws {
    let original=try OriginalProofImage(source),profile=try WorkICC(printer)
    let analysis=try TransitionAnalysis(source:original,pair:pair,profiles:[profile,profile])
    try ProofHandoff(pair:pair,image:source,profiles:[printer,printer]).write(to:folder)
    let width=pair.crop.width,height=pair.crop.height,count=width*height*3,stride=width*3*MemoryLayout<Float>.size
    let input=try original.values(pair.crop),inputStride=width*original.channels*MemoryLayout<Float>.size
    for (i,side) in [pair.a,pair.b].enumerated(){
        let name=i==0 ? "A":"B",url=folder.appendingPathComponent("Device "+name+".tif")
        let bytes=try Data(contentsOf:url)
        guard let reader=CGImageSourceCreateWithURL(url as CFURL,nil),let image=CGImageSourceCreateImageAtIndex(reader,0,nil) else{throw WorkError("Device TIFF cannot be read.")}
        try checkProof(image.bitsPerComponent==16 && image.width==width && image.height==height,"readable sixteen-bit \(name) crop")
        let tail=Array(bytes.suffix(count*2))
        let delivered=(0..<count).map{UInt16(tail[2*$0])+UInt16(tail[2*$0+1])*256}
        let sampled=analysis.samples.flatMap{$0.recipes[i]}.map{UInt16(($0*65535).rounded())}
        try checkProof(delivered==sampled,"device file \(name) exactly matches the diagnostics' sampled recipes")
        let bpc=pair.options(forSide:i).compensation
        let chain=[step(original.source,kColorSyncTransformDeviceToPCS,side.intent.colorSync,bpc),step(profile.profile,kColorSyncTransformPCSToDevice,side.intent.colorSync,bpc)]
        guard let cmm=ColorSyncTransformCreate(chain as CFArray,nil)?.takeRetainedValue() else{throw WorkError("Missing reference source-to-device conversion.")}
        var output=[Float](repeating:0,count:count)
        try checkProof(ColorSyncTransformConvert(cmm,width,height,&output,kColorSync32BitFloat,0,stride,input,kColorSync32BitFloat,0,inputStride,nil),"reference CMM executed")
        for channel in output.indices {
            try checkProof(abs(Double(delivered[channel])-min(1,max(0,Double(output[channel])))*65535)<=0.501,"quantized \(name) device channel matches the reference for its BPC and intent")
        }
    }
}

/// Run inside the native verification app using an RGB printer ICC and a disposable Library.
func verifyProofWorkflow(printer:URL,in folder:URL)throws {
    let fm=FileManager.default,root=folder.appendingPathComponent("Matched proofs "+UUID().uuidString)
    try fm.createDirectory(at:root,withIntermediateDirectories:true)
    let source=root.appendingPathComponent("High bit transition.tif");try writeProofFixture(source)
    let rotated=root.appendingPathComponent("Rotated Display P3.tif");try writeProofFixture(rotated,orientation:6,spaceName:CGColorSpace.displayP3)
    let original=try OriginalProofImage(source),rotation=try OriginalProofImage(rotated)
    let pixels=try original.values(original.full)
    try checkProof(original.image.bitsPerComponent>=16 && abs(Double(pixels[0])*65535-26800)<1 && abs(Double(pixels[3])*65535-26804)<1,"two original scarlets survive decoding")
    let preview=try ProofPixels(source)
    try checkProof(Array(preview.bytes[0...2])==Array(preview.bytes[4...6]),"the close original samples collapse in the eight-bit preview")
    try checkProof(rotation.width==2 && rotation.height==4,"oriented source dimensions")
    let rotatedPixel=try rotation.values(ProofCrop(x:0,y:0,width:1,height:1))
    try checkProof(abs(Double(rotatedPixel[0])*65535-1000)<1,"upright orientation maps the sample to the correct raw pixel")
    let pr=try WorkICC(printer)
    var work=try OpenWork.open([printer,source])
    let profile=work.record.files.first(where:\.isProfile)!,image=work.record.files.first(where:{$0.name==source.lastPathComponent})!
    work.record.name=pr.name;work.record.a=profile.id;work.record.image=image.id;work.record.mode="Proof";work.record.perceptual=true
    let library=root.appendingPathComponent("Library")
    let owner=try WorkInspector(work:work,library:library,projects:{[]},didKeep:{_,_,_ in})
    owner.window.setContentSize(NSSize(width:1180,height:750))
    owner.window.makeKeyAndOrderFront(nil);defer{owner.window.close()}
    try openIntentPair(owner)
    guard var pair=owner.work.record.proofPair else{throw WorkError("The proof did not open as a pair.")}
    try checkProof(pair.a.file==profile.id && pair.b.file==profile.id && pair.a.intent == .perceptual && pair.b.intent == .relative,"same ICC, per-side intents")
    try checkProof(pair.image==image.id && pair.sourceProfileDigest==original.profileDigest && pair.crop==original.full,"the pair uses the selected tagged original")
    pair.crop=ProofCrop(x:0,y:0,width:3,height:1);pair.points=[ProofPoint(x:0,y:0),ProofPoint(x:1,y:0),ProofPoint(x:2,y:0)]
    pair.a.printID="Fixture P";pair.b.printID="Fixture R";pair.printPreset="Fixture preset";pair.viewingLight="Fixture D50";pair.observation="Fixture: the relative print kept the scarlet transition.";pair.relativePreserved=true
    pair.printPath = .controlled;pair.printCMM=pair.cmm;pair.printBPC=pair.compensation
    owner.work.record.proofPair=pair
    let page=try ProofPageFixture(owner);defer{page.close()}
    try verifyPaintedProofs(page.images.compactMap(\.image),pair:pair,pixels:ProofPixels(source,crop:pair.crop),profile:pr,screen:page.browser.screenSpace)
    try checkProof(page.browser.crop==pair.crop && page.browser.pins==pair.points && page.images.allSatisfy{$0.pins.count==3},"the page takes the record's crop and pinned samples")
    try verifyProofGesture(page,keeper:owner)
    let fields=descendants(page.browser.view,NSTextField.self).map(\.stringValue)
    try checkProof(fields.contains{$0.contains("Image profile: "+pair.sourceTag)} && page.browser.selected.map(\.name)==[pr.name],"the shared printer ICC and embedded source profile are identified")
    for (letter,side) in [("A",pair.a),("B",pair.b)]{
        try checkProof(try page.control(NSSegmentedControl.self,"Rendering intent for "+letter).selectedSegment==(side.intent.perceptual ? 1:0),"the visible intent selector identifies side "+letter)
    }
    try checkProof(page.images[0].accessibilityLabel()?.contains("Perceptual")==true && page.images[1].accessibilityLabel()?.contains("Relative colorimetric")==true,"accessible side names match their painted intents")
    page.settings.refresh()
    let notes=descendants(page.settings.view,NSTextField.self).map(\.stringValue)
    try checkProof(notes.contains("Print record") && notes.contains("Fixture P") && notes.contains("Fixture D50") && notes.contains("Pins"),"the inspector shows the record's prints, viewing light and pins")
    try page.press("Swap A and B")
    guard let turned=try page.browser.keeper().work.record.proofPair else{throw WorkError("Swapping dropped the pair.")}
    try checkProof(turned.a.printID=="Fixture R" && turned.a.intent == .relative && turned.b.printID=="Fixture P" && turned.observation==pair.observation && page.images[0].accessibilityLabel()?.contains("Relative colorimetric")==true,"swapping keeps each print with its own intent and the observation with the pair")
    for mode in [ProofLayout.split,.overlay] {
        try page.choose(mode)
        try checkProof(page.images[0].overlayImage != nil && page.images[0].accessibilityLabel()?.contains("Relative colorimetric")==true,"both renderings are drawn together in "+mode.title)
    }
    try page.choose(.pair)
    try page.press("Swap A and B")
    guard let back=try page.browser.keeper().work.record.proofPair else{throw WorkError("Swapping back dropped the pair.")}
    try checkProof(back.a==pair.a && back.b==pair.b && back.observedRecovery,"swapping back restores the record as it was")
    let package=root.appendingPathComponent("Pair.lightpresswork"),stage=root.appendingPathComponent(".copy")
    let kept=owner.work.selection([],includeComparison:true)
    try kept.keep(to:package,staging:stage,progress:Progress())
    let reopened=try OpenWork.package(package)
    guard let saved=reopened.record.proofPair else{throw WorkError("Library lost the matched proof.")}
    try checkProof(saved.crop==pair.crop && saved.a==pair.a && saved.b==pair.b && saved.observedRecovery && saved.points==pair.points && saved.imageDigest==pair.imageDigest,"reopened proof identity, settings, crop and observations")
    var requested:UUID?,resume:(()->Void)?
    owner.onChooseProjectEvidence={revision,redraw in requested=revision.id;resume=redraw}
    let wrong=root.appendingPathComponent("Other print condition.ti3")
    try "CTI3\nNUMBER_OF_FIELDS 7\nBEGIN_DATA_FORMAT\nSAMPLE_ID RGB_R RGB_G RGB_B LAB_L LAB_A LAB_B\nEND_DATA_FORMAT\nNUMBER_OF_SETS 1\nBEGIN_DATA\n1 100 0 0 50 60 40\nEND_DATA\n".write(to:wrong,atomically:true,encoding:.utf8)
    owner.work.record.evidence=owner.include(wrong).id
    owner.freshProofRows={_,_,_,_,_,_ in throw WorkError("A different print condition.")}
    owner.inspectTransition()
    guard let evidencePanel=owner.window.attachedSheet,let content=evidencePanel.contentView,
          let choose=descendants(content,WorkButton.self).first(where:{$0.title=="Open saved check…"}) else{throw WorkError("The saved check action is missing from the transition inspector.")}
    try checkProof(descendants(content,ProofSlice.self).first?.measured.isEmpty==true && descendants(content,NSTextField.self).contains(where:{$0.stringValue=="A different print condition."}),"an incompatible sheet contributes no apparent measured support")
    choose.performClick(nil)
    try checkProof(requested==profile.id && resume != nil,"the transition requests checks for its chosen ICC revision")
    resume?()
    try checkProof(owner.work.record.proofPair?.crop==pair.crop && owner.work.record.proofPair?.points==pair.points,"redrawing a loaded check preserves the selected transition")
    if let panel=owner.window.attachedSheet{owner.window.endSheet(panel)}
    let old=owner.work.selection([profile.id],includeComparison:false)
    try checkProof(old.record.proofPair==nil && old.record.image==nil,"a plain file selection cannot carry a stale pair")
    var legacy=work.record;legacy.b=profile.id;legacy.perceptual=true
    let restoredLegacy=try JSONDecoder().decode(WorkRecord.self,from:JSONEncoder().encode(legacy))
    try checkProof(restoredLegacy.proofPair==nil && restoredLegacy.perceptual,"old records retain their shared rendering intent")
    let handoff=root.appendingPathComponent("External print job")
    try verifyDeviceHandoff(pair,source:source,printer:printer,to:handoff)
    // Gray and CMYK originals are read in their own channels, previewed in them, sampled and handed off like RGB.
    let gray=root.appendingPathComponent("Tagged gray.tif"),cmyk=root.appendingPathComponent("Tagged CMYK.tif")
    let grayValues:[UInt16]=[0,8000,16000,24000,32768,40000,52000,65535],cmykValues=(0..<32).map{UInt16($0*2000+($0%4)*500)}
    try writeProofFixture(gray,spaceName:CGColorSpace.genericGrayGamma2_2,pixels:grayValues)
    try writeProofFixture(cmyk,spaceName:CGColorSpace.genericCMYK,pixels:cmykValues)
    for (url,values,n,model) in [(gray,grayValues,1,"gray"),(cmyk,cmykValues,4,"CMYK")] {
        let tagged=try OriginalProofImage(url),read=try tagged.values(tagged.full)
        try checkProof(tagged.channels==n,"a \(model) original has \(n) channels, not \(tagged.channels)")
        try checkProof(read.count==values.count && zip(read,values).allSatisfy{abs(Double($0)-Double($1)/65535)<=1.0/65535},"a \(model) original reads back its own 16-bit values: \(read)")
        let shown=try ProofPixels(url)
        try checkProof(shown.channels==n,"the \(model) preview has \(n) channels, not \(shown.channels)")
        try checkProof(shown.bytes.count==8*n,"the \(model) preview holds \(8*n) bytes, not \(shown.bytes.count)")
        try checkProof(zip(shown.bytes,values).allSatisfy{abs(Double($0)-Double($1)/65535*255)<=1},"each \(model) preview byte is within 1 of the original's value: \(shown.bytes)")
        var sampled=ProofPair(image:pair.image,imageDigest:try OpenWork.stream(url).digest,sourceTag:tagged.sourceName,sourceProfileDigest:tagged.profileDigest,crop:tagged.full,a:pair.a,b:pair.b,compensation:pair.compensation,simulatePaper:pair.simulatePaper)
        sampled.points=[ProofPoint(x:0,y:0),ProofPoint(x:3,y:1)]
        let samples=try TransitionAnalysis(source:tagged,pair:sampled,profiles:[pr,pr]).samples
        try checkProof(samples.count==2 && samples.allSatisfy{$0.source.count==n},"Inspect Transition gives each \(model) sample \(n) source values: \(samples.map(\.source))")
        // The handoff check compares every pixel of the crop with a sample, so every pixel is pinned for it.
        sampled.points=(0..<8).map{ProofPoint(x:$0%4,y:$0/4)}
        let folder=root.appendingPathComponent("External \(model) print job")
        try verifyDeviceHandoff(sampled,source:url,printer:printer,to:folder)
        try checkProof(try OpenWork.stream(folder.appendingPathComponent("Source/"+url.lastPathComponent)).digest==sampled.imageDigest,"the \(model) handoff copies the original under Source/ byte for byte")
    }
    // A crop is drawn upright in the original's own channels, for CMYK as for RGB.
    let turnedCMYK=root.appendingPathComponent("Rotated CMYK.tif")
    try writeProofFixture(turnedCMYK,orientation:6,spaceName:CGColorSpace.genericCMYK,pixels:cmykValues)
    for url in [turnedCMYK,rotated] {
        let tagged=try OriginalProofImage(url),read=try tagged.values(tagged.full),crop=try ProofPixels(url,crop:tagged.full)
        let n=tagged.channels,stride=n==3 ? 4:n
        try checkProof(crop.width==2 && crop.height==4,"the cropped preview of \(url.lastPathComponent) is 2 × 4, not \(crop.width) × \(crop.height)")
        try checkProof((0..<8).allSatisfy{p in (0..<n).allSatisfy{abs(Double(crop.bytes[p*stride+$0])-Double(read[p*n+$0])*255)<=1}},"each upright pixel of the cropped preview of \(url.lastPathComponent) is within 1 of the original: \(crop.bytes)")
    }
    try verifyTransitionEvidence()
    try verifyProofMarks()
    func at(_ x:Int,_ y:Int)->ProofPoint {ProofPoint(x:x,y:y)}
    var marked=pair;marked.crop=original.full;marked.points=[at(0,0)]
    marked.marks=[ProofMark(kind:.line,from:at(0,1),to:at(3,1),count:4),ProofMark(kind:.line,from:at(0,0),to:at(3,1),count:2)]
    try checkProof(try TransitionAnalysis(source:original,pair:marked,profiles:[pr,pr]).samples.map(\.point)==[at(0,0),at(0,1),at(1,1),at(2,1),at(3,1)],"Inspect Transition reads a pin and then each marked pixel once")
    marked.points=[];marked.marks=[ProofMark(kind:.area,from:at(0,0),to:at(3,1),count:2)]
    try checkProof(try TransitionAnalysis(source:original,pair:marked,profiles:[pr,pr]).samples.map(\.point)==[at(1,0),at(3,0),at(1,1),at(3,1)],"one area alone gives Inspect Transition its samples")
    // Pins and marks are listed by one rule, once for each pixel: on an image of one color, every pixel prints
    // as one recipe, and each pinned or marked pixel is still listed.
    let plain=root.appendingPathComponent("One color.tif");try writeProofFixture(plain,pixels:(0..<8).flatMap{_ in [30000,20000,10000] as [UInt16]})
    marked.points=[at(0,0),at(1,0)];marked.marks=[ProofMark(kind:.line,from:at(0,1),to:at(3,1),count:4)]
    let flat=try TransitionAnalysis(source:OriginalProofImage(plain),pair:marked,profiles:[pr,pr]).samples
    try checkProof(flat.map(\.point)==[at(0,0),at(1,0),at(0,1),at(1,1),at(2,1),at(3,1)] && Set(flat.map(\.recipes)).count==1,"a marked pixel is listed once, as a pinned one is, though every one prints as the same recipe: \(flat.map(\.point))")
    // Remove last sample takes out the last one listed, whatever made it: here a line's last place, then a pin.
    let before=owner.work.record.proofPair
    func undo()throws->NSButton {
        owner.inspectTransition()
        guard let content=owner.window.attachedSheet?.contentView,let button=descendants(content,NSButton.self).first(where:{$0.title=="Remove last sample"}),
              !descendants(content,NSButton.self).contains(where:{$0.title=="Remove last pixel"}) else{throw WorkError("Proof verification failed · Inspect Transition offers Remove last sample")}
        let scrolled=descendants(content,NSButton.self).filter{$0.enclosingScrollView != nil}.map(\.title)
        try checkProof(scrolled.isEmpty && Set(["Add pixel","Remove last sample","Choose measurements…","Inspect side B","Done"]).isSubset(of:Set(descendants(content,NSButton.self).map(\.title))),"Inspect Transition keeps every command out of the part that scrolls: \(scrolled)")
        return button
    }
    func rows()->Int {owner.window.attachedSheet?.contentView.flatMap{descendants($0,WorkGrid.self).first}?.rows.count ?? -1}
    marked.points=[at(0,0)];marked.marks=[ProofMark(kind:.line,from:at(0,1),to:at(3,1),count:4)]
    owner.work.record.proofPair=marked
    var followed=0;let follow=owner.changed;owner.changed={followed+=1}
    var remove=try undo()
    try checkProof(remove.isEnabled && rows()==5,"a pin and a line of four give five samples to remove from: \(rows())")
    guard let samplesGrid=owner.window.attachedSheet?.contentView.flatMap({descendants($0,WorkGrid.self).first}) else{throw WorkError("Proof verification failed · Inspect Transition shows its samples table")}
    let unsorted=samplesGrid.table.tableColumns.filter{$0.sortDescriptorPrototype != nil}.map(\.title)
    try checkProof(unsorted.isEmpty,"no Inspect Transition column sorts the rows out of sample order: \(unsorted)")
    func chip(_ column:Int)throws->NSView {
        let slot=samplesGrid.table.column(withIdentifier:.init("swatch-"+String(column)))
        guard slot>=0 else{throw WorkError("Proof verification failed · Inspect Transition has a swatch for column \(column)")}
        guard let cell=samplesGrid.table.view(atColumn:slot,row:0,makeIfNecessary:true) as? SwatchCell else{throw WorkError("Proof verification failed · Inspect Transition's swatch for column \(column) draws a swatch cell")}
        return cell.chip
    }
    try checkProof(!(try chip(2)).isHidden,"row 0 shows a swatch beside Predicted Lab")
    try checkProof(!(try chip(8)).isHidden,"row 0 shows a swatch beside the source values, from their Lab")
    try checkProof(samplesGrid.rows[0][3]=="—","row 0 has no independent measured Lab without measurements, not \(samplesGrid.rows[0][3])")
    try checkProof((try chip(3)).isHidden,"row 0's measured Lab swatch stays empty while its cell is —")
    remove.performClick(nil)
    try checkProof(owner.work.record.proofPair?.marks?[0].omitted==1 && owner.work.record.proofPair?.points==[at(0,0)] && rows()==4 && followed==1,"Remove last sample takes a line's last place, leaves the pin, and tells the page: \(rows())")
    owner.work.record.proofPair?.marks=nil
    if let panel=owner.window.attachedSheet {owner.window.endSheet(panel)}
    remove=try undo();remove.performClick(nil)
    try checkProof(owner.work.record.proofPair?.points.isEmpty==true && rows()==0 && owner.window.attachedSheet?.contentView.flatMap{descendants($0,NSButton.self).first{$0.title=="Remove last sample"}}?.isEnabled==false,"with one pin left it removes the pin, and then has nothing to remove")
    if let panel=owner.window.attachedSheet {owner.window.endSheet(panel)}
    owner.changed=follow;owner.work.record.proofPair=before
    // A chart from marks, end to end: the marked pixels' printer recipes become a diagnostic strip whose TI2 holds each of them.
    marked.points=[];marked.marks=[ProofMark(kind:.line,from:at(0,1),to:at(3,1),count:4),ProofMark(kind:.area,from:at(0,0),to:at(3,1),count:2)]
    let chosen=try TransitionAnalysis(source:original,pair:marked,profiles:[pr,pr]).samples.map{$0.recipes[0]}
    let stripFlags=["-i3p","-T45","-M6"],stripEncoding=TargetEncoding(flags:stripFlags)
    let strip=try SupplementalTarget.local(selected:chosen,neighbors:ProofNeighborhood.neighbors(of:chosen),training:false,fitControls:[],encoding:stripEncoding,profileSHA256:pr.digest,fitSHA256:nil)
    let stripFolder=root.appendingPathComponent("Strip from marks"),count=strip.patches.count
    let stripPreset=TargetPreset(fields:["dpi":"45"],menus:["instrument":0,"format":0],rulerSpan:0,manualSpan:0,calibration:nil,plannerTotal:count,validation:0,repeats:0,boundary:0)
    try TargetExport(printCondition:["printerModel":"Test printer"],preset:stripPreset,total:count,capacity:count,pages:1,width:210,fullLength:297,finalLength:297,scanSpan:297,across:false,argyll:false,flags:stripFlags,supplemental:strip).write(to:stripFolder)
    guard let design=try ChartAssets.designs(in:stripFolder,project:UUID(),index:0).first,let chart=try WorkTable.read(design.url,indexOnly:true).first,let columns=chart.indices(rgbFields) else{throw WorkError("Proof verification failed · the strip made from marks has a chart")}
    let printed=Set(chart.rows.compactMap{chart.values($0,columns).map{stripEncoding.key($0.map{$0/100})}})
    try checkProof(chosen.count>=4 && strip.purpose == .diagnostic && chart.rows.count==count && chosen.allSatisfy{printed.contains(stripEncoding.key($0))} && strip.patches.filter{$0.role=="control"}.count==Set(chosen.map(stripEncoding.key)).count,
                   "a diagnostic strip designed from marks alone prints every marked recipe, each once more as a control: \(chosen.count) recipes, \(count) patches, \(chart.rows.count) rows")
    // Wanted colors through this printer profile. A color the profile predicts for a recipe is looked up as that
    // recipe again and is printable as wanted; one far outside the gamut is given its nearest printable color.
    let recipe:[Float]=[0.4,0.5,0.6],known=try pr.predict(recipe,absolute:true)[0]
    let through=try WantedChart.rows([WantedColor(name:"In",lab:known),WantedColor(name:"Out",lab:Lab(l:50,a:120,b:-120))],profile:printer)
    try checkProof(through.count==2 && through[0].difference<1.5 && zip(through[0].rgb,recipe).allSatisfy{abs($0-Double($1))<0.05} && through[1].difference>10 && through[1].rgb.contains{$0==0 || $0==1}
                   && through.allSatisfy{$0.rgb.allSatisfy((0...1).contains) && $0.difference==workDE00($0.color.lab,$0.printable)},
                   "a wanted color is given the printer RGB of the profile's absolute colorimetric table, its nearest printable color and their ΔE00: \(through.map{($0.rgb,$0.printable,$0.difference)})")
    try checkProof((try? WantedChart.rows([WantedColor(name:"In",lab:known)],profile:source))==nil,"a file that is not a profile gives no chart")
    // A file value through this profile. The color one file value prints as is found again as a value that prints
    // within a small difference of it; the nearest printable color to one beyond the gamut is found as near as
    // an independent, finer grid of file values finds it, or nearer; and the intent changes what a value prints as.
    let file=try FilePrint(space:CGColorSpace.sRGB,printer:pr,intent:.relative,bpc:true),start=[0.3,0.6,0.4]
    let reached=try file.printed([start])[0],edge=through[1].printable
    let sought=try file.nearest(to:[reached,edge])
    let finer=try file.printed((0..<2197).map{i in [i%13,i/13%13,i/169].map{(Double($0)+0.37)/13}}).map{$0.distance(edge)}.min()!
    try checkProof(sought.count==2 && sought[0].printed.distance(reached)<0.3 && sought[0].printed==(try file.printed([sought[0].rgb])[0]) && sought[1].printed.distance(edge)<=finer+0.05
                   && sought.allSatisfy{$0.rgb.count==3 && $0.rgb.allSatisfy((0...1).contains)},
                   "the file value found for a color prints nearest it: \(sought[0].printed.distance(reached)) from a color a file value prints, \(sought[1].printed.distance(edge)) from the gamut's edge against \(finer) on a finer grid")
    let vivid=[[1.0,0.0,0.0]],other=try FilePrint(space:CGColorSpace.sRGB,printer:pr,intent:.perceptual,bpc:true).printed(vivid)[0]
    try checkProof(workDE00(try file.printed(vivid)[0],other)>0.5 && workDE00(try FilePrint(space:CGColorSpace.adobeRGB1998,printer:pr,intent:.relative,bpc:true).printed([start])[0],reached)>1,
                   "the rendering intent and the working space each change what a file value prints as")
    var external=pair;external.printPath = .managed;external.printCMM=nil;external.printBPC=nil
    try checkProof(!external.observedRecovery,"unconfirmed external CMM and BPC keep the physical comparison open")
    external.printCMM="Fixture external CMM";external.printBPC=external.compensation
    try checkProof(external.observedRecovery,"explicitly matched external settings are recorded")
    try verifyTaggedImageChanges(owner,source:source,rotated:rotated,gray:gray,invalid:handoff.appendingPathComponent("Device A.tif"),printer:printer,output:folder)
    owner.work.urls[image.id]=rotated
    try checkProof((try? owner.verifyProofInputs(pair))==nil,"a changed loose image cannot reuse saved observations")
    owner.work.urls[image.id]=source;owner.work.urls[profile.id]=source
    try checkProof((try? owner.verifyProofInputs(pair))==nil,"a cached printer profile cannot mask changed ICC bytes")
    print("Verified matched intent pixels, saved proof crop and observation, 16-bit RGB handoff, oriented source samples, and exact-recipe coverage and repeat variation.")
}

private func verifyTaggedImageChanges(_ owner:WorkInspector,source:URL,rotated:URL,gray:URL,invalid:URL,printer:URL,output:URL)throws {
    let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
    let before=try encoder.encode(owner.work.record),urls=owner.work.urls
    try owner.setProofImage(source)
    try checkProof(try encoder.encode(owner.work.record)==before && owner.work.urls==urls,"choosing the same artwork preserves the crop, samples, observations and files")
    try checkProof((try? owner.setProofImage(invalid))==nil,"the untagged device TIFF is rejected as artwork")
    try checkProof(try encoder.encode(owner.work.record)==before && owner.work.urls==urls,"a rejected image leaves the complete proof and its files intact")

    guard let previous=owner.work.record.proofPair else{throw WorkError("Missing intent pair before replacing the artwork.")}
    try owner.setProofImage(rotated)
    guard let replacement=owner.work.record.proofPair else{throw WorkError("Replacing the artwork dropped the intent comparison.")}
    let upright=try OriginalProofImage(rotated)
    try checkProof(replacement.image != previous.image && replacement.image==owner.work.record.image && replacement.crop==upright.full && replacement.sourceProfileDigest==upright.profileDigest && replacement.sourceProfileDigest != previous.sourceProfileDigest,"replacement uses the upright Display P3 image and its embedded ICC in place of sRGB")
    try checkProof(replacement.a.file==previous.a.file && replacement.b.file==previous.b.file && replacement.presentation.swapped==previous.presentation.swapped,"replacing artwork preserves the selected printer and side positions")
    try checkProof(replacement.points.isEmpty && replacement.a.printID.isEmpty && replacement.b.printID.isEmpty && replacement.observation.isEmpty,"the new image starts with its own samples and observations")

    let page=try ProofPageFixture(owner)
    for (letter,segment) in [("A",0),("B",1)] {
        let intent=try page.control(NSSegmentedControl.self,"Rendering intent for "+letter)
        intent.selectedSegment=segment;_=intent.sendAction(intent.action,to:intent.target)
    }
    for letter in ["A","B"] {
        let compensation=try page.control(NSButton.self,"Black-point compensation for "+letter);if compensation.state == .off {compensation.performClick(nil)}
        let paper=try page.control(NSButton.self,"Simulate paper for "+letter);if paper.state == .on {paper.performClick(nil)}
    }
    try checkProof(descendants(page.browser.view,NSButton.self).contains{$0.title=="Choose Image…" && !$0.isHiddenOrHasHiddenAncestor},"the proof offers a choice of image")
    try page.browser.setProofImage(gray);page.browser.pin(at:NSPoint(x:0.6,y:0.75))
    try checkProof(page.browser.pins==[ProofPoint(x:2,y:1)],"Option-click pins the gray image at (2,1): \(page.browser.pins)")
    let grayKeeper=try page.browser.keeper()
    guard let grayPair=grayKeeper.work.record.proofPair else{throw WorkError("Proof verification failed · the gray image makes a proof pair")}
    try checkProof(grayPair.sourceTag==(try OriginalProofImage(gray)).sourceName,"the gray pair names the gray image's profile, not \(grayPair.sourceTag)")
    try checkProof(grayPair.crop==ProofCrop(x:0,y:0,width:4,height:2),"the gray pair's crop is 0,0,4,2, not \(grayPair.crop)")
    try checkProof(grayPair.points==[ProofPoint(x:2,y:1)],"the gray pair records the pin at (2,1): \(grayPair.points)")
    grayKeeper.inspectTransition()
    guard let graySheet=grayKeeper.window.attachedSheet,let grayGrid=graySheet.contentView.flatMap({descendants($0,WorkGrid.self).first}) else{throw WorkError("Proof verification failed · Inspect Transition opens for the gray image")}
    let grayColumns=grayGrid.table.tableColumns.map(\.title),grayCell=grayGrid.rows.first.map{$0.count>8 ? $0[8]:""}
    let graySlot=grayGrid.table.column(withIdentifier:.init("swatch-8"))
    let graySwatch=graySlot<0 ? nil:grayGrid.table.view(atColumn:graySlot,row:0,makeIfNecessary:true) as? SwatchCell
    grayKeeper.window.endSheet(graySheet)
    try checkProof(grayColumns.contains("Source gray"),"Inspect Transition heads the gray image's values Source gray: \(grayColumns)")
    try checkProof(!grayColumns.contains("Source RGB"),"Inspect Transition has no Source RGB column for a gray image: \(grayColumns)")
    try checkProof(graySlot>=0,"Inspect Transition has a swatch beside Source gray")
    try checkProof(graySwatch?.chip.isHidden==false,"the gray pin's source swatch shows the color its profile gives it")
    try checkProof(grayCell==String(format:"%.6f",52000.0/65535),"the gray pin's source value is 52000/65535, not \(grayCell ?? "no row")")
    try verifyPaintedProofs(page.images.compactMap(\.image),pair:grayPair,pixels:ProofPixels(gray),profile:WorkICC(printer),screen:page.browser.screenSpace)
    try page.browser.setProofImage(source)
    guard let adjusted=try page.browser.keeper().work.record.proofPair else{throw WorkError("The adjusted proof lost its intent pair.")}
    let saved=source.deletingLastPathComponent().appendingPathComponent("Saved over artwork.tif")
    try? FileManager.default.removeItem(at:saved);try FileManager.default.copyItem(at:source,to:saved)
    func saveOver(hours:Double,pixels:[UInt16]?=nil)throws {
        if let pixels {try writeProofFixture(saved,orientation:6,spaceName:CGColorSpace.displayP3,pixels:pixels)} else {try writeProofFixture(saved,orientation:6,spaceName:CGColorSpace.displayP3)}
        try FileManager.default.setAttributes([.modificationDate:Date().addingTimeInterval(hours*3600)],ofItemAtPath:saved.path)
    }
    func line()->String {descendants(page.browser.view,NSTextField.self).map(\.stringValue).first{$0.contains("changed on disk")} ?? ""}
    try page.browser.setProofImage(saved);page.browser.pin(at:NSPoint(x:0.9,y:0.75))
    try checkProof(page.browser.pins==[ProofPoint(x:3,y:1)],"a pin in the chosen copy lands at (3,1)")
    try saveOver(hours:1)
    guard let reread=try page.browser.keeper().work.record.proofPair else{throw WorkError("The image saved over lost its intent pair.")}
    try checkProof(reread.crop==ProofCrop(x:0,y:0,width:2,height:4),"a command after the image is saved over at 2 × 4 records its whole crop 0,0,2,4, not the old 0,0,4,2")
    try checkProof(reread.points.isEmpty,"the image saved over at another size records no pins")
    try checkProof(page.browser.pins.isEmpty,"the image saved over at another size clears the page's pins")
    try checkProof(page.images.count==2,"the image saved over still shows two panes")
    try checkProof(page.images.allSatisfy{$0.image?.size==NSSize(width:2,height:4)},"each pane shows the image saved over at 2 × 4")
    try checkProof(line().contains("Its size changed, so the crop, pins and marks were cleared."),"the result line says the size change cleared the crop, pins and marks")
    guard let shownBefore=page.browser.proofFigures()?.original else{throw WorkError("The image saved over has no figures.")}
    let heldKeeper=try page.browser.keeper()
    heldKeeper.work.record.proofPair?.a.printID="Matte sheet A";heldKeeper.work.record.proofPair?.b.printID="Matte sheet B"
    heldKeeper.work.record.proofPair?.viewingLight="D50 booth";heldKeeper.work.record.proofPair?.observation="Shadow steps on sheet B"
    try checkProof(page.browser.recorded?.a.printID=="Matte sheet A","the original pair shows its recorded sheets")
    let retained=saved.deletingLastPathComponent().appendingPathComponent("Recorded artwork pair.lightpresswork")
    try heldKeeper.work.selection([],includeComparison:true).keep(to:retained,staging:saved.deletingLastPathComponent().appendingPathComponent(".recorded-artwork"),progress:Progress())
    let heldAttributes=try FileManager.default.attributesOfItem(atPath:saved.path)
    try saveOver(hours:2,pixels:(0..<24).map{UInt16($0*2700)})
    if let date=heldAttributes[.modificationDate] {try FileManager.default.setAttributes([.modificationDate:date],ofItemAtPath:saved.path)}
    let replacedAttributes=try FileManager.default.attributesOfItem(atPath:saved.path)
    try checkProof(heldAttributes[.size] as? NSNumber == replacedAttributes[.size] as? NSNumber,"same-size artwork fixture")
    NotificationCenter.default.post(name:NSApplication.didBecomeActiveNotification,object:NSApp)
    let deadline=Date().addingTimeInterval(5)
    while page.browser.proofFigures()?.original==shownBefore && Date()<deadline {RunLoop.current.run(until:Date().addingTimeInterval(0.02))}
    try checkProof(page.browser.proofFigures()?.original != shownBefore,"returning to the app reads the image saved over again at the same size")
    try checkProof(!line().isEmpty,"returning to the app says the image changed on disk")
    try checkProof(page.browser.recorded==nil,"new pixels must never show the prior physical record")
    let refreshed=try page.browser.keeper().work.record.proofPair
    try checkProof(refreshed?.a.printID=="" && refreshed?.b.printID=="" && refreshed?.viewingLight=="" && refreshed?.observation=="","new artwork clears both IDs, viewing light and observation")
    let archived=try OpenWork.package(retained)
    try checkProof(archived.record.proofPair?.a.printID=="Matte sheet A" && archived.record.proofPair?.observation=="Shadow steps on sheet B","the saved pair still owns its original print evidence")
    try checkProof(!line().contains("Its size changed"),"an image saved over at the same size keeps its crop and pins")
    try page.browser.setProofImage(source);_=try page.browser.keeper()
    page.close()
    try checkProof(adjusted.a.intent == .relative && adjusted.b.intent == .perceptual && adjusted.compensation && !adjusted.simulatePaper && adjusted.options(forSide:1)==adjusted.aOptions,"new artwork keeps both operator-selected intents and shared settings")
    try checkProof(owner.work.record.perceptual,"changing paired intents preserves the original shared Perceptual intent")

    let gradient=source.deletingLastPathComponent().appendingPathComponent("Tagged color ramps.tif")
    try ProofPixels.reference(at:gradient)
    var fresh=try OpenWork.open([printer])
    fresh.record.a=fresh.record.files.first?.id;fresh.record.name=owner.work.record.name;fresh.record.mode="Proof"
    let preview=try WorkInspector(work:fresh,library:owner.library,projects:{[]},didKeep:{_,_,_ in})
    try preview.configureProofPair(sameProfile:true,imageURL:gradient)
    guard let shown=preview.work.record.proofPair,let artwork=preview.file(shown.image) else{throw WorkError("The explicit image did not open in the proof pair.")}
    try checkProof(try preview.work.url(artwork)==gradient && preview.work.record.files.count==2 && shown.a.file==shown.b.file && shown.a.intent == .perceptual && shown.b.intent == .relative,"the chosen image opens directly with one printer ICC and both intents")
    defer{preview.window.close()}
    let shownPage=try ProofPageFixture(preview)
    try captureWindow(shownPage.window,to:output.appendingPathComponent("Tagged image intent comparison.png"))
    shownPage.close()
    try verifyProofNavigation(preview,output:output)
    try verifyIndependentProofSettings(preview,artwork:gradient,printer:printer,output:output)
    print("Verified tagged artwork selection, image replacement and intent labels.")
}

private func verifyIndependentProofSettings(_ owner:WorkInspector,artwork:URL,printer:URL,output:URL)throws {
    guard var initial=owner.work.record.proofPair else{throw WorkError("Missing intent pair for the BPC comparison.")}
    let profile=try WorkICC(printer),root=artwork.deletingLastPathComponent()
    try checkProof(initial.bOptions==nil,"an intent comparison starts with one shared set of proof settings")
    initial.crop=ProofCrop(x:4,y:2,width:initial.crop.width-8,height:initial.crop.height-4)
    initial.points=[ProofPoint(x:initial.crop.x,y:initial.crop.y)]
    var differing=initial
    differing.a.intent = .relative;differing.b.intent = .relative;differing.compensation=true
    differing.bOptions=ProofOptions(compensation:false,simulatePaper:initial.simulatePaper)
    owner.work.record.proofPair=differing
    let page=try ProofPageFixture(owner);defer{page.close()}
    guard let bpcPair=owner.work.record.proofPair else{throw WorkError("The proof lost its pair.")}
    let on=ProofOptions(compensation:true,simulatePaper:initial.simulatePaper),off=ProofOptions(compensation:false,simulatePaper:initial.simulatePaper)
    try checkProof(bpcPair.image==initial.image && bpcPair.crop==initial.crop && bpcPair.points==initial.points && bpcPair.a.file==initial.a.file && bpcPair.b.file==initial.a.file,"the pair keeps the tagged crop, samples and ICC")
    try checkProof(bpcPair.a.intent == .relative && bpcPair.b.intent == .relative && bpcPair.aOptions==on && bpcPair.bOptions==off,"only BPC differs between the sides")
    let pixels=try ProofPixels(artwork,crop:bpcPair.crop)
    /// The panes' pictures against the record as it stands once the page's settings are put into it.
    @discardableResult func checkPictures(_ shown:ProofPageFixture)throws->ProofPair {
        guard let pair=try shown.browser.keeper().work.record.proofPair else{throw WorkError("Missing pair on the proof canvas.")}
        try verifyPaintedProofs(shown.images.compactMap(\.image),pair:pair,pixels:pixels,profile:profile,screen:shown.browser.screenSpace)
        return pair
    }
    func box(_ name:String)throws->NSButton {try page.control(NSButton.self,name)}
    func click(_ name:String)throws {try box(name).performClick(nil);page.window.layoutIfNeeded()}
    try checkPictures(page)
    try checkProof(try box("Black-point compensation for A").state == .on && box("Black-point compensation for B").state == .off && box("Simulate paper for A").state==box("Simulate paper for B").state,"the side controls show the one differing setting")
    try captureWindow(page.window,to:output.appendingPathComponent("Black-point compensation comparison.png"))
    try verifyBPCPrintRecord(owner,page:page,pair:bpcPair,artwork:artwork,printer:printer,root:root)

    try click("Black-point compensation for A");try click("Simulate paper for A")
    let aChanged=ProofOptions(compensation:false,simulatePaper:!on.simulatePaper)
    var now=try checkPictures(page)
    try checkProof(now.aOptions==aChanged && now.bOptions==off,"A's checkboxes edit only A")
    try click("Black-point compensation for A");try click("Simulate paper for A")
    try click("Black-point compensation for B")
    now=try checkPictures(page)
    try checkProof(now.aOptions==on && now.bOptions==on,"B's compensation control edits B independently")
    try click("Black-point compensation for B");try click("Simulate paper for B")
    let independent=ProofOptions(compensation:false,simulatePaper:!off.simulatePaper)
    now=try checkPictures(page)
    try checkProof(now.aOptions==on && now.bOptions==independent,"paper simulation can change on B while A keeps its setting")
    try page.press("Swap A and B")
    now=try checkPictures(page)
    try checkProof(now.aOptions==independent && now.bOptions==on,"swapping the panes exchanges their settings in the record")
    let package=root.appendingPathComponent("Independent BPC.lightpresswork")
    try owner.work.selection([],includeComparison:true).keep(to:package,staging:root.appendingPathComponent(".bpc-copy"),progress:Progress())
    let reopened=try OpenWork.package(package)
    guard let saved=reopened.record.proofPair else{throw WorkError("Library lost the independent proof settings.")}
    try checkProof(saved.aOptions==independent && saved.bOptions==on && saved.crop==bpcPair.crop,"saved proof reopens with both option sets as the panes had them")
    let restored=try WorkInspector(work:reopened,library:owner.library,projects:{[]},didKeep:{_,_,_ in})
    defer{restored.window.close()}
    let restoredPage=try ProofPageFixture(restored);defer{restoredPage.close()}
    try checkPictures(restoredPage)
    try checkProof(try restoredPage.control(NSButton.self,"Black-point compensation for A").state == .off && restoredPage.control(NSButton.self,"Black-point compensation for B").state == .on,"reopened proof controls show each pane's own settings")
    print("Verified per-side BPC and paper controls, reopened pixels, matched recipes and print attribution.")
}

private func verifyBPCPrintRecord(_ owner:WorkInspector,page:ProofPageFixture,pair:ProofPair,artwork:URL,printer:URL,root:URL)throws {
    owner.window.makeKeyAndOrderFront(nil)
    try runProofCommand("Record Print Comparison…",on:page)
    guard let sheet=owner.window.attachedSheet,let view=sheet.contentView,
          let observation=descendants(view,NSTextField.self).first(where:{$0.accessibilityLabel()=="Print observation"}),
          let cancel=descendants(view,NSButton.self).first(where:{$0.title=="Cancel"})
    else{throw WorkError("Missing native physical comparison sheet.")}
    let actual=descendants(view,NSPopUpButton.self).compactMap{$0.accessibilityLabel()}
    try checkProof(actual.contains("External BPC for A") && actual.contains("External BPC for B") && observation.isEditable,"the sheet requests actual BPC per print and disables an intent-only conclusion")
    try checkProof(descendants(view,NSTextField.self).contains{$0.stringValue=="Shared printer / media preset"},"a one-profile pair's print record offers one shared printer / media preset")
    cancel.performClick(nil)

    var job=pair
    job.crop=ProofCrop(x:pair.crop.x,y:pair.crop.y,width:16,height:1)
    job.points=(0..<job.crop.width).map{ProofPoint(x:job.crop.x+$0,y:job.crop.y)}
    job.printPath = .managed;job.printCMM="Fixture CMM";job.printBPC=false;job.printBPCForB=true
    let folder=root.appendingPathComponent("BPC handoff")
    try verifyDeviceHandoff(job,source:artwork,printer:printer,to:folder)
    struct Receipt:Decodable {let pair:ProofPair}
    let receipt=try JSONDecoder().decode(Receipt.self,from:Data(contentsOf:folder.appendingPathComponent("Proof pair.json"))).pair
    let text=try String(contentsOf:folder.appendingPathComponent("Print instructions.txt"),encoding:.utf8)
    try checkProof(receipt.aOptions==job.aOptions && receipt.bOptions==job.bOptions && receipt.recordedPrintBPC(forSide:0)==false && receipt.recordedPrintBPC(forSide:1)==true,"handoff JSON distinguishes each planned BPC from its recorded physical setting")
    for line in ["A · Profile A.icc · Relative colorimetric · BPC on","B · Profile B.icc · Relative colorimetric · BPC off","A recorded print BPC: off","B recorded print BPC: on","Paper simulation for the screen previews only · A on · B on"]{
        try checkProof(text.contains(line),"handoff instructions include "+line)
    }
    let sameMedia="physical media, direction, quality and CMM for both prints"
    try checkProof(text.contains(sameMedia),"a one-profile handoff asks for one physical media, direction, quality and CMM")
    let generic=URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/Generic RGB Profile.icc")
    var twoProfiles=job;twoProfiles.b=ProofSide(file:job.b.file,digest:try WorkICC(generic).digest,intent:job.b.intent,printID:job.b.printID)
    let twoFolder=root.appendingPathComponent("Two-profile handoff")
    try ProofHandoff(pair:twoProfiles,image:artwork,profiles:[printer,generic]).write(to:twoFolder)
    let twoText=try String(contentsOf:twoFolder.appendingPathComponent("Print instructions.txt"),encoding:.utf8)
    try checkProof(twoText.contains("its profile was made for"),"a two-profile handoff prints each side on the media its profile was made for")
    try checkProof(!twoText.contains(sameMedia),"a two-profile handoff no longer asks for one physical media for both prints")
    let kept=owner.work.record.proofPair
    owner.work.record.proofPair=twoProfiles
    defer{owner.work.record.proofPair=kept}
    owner.editPhysicalProof()
    guard let twoSheet=owner.window.attachedSheet,let twoView=twoSheet.contentView,
          let twoCancel=descendants(twoView,NSButton.self).first(where:{$0.title=="Cancel"})
    else{throw WorkError("Missing print record sheet for a two-profile pair.")}
    let twoLabels=descendants(twoView,NSTextField.self).map(\.stringValue)
    try checkProof(twoLabels.contains("Printer / media preset"),"a two-profile pair's print record shows Printer / media preset")
    try checkProof(!twoLabels.contains("Shared printer / media preset"),"a two-profile pair's print record does not offer a shared printer / media preset")
    try checkProof(twoLabels.contains("Record the two prints"),"a two-profile pair's print record is titled Record the two prints")
    twoCancel.performClick(nil)
    var screenOnly=job;screenOnly.bOptions?.simulatePaper.toggle()
    let alternate=root.appendingPathComponent("Paper simulation handoff")
    try verifyDeviceHandoff(screenOnly,source:artwork,printer:printer,to:alternate)
    for name in ["Device A.tif","Device B.tif"]{
        try checkProof(try Data(contentsOf:folder.appendingPathComponent(name))==Data(contentsOf:alternate.appendingPathComponent(name)),"paper simulation changes the preview and preserves "+name)
    }
    var old=try JSONSerialization.jsonObject(with:JSONEncoder().encode(job)) as! [String:Any]
    old.removeValue(forKey:"bOptions");old.removeValue(forKey:"printBPCForB")
    let legacy=try JSONDecoder().decode(ProofPair.self,from:JSONSerialization.data(withJSONObject:old))
    try checkProof(legacy.bOptions==nil && legacy.options(forSide:1)==legacy.aOptions && legacy.recordedPrintBPC(forSide:1)==legacy.printBPC,"old pair records reopen with shared preview and actual print settings")

    var mixed=job;mixed.a.intent = .perceptual
    mixed.printBPC=true;mixed.printBPCForB=false;mixed.relativePreserved=true
    mixed.a.printID="Fixture A";mixed.b.printID="Fixture B";mixed.printPreset="Fixture preset";mixed.viewingLight="Fixture D50";mixed.observation="Fixture print difference"
    try checkProof(!mixed.observedRecovery,"different BPC settings cannot isolate rendering intent even with two fully identified physical prints")
    mixed.bOptions=ProofOptions(compensation:true,simulatePaper:false);mixed.printBPCForB=true
    try checkProof(mixed.observedRecovery,"equal BPC restores the intent-only physical comparison even with different paper simulations")
}

private func verifyTransitionEvidence()throws {
    let a=[1.0,0,0],b=[0.9,0,0],prediction=Lab(l:50,a:60,b:40)
    let samples=[a,b].enumerated().map{i,rgb in TransitionSample(point:ProofPoint(x:i,y:0),source:rgb.map(Float.init),artwork:Lab(l:50,a:Double(i*12+48),b:40),recipes:[rgb,rgb],predictions:[prediction,prediction])}
    let first=TransitionSupport(rgb:a,lab:prediction,fresh:true,controlVariation:nil,impression:"D1")
    var repeated=TransitionSupport(rgb:a,lab:Lab(l:51,a:60,b:40),fresh:true,controlVariation:nil,impression:"D1")
    let sameSpot=TransitionEvidence(samples,side:0,support:[first,repeated])
    try checkProof(sameSpot.summary.hasPrefix("1 of 2") && sameSpot.rows[0][5]=="—" && sameSpot.rows[1][4]=="—","independent coverage, unmeasured recipes and duplicate impression IDs")
    repeated.impression="D2"
    let separate=TransitionEvidence(samples,side:0,support:[first,repeated])
    let delta=String(format:"%.3f",workDE00(first.lab,repeated.lab))
    try checkProof(separate.rows[0][4]=="0.000–"+delta && separate.rows[0][5]==delta && separate.rows[1][6] != "0.000" && separate.rows[1][7]=="0.000","prediction error, repeat variation and neighboring artwork and output differences")
}

/// Where line and area marks are sampled, and how their samples join the pinned ones.
func verifyProofMarks()throws {
    func at(_ x:Int,_ y:Int)->ProofPoint {ProofPoint(x:x,y:y)}
    let line=ProofMark(kind:.line,from:at(0,0),to:at(9,3),count:4)
    try checkProof(line.points==[at(0,0),at(3,1),at(6,2),at(9,3)],"a line is sampled at evenly spaced places with both ends included")
    try checkProof(ProofMark(kind:.line,from:at(9,3),to:at(0,0),count:4).points==line.points.reversed(),"a line drawn the other way gives the same places in the other order")
    try checkProof(ProofMark(kind:.area,from:at(18,9),to:at(10,4),count:3).points==[5,7,9].flatMap{y in [11,14,17].map{at($0,y)}},"an area is sampled at the centers of a grid of equal cells, row by row")
    try checkProof(ProofMark(kind:.line,from:at(0,0),to:at(1,0),count:5).points==[at(0,0),at(1,0)] && ProofMark(kind:.area,from:at(0,0),to:at(1,1),count:3).points==[at(0,0),at(1,0),at(0,1),at(1,1)],"a mark lists a pixel it reaches twice once")
    let part=ProofCrop(x:10,y:20,width:100,height:50)
    try checkProof(part.point(at:NSPoint(x:-0.5,y:2))==at(10,69) && part.point(at:NSPoint(x:1,y:-3))==at(109,20) && part.point(at:NSPoint(x:0.5,y:0.5))==at(60,45),"a place outside the image is taken at its nearest edge")
    let side=ProofSide(file:UUID(),digest:"",intent:.relative)
    var pair=ProofPair(image:UUID(),imageDigest:"",sourceTag:"",sourceProfileDigest:"",crop:ProofCrop(x:0,y:0,width:20,height:10),a:side,b:side,compensation:false,simulatePaper:false)
    pair.points=[at(3,1),at(5,5)];pair.marks=[line,ProofMark(kind:.line,from:at(5,5),to:at(6,2),count:2)]
    try checkProof(pair.samples==[at(3,1),at(5,5),at(0,0),at(6,2),at(9,3)],"the samples are the pins, then each marked pixel not already among them")
    // One sample taken out: a pin goes; a mark is cut short just before it, and goes when nothing of it is left.
    var cut=pair;cut.remove(at(5,5))
    try checkProof(cut.points==[at(3,1)] && cut.marks?.count==1 && cut.marks?[0].omitted==nil && cut.samples==[at(3,1),at(0,0),at(6,2),at(9,3)],"removing a sample that a pin and a mark's first place share takes the pin and that mark: \(cut.samples)")
    cut.remove(at(6,2))
    try checkProof(cut.marks?[0].omitted==2 && cut.marks?[0].points==[at(0,0),at(3,1)] && cut.samples==[at(3,1),at(0,0)],"removing a place along a line cuts the line short just before it: \(cut.samples)")
    try checkProof(try JSONDecoder().decode(ProofPair.self,from:JSONEncoder().encode(cut)).samples==cut.samples,"a mark cut short is recorded as cut")
    cut.remove(at(0,0));cut.remove(at(3,1))
    try checkProof(cut.marks==nil && cut.points.isEmpty && cut.samples.isEmpty,"with its last place removed a mark is gone, and a pair with none records none")
    // Cropping with marks present keeps what lies wholly inside the new part.
    var cropped=pair;cropped.a.printID="P";cropped.recrop(ProofCrop(x:0,y:0,width:10,height:4))
    try checkProof(cropped.points==[at(3,1)] && cropped.marks==[line] && cropped.a.printID.isEmpty,"a crop keeps the pins and marks inside it, drops those with an end outside, and clears the prints: \(cropped.marks ?? [])")
    cropped.recrop(ProofCrop(x:0,y:0,width:5,height:4))
    try checkProof(cropped.marks==nil && cropped.points==[at(3,1)],"a crop that leaves no mark whole records none")
    var same=pair;same.a.printID="P";same.recrop(pair.crop)
    try checkProof(same.a.printID=="P" && same.marks==pair.marks,"the same crop again changes nothing")
    var old=try JSONSerialization.jsonObject(with:JSONEncoder().encode(pair)) as! [String:Any]
    try checkProof(try JSONDecoder().decode(ProofPair.self,from:JSONEncoder().encode(pair)).marks==pair.marks && old.removeValue(forKey:"marks") != nil,"a pair is recorded with its marks")
    let legacy=try JSONDecoder().decode(ProofPair.self,from:JSONSerialization.data(withJSONObject:old))
    try checkProof(legacy.marks==nil && legacy.samples==pair.points,"a pair recorded before marks existed reopens with its pins")
}
/// The marking gesture itself, as mouse events on a pane of a page in a window, whose proof is cropped to three
/// pixels in a row: Option-drag marks the chosen kind, Option-click pins with Point chosen, and a plain drag neither.
func verifyProofGesture(_ page:ProofPageFixture,keeper:WorkInspector)throws {
    func at(_ x:Int,_ y:Int)->ProofPoint {ProofPoint(x:x,y:y)}
    let browser=page.browser,pinned=browser.pins
    let kinds=try page.control(NSSegmentedControl.self,"Mark kind"),steps=try page.control(NSStepper.self,"Samples along a line")
    func choose(_ segment:Int){kinds.selectedSegment=segment;_=kinds.sendAction(kinds.action,to:kinds.target)}
    guard let clear=browser.proofMenu.menu?.items.first(where:{$0.title=="Remove Pins and Marks"}) else{throw WorkError("Proof verification failed · the page offers Remove Pins and Marks")}
    browser.runProofCommand(clear)
    page.window.layoutIfNeeded()
    let pane=page.images[0]
    try checkProof(pane.bounds.width>0 && pane.bounds.height>0 && pane.window != nil && browser.crop==ProofCrop(x:0,y:0,width:3,height:1),"the pane is laid out to take the mouse: \(pane.bounds)")
    func mouse(_ type:NSEvent.EventType,_ x:CGFloat,_ y:CGFloat,option:Bool)->NSEvent {
        NSEvent.mouseEvent(with:type,location:pane.convert(NSPoint(x:x*pane.bounds.width,y:y*pane.bounds.height),to:nil),modifierFlags:option ? .option:[],timestamp:0,
                           windowNumber:pane.window!.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1)!
    }
    func drag(option:Bool=true) {
        pane.mouseDown(with:mouse(.leftMouseDown,0.1,0.5,option:option));pane.mouseDragged(with:mouse(.leftMouseDragged,0.5,0.9,option:option))
        pane.mouseDragged(with:mouse(.leftMouseDragged,0.9,0.5,option:option));pane.mouseUp(with:mouse(.leftMouseUp,0.9,0.5,option:option))
    }
    choose(1);steps.integerValue=3;_=steps.sendAction(steps.action,to:steps.target)
    drag(option:false)
    try checkProof(browser.marks.isEmpty && browser.pins.isEmpty,"a drag without Option marks nothing")
    drag()
    try checkProof(browser.marks==[ProofMark(kind:.line,from:at(0,0),to:at(2,0),count:3)] && browser.pins.isEmpty && page.images.allSatisfy{$0.marks.count==1},"an Option-drag marks a line from where the button went down to where it came up: \(browser.marks)")
    choose(2);drag()
    try checkProof(browser.marks.count==2 && browser.marks[1].kind == .area && browser.marks[1].from==at(0,0) && browser.marks[1].to==at(2,0),"with Area chosen the same drag marks an area: \(browser.marks)")
    choose(0);drag()
    try checkProof(browser.marks.count==2 && browser.pins==[at(0,0)],"with Point chosen an Option-click pins the pixel under it, and dragging on marks nothing more: \(browser.pins)")
    let pointerMarks=browser.marks
    guard let edit=browser.proofMenu.menu?.items.first(where:{$0.title=="Edit Marks…"}) else{throw WorkError("Missing numeric mark entry")}
    browser.runProofCommand(clear)
    for (i,mark) in pointerMarks.enumerated(){
        browser.runProofCommand(edit)
        guard let sheet=page.window.attachedSheet,let form=sheet.contentView,
              let choice=descendants(form,LivePopUpButton.self).first(where:{$0.accessibilityLabel()=="Mark"}),
              let count=descendants(form,LiveTextField.self).first(where:{$0.accessibilityLabel()=="Samples per axis"}),
              let save=descendants(form,NSButton.self).first(where:{$0.title=="Save Mark"}) else{throw WorkError("Missing mark coordinates or save action")}
        choice.selectItem(at:mark.kind == .line ? 0:1);choice.changed?()
        count.stringValue=String(mark.count);count.changed?(count.stringValue);save.performClick(nil)
        let deadline=Date().addingTimeInterval(4)
        while browser.marks.count<=i && Date()<deadline {RunLoop.current.run(until:Date().addingTimeInterval(0.02))}
        try checkProof(browser.marks==Array(pointerMarks.prefix(i+1)),"numeric endpoints and pointer marks agree in the cropped original")
    }
    // The record was not asked for meanwhile, so showing it again puts the page back as it was.
    try browser.proof(keeper)
    try checkProof(browser.pins==pinned && browser.marks.isEmpty,"the page shows the record's pins again")
}
/// Marks made on the Proof view, which must show the reference ramps whole, 512 × 256, with a keeper to record them.
func verifyProofMarks(on browser:ProfileBrowser,inspector:ContextInspector)throws {
    func at(_ x:Int,_ y:Int)->ProofPoint {ProofPoint(x:x,y:y)}
    func control<T:NSView>(_ type:T.Type,_ name:String)throws->T {
        guard let found=descendants(browser.view,type).first(where:{$0.accessibilityLabel()==name}) else{throw WorkError("The proof has no control named "+name+".")}
        return found
    }
    let kinds=try control(NSSegmentedControl.self,"Mark kind"),steps=try control(NSStepper.self,"Samples along a line"),perSide=try control(NSStepper.self,"Samples per side of an area")
    func choose(_ segment:Int){kinds.selectedSegment=segment;_=kinds.sendAction(kinds.action,to:kinds.target)}
    func images()->[ProofImageView] {descendants(browser.view,ProofImageView.self)}
    func removePins()throws {
        guard let item=browser.proofMenu.menu?.items.first(where:{$0.title=="Remove Pins and Marks"}),browser.canRun(proofCommand:item.tag) else{throw WorkError("Proof verification failed · Remove Pins and Marks is offered while anything is marked")}
        browser.runProofCommand(item)
    }
    try checkProof((0..<kinds.segmentCount).map{kinds.label(forSegment:$0)}==["Point","Line","Area"] && kinds.selectedSegment==0 && kinds.isDescendant(of:browser.proofMenu.superview!) && steps.isHiddenOrHasHiddenAncestor && perSide.isHiddenOrHasHiddenAncestor,"the kind of mark is chosen beside the proof's commands, and starts as a point with no count shown")
    browser.pin(at:NSPoint(x:0.5,y:0.5));browser.mark(from:.zero,to:NSPoint(x:1,y:1))
    try checkProof(browser.pins==[at(256,128)] && browser.marks.isEmpty,"with Point chosen a drag marks nothing")
    choose(1)
    try checkProof(!steps.isHiddenOrHasHiddenAncestor && perSide.isHiddenOrHasHiddenAncestor && steps.integerValue==ProofMark.Kind.line.usual && steps.minValue==2 && steps.maxValue==64 && images().allSatisfy{$0.marking == .line && $0.onMark != nil},"choosing Line shows its count within its limits and sets both panes to mark lines")
    steps.integerValue=5;_=steps.sendAction(steps.action,to:steps.target)
    browser.mark(from:NSPoint(x:-0.5,y:0.25),to:NSPoint(x:2,y:0.25))
    let line=ProofMark(kind:.line,from:at(0,64),to:at(511,64),count:5)
    try checkProof(browser.marks==[line] && line.points.map(\.x)==[0,128,256,383,511],"a line dragged past both edges ends at the edges and has the count set for it")
    try checkProof(images().count==2 && images().allSatisfy{$0.marks.count==1 && $0.marks[0].kind == .line && $0.marks[0].samples.count==5 && $0.marks[0].from==NSPoint(x:0.5/512,y:64.5/256) && $0.pins.count==1},"both panes draw the line and its samples beside the pin")
    choose(2)
    try checkProof(steps.isHiddenOrHasHiddenAncestor && !perSide.isHiddenOrHasHiddenAncestor && perSide.integerValue==ProofMark.Kind.area.usual && perSide.minValue==2 && perSide.maxValue==8,"choosing Area shows its own count")
    for _ in 0..<2 {browser.mark(from:NSPoint(x:0.25,y:0.25),to:NSPoint(x:0.75,y:0.75))}
    let area=ProofMark(kind:.area,from:at(128,64),to:at(384,192),count:3)
    try checkProof(browser.marks==[line,area] && area.points.count==9 && area.points.contains(at(256,128)) && images().allSatisfy{$0.marks.count==2 && $0.marks[1].samples.count==9},"an area is marked once however often it is dragged, and drawn in both panes")
    guard let kept=try browser.keeper().work.record.proofPair else{throw WorkError("Proof verification failed · the marks have a record")}
    try checkProof(kept.points==[at(256,128)] && kept.marks==[line,area] && kept.samples.count==14 && kept.samples.first==at(256,128) && Set(kept.samples.map{[$0.x,$0.y]}).count==14,"Inspect Transition's record takes the pin and both marks, and the pixel the area shares with the pin once")
    // The inspector lists each mark with its samples, and a row's context menu removes that mark alone.
    func listed()->[String] {
        inspector.refresh();browser.inspect(inspector,files:false)
        return descendants(inspector.view,NSTextField.self).compactMap{$0.accessibilityLabel()}.filter{$0.hasPrefix("Line ") || $0.hasPrefix("Area ")}
    }
    try checkProof(listed()==["Line 1: 5 samples","Area 2: 9 samples"] && descendants(inspector.view,NSTextField.self).contains{$0.stringValue=="Marks"},"the inspector lists each mark with its samples: \(listed())")
    guard let row=descendants(inspector.view,NSTextField.self).first(where:{$0.accessibilityLabel()=="Line 1: 5 samples"}),let remove=row.menu?.items.first,remove.title=="Remove Line 1",
          descendants(inspector.view,NSButton.self).allSatisfy({!$0.title.hasPrefix("Remove")}) else{throw WorkError("Proof verification failed · a mark's row in the inspector offers to remove it from its context menu, with no button in the scrolling pane")}
    _=NSApp.sendAction(remove.action!,to:remove.target,from:remove)
    try checkProof(browser.marks==[area] && browser.pins==[at(256,128)] && images().allSatisfy{$0.marks.count==1 && $0.marks[0].kind == .area} && listed()==["Area 1: 9 samples"],"removing one mark leaves the pin and the other mark, in the panes and in the list: \(listed())")
    try removePins()
    try checkProof(browser.pins.isEmpty && browser.marks.isEmpty && !browser.canRun(proofCommand:1) && images().allSatisfy{$0.pins.isEmpty && $0.marks.isEmpty},"Remove Pins and Marks clears the pins and every mark, in both panes")
    choose(1);browser.mark(from:NSPoint(x:0,y:0.5),to:NSPoint(x:1,y:0.5))
    try checkProof(browser.canRun(proofCommand:1) && (try browser.keeper().work.record.proofPair?.samples.count)==5,"one line alone gives Inspect Transition more than one sample")
    try removePins();choose(0)
    try checkProof(try browser.keeper().work.record.proofPair?.marks==nil && images().allSatisfy{$0.marking==nil},"a proof with no marks records none")
}
