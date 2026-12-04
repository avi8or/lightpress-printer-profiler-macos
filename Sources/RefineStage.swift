import AppKit

/// The parts of a printer's range Refine reports on and adds patches to. A recipe belongs to the first region
/// that claims it, so the page's counts add up to the chart.
enum RefineRegion:String,CaseIterable {
    case shadows="Shadows",highlights="Highlights",neutrals="Neutrals",nearNeutrals="Near-neutrals"
    case reds="Reds",yellows="Yellows",greens="Greens",cyans="Cyans",blues="Blues",magentas="Magentas"

    /// `lab` is the profile's media-relative prediction for `rgb`, so paper white is L* 100 on every paper, and
    /// `black` its prediction for device black, where this paper's range ends. Measured Lab is not used: a region
    /// must be the same for a recipe already printed and one only proposed.
    init(rgb:[Double],lab:Lab,black:Double) {
        let chroma=hypot(lab.a,lab.b),range=100-black
        if lab.l<black+0.2*range {self = .shadows}
        else if lab.l>100-0.1*range,chroma<15 {self = .highlights}
        else if chroma<5 {self = .neutrals}
        else if chroma<15 {self = .nearNeutrals}
        else {
            let high=rgb.max() ?? 0,span=high-(rgb.min() ?? 0)
            var hue=0.0
            if span>0 {hue=high==rgb[0] ? (rgb[1]-rgb[2])/span:high==rgb[1] ? (rgb[2]-rgb[0])/span+2:(rgb[0]-rgb[1])/span+4}
            self=[.reds,.yellows,.greens,.cyans,.blues,.magentas][Int((hue<0 ? hue+6:hue).rounded())%6]
        }
    }
}

/// How well a profile predicts readings in each region, and how many fitted patches each region already has.
struct RefineEvidence {
    struct Row {
        let region:RefineRegion,fitted:Int,count:Int
        /// Left out below `medianFloor` readings, and the 95th percentile below `percentileFloor`, where they would be noise.
        let median:Double?,p95:Double?
    }
    static let medianFloor=5,percentileFloor=20
    let rows:[Row]
    /// Whether the errors come from readings the fit never saw. Otherwise they are the fit's own residuals, which
    /// show noise and smoothing and cannot show a gap.
    let unseen:Bool
    let overall:Double?
    /// The fit's own median error, whichever readings the rows show.
    let fitted:Double
    /// Median difference between readings of one recipe, over the recipes read more than once.
    let spread:Double?,repeated:Int
    /// How many unseen readings are same-sheet holdouts of a print the fit used; the rest are separately printed checks.
    let heldBack:Int
    /// The light and observer the profile was built for, under which the readings were taken.
    var basis:ProfileBasis = .standard

    init(fitted:[(RefineRegion,Double)],unseen readings:[(RefineRegion,Double)],repeats:[Double],heldBack:Int=0) {
        func median(_ values:[Double])->Double? {
            let sorted=values.sorted()
            return sorted.isEmpty ? nil:(sorted[(sorted.count-1)/2]+sorted[sorted.count/2])/2
        }
        unseen = !readings.isEmpty
        let errors=Dictionary(grouping:unseen ? readings:fitted,by:{$0.0}).mapValues{$0.map(\.1).sorted()}
        let known=Dictionary(grouping:fitted,by:{$0.0}).mapValues(\.count)
        rows=RefineRegion.allCases.map{region in
            let values=errors[region] ?? []
            return Row(region:region,fitted:known[region] ?? 0,count:values.count,median:values.count<Self.medianFloor ? nil:median(values),
                       p95:values.count<Self.percentileFloor ? nil:values[Int(ceil(0.95*Double(values.count)))-1])
        }
        overall=median((unseen ? readings:fitted).map(\.1));self.fitted=median(fitted.map(\.1)) ?? 0
        spread=median(repeats);repeated=repeats.count;self.heldBack=heldBack
    }

}

