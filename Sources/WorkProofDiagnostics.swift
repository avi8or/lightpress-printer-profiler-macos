import AppKit

struct TransitionSupport {
    let rgb:[Double],lab:Lab,fresh:Bool
    let controlVariation:Double?
    var independentControl=false,impression:String?
}
struct TransitionSample {
    let point:ProofPoint,source:[Float],artwork:Lab
    let recipes:[[Double]],predictions:[Lab]
}
struct TransitionAnalysis {
    let samples:[TransitionSample]
    init(source:OriginalProofImage,pair:ProofPair,profiles:[WorkICC])throws {
        let points=pair.samples
        guard profiles.count==2,points.allSatisfy(pair.crop.contains) else{throw WorkError("The saved transition has a point outside the crop.")}
        guard !points.isEmpty else{samples=[];return}
        let values=try points.flatMap{try source.values(ProofCrop(x:$0.x,y:$0.y,width:1,height:1))},n=source.channels
        let labs=try source.sourceLabs(values)
        let recipes=try [pair.a,pair.b].enumerated().map{index,side in
            let transform=try ProofDeviceTransform(source:source.taggedProfile,printer:profiles[index],intent:side.intent,bpc:pair.options(forSide:index).compensation)
            return try transform.recipes(values).map{Double($0)/65535}
        }
        let predictions=try zip(recipes,profiles).map{try $1.predict($0.map(Float.init),absolute:true)}
        let own=points.indices.map{i in recipes.map{Array($0[i*3..<i*3+3])}}
        // Every sampled pixel is listed, a pin's or a mark's alike, so pixels that print as one recipe are seen to.
        samples=points.indices.map{i in
            TransitionSample(point:points[i],source:Array(values[i*n..<i*n+n]),artwork:labs[i],recipes:own[i],predictions:predictions.map{$0[i]})
        }
    }
}
struct TransitionEvidence {
    let rows:[[String]],summary:String
    init(_ samples:[TransitionSample],side:Int,support:[TransitionSupport]) {
        func key(_ rgb:[Double])->[Int]{rgb.map{Int((min(1,max(0,$0))*65535).rounded())}}
        func numbers(_ values:[Double])->String {
            guard let lo=values.min(),let hi=values.max() else{return "—"}
            return hi-lo<0.0005 ? String(format:"%.3f",hi):String(format:"%.3f–%.3f",lo,hi)
        }
        let grouped=Dictionary(grouping:support,by:{key($0.rgb)})
        let keys=Set(samples.map{key($0.recipes[side])})
        let checked=keys.filter{grouped[$0]?.contains(where:{$0.fresh})==true}.count
        summary=keys.isEmpty ? "Add pixels in order along an image transition to compare neighboring colors.":
            "\(checked) of \(keys.count) selected device recipes have independent measurements at the exact 16-bit RGB values. Differences are ΔE00."
        rows=samples.enumerated().map{i,s in
            let rgb=key(s.recipes[side]),same=grouped[rgb] ?? [],fresh=same.filter(\.fresh)
            var seen=Set<String>()
            let printed=same.filter{row in
                guard row.fresh || row.independentControl,let id=row.impression,!id.isEmpty else{return false}
                return seen.insert(id).inserted
            }
            var spread=same.filter(\.independentControl).compactMap(\.controlVariation).max()
            for i in printed.indices{for j in 0..<i{spread=max(spread ?? 0,workDE00(printed[i].lab,printed[j].lab))}}
            let previous=i>0 ? samples[i-1]:nil
            func distance(_ row:TransitionSupport)->Double{zip(row.rgb,s.recipes[side]).reduce(0){$0+pow($1.0-$1.1,2)}}
            let nearest=same.first ?? support.min{distance($0)<distance($1)}
            let nearestText=nearest.map{key($0.rgb).map(String.init).joined(separator:" ")+($0.fresh ? " · independent":" · measured")} ?? "—"
            return ["\(s.point.x), \(s.point.y)",rgb.map(String.init).joined(separator:" "),s.predictions[side].label,
                    fresh.isEmpty ? "—":fresh.map{$0.lab.label}.joined(separator:" / "),numbers(fresh.map{workDE00($0.lab,s.predictions[side])}),
                    numbers(spread.map{[$0]} ?? []),numbers(previous.map{[workDE00($0.artwork,s.artwork)]} ?? []),
                    numbers(previous.map{[workDE00($0.predictions[side],s.predictions[side])]} ?? []),
                    s.source.map{String(format:"%.6f",$0)}.joined(separator:" "),nearestText]
        }
    }
}

