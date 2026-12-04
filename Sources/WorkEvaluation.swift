import AppKit

/// Profiles checked against measured readings, as text and rows, so any page can show the check.
struct ReadingsCheck {
    struct Line {let text:String,headline:Bool}
    let evidence:WorkFile,index:Int,source:String
    /// Each profile's figures and notes, in reading order, then notes about the readings as a whole. A stand-in's
    /// readings put a line saying so before them all.
    let lines:[[Line]],notes:[String]
    let fields:[String],rows:[[String]],swatches:[SwatchColumn]
}

extension WorkInspector {
    /// The readings now chosen and which of the file's tables they are, or nil when none is chosen.
    func chosenReadings()throws->(file:WorkFile,table:WorkTable,index:Int)? {
        guard let evidence=file(work.record.evidence) else{return nil}
        let idx=work.record.evidenceTable,tables=try tableList(evidence)
        guard tables.indices.contains(idx) else{throw WorkError("Missing evidence table.")}
        return (evidence,tables[idx],idx)
    }
    /// The profiles checked against the chosen readings, or nil while the readings' columns still need interpreting.
    func readingsCheck(_ files:[WorkFile],_ profiles:[WorkICC])throws->ReadingsCheck? {
        guard let (evidence,t,idx)=try chosenReadings() else{throw WorkError("Choose measured device recipes.")}
        guard !t.explicitlyEmissive else{throw WorkError("These are emissive display measurements. Open the table to inspect its luminance, or choose reflective printer readings to check this profile.")}
        guard let map=work.record.mappings[evidence.id.uuidString+"/\(idx)"] ?? ColumnMap.standard(t) else{return nil}
        let classifications=try zip(files,profiles).map{ f,p in try work.patchEvidence(profile:f,icc:p,evidence:evidence,table:t,index:idx,mapping:map)}
        let measured=try files.map{try work.measured(evidence,table:t,index:idx,mapping:map,for:$0)}
        let checks=try profiles.indices.map{try ProfileCheck(profiles[$0],table:measured[$0].table,mapping:measured[$0].mapping,precision:classifications[$0].precision,basis:measured[$0].basis)}
        var lines:[[ReadingsCheck.Line]]=t.simulated ? [[.init(text:SimulatedInstrument.unmeasured+" A check against them is not kept.",headline:true)]]:[]
        for (i,c) in checks.enumerated(){
            let title=i==0 ? "A":"B",groups=classifications[i]
            var own=[ReadingsCheck.Line]()
            for s in groups.stats(c) {
                own.append(.init(text:"\(title) · \(measured[i].basis.label) · \(t.simulated ? "Simulated · ":"")\(s.population.label) · \(s.count) patches · Median \(String(format:"%.3f",s.median)) · 95th-percentile ΔE00 \(String(format:"%.3f",s.percentile95)) · Worst \(String(format:"%.3f",s.maximum))",headline:true))
                if let variation=s.maxControlVariation{own.append(.init(text:"Largest difference between control impressions · \(String(format:"%.3f",variation)) ΔE00",headline:false))}
            }
            if groups.populations.contains(.mismatch){own.append(.init(text:"\(title) · Different print condition. These readings are excluded from this revision’s accuracy check.",headline:false))}
            if groups.populations.allSatisfy({$0 == .fit}){own.append(.init(text:"Awaiting independent verification.",headline:false))}
            if let origin=groups.origin,!origin.reference.isEmpty{own.append(.init(text:"\(title) · \(origin.reference)",headline:false))}
            lines.append(own)
        }
        let byIndex=checks.map{Dictionary(uniqueKeysWithValues:$0.rows.map{($0.index,$0)})}
        let precision=classifications[0].precision,recipes=try map.samples(t).map{$0.rgb.map(precision.delivered)}
        let recipeLabel=precision==PatchPrecision() ? "Recorded device recipe (0–1)":"Delivered device recipe (0–1)"
        // One measured column while both profiles were built under the same light and observer, else each its own.
        let shared=measured.allSatisfy{$0.basis==measured[0].basis}
        let measuredFields=shared ? ["Measured Lab · "+measured[0].basis.label]:files.indices.map{$0==0 ? "A · measured Lab":"B · measured Lab"}
        let fields=["Patch","Chart position",recipeLabel]+files.indices.map{$0==0 ? "A · ΔE00":"B · ΔE00"}+measuredFields+files.indices.map{$0==0 ? "A · predicted Lab":"B · predicted Lab"}+files.indices.map{$0==0 ? "A · evidence":"B · evidence"}+["Within-file repeat ΔE00","Max control ΔE00"]
        let loc=t.fields.firstIndex(of:"SAMPLE_LOC"),id=t.fields.firstIndex(of:"SAMPLE_ID")
        let assoc=match(evidence,t)
        let display=checks[0].rows.map{ r->[String] in
            let chartLoc=assoc.flatMap{(_,chart,m) in m.slots[r.index].flatMap{j in chart.fields.firstIndex(of:"SAMPLE_LOC").map{chart.rows[j][$0]}}}
            let nums=byIndex.indices.map{classifications[$0].populations[r.index] == .mismatch ? "—":String(format:"%.3f",byIndex[$0][r.index]!.error)},labs=byIndex.map{$0[r.index]!.predicted.label}
            let measuredLabs=shared ? [r.measured.label]:byIndex.map{$0[r.index]!.measured.label}
            let evidenceLabels=classifications.map{ c in
                let seen=c.recipeSeen[r.index].map{$0 ? "fitted RGB":"unseen RGB"} ?? "fit ancestry unknown"
                return (t.simulated ? "Simulated · ":"")+c.populations[r.index].label+" · "+seen+" · "+c.physicalSources[r.index]
            }
            let variation=classifications.compactMap{$0.controlVariation[r.index]}.max()
            let rgb=recipes[r.index].map{String(format:"%.7f",$0)}.joined(separator:"  ")
            let spreads=[r.variation,variation].map{$0.map{String(format:"%.3f",$0)} ?? "—"}
            return [id.map{t.rows[r.index][$0]} ?? String(r.index+1),chartLoc ?? loc.map{t.rows[r.index][$0]} ?? "Unknown",rgb]+nums+measuredLabs+labs+evidenceLabels+spreads
        }
        return ReadingsCheck(evidence:evidence,index:idx,source:"\(evidence.path) · table \(idx+1) · ColorSync · absolute colorimetric",lines:lines,
                             notes:precision.dithered==true ? ["Dithered 8-bit TIFF · effective 16-bit patch average"]:[],
                             fields:fields,rows:display,swatches:(3+files.count..<(3+measuredFields.count+2*files.count)).map{SwatchColumn(.lab(.d50),[$0])})
    }
    /// Keeps the profiles and the readings they were checked against in the Library.
    func saveCheck()throws {
        let saved=try checkPackage()
        try FileManager.default.createDirectory(at:library,withIntermediateDirectories:true)
        save(to:library.appendingPathComponent(UUID().uuidString+".lightpresswork"),source:saved)
    }
    /// The record Save Check to Library keeps: the profiles, the readings they were checked against, and the date.
    func checkPackage()throws->OpenWork {
        guard let evidence=file(work.record.evidence) else{throw WorkError("Choose measured device recipes.")}
        var saved=work.selection(Set([work.record.a,work.record.b].compactMap{$0}+[evidence.id]),includeComparison:true)
        saved.record.name="Check · "+evidence.name;saved.record.checked=Date()
        return saved
    }
    func mapDialog(_ file:WorkFile,_ t:WorkTable,index:Int){
        let a=NSAlert();a.messageText="Interpret columns";let confirm=a.addButton(withTitle:"Use mapping");a.addButton(withTitle:"Cancel")
        let key=file.id.uuidString+"/\(index)",old=work.record.mappings[key]
        let guesses=["device_R","device_G","device_B","LAB_L","LAB_A","LAB_B"]
        let controls=guesses.enumerated().map{ i,name in
            let p=LivePopUpButton();p.addItem(withTitle:"Choose column");p.addItems(withTitles:t.fields.enumerated().map{"\($0.offset+1) · \($0.element)"})
            let choice=(old.map{$0.device+$0.measured}).flatMap{$0.indices.contains(i) ? $0[i]:nil} ?? t.fields.firstIndex(of:name)
            p.selectItem(at:(choice ?? -1)+1);return p
        }
        let units=LivePopUpButton(),kind=LivePopUpButton()
        units.addItems(withTitles:["Choose RGB range","0–1","0–100","0–255"]);units.selectItem(at:old.flatMap{[1.0,100,255].firstIndex(of:$0.maximum)}.map{$0+1} ?? 0)
        kind.addItems(withTitles:["Choose measured values","D50 Lab · L* a* b*","D50 XYZ · Y white = 100"]);kind.selectItem(at:old.map{$0.xyz ? 2:1} ?? 0)
        let grid=NSGridView(views:zip(["Device R","Device G","Device B","Measured 1","Measured 2","Measured 3"],controls).map{[label($0.0),$0.1]}+[[label("Device units"),units],[label("Measured units"),kind]])
        let mapping={()->ColumnMap? in
            let c=controls.map{$0.indexOfSelectedItem-1}
            guard units.indexOfSelectedItem>0,kind.indexOfSelectedItem>0,!c.contains(-1) else{return nil}
            return ColumnMap(device:Array(c.prefix(3)),measured:Array(c.suffix(3)),xyz:kind.indexOfSelectedItem==2,maximum:[1,100,255][units.indexOfSelectedItem-1])
        }
        let gated=formGate(grid,confirm:confirm,watching:[]){
            guard let map=mapping() else{return ""}
            do{_=try map.samples(t);return nil}catch{return error.localizedDescription}
        }
        for p in controls+[units,kind] {p.changed=gated.refresh}
        a.fitAccessory(gated.view,relativeTo:window)
        a.beginSheetModal(for:window){[weak self] res in guard res == .alertFirstButtonReturn,let self,let map=mapping() else{return}
            self.work.record.mappings[key]=map;self.render()
        }
    }
    func joinDialog(_ left:WorkFile,_ t:WorkTable,index:Int){
        selectFile("Join by patch ID",importTitle:"Import data table",candidates:work.record.files.filter{$0.isTable && $0.id != left.id},ext:["csv","tsv","ti1","ti2","ti3","cgats"]){[weak self] right in
            guard let self else{return}
            do{let tables=try self.tableList(right)
                self.pick("Right table",tables.enumerated().map{"\($0.offset+1) · \($0.element.kind) · \($0.element.rows.count) rows"}){j in let u=tables[j]
                    self.pick("Left ID column",t.fields){x in self.pick("Right ID column",u.fields){y in
                        let l=Dictionary(grouping:t.rows,by:{$0[x]}),r=Dictionary(grouping:u.rows,by:{$0[y]})
                        let unique=t.rows.filter{l[$0[x]]?.count==1 && r[$0[x]]?.count==1}
                        let a=NSAlert();a.messageText="Preview join";a.informativeText="\(unique.count) unique matches. Duplicate IDs · left \(l.values.filter{$0.count>1}.count), right \(r.values.filter{$0.count>1}.count). Unmatched IDs · left \(Set(l.keys).subtracting(r.keys).count), right \(Set(r.keys).subtracting(l.keys).count)."
                        let ids=Set(l.keys).union(r.keys).sorted()
                        let preview=ids.map{id->[String] in
                            let left=l[id]?.count ?? 0,right=r[id]?.count ?? 0
                            let state=left==0 || right==0 ? "Unmatched":left==1 && right==1 ? "Match":"Duplicate"
                            return [id,String(left),String(right),state]
                        }.sorted{($0[3]=="Match" ? 1:0)<($1[3]=="Match" ? 1:0)}
                        let grid=WorkGrid(["ID","Left rows","Right rows","Result"],preview,title:"Join preview")
                        a.addButton(withTitle:"Keep matched rows").isEnabled = !unique.isEmpty;a.addButton(withTitle:"Cancel")
                        a.fitAccessory(grid,relativeTo:self.window)
                        a.beginSheetModal(for:self.window){if $0 == .alertFirstButtonReturn{do{
                            let folder=self.scratch.appendingPathComponent(UUID().uuidString);try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
                            let url=folder.appendingPathComponent("Joined.csv"), rows=[t.fields+u.fields]+unique.map{$0+r[$0[x]]![0]}
                            let csv=rows.map{$0.map{"\""+$0.replacingOccurrences(of:"\"",with:"\"\"")+"\""}.joined(separator:",")}.joined(separator:"\n")
                            try csv.write(to:url,atomically:true,encoding:.utf8)
                            let f=self.include(url),receipt=folder.appendingPathComponent("Join.json")
                            let recipe:[String:Any]=["derived":f.id.uuidString,"left":left.id.uuidString,"right":right.id.uuidString,"leftTable":index,"rightTable":j,"leftColumn":x,"rightColumn":y,"match":"unique IDs only"]
                            try JSONSerialization.data(withJSONObject:recipe,options:.prettyPrinted).write(to:receipt);let origin=self.include(receipt);self.work.depend(f,on:[left,right,origin]);self.choose(f)
                        }catch{self.error(error)}}}
                    }}
                }
            }catch{self.error(error)}
        }
    }
}