extension SupplementalTarget {
    /// A characterization round that adds recipes inside chosen regions, spread away from each other and from what
    /// the fit already has there, with shared controls and optional recipes held back as a fresh check.
    /// `predict` is the profile's media-relative Lab for device recipes.
    static func regional(counts:[RefineRegion:Int],controls:Int,checks:Int,fit:[[Double]],avoiding:[[Double]],fitControls:[[Double]],
                         encoding:TargetEncoding,seed:Int,profileSHA256:String?,fitSHA256:String?,
                         predict:([[Double]])throws->[Lab])throws->Self {
        let wanted=counts.filter{$0.value>0}
        guard !wanted.isEmpty,wanted.values.reduce(0,+)<=2000,(0...1000).contains(checks) else{throw WorkError("Add 1–2,000 patches in at least one region.")}
        // A round with no control cannot be compared with the print it is merged into.
        guard (1...100).contains(controls) else{throw WorkError("Keep 1–100 shared controls so the new print can be compared with the original.")}
        var unique=Set<Int>()
        let familiar=fitControls.compactMap(encoding.reproducible).filter{unique.insert(encoding.key($0)).inserted}
        guard controls<=familiar.count else{throw WorkError("Only \(familiar.count) fitted recipes can be repeated as shared controls at this raster depth. Choose fewer controls or a 16-bit raster.")}
        // Paper white and full black are controls, never additions: they are already the best-measured recipes.
        var occupied=Set((fit+avoiding+[[0,0,0],[1,1,1]]).compactMap(encoding.reproducible).map(encoding.key))
        let black=try predict([[0,0,0]])[0].l
        var known=[RefineRegion:[Lab]]()
        let printed=fit.compactMap(encoding.reproducible)
        for (rgb,lab) in zip(printed,try predict(printed)) {
            let region=RefineRegion(rgb:rgb,lab:lab,black:black)
            if wanted[region] != nil {known[region,default:[]].append(lab)}
        }
        var pools=[RefineRegion:[(rgb:[Double],lab:Lab)]](),cursor=0
        func next(_ count:Int)->[[Double]] {
            var batch=[[Double]]()
            // The same walk of the 24-bit cube the verification chart uses, so a seed fixes the chart.
            while batch.count<count && cursor<1<<24 {
                let v=encoding.delivered(validationCandidate((seed+cursor)&0xFFFFFF).map{Double($0)/255})
                cursor+=1
                if occupied.insert(encoding.key(v)).inserted {batch.append(v)}
            }
            return batch
        }
        // Each region draws from eight times what it needs, enough to space its patches without walking the cube.
        while cursor<1<<18,wanted.contains(where:{(pools[$0.key]?.count ?? 0)<$0.value*8}) {
            let batch=next(4096)
            for (rgb,lab) in zip(batch,try predict(batch)) {
                let region=RefineRegion(rgb:rgb,lab:lab,black:black)
                if let goal=wanted[region],(pools[region]?.count ?? 0)<goal*8 {pools[region,default:[]].append((rgb,lab))}
                else {occupied.remove(encoding.key(rgb))}
            }
        }
        var patches=[Impression]()
        for region in RefineRegion.allCases {
            guard let count=wanted[region] else{continue}
            let pool=pools[region] ?? []
            guard pool.count>=count else{throw WorkError("Only \(pool.count) unprinted recipes fall in \(region.rawValue). Add fewer patches there.")}
            var nearest=pool.map{candidate in known[region]?.map{candidate.lab.distance($0)}.min() ?? .infinity}
            for _ in 0..<count {
                let pick=nearest.indices.max{nearest[$0]<nearest[$1]}!
                patches.append(Impression(rgb:pool[pick].rgb,role:"build"))
                for i in pool.indices {nearest[i]=min(nearest[i],pool[i].lab.distance(pool[pick].lab))}
                nearest[pick] = -1
            }
        }
        let fresh=next(checks)
        guard fresh.count==checks else{throw WorkError("Cannot find more unprinted check colors at this precision.")}
        patches += fresh.map{Impression(rgb:$0,role:"validation")}
        var shared=[Int]()
        func gap(_ i:Int,_ anchor:Double)->Double {familiar[i].map{abs($0-anchor)}.reduce(0,+)}
        for anchor in [1.0,0.0,0.5] where shared.count<controls {
            shared.append(familiar.indices.filter{!shared.contains($0)}.min{gap($0,anchor)<gap($1,anchor)}!)
        }
        let rest=familiar.indices.filter{!shared.contains($0)},more=controls-shared.count
        for k in 0..<more {shared.append(rest[k*rest.count/more])}
        patches += shared.map{Impression(rgb:familiar[$0],role:"control")}
        return Self(purpose:.characterization,profileSHA256:profileSHA256,fitSHA256:fitSHA256,patches:patches)
    }
}