/// The hull and all three point layers use the same absolute D50 convention.
final class ProofSlice:NSView {
    let gamut:GamutSamples,measured:[Lab],artwork:[Lab],proposed:[Lab]
    var lightness:Double{didSet{needsDisplay=true}}
    init(gamut:GamutSamples,measured:[Lab],artwork:[Lab],proposed:[Lab],lightness:Double){
        self.gamut=gamut;self.measured=measured;self.artwork=artwork;self.proposed=proposed;self.lightness=lightness
        super.init(frame:.zero)
        setAccessibilityElement(true);setAccessibilityRole(.image);setAccessibilityLabel("D50 absolute lightness slice, measured circles, artwork crosses and predicted squares")
    }
    required init?(coder:NSCoder){fatalError()}
    override func draw(_ rect:NSRect){
        NSColor.controlBackgroundColor.setFill();bounds.fill()
        let s=min(bounds.height-28,bounds.width-50)/260
        func xy(_ a:Double,_ b:Double)->NSPoint{NSPoint(x:bounds.midX+a*s,y:bounds.midY+b*s)}
        let axis=NSBezierPath()
        axis.move(to:xy(-128,0));axis.line(to:xy(128,0));axis.move(to:xy(0,-128));axis.line(to:xy(0,128));NSColor.gridColor.setStroke();axis.stroke()
        let ring=gamut.slice(lightness),edge=NSBezierPath()
        if let first=ring.first{edge.move(to:xy(first.x,first.y));for point in ring.dropFirst(){edge.line(to:xy(point.x,point.y))};edge.close();NSColor.secondaryLabelColor.setStroke();edge.stroke()}
        for (index,items) in [measured,artwork,proposed].enumerated(){
            for lab in items where abs(lab.l-lightness)<=3 {
                let p=xy(lab.a,lab.b),rect=NSRect(x:p.x-3,y:p.y-3,width:6,height:6)
                if index==0{NSColor.systemBlue.setFill();NSBezierPath(ovalIn:rect).fill()}
                if index==1{let mark=NSBezierPath();mark.move(to:.init(x:p.x-4,y:p.y-4));mark.line(to:.init(x:p.x+4,y:p.y+4));mark.move(to:.init(x:p.x-4,y:p.y+4));mark.line(to:.init(x:p.x+4,y:p.y-4));NSColor.systemOrange.setStroke();mark.lineWidth=2;mark.stroke()}
                if index==2{NSColor.systemPurple.setStroke();NSBezierPath(rect:rect).stroke()}
            }
        }
    }
}