final class WorkSlider:NSSlider {
    let change:(Double)->Void
    init(value:Double,min:Double,max:Double,change:@escaping(Double)->Void){
        self.change=change;super.init(frame:.zero);minValue=min;maxValue=max;doubleValue=value;isContinuous=true;target=self;action=#selector(move)
    }
    @objc private func move(){change(doubleValue)}
    required init?(coder:NSCoder){fatalError()}
}
final class LinkedProofScroll:NSScrollView {
    var onPan:(()->Void)?,onFocus:(()->Void)?,onZoom:((CGFloat)->Void)?
    private var lastOrigin:NSPoint?
    override func reflectScrolledClipView(_ c:NSClipView){
        super.reflectScrolledClipView(c)
        (documentView as? ProofImageView)?.updateDivider()
        if lastOrigin != c.bounds.origin{lastOrigin=c.bounds.origin;onPan?()}
    }
    override func magnify(with event:NSEvent){if let onZoom{onZoom(1+event.magnification)}else{super.magnify(with:event)}}
    override func scrollWheel(with event:NSEvent){onFocus?();super.scrollWheel(with:event)}
    func move(to origin:NSPoint){
        let clip=contentView
        clip.scroll(to:clip.constrainBoundsRect(NSRect(origin:origin,size:clip.bounds.size)).origin)
        reflectScrolledClipView(clip)
    }
}