extension WorkInspector {
    /// A revision's errors by region: on readings its fit never saw when the record holds any, else on the fit.
    func refineEvidence(_ profile:WorkFile,retained:[(WorkFile,SavedCheck)]=[])throws->RefineEvidence {
        let icc=try self.profile(profile),receipt=work.record.candidateFits?[profile.id.uuidString]
        guard let fitted=file(receipt?.actual ?? work.record.buildInputs[profile.id.uuidString]),let table=try tableList(fitted).first,
              let map=ColumnMap.standard(table),map.device.count==3 else{throw WorkError("This revision's fitted measurements are not kept with it.")}
        let black=try icc.predict([0,0,0])[0].l
        func check(_ measured:(table:WorkTable,mapping:ColumnMap,basis:ProfileBasis),_ precision:PatchPrecision)throws->[(row:ProfileCheck.Row,region:RefineRegion,key:[Int])] {
            let samples=try measured.mapping.samples(measured.table),recipes=samples.map{$0.rgb.map(precision.delivered)}
            let places=try icc.predict(recipes.flatMap{$0}.map(Float.init))
            return try ProfileCheck(icc,table:measured.table,mapping:measured.mapping,precision:precision,basis:measured.basis).rows.map{row in
                let lab=samples[row.index].lab
                return (row,RefineRegion(rgb:recipes[row.index],lab:places[row.index],black:black),
                        precision.recipe(samples[row.index].rgb)+[lab.l,lab.a,lab.b].map{Int(($0*10_000).rounded())})
            }
        }
        let fit=try check(work.measured(fitted,table:table,index:0,mapping:map,for:profile),receipt?.precision ?? PatchPrecision())
        // Repeats come from the sheet the build started from: averaging leaves the fit one row per recipe, and a
        // chart's reserved repeats are controls outside it. Each recipe counts once, by its largest difference.
        var sheet=fit
        if let receipt,let source=file(receipt.source),source.id != fitted.id,let t=try tableList(source).first,let m=ColumnMap.standard(t),m.device.count==3 {
            sheet=try check(work.measured(source,table:t,index:0,mapping:m,for:profile),receipt.precision)
        }
        let repeats=Dictionary(grouping:sheet.compactMap{item in item.row.variation.map{(Array(item.key.prefix(3)),$0)}},by:\.0).values.map{$0.map(\.1).max()!}
        var unseen=[(RefineRegion,Double)](),holdoutCounts=[[Int]:Int](),heldBack=0
        let retainedIDs=Set(retained.map{$0.0.id})
        var seenTables=Set<String>()
        let inputs=retained.map{($0.0,Optional($0.1))}+readings.filter{!retainedIDs.contains($0.id)}.map{($0,nil)}
        for (reading,saved) in inputs {
            let index=saved?.table ?? 0
            if reading.id==fitted.id && index==0 {continue}
            do {
                let tables=try tableList(reading)
                guard tables.indices.contains(index) else{throw WorkError("Missing table "+String(index+1))}
                let t=tables[index]
                guard !t.simulated else{continue}
                guard !t.explicitlyEmissive,let m=saved?.mapping ?? ColumnMap.standard(t),m.device.count==3 else{throw WorkError("No compatible reflective device mapping.")}
                let key=(reading.digest ?? reading.id.uuidString)+"/"+String(index)+"/"+String(describing:m)
                guard seenTables.insert(key).inserted else{continue}
                let evidence=try work.patchEvidence(profile:profile,icc:icc,evidence:reading,table:t,index:index,mapping:m,savedOrigin:saved?.origin)
                guard evidence.populations.contains(where:{[.fresh,.holdout].contains($0)}) else{continue}
                let measured=try work.measured(reading,table:t,index:index,mapping:m,for:profile)
                var counts=[[Int]:Int]()
                for item in try check(measured,evidence.precision) where [.holdout,.fresh].contains(evidence.populations[item.row.index]) {
                    if evidence.populations[item.row.index] == .holdout {
                        counts[item.key,default:0]+=1
                        if counts[item.key,default:0]<=holdoutCounts[item.key,default:0]{continue}
                    }
                    unseen.append((item.region,item.row.error))
                    if evidence.populations[item.row.index] == .holdout {heldBack+=1}
                }
                holdoutCounts.merge(counts,uniquingKeysWith:max)
            }catch{if saved != nil {work.problems.append(reading.name+" · table "+String(index+1)+" · "+error.localizedDescription)}}
        }
        var result=RefineEvidence(fitted:fit.map{($0.region,$0.row.error)},unseen:unseen,repeats:repeats,heldBack:heldBack)
        result.basis=work.basis(of:profile);return result
    }
}

/// A text field that reports each change as it is typed.
final class LiveTextField:NSTextField {
    var changed:((String)->Void)?
    override func textDidChange(_ notification:Notification){super.textDidChange(notification);changed?(stringValue)}
}