extension WorkInspector {
    @objc func inspectTransition(){showTransition(side:0)}
    private func showTransition(side:Int){
        do{try transitionPanel(side:side)}catch{self.error(error)}
    }
    private func transitionPanel(side:Int)throws {
        guard let pair=work.record.proofPair,let f=file(pair.image),let a=file(pair.a.file),let b=file(pair.b.file) else{throw WorkError("Choose a proof pair.")}
        try verifyProofInputs(pair)
        let profiles=try [a,b].map(profile),chosen=[a,b][side],icc=profiles[side]
        let source=try OriginalProofImage(work.url(f)),analysis=try TransitionAnalysis(source:source,pair:pair,profiles:profiles)
        let evidence=file(work.record.evidence) ?? file(work.record.buildInputs[chosen.id.uuidString])
        var support=[TransitionSupport](),supportIssue:String?
        if let evidence {
            do{
                let index=evidence.id==work.record.evidence ? work.record.evidenceTable:0,tables=try tableList(evidence)
                guard tables.indices.contains(index) else{throw WorkError("The selected measurement table is missing.")}
                let t=tables[index],key=evidence.id.uuidString+"/\(index)"
                guard let mapping=work.record.mappings[key] ?? ColumnMap.standard(t),mapping.device.count==3 else{throw WorkError("Select a measured table with RGB and D50 Lab or XYZ columns.")}
                let measured=try work.measured(evidence,table:t,index:index,mapping:mapping,for:chosen)
                let values=try measured.mapping.samples(measured.table),classification=try freshProofRows?(chosen,icc,evidence,t,index,mapping)
                if let classification,classification.delivered.count != values.count{throw WorkError("The measurement table changed after its evidence was identified.")}
                let location=t.fields.firstIndex(of:"SAMPLE_LOC"),id=t.fields.firstIndex(of:"SAMPLE_ID")
                support=values.enumerated().map{i,s in
                    let loc=location.map{t.rows[i][$0]},position=loc?.isEmpty==false ? loc:id.map{t.rows[i][$0]}
                    return TransitionSupport(rgb:classification?.delivered[i] ?? s.rgb,lab:s.lab,fresh:classification?.fresh.contains(i)==true,controlVariation:classification?.controls[i],independentControl:classification?.independentControls.contains(i)==true,impression:position)
                }
            }catch{supportIssue=error.localizedDescription}
        }
        let samples=analysis.samples,selected=samples.map{$0.recipes[side]},neighbors=ProofNeighborhood.neighbors(of:selected)
        let predicted=samples.map{$0.predictions[side]}+(neighbors.isEmpty ? [] : try icc.predict(neighbors.flatMap{$0}.map(Float.init),absolute:true))
        let measurements=TransitionEvidence(samples,side:side,support:support)
        let sheet=NSPanel(contentRect:.zero,styleMask:[.titled,.resizable],backing:.buffered,defer:false)
        sheet.title="Inspect transition"
        let done=WorkButton("Done"){[weak sheet] in if let sheet{sheet.sheetParent?.endSheet(sheet)}}
        let redraw:(Int)->Void = {[weak self,weak sheet] next in
            guard let self,let panel=sheet else{return}
            // The page that shows the proof takes back what was added or removed here.
            self.window.endSheet(panel);self.changed?();self.showTransition(side:next)
        }
        let change=WorkButton(side==0 ? "Inspect side B":"Inspect side A"){redraw(1-side)}
        let bpc=pair.options(forSide:side).compensation ? "on":"off"
        let sourceInfo=NSTextField(wrappingLabelWithString:"\(source.sourceName) · \(source.image.bitsPerComponent)-bit original · \(pair.cmm) · \([pair.a,pair.b][side].intent.rawValue) · BPC \(bpc). Device RGB matches the controlled 16-bit handoff. Recipes for other managed print paths are estimates.")
        let xy=[NSTextField(string:""),NSTextField(string:"")]
        for (i,field) in xy.enumerated(){field.placeholderString=i==0 ? "Pixel X":"Pixel Y";field.widthAnchor.constraint(equalToConstant:66).isActive=true}
        let addPoint=WorkButton("Add pixel"){[weak self] in
            guard let self else{return}
            guard let x=Int(xy[0].stringValue),let y=Int(xy[1].stringValue),pair.crop.contains(ProofPoint(x:x,y:y)) else{xy[0].placeholderString="In crop";NSSound.beep();return}
            let point=ProofPoint(x:x,y:y)
            if !pair.samples.contains(point){self.work.record.proofPair?.points.append(point)}
            redraw(side)
        }
        let undo=WorkButton("Remove last sample"){[weak self] in
            if let last=samples.last?.point {self?.work.record.proofPair?.remove(last)}
            redraw(side)
        }
        undo.isEnabled = !samples.isEmpty
        let pickReadings=WorkButton("Choose measurements…"){[weak self,weak sheet] in
            guard let self,let panel=sheet else{return};self.window.endSheet(panel)
            self.selectFile("Measurements",importTitle:"Import measurements",candidates:self.readings,ext:["ti3","csv","cgats"]){[weak self] item in
                guard let self else{return}
                self.useReadings(item){[weak self] in self?.showTransition(side:side)}
            }
        }
        let columns=["Original pixel","Device RGB · 0–65535","Predicted Lab","Independent measured Lab","Prediction error","Max repeat difference","From previous · artwork","From previous · prediction","Source "+[1:"gray",4:"CMYK"][source.channels,default:"RGB"],"Nearest measured recipe"]
        // The source values are in the image's own profile, so their swatch is the color that profile gives them as Lab, never an sRGB reading.
        var measured=SwatchColumn(.lab(.d50),[3]),original=SwatchColumn(.lab(.d50),[8])
        measured.reading={i in
            let parts=measurements.rows[i][3].split(whereSeparator:\.isWhitespace).prefix(3).compactMap{Double($0)}
            return parts.count==3 ? parts:nil
        }
        original.reading={i in let lab=samples[i].artwork;return [lab.l,lab.a,lab.b]}
        let grid=WorkGrid(columns,measurements.rows,title:"Ordered original samples",swatches:[SwatchColumn(.lab(.d50),[2]),measured,original])
        // Rows keep sample order: the From previous columns compare each row with the one above it.
        for column in grid.table.tableColumns{column.sortDescriptorPrototype=nil}
        grid.hasVerticalScroller=false
        let slice=ProofSlice(gamut:try GamutSamples(icc,absolute:true),measured:support.map(\.lab),artwork:samples.map(\.artwork),proposed:predicted,lightness:samples.first?.artwork.l ?? 50)
        let l=label("L* \(Int(slice.lightness)) ±3")
        let slider=WorkSlider(value:slice.lightness,min:0,max:100){[weak slice] value in slice?.lightness=value;l.stringValue="L* \(Int(value)) ±3"}
        slider.setAccessibilityLabel("Absolute D50 lightness slice");slider.widthAnchor.constraint(equalToConstant:160).isActive=true
        let evidenceSummary=NSTextField(wrappingLabelWithString:measurements.summary)
        let export=WorkButton("Design diagnostic strip…"){[weak self,weak sheet] in
            guard let self,let panel=sheet else{return};self.window.endSheet(panel);self.onDiagnosticTarget?(chosen,selected)
        }
        export.isEnabled=selected.count>=2 && onDiagnosticTarget != nil
        // Every command stays put above and below the part that scrolls.
        let actions=workStack([export]);actions.addArrangedSubview(NSView());actions.addArrangedSubview(done)
        let sideName=side==0 ? "A":"B"
        let title=inspectorHeading("Side "+sideName+" · "+icc.name)
        title.lineBreakMode = .byTruncatingMiddle;title.toolTip=title.stringValue
        title.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        let heading=workStack([title,NSView(),change])
        let order=workStack([xy[0],xy[1],addPoint,undo])
        let info=label(supportIssue ?? ((evidence?.name ?? "No measurements selected")+" · Absolute · "+work.basis(of:chosen).label+" · ΔE00"),12)
        info.toolTip=info.stringValue
        info.lineBreakMode = .byTruncatingMiddle;info.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        let evidenceBar=workStack([info,NSView()])
        if onChooseProjectEvidence != nil{
            evidenceBar.addArrangedSubview(WorkButton("Open saved check…"){[weak self,weak sheet] in
                guard let self,let sheet else{return}
                self.window.endSheet(sheet)
                self.onChooseProjectEvidence?(chosen){[weak self] in self?.showTransition(side:side)}
            })
        }
        evidenceBar.addArrangedSubview(pickReadings)
        let marks=workStack([l,slider,label("● Measured   × Artwork   □ Predicted recipes",12)])
        let panel=workStack([sourceInfo,evidenceSummary,grid,marks,slice],vertical:true)
        heading.edgeInsets = .init(top:12,left:18,bottom:6,right:18)
        let footer=workStack([order,evidenceBar,actions],vertical:true)
        for row in [order,evidenceBar,actions] {row.widthAnchor.constraint(equalTo:footer.widthAnchor).isActive=true}
        if !pair.observation.isEmpty {panel.addArrangedSubview(NSTextField(wrappingLabelWithString:"Print observation · "+pair.observation))}
        panel.edgeInsets = .init(top:6,left:18,bottom:4,right:18)
        for child in panel.arrangedSubviews{child.widthAnchor.constraint(equalTo:panel.widthAnchor,constant:-36).isActive=true}
        let viewport=grid.preferredViewport()
        grid.heightAnchor.constraint(equalToConstant:viewport.height).isActive=true
        slice.heightAnchor.constraint(greaterThanOrEqualToConstant:180).isActive=true
        let plotHeight=slice.heightAnchor.constraint(equalToConstant:230);plotHeight.priority = .init(100);plotHeight.isActive=true
        let minWidth=36+max(footer.fittingSize.width,marks.fittingSize.width,heading.fittingSize.width)
        let width=max(680,minWidth,viewport.width+36)
        let measureWidth=panel.widthAnchor.constraint(equalToConstant:min(width,window.contentLayoutRect.width))
        measureWidth.isActive=true
        let height=heading.fittingSize.height+panel.fittingSize.height+footer.fittingSize.height+22
        measureWidth.isActive=false

        let host=NSView(),scroll=NSScrollView(),document=WorkFlippedView()
        scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true;scroll.drawsBackground=false
        scroll.documentView=document;document.addSubview(panel)
        host.addSubview(heading);host.addSubview(scroll);host.addSubview(footer);sheet.contentView=host
        for child in [heading,scroll,document,panel,footer] as [NSView]{child.translatesAutoresizingMaskIntoConstraints=false}
        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo:host.leadingAnchor),heading.trailingAnchor.constraint(equalTo:host.trailingAnchor),heading.topAnchor.constraint(equalTo:host.topAnchor),
            scroll.leadingAnchor.constraint(equalTo:host.leadingAnchor),scroll.trailingAnchor.constraint(equalTo:host.trailingAnchor),
            scroll.topAnchor.constraint(equalTo:heading.bottomAnchor),scroll.bottomAnchor.constraint(equalTo:footer.topAnchor,constant:-8),
            footer.leadingAnchor.constraint(equalTo:host.leadingAnchor,constant:18),footer.trailingAnchor.constraint(equalTo:host.trailingAnchor,constant:-18),
            footer.bottomAnchor.constraint(equalTo:host.bottomAnchor,constant:-14),
            document.leadingAnchor.constraint(equalTo:scroll.contentView.leadingAnchor),document.topAnchor.constraint(equalTo:scroll.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo:scroll.contentView.widthAnchor),document.heightAnchor.constraint(greaterThanOrEqualTo:scroll.contentView.heightAnchor),
            panel.leadingAnchor.constraint(equalTo:document.leadingAnchor),panel.trailingAnchor.constraint(equalTo:document.trailingAnchor),
            panel.topAnchor.constraint(equalTo:document.topAnchor),panel.bottomAnchor.constraint(equalTo:document.bottomAnchor)])
        sheet.contentMinSize=NSSize(width:minWidth,height:240)
        sheet.fitOpeningContent(NSSize(width:width,height:height),relativeTo:window)
        window.beginSheet(sheet);sheet.defaultButtonCell=done.cell as? NSButtonCell
    }
}