/// A whole number with a stepper.
final class CountField:NSStackView {
    private let field=LiveTextField(),stepper=NSStepper()
    var changed:((Int)->Void)?
    var value:Int {
        get{stepper.integerValue}
        set{stepper.integerValue=newValue;field.integerValue=stepper.integerValue}
    }
    init(_ value:Int,min:Int=0,max:Int,label:String) {
        super.init(frame:.zero)
        orientation = .horizontal;spacing=4
        stepper.minValue=Double(min);stepper.maxValue=Double(max);stepper.valueWraps=false
        field.alignment = .right;field.widthAnchor.constraint(equalToConstant:52).isActive=true
        let whole=NumberFormatter();whole.allowsFloats=false;whole.minimum=min as NSNumber;whole.maximum=max as NSNumber
        field.formatter=whole
        for control in [field,stepper] as [NSControl] {control.target=self;control.action=#selector(edited(_:));control.setAccessibilityLabel(label);addArrangedSubview(control)}
        // A count counts as soon as it is typed: a command clicked next must not act on the number before it.
        field.changed={[weak self] text in
            guard let self,let typed=Int(text.trimmingCharacters(in:.whitespaces)) else{return}
            self.stepper.integerValue=typed;self.changed?(self.stepper.integerValue)
        }
        self.value=value
    }
    required init?(coder:NSCoder){fatalError("Programmatic view")}
    @objc private func edited(_ sender:NSControl){value=sender.integerValue;changed?(value)}
}

/// The Refine page's table: each region's fitted patches and error, and how many patches to add there. A fixed
/// grid, not a scrolling table, so every row is on the page at once.
final class RefineRegionGrid:NSStackView {
    private(set) var counts=[RefineRegion:CountField]()
    let controls:CountField,checks:CountField
    private let total=label("",13,.medium)
    var changed:(()->Void)?
    var additions:[RefineRegion:Int] {counts.mapValues(\.value).filter{$0.value>0}}

    init(_ evidence:RefineEvidence,adding:[RefineRegion:Int],controls shared:Int,checks fresh:Int) {
        controls=CountField(shared,min:1,max:100,label:"Shared controls");checks=CountField(fresh,max:1000,label:"Fresh check patches")
        super.init(frame:.zero)
        orientation = .vertical;alignment = .leading;spacing=10
        func heading(_ text:String)->NSTextField {let field=label(text,11,.medium);field.textColor = .secondaryLabelColor;return field}
        func figure(_ value:Double?,floor:Int)->NSTextField {
            let field=label(value.map{String(format:"%.2f",$0)} ?? "–");field.font = .monospacedDigitSystemFont(ofSize:13,weight:.regular)
            if value==nil {field.textColor = .tertiaryLabelColor;field.toolTip="Fewer than \(floor) readings";field.setAccessibilityLabel(field.toolTip)}
            return field
        }
        // On the fit's own errors the readings are the fitted patches, so their count is not shown twice.
        var cells:[[NSView]]=[[heading("Region"),heading("Fitted")]+(evidence.unseen ? [heading("Unseen")]:[])+[heading("Median ΔE00"),heading("95th"),heading("Add")]]
        for row in evidence.rows {
            let add=CountField(adding[row.region] ?? 0,max:500,label:"Patches to add in "+row.region.rawValue)
            add.changed={[weak self] _ in self?.refresh()}
            counts[row.region]=add
            cells.append([label(row.region.rawValue),label(String(row.fitted))]+(evidence.unseen ? [label(String(row.count))]:[])+[figure(row.median,floor:RefineEvidence.medianFloor),figure(row.p95,floor:RefineEvidence.percentileFloor),add])
        }
        let grid=NSGridView(views:cells)
        grid.rowSpacing=5;grid.columnSpacing=18
        // Kept to its columns' own widths: stretched to match a longer row below, it would open a gap between two of them.
        grid.setContentHuggingPriority(.required,for:.horizontal)
        // Figures fill their column and align right within it, so they line up whatever width the column is given.
        for column in 1..<grid.numberOfColumns-1 {
            grid.column(at:column).xPlacement = .fill
            for row in 0..<grid.numberOfRows {(grid.cell(atColumnIndex:column,rowIndex:row).contentView as? NSTextField)?.alignment = .right}
        }
        grid.setAccessibilityLabel("Regions")
        for field in [controls,checks] {field.changed={[weak self] _ in self?.refresh()}}
        let extras=NSStackView(views:[label("Shared controls"),controls,label("Fresh check patches"),checks])
        extras.orientation = .horizontal;extras.spacing=8;extras.setCustomSpacing(20,after:controls)
        let guidance=NSTextField(wrappingLabelWithString:WorkflowHelp.refine.text)
        guidance.font = .preferredFont(forTextStyle:.callout);guidance.preferredMaxLayoutWidth=440
        for part in [grid,extras,guidance,total] as [NSView] {addArrangedSubview(part)}
        refresh()
    }
    required init?(coder:NSCoder){fatalError("Programmatic view")}
    private func refresh(){
        let new=additions.values.reduce(0,+)
        total.stringValue=new==0 ? "No patches to add yet.":"\(new) new \(new==1 ? "patch":"patches") · \(new+controls.value+checks.value) on the chart"
        changed?()
    }
}
