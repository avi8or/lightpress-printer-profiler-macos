import AppKit
import UniformTypeIdentifiers

extension SpotReadState {
    /// The words and colors of the page's top band.
    struct Display:Equatable {
        var tone=ScanProgress.Tone.accent,title="",hint="",values=""
        var earlier:Lab?,now:Lab?
        /// The color on the left is one the person asked for, not an earlier reading.
        var wanted=false
        /// The one command the moment calls for, and whether it can be given yet.
        var primary="Read",primaryEnabled=true
    }
    private static func figures(_ label:String,_ values:[Double])->String {
        label.padding(toLength:8,withPad:" ",startingAt:0)+values.map{String(format:"%7.1f",$0)}.joined()
    }
    /// `requested` is the condition chosen on the page, which takes effect only when the instrument reconnects.
    func display(requested:String)->Display {
        var shown=Display()
        func result() {
            guard let sample=current else{return}
            let used=sample.used.count,left=sample.readings.count-used
            // A sample with every reading left out has no figures of its own; none of its readings' are shown in its place.
            guard let lab=sample.lab else{
                shown.title=sample.name+": no reading in use"
                shown.hint="\(left) reading"+(left==1 ? "":"s")+" taken, \(left) left out.";return
            }
            shown.now=lab;shown.earlier=sample.patch?.lab;shown.wanted=sample.patch?.wanted==true
            if let patch=sample.patch,let difference=sample.difference {
                shown.title=String(format:"%@ differs by %.1f ΔE00",patch.name,difference)
                let chroma=hypot(lab.a,lab.b)-hypot(patch.lab.a,patch.lab.b)
                // A change that rounds to nothing is written as 0.0, never as −0.0.
                func signed(_ value:Double)->String {abs(value)<0.05 ? "0.0":String(format:"%+.1f",value)}
                let side=patch.wanted ? "Wanted":"Earlier"
                shown.hint=side+" on the left, now on the right. L* "+signed(lab.l-patch.lab.l)+", chroma "+signed(chroma)+"."
                // A wanted color or a chart read under another condition than this reading: both are stated beside their figures.
                let earlier=sample.readings.last?.referenceCondition ?? patch.condition
                if patch.suppliedByArtist==true,let earlier {shown.hint += " Artist supplied the reference condition "+earlier+"."}
                let read=sample.readings.last?.condition,across=earlier.flatMap{was in read.flatMap{$0==was ? nil:(was:was,now:$0)}}
                shown.values=Self.figures(side,[patch.lab.l,patch.lab.a,patch.lab.b])+(across.map{"  "+$0.was} ?? "")+"\n"+Self.figures("Now",[lab.l,lab.a,lab.b])+(across.map{"  "+$0.now} ?? "")
            }else{
                shown.title=used>1 ? "\(sample.name): average of \(used)":sample.name
                var hue=atan2(lab.b,lab.a)*180 / .pi;if hue<0 {hue+=360}
                shown.values=Self.figures("L*a*b*",[lab.l,lab.a,lab.b])+"\n"+Self.figures("L C h",[lab.l,hypot(lab.a,lab.b),hue])
                if used==1,let xyz=sample.used.first?.xyz {shown.values+="\n"+Self.figures("XYZ",xyz)}
            }
            var notes=[String]()
            if sample.readings.count>1 {notes.append("\(sample.readings.count) readings taken"+(left>0 ? ", \(left) left out.":"."))}
            if let spread=sample.spread {notes.append(String(format:"Spread: %.1f ΔE00 average, %.1f at most.",spread.average,spread.most))}
            if sample.patch==nil,sample.readings.count<perSample {notes.append("Reading \(sample.readings.count) of \(perSample): move the instrument and read again.")}
            if !notes.isEmpty {shown.hint=(shown.hint.isEmpty ? "":shown.hint+" ")+notes.joined(separator:" ")}
        }
        func ask() {
            if let target,last?.patch != target {
                shown.title=(target.wanted ? "Read the color to compare with ":"Read patch ")+target.name;shown.earlier=target.lab;shown.wanted=target.wanted
                shown.hint=String(format:target.wanted ? "Wanted: L* %.1f  a* %.1f  b* %.1f.":"It was L* %.1f  a* %.1f  b* %.1f in the earlier readings.",target.lab.l,target.lab.a,target.lab.b)
            }else if last != nil {result()}
            else {
                shown.title=reference==nil ? "Read a color":reference?.wanted==true ? "Click the wanted color to compare with":"Click the patch you are about to read"
                shown.hint="Hold the instrument flat on the spot, then press Read, Space or the instrument’s button."
            }
        }
        switch waiting {
        case .disconnected:
            shown.title="Connect an instrument";shown.primary="Connect"
            shown.hint="Say what you are measuring first: the condition is fixed while the instrument is connected."
        case .working:
            shown.primaryEnabled=false
            if !heard && readings.isEmpty {shown.title="Connecting to the instrument…"} else {ask()}
        case .calibrate(let instruction):
            shown.primary="Continue"
            if instruction.contains("white reference") {
                shown.title="Place the instrument on its white tile"
                let serial=instruction.range(of:"S/N ").map{"Tile S/N "+instruction[$0.upperBound...].prefix{!$0.isWhitespace && $0 != ","}+". "} ?? ""
                shown.hint=serial+"Then press Continue."
            }else{shown.title="Calibrate the instrument";shown.hint=instruction+". Then press Continue."}
        case .ready:
            if requested != condition {
                shown.tone = .warning;shown.primary="Reconnect";shown.title="Reconnect to use \(requested)?"
                shown.hint="Reconnecting applies the new condition and asks for calibration again. Readings so far stay, marked \(condition)."
            }else{ask()}
        case .problem(let problem):
            let words=problem.guidance
            shown.tone = .danger;shown.title=words.title;shown.hint=words.advice
        case .unknown:
            shown.tone = .warning;shown.primaryEnabled=false
            shown.title="The instrument is asking something";shown.hint="Its question is in the console. Answer it there."
        }
        return shown
    }
    /// What has been read, in a line.
    var summary:String {
        guard !readings.isEmpty else{return "No readings yet."}
        if let comparison {
            // Counted as what they are: patches of a chart, wanted colors, or each when both were read against.
            let colours=samples.filter{$0.difference != nil && $0.patch?.wanted==true}.count,patches=comparison.count-colours
            let counted=[patches==0 ? nil:patches==1 ? "1 patch":"\(patches) patches",colours==0 ? nil:colours==1 ? "1 color":"\(colours) colors"].compactMap{$0}.joined(separator:" and ")
            var line=String(format:"%@ checked · average %.1f ΔE00 · largest %.1f (%@)",counted,comparison.mean,comparison.largest.value,comparison.largest.name)
            // The spread belongs to one chart, so it is given only when every patch counted was read against that chart.
            if let reference,let spread=reference.repeatSpread,self.comparison(reference:reference.key)?.count==comparison.count {line+=String(format:" · the chart’s own repeat readings varied by %.1f",spread)}
            return line
        }
        let count=samples.count,left=readings.filter{!$0.used}.count
        return (count==1 ? "1 sample":"\(count) samples")+" · "+(readings.count==1 ? "1 reading":"\(readings.count) readings kept")+(left>0 ? " · \(left) left out of averages":"")
    }
}

/// The latest color, and beside it the earlier reading of the same patch when there is one to compare.
final class SpotSwatchView:NSView {
    private var earlier:Lab?,now:Lab?,tone=NSColor.controlAccentColor
    private static func color(_ lab:Lab?)->NSColor? {lab.flatMap{TableColorSpace.lab(.d50).color([$0.l,$0.a,$0.b])}}
    override func draw(_ dirtyRect:NSRect) {
        let frame=bounds.insetBy(dx:0.5,dy:0.5),shape=NSBezierPath(roundedRect:frame,xRadius:10,yRadius:10)
        NSGraphicsContext.saveGraphicsState();shape.addClip()
        let halves=[Self.color(earlier),Self.color(now)]
        if earlier==nil,let only=halves[1] {only.setFill();bounds.fill()}
        else if earlier != nil {
            for (index,color) in halves.enumerated() {
                (color ?? .quaternaryLabelColor).setFill()
                NSRect(x:bounds.minX+CGFloat(index)*bounds.width/2,y:bounds.minY,width:bounds.width/2,height:bounds.height).fill()
            }
        }else if let image=NSImage(systemSymbolName:"scope",accessibilityDescription:nil)?.withSymbolConfiguration(.init(pointSize:44,weight:.regular).applying(.init(paletteColors:[tone]))) {
            image.draw(in:NSRect(x:bounds.midX-image.size.width/2,y:bounds.midY-image.size.height/2,width:image.size.width,height:image.size.height))
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor.separatorColor.setStroke();shape.lineWidth=1;shape.stroke()
    }
    func show(earlier:Lab?,now:Lab?,tone:NSColor,wanted:Bool=false) {
        self.earlier=earlier;self.now=now;self.tone=tone;needsDisplay=true
        setAccessibilityElement(true);setAccessibilityRole(.image)
        let left=wanted ? "Wanted color":"Earlier reading"
        setAccessibilityLabel(now==nil ? (earlier==nil ? "No color read":left):earlier==nil ? "Color read":left+" and color read")
    }
}

/// The reference's patches as they lie on its chart, to say which one the next reading is of.
final class SpotChartView:NSView {
    private(set) var rows=[(name:String,patches:[SpotReference.Patch])]()
    private(set) var frames=[String:NSRect]()
    var selected:String? {didSet {needsDisplay=true}}
    var done=Set<String>() {didSet {needsDisplay=true}}
    var onPick:((SpotReference.Patch)->Void)?
    /// Where key presses go after a click, so the page's keys keep working.
    weak var keys:NSView?
    override var isFlipped:Bool{true}
    private let gutter:CGFloat=30,cell:CGFloat=20
    /// Wanted colors have no place on a sheet: they are listed one to a row, each beside its name and values.
    private var listed=false
    /// One patch as VoiceOver meets it: a button that chooses the patch, placed where the patch is drawn now.
    private final class PatchElement:NSAccessibilityElement {
        weak var chart:SpotChartView?
        var patch:SpotReference.Patch?
        override func accessibilityFrame()->NSRect {
            guard let chart,let patch,let frame=chart.frames[patch.name],let window=chart.window else{return .zero}
            return window.convertToScreen(chart.convert(frame,to:nil))
        }
        // Said afresh each time, so a patch that has been read or is the one chosen is heard as such.
        override func accessibilityLabel()->String? {
            guard let chart,let patch else{return nil}
            return String(format:patch.wanted ? "%@, wanted L* %.1f, a* %.1f, b* %.1f":"Patch %@, earlier L* %.1f, a* %.1f, b* %.1f",patch.name,patch.lab.l,patch.lab.a,patch.lab.b)+(patch.condition.map{(patch.suppliedByArtist==true ? ", supplied by artist as ":", read as ")+$0} ?? "")+(patch.place.map{", patch "+$0} ?? "")+(chart.done.contains(patch.name) ? ", read":"")
        }
        override func isAccessibilitySelected()->Bool {chart != nil && chart?.selected==patch?.name}
        override func accessibilityPerformPress()->Bool {
            guard let chart,let patch else{return false}
            chart.onPick?(patch);return true
        }
    }
    private var elements=[NSAccessibilityElement]()
    override func accessibilityChildren()->[Any]? {elements}
    /// The patch one step from the chosen one, along its strip or across to the next; the first patch when none is chosen.
    func neighbour(of name:String?,across:Int,down:Int)->SpotReference.Patch? {
        guard let name,let strip=rows.firstIndex(where:{$0.patches.contains{$0.name==name}}),let place=rows[strip].patches.firstIndex(where:{$0.name==name}) else{return rows.first?.patches.first}
        let row=rows[min(rows.count-1,max(0,strip+down))].patches
        return row[min(row.count-1,max(0,place+across))]
    }
    func reveal(_ name:String) {if let frame=frames[name] {scrollToVisible(frame.insetBy(dx:-4,dy:-4))}}

    func show(_ reference:SpotReference?) {
        rows=[];listed=reference?.wanted==true
        let patches=reference?.patches ?? [],places=patches.map{$0.location.flatMap(ScanChart.place)}
        if listed {rows=patches.map{("",[$0])}}
        else if !patches.isEmpty,!places.contains(where:{$0==nil}) {
            // Readings are stored in patch order, not sheet order: a strip is the patches whose places share a row,
            // laid out by patch, with the rows in the order the instrument reads them.
            let strips=Dictionary(grouping:patches.indices){places[$0]!.row}
            rows=ScanChart.ordered(Array(strips.keys)).map{name in (name,strips[name]!.sorted{places[$0]!.patch<places[$1]!.patch}.map{patches[$0]})}
        }else{
            // Readings without places, or with any place that does not decode, wrap in the order they were stored.
            for (index,patch) in patches.enumerated() {
                if index%20==0 {rows.append((String(index/20+1),[patch]))} else {rows[rows.count-1].patches.append(patch)}
            }
        }
        selected=nil;done=[];needsLayout=true;needsDisplay=true
        setAccessibilityElement(true);setAccessibilityRole(.group)
        setAccessibilityLabel(reference.map{listed ? $0.name:"Chart of "+$0.name} ?? "Chart")
        elements=rows.flatMap(\.patches).map{patch in
            let element=PatchElement();element.chart=self;element.patch=patch
            element.setAccessibilityRole(.button);element.setAccessibilityParent(self)
            return element
        }
    }
    func layout(width:CGFloat) {
        let columns=CGFloat(max(1,rows.map(\.patches.count).max() ?? 1)),step=min(28,max(8,(width-gutter-12)/columns))
        frames=[:]
        for (r,row) in rows.enumerated() {
            for (c,patch) in row.patches.enumerated() {
                frames[patch.name]=NSRect(x:(listed ? 6:gutter)+CGFloat(c)*step,y:6+CGFloat(r)*cell,width:step-2,height:cell-2)
            }
        }
        setFrameSize(NSSize(width:max(width,(listed ? 6:gutter)+columns*step+12),height:12+CGFloat(rows.count)*cell))
    }
    func patch(at point:NSPoint)->SpotReference.Patch? {
        // A listed color is chosen anywhere along its row, its name included.
        rows.lazy.flatMap(\.patches).first{frames[$0.name].map{self.listed ? NSRect(x:0,y:$0.minY,width:self.bounds.width,height:$0.height):$0}?.contains(point)==true}
    }
    override func mouseDown(with event:NSEvent) {
        if let patch=patch(at:convert(event.locationInWindow,from:nil)) {onPick?(patch)}
        if let keys {window?.makeFirstResponder(keys)}
    }
    override func draw(_ dirtyRect:NSRect) {
        let names:[NSAttributedString.Key:Any]=[.font:NSFont.systemFont(ofSize:11),.foregroundColor:NSColor.secondaryLabelColor]
        for (r,row) in rows.enumerated() {
            let y=6+CGFloat(r)*cell
            guard dirtyRect.intersects(NSRect(x:0,y:y,width:bounds.width,height:cell)) else{continue}
            (row.name as NSString).draw(at:NSPoint(x:4,y:y+2),withAttributes:names)
            for patch in row.patches {
                guard let frame=frames[patch.name] else{continue}
                (TableColorSpace.lab(.d50).color([patch.lab.l,patch.lab.a,patch.lab.b]) ?? .quaternaryLabelColor).setFill();frame.fill()
                if done.contains(patch.name) {
                    let mark=NSAttributedString(string:"✓",attributes:[.font:NSFont.systemFont(ofSize:11,weight:.bold),.foregroundColor:patch.lab.l>55 ? NSColor.black:NSColor.white])
                    mark.draw(at:NSPoint(x:frame.midX-mark.size().width/2,y:frame.midY-mark.size().height/2))
                }
                if listed {
                    let words=NSMutableAttributedString(string:patch.name+"   ",attributes:[.font:NSFont.systemFont(ofSize:12),.foregroundColor:NSColor.labelColor])
                    words.append(NSAttributedString(string:String(format:"L* %.1f  a* %.1f  b* %.1f",patch.lab.l,patch.lab.a,patch.lab.b)+(patch.condition.map{"  ·  read as "+$0} ?? "")+(patch.place.map{"  ·  patch "+$0} ?? ""),attributes:names))
                    words.draw(at:NSPoint(x:frame.maxX+8,y:y+1))
                }
            }
        }
        if let selected,let frame=frames[selected] {
            let ring=NSBezierPath(rect:frame.insetBy(dx:-2,dy:-2));ring.lineWidth=2.5
            NSColor.controlAccentColor.setStroke();ring.stroke()
        }
    }
}

/// Spot Read: one color at a time from the instrument, shown as it is read, averaged over a sample when
/// asked, and compared with the earlier reading of the same patch when a chart's readings are chosen.
final class SpotReadPage:NSObject,NSTableViewDataSource,NSTableViewDelegate {
    static let unrecordedCondition="These readings do not record their condition. A comparison holds only between readings made under the same one."
    /// A set of earlier readings on offer, loaded only when chosen.
    typealias Source=(name:String,load:()throws->SpotReference)
    /// A project holding several sets of chart readings with none chosen: its sets, so one is picked here.
    struct Undecided:Error {let message:String,sets:[Source]}
    let view=ScanPageView()
    let swatch=SpotSwatchView(),title=NSTextField(wrappingLabelWithString:""),hint=NSTextField(wrappingLabelWithString:""),values=label("",13)
    let chartView=SpotChartView(),chartScroll=NSScrollView(),chartNote=label("",12),table=SortableDataTable(),result=label("",13)
    let referenceMenu=NSPopUpButton(frame:.zero,pullsDown:false),referenceNote=label("",12)
    let brighteners=NSPopUpButton(frame:.zero,pullsDown:false),texture=NSPopUpButton(frame:.zero,pullsDown:false)
    let conditionMenu=NSPopUpButton(frame:.zero,pullsDown:false),perSampleMenu=NSPopUpButton(frame:.zero,pullsDown:false)
    let conditionNote=NSTextField(wrappingLabelWithString:""),averagingNote=NSTextField(wrappingLabelWithString:""),instrumentNote=NSTextField(wrappingLabelWithString:"")
    let console=InstrumentConsole(windowTitle:"Spot Read Console")
    private(set) lazy var primary=WorkButton("Connect"){[weak self] in self?.runPrimary()}
    private(set) lazy var calibrate=WorkButton("Calibrate"){[weak self] in self?.session?.calibrate()}
    private(set) lazy var newSample=WorkButton("New Sample"){[weak self] in self?.change{$0.newSample()}}
    private(set) lazy var export=WorkButton("Export…"){[weak self] in self?.askExport()}
    private(set) lazy var saveCheck=WorkButton("Save to Project"){[weak self] in self?.saveToProject()}
    private(set) lazy var disconnect=WorkButton("Disconnect"){[weak self] in self?.endSession()}
    private(set) lazy var closest=WorkButton("Find Closest Patch"){[weak self] in self?.change{$0.assignClosest()}}
    private(set) lazy var addWanted=WorkButton("Add Wanted Color…"){[weak self] in self?.askWanted()}
    private(set) lazy var editWanted=WorkButton("Edit Wanted Color…"){[weak self] in self?.askWanted(editing:true)}
    private(set) lazy var newChart=WorkButton("New Chart from Wanted Colors…"){[weak self] in self?.askChart()}
    let chartBox=NSView()
    private var chartHeight:NSLayoutConstraint!,chartMost:NSLayoutConstraint!,chartLeast:NSLayoutConstraint!
    /// Settings scroll from their top when the page is too short for them all.
    private final class TopClipView:NSClipView {override var isFlipped:Bool{true}}

    private(set) var session:SpotReadSession?
    /// The readings and settings while no instrument is connected. A session carries them while it runs.
    private var idle=SpotReadState()
    var state:SpotReadState {session?.state ?? idle}
    private(set) var surface=SpotSurface()
    /// The condition chosen on the page. It reaches the instrument when it next connects.
    private(set) var requested="M1"
    private var manualCondition:String?,manualCount=false
    /// The stand-in chosen in Settings, run in place of spotread from the next connection on.
    var simulated:SimulatedInstrument? {didSet {update()}}
    /// Runs in place of spotread with nothing said of it, for verification alone: the page then treats what it
    /// reads as measured, which is the only way to check what it does with real readings.
    var instrument:URL?
    let notice=SimulationNotice()
    var sources:()->[Source]={[]}
    /// The place in spotread's port list of the port chosen in Settings, or nil for the first listed.
    var port:()throws->Int?={nil}
    private(set) var wanted:WantedColors
    /// The sheet asking for a wanted color, while it is up.
    private(set) var wantedForm:WantedColorForm?
    /// The profiles a chart of the wanted colors can be printed through, and the sheet showing them through one.
    var chartProfiles:()->[CatalogProfile]={[]}
    private(set) var chartForm:WantedChartForm?
    /// The question asking which of a project's sets to compare with, while it is up.
    private(set) var choosing:(alert:NSAlert,sets:NSPopUpButton)?
    /// Lays out a chart of these colors through a profile, and gives the folder it was saved in.
    var layOutChart:((URL,[WantedChartRow],@escaping(URL)->Void)->Void)?
    /// The project that holds a chart of this digest, if any: a check against a printed chart of wanted colors is kept there.
    var chartOwner:((String)->UUID?)?
    /// The toolbar shows the primary command by name, so it is rebuilt when that name changes.
    var onCommands:(()->Void)?
    var onProgress:(()->Void)?
    /// Keeps a check with the project its earlier readings belong to, and returns where it was kept.
    var save:((SpotReference,String,(count:Int,mean:Double,largest:(name:String,value:Double)))throws->String)?
    private var saved:(note:String,readings:[SpotReading])?
    private var listed=[Source](),rows=[Row](),shownPrimary="",reconnecting=false,asked=false
    struct Row {var name="",earlier:Lab?,now:Lab?,difference:Double?,reading:Int?,used=true,average=false,member=false,wanted=false}

    init(wanted:WantedColors) {
        self.wanted=wanted
        super.init()
        build();update()
    }
    var isConnected:Bool {session != nil}
    var commands:[(button:NSButton,title:String,primary:Bool)] {
        [(calibrate,"Calibrate",false),(newSample,"New Sample",false),(export,"Export…",false),(saveCheck,"Save to Project",false),(disconnect,"Disconnect",false),(primary,primary.title,true)]
    }
    /// Commands kept to the Actions menu, so the toolbar holds what a reading session uses and fits the window.
    var menuCommands:[(button:NSButton,title:String)] {
        [(addWanted,"Add Wanted Color…"),(editWanted,"Edit Wanted Color…"),(newChart,"New Chart from Wanted Colors…")]
    }
    var subtitle:String {
        let state=state
        guard state.connected else{return state.readings.isEmpty ? (simulated==nil ? "No instrument connected":"Simulated instrument, not connected"):state.summary}
        let name=[state.instrumentName,state.serial.map{"S/N "+$0}].compactMap{$0}.joined(separator:" · ")
        return [state.simulated==nil ? nil:"Simulated",name.isEmpty ? nil:name,state.condition+" requested",state.perSample>1 ? "\(state.perSample) readings per sample":nil].compactMap{$0}.joined(separator:" · ")
    }

    // MARK: Layout
    private func build() {
        title.font = .systemFont(ofSize:22,weight:.semibold);title.maximumNumberOfLines=2
        hint.font = .systemFont(ofSize:14);hint.textColor = .secondaryLabelColor;hint.maximumNumberOfLines=3
        values.font = .monospacedSystemFont(ofSize:12,weight:.regular);values.maximumNumberOfLines=3;values.setAccessibilityLabel("Color values")
        for text in [title,hint,values] {text.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)}
        let words=workStack([title,hint,values],vertical:true);words.spacing=4;words.setHuggingPriority(.init(1),for:.horizontal)
        let band=workStack([swatch,words]);band.spacing=18;band.edgeInsets = .init(top:10,left:20,bottom:10,right:20)
        band.distribution = .fill;band.setAccessibilityLabel("Reading")

        chartScroll.documentView=chartView;chartScroll.hasVerticalScroller=true;chartScroll.hasHorizontalScroller=true;chartScroll.autohidesScrollers=true;chartScroll.borderType = .noBorder
        chartScroll.drawsBackground=false;chartScroll.postsFrameChangedNotifications=true
        NotificationCenter.default.addObserver(self,selector:#selector(chartResized),name:NSView.frameDidChangeNotification,object:chartScroll)
        chartView.onPick={[weak self] patch in self?.change{$0.target=patch}};chartView.keys=view
        chartNote.textColor = .secondaryLabelColor;chartNote.lineBreakMode = .byTruncatingTail
        chartNote.setContentCompressionResistancePriority(.defaultLow,for:.horizontal);chartNote.setContentHuggingPriority(.init(1),for:.horizontal)
        closest.controlSize = .small
        addWanted.toolTip="Name a color to compare readings with, by its L*a*b* values or from the latest reading"
        editWanted.toolTip="Rename, change or delete the wanted color chosen in the list"
        newChart.toolTip="Show the wanted colors through a profile, and make a chart of them to print and read"
        // The command sits in the strip above the chart, which does not scroll.
        let chartHead=workStack([chartNote,closest]);chartHead.edgeInsets = .init(top:8,left:20,bottom:4,right:20);chartHead.distribution = .fill
        for part in [chartHead,chartScroll] as [NSView] {part.translatesAutoresizingMaskIntoConstraints=false;chartBox.addSubview(part)}
        NSLayoutConstraint.activate([chartHead.topAnchor.constraint(equalTo:chartBox.topAnchor),chartHead.leadingAnchor.constraint(equalTo:chartBox.leadingAnchor),chartHead.trailingAnchor.constraint(equalTo:chartBox.trailingAnchor),
            chartScroll.topAnchor.constraint(equalTo:chartHead.bottomAnchor),chartScroll.leadingAnchor.constraint(equalTo:chartBox.leadingAnchor,constant:14),chartScroll.trailingAnchor.constraint(equalTo:chartBox.trailingAnchor,constant:-14),
            chartScroll.bottomAnchor.constraint(equalTo:chartBox.bottomAnchor,constant:-6)])
        chartBox.clipsToBounds=true
        // The chart has the height its strips need, and gives some of it up before the window is made to grow.
        chartHeight=chartBox.heightAnchor.constraint(equalToConstant:0);chartHeight.priority = .init(490)
        chartMost=chartBox.heightAnchor.constraint(lessThanOrEqualToConstant:0);chartLeast=chartBox.heightAnchor.constraint(greaterThanOrEqualToConstant:0)

        for (id,name,width) in [("name","Sample",130),("earlier","Earlier",52),("now","Now",40),("l","L*",48),("a","a*",48),("b","b*",48),("difference","ΔE00",50),("use","Use",34)] as [(String,String,CGFloat)] {
            let column=NSTableColumn(identifier:.init(id));column.title=name;column.width=width;column.minWidth=id=="name" ? 110:width
            // Only the name gives or takes room: figures and swatches keep their width.
            column.resizingMask=id=="name" ? .autoresizingMask:[]
            if ["l","a","b","difference"].contains(id) {column.headerCell.alignment = .right}
            table.addTableColumn(column);column.sortDescriptorPrototype=nil
        }
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle;table.style = .fullWidth;table.intercellSpacing=NSSize(width:6,height:2);table.rowHeight=24;table.usesAlternatingRowBackgroundColors=true
        table.delegate=self;table.dataSource=self;table.allowsEmptySelection=true;table.selectionHighlightStyle = .none
        // The list has nothing for the keyboard to do, and with the focus it would take half the arrow keys from the chart.
        table.refusesFirstResponder=true
        table.setAccessibilityLabel("Readings")
        let list=NSScrollView();list.documentView=table;list.hasVerticalScroller=true;list.autohidesScrollers=true;list.borderType = .noBorder

        referenceMenu.target=self;referenceMenu.action=#selector(chooseReference);referenceMenu.setAccessibilityLabel("Compare with")
        referenceNote.textColor = .secondaryLabelColor;referenceNote.lineBreakMode = .byTruncatingTail
        referenceNote.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        let compare=label("Compare with",13);compare.textColor = .secondaryLabelColor
        let subject=workStack([compare,referenceMenu,referenceNote]);subject.edgeInsets = .init(top:6,left:20,bottom:8,right:20)

        func menu(_ button:NSPopUpButton,_ titles:[String],_ name:String,_ action:Selector) {
            button.addItems(withTitles:titles);button.target=self;button.action=action;button.setAccessibilityLabel(name)
            button.setContentHuggingPriority(.defaultLow,for:.horizontal)
        }
        menu(brighteners,SpotSurface.Brighteners.allCases.map(\.title),"Optical brighteners",#selector(surfaceChanged))
        menu(texture,SpotSurface.Texture.allCases.map(\.title),"Texture",#selector(surfaceChanged))
        menu(conditionMenu,ChartAcquisition.modes.map(\.0),"Measurement condition",#selector(conditionChanged))
        menu(perSampleMenu,(1...8).map(String.init),"Readings per sample",#selector(perSampleChanged))
        // Left to validate itself, the menu would enable M3 again each time it opened.
        conditionMenu.autoenablesItems=false
        brighteners.selectItem(at:surface.brighteners.rawValue)
        for note in [conditionNote,averagingNote,instrumentNote] {
            note.font = .systemFont(ofSize:12);note.textColor = .secondaryLabelColor
            note.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        }
        func heading(_ text:String)->NSTextField {
            let made=label(text.uppercased(),11,.semibold);made.textColor = .secondaryLabelColor
            made.setAccessibilityRole(NSAccessibility.Role(rawValue:"AXHeading"));return made
        }
        func field(_ name:String,_ control:NSView)->NSStackView {
            let row=workStack([label(name,13),control]);row.distribution = .fill;return row
        }
        let settings:[NSView]=[heading("Surface"),field("Optical brighteners",brighteners),field("Texture",texture),
            heading("Condition"),conditionMenu,conditionNote,heading("Averaging"),field("Readings per sample",perSampleMenu),averagingNote,
            heading("Instrument"),instrumentNote]
        let panel=workStack(settings,vertical:true);panel.edgeInsets = .init(top:12,left:14,bottom:12,right:14);panel.spacing=6
        for mark in [3,6,9] {panel.setCustomSpacing(16,after:settings[mark-1])}
        for row in settings {row.widthAnchor.constraint(equalTo:panel.widthAnchor,constant:-28).isActive=true}
        panel.setAccessibilityLabel("Measurement settings")
        let settingsScroll=NSScrollView(),clip=TopClipView()
        clip.drawsBackground=false;settingsScroll.contentView=clip;settingsScroll.documentView=panel
        settingsScroll.hasVerticalScroller=true;settingsScroll.autohidesScrollers=true;settingsScroll.drawsBackground=false;settingsScroll.borderType = .noBorder
        panel.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([panel.topAnchor.constraint(equalTo:clip.topAnchor),panel.leadingAnchor.constraint(equalTo:clip.leadingAnchor),panel.widthAnchor.constraint(equalTo:clip.widthAnchor)])

        result.lineBreakMode = .byTruncatingTail;result.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        result.setAccessibilityLabel("Summary of readings")
        let resultBar=workStack([result]);resultBar.edgeInsets = .init(top:7,left:20,bottom:7,right:20)

        func rule(vertical:Bool=false)->NSBox{let line=NSBox();line.boxType = .separator;return line}
        let rules=(0..<6).map{_ in rule()},side=rule()
        let left:[NSView]=[band,rules[1],chartBox,rules[2],list]
        let parts:[NSView]=[notice,subject,rules[0]]+left+[rules[3],resultBar,rules[4],console.host,rules[5],console.bar,settingsScroll,side]
        for part in parts {part.translatesAutoresizingMaskIntoConstraints=false;view.addSubview(part)}
        var pins=[NSLayoutConstraint]()
        func chain(_ column:[NSView]) {for (above,below) in zip(column,column.dropFirst()) {pins.append(below.topAnchor.constraint(equalTo:above.bottomAnchor))}}
        chain([notice,subject,rules[0]]+left+[rules[3],resultBar,rules[4],console.host,rules[5],console.bar])
        for part in [notice,subject,rules[0],rules[3],resultBar,rules[4],console.host,rules[5],console.bar] as [NSView] {
            pins += [part.leadingAnchor.constraint(equalTo:view.leadingAnchor),part.trailingAnchor.constraint(equalTo:view.trailingAnchor)]
        }
        for part in left {pins += [part.leadingAnchor.constraint(equalTo:view.leadingAnchor),part.trailingAnchor.constraint(equalTo:side.leadingAnchor)]}
        let bandHeight=band.heightAnchor.constraint(equalToConstant:132)
        // The band keeps its height so the list does not jump as its words change; long advice may still grow it.
        bandHeight.priority = .init(749)
        pins += [notice.topAnchor.constraint(equalTo:view.topAnchor),console.bar.bottomAnchor.constraint(equalTo:view.bottomAnchor),
            bandHeight,band.heightAnchor.constraint(greaterThanOrEqualToConstant:132),chartHeight,chartMost,chartLeast,
            swatch.widthAnchor.constraint(equalToConstant:104),swatch.heightAnchor.constraint(equalToConstant:104),
            list.heightAnchor.constraint(greaterThanOrEqualToConstant:96),
            side.topAnchor.constraint(equalTo:rules[0].bottomAnchor),side.bottomAnchor.constraint(equalTo:rules[3].topAnchor),side.widthAnchor.constraint(equalToConstant:1),
            settingsScroll.leadingAnchor.constraint(equalTo:side.trailingAnchor),settingsScroll.trailingAnchor.constraint(equalTo:view.trailingAnchor),settingsScroll.widthAnchor.constraint(equalToConstant:260),
            settingsScroll.topAnchor.constraint(equalTo:rules[0].bottomAnchor),settingsScroll.bottomAnchor.constraint(equalTo:rules[3].topAnchor)]
        NSLayoutConstraint.activate(pins)
        list.setContentHuggingPriority(.init(1),for:.vertical);list.setContentCompressionResistancePriority(.init(1),for:.vertical)
        console.send={[weak self] in self?.session?.send($0)}
        // Only Space: spotread takes letters as commands of its own, so stray typing must not reach it.
        view.onKey={[weak self] event in
            guard let self else{return false}
            // The arrows choose the patch to read, as the patches lie on the chart, so no mouse is needed between readings.
            let moves:[UInt16:(across:Int,down:Int)]=[123:(-1,0),124:(1,0),125:(0,1),126:(0,-1)]
            if let move=moves[event.keyCode],self.state.reference != nil {
                if let next=self.chartView.neighbour(of:self.state.target?.name,across:move.across,down:move.down) {
                    self.change{$0.target=next};self.chartView.reveal(next.name)
                }
                return true
            }
            guard event.keyCode==49,self.primary.isEnabled,!event.isARepeat else{return false}
            self.runPrimary();return true
        }
        listSources()
    }
    @objc private func chartResized() {chartView.layout(width:chartScroll.contentSize.width)}

    // MARK: Showing the state
    private func change(_ change:(inout SpotReadState)->Void) {
        if let session {session.change(change)} else {change(&idle);update()}
    }
    func update() {
        let state=state,shown=state.display(requested:requested)
        swatch.show(earlier:shown.earlier,now:shown.now,tone:shown.tone.color,wanted:shown.wanted)
        title.stringValue=shown.title;title.textColor=shown.tone == .accent ? .labelColor:shown.tone.color
        hint.stringValue=shown.hint;hint.isHidden=shown.hint.isEmpty;values.stringValue=shown.values;values.isHidden=shown.values.isEmpty
        primary.title=shown.primary;primary.isEnabled=shown.primaryEnabled
        calibrate.isEnabled=state.waiting == .ready;disconnect.isEnabled=state.connected
        newSample.isEnabled=state.target==nil && !state.readings.isEmpty;export.isEnabled = !state.readings.isEmpty
        // Only a check against a project's own readings, or a printed chart of wanted colors a project holds, has a project to be kept with.
        // And only measured readings, on both sides, are kept: one from a stand-in would sit among a project's records as if real.
        // A stand-in's new readings are left out of the check; earlier readings from one keep no check at all.
        let standIn=state.reference.map{reference in state.readings.contains{$0.reference==reference.key && $0.simulated}}==true,madeUp=state.reference?.simulated==true
        saveCheck.isEnabled=state.reference.map{$0.project != nil && state.comparison(reference:$0.key) != nil && !$0.simulated} ?? false
        saveCheck.toolTip=madeUp ? "The earlier readings came from a simulated instrument: a check against them is not kept with a project"
            :standIn ? "Readings from a simulated instrument are not kept with a project"
            :state.reference.map{$0.wanted && !$0.wantedList}==true ? "Keep this check with the project that holds the chart":"Keep this check with the project whose readings it was compared with"
        // While connected the strip speaks of the session; otherwise of what the next connection will be.
        notice.text=state.connected ? state.simulated.map(SimulatedInstrument.notice):simulated?.notice
        // Any change to the readings, a tick included, makes the page differ from what was saved.
        if let saved,saved.readings != state.readings {self.saved=nil}

        let reference=state.reference,listing=reference?.wanted==true
        // A printed chart's colors are as they were when it was made: only the list itself is changed or charted.
        editWanted.isEnabled=reference?.wantedList==true && state.target != nil;newChart.isEnabled=reference?.wantedList==true
        let wanted:CGFloat=reference==nil ? 0:min(190,CGFloat(chartView.rows.count)*20+12+34+6)
        chartHeight.constant=wanted;chartMost.constant=wanted;chartLeast.constant=min(wanted,90)
        chartBox.isHidden=reference==nil
        // Only what was read against the chart now shown: another chart's patch of the same name is another patch.
        chartView.selected=state.target?.name;chartView.done=Set(state.readings.filter{$0.reference==reference?.key}.compactMap{$0.patch?.name})
        chartNote.stringValue=state.target.map{listing ? "\($0.name) selected.":"Patch \($0.name) selected."} ?? (listing ? "Click the wanted color to compare the next reading with, or choose it with the arrow keys.":"Click the patch you are about to read, or choose it with the arrow keys.")
        closest.isEnabled=reference != nil && state.last != nil;closest.title=listing ? "Find Closest Wanted Color":"Find Closest Patch"
        closest.toolTip=listing ? "Put the latest reading on the wanted color nearest it":"Put the latest reading on the patch whose earlier color is nearest"
        referenceNote.stringValue=reference.map{listing ? ($0.patches.count==1 ? "1 color":"\($0.patches.count.formatted()) colors"):"\($0.patches.count.formatted()) patches · "+($0.condition ?? "condition not recorded")+($0.simulated ? " · simulated":"")} ?? ""

        let locked=reference?.condition != nil
        conditionMenu.selectItem(withTitle:requested);conditionMenu.isEnabled = !locked
        // An instrument that says it cannot polarise is not offered M3; one that does not say is.
        conditionMenu.item(withTitle:"M3")?.isEnabled=state.polarised != false
        var notes=[SpotSurface.explain(requested)]
        if locked {notes.append("Set by the readings you are comparing with.")}
        else if reference != nil,!listing {notes.append(Self.unrecordedCondition)}
        if state.connected,requested != state.condition {notes.append("Takes effect when the instrument reconnects.")}
        conditionNote.stringValue=notes.joined(separator:" ")
        perSampleMenu.selectItem(withTitle:String(state.perSample))
        averagingNote.stringValue=state.perSample<=1 ? "Each reading is a sample of its own.":surface.texture == .textured ? "Move and turn the instrument between readings. Weave direction changes the result.":"Move the instrument between readings."
        averagingNote.isHidden=false
        instrumentNote.stringValue=state.instrument.isEmpty ? (state.connected ? (state.heard ? "It printed nothing about itself.":"Connecting…"):"Not connected."):state.instrument.prefix(8).map{$0.key+": "+$0.value}.joined(separator:"\n")+(state.simulated==nil ? "\nAs reported by the instrument.":"\nAs printed by the stand-in.")

        result.stringValue=state.summary+(saved.map{" · "+$0.note} ?? "");result.textColor=state.readings.isEmpty ? .secondaryLabelColor:.labelColor
        rows=Self.rows(state)
        let comparing=state.readings.contains{$0.patch != nil},averaging=rows.contains{$0.average}
        table.tableColumns[0].title=comparing ? "Patch":"Sample"
        // The column is named for what its rows are compared with, and for neither when the list holds both.
        let compared=state.samples.compactMap(\.patch)
        table.tableColumn(withIdentifier:.init("earlier"))?.title=compared.allSatisfy(\.wanted) ? "Wanted":compared.contains(where:\.wanted) ? "Against":"Earlier"
        table.tableColumn(withIdentifier:.init("earlier"))?.isHidden = !comparing
        table.tableColumn(withIdentifier:.init("difference"))?.isHidden = !comparing
        table.tableColumn(withIdentifier:.init("use"))?.isHidden = !averaging
        // Columns come and go with what is being compared, so the rest are fitted to the list again.
        table.reloadData();table.sizeToFit()
        if case .unknown=state.waiting,!console.isOpen,console.window==nil {console.show(true)}
        view.window?.toolbar?.validateVisibleItems()
        if shown.primary != shownPrimary {shownPrimary=shown.primary;onCommands?()}
        onProgress?()
    }
    static func rows(_ state:SpotReadState)->[Row] {
        state.samples.flatMap{sample->[Row] in
            // A lone reading left out is listed as an average's are, so its Use box can count it again.
            let lone=sample.readings.count==1 && sample.readings[0].used,mark=sample.readings[0].simulated ? " · simulated":""
            let head=Row(name:(lone ? sample.name:sample.name+" average")+mark,earlier:sample.patch?.lab,now:sample.lab,difference:sample.difference,
                         reading:lone ? sample.readings[0].number:nil,average:!lone,wanted:sample.patch?.wanted==true)
            return lone ? [head]:[head]+sample.readings.enumerated().map{index,reading in
                Row(name:"Reading \(index+1)",now:reading.lab,reading:reading.number,used:reading.used,member:true)
            }
        }
    }
    func numberOfRows(in tableView:NSTableView)->Int {rows.count}
    func tableView(_ tableView:NSTableView,viewFor column:NSTableColumn?,row index:Int)->NSView? {
        guard let key=column?.identifier.rawValue,rows.indices.contains(index) else{return nil}
        let row=rows[index],size=NSFont.preferredFont(forTextStyle:.callout).pointSize
        if key=="use" {
            guard let number=row.reading,row.member else{return nil}
            let id=NSUserInterfaceItemIdentifier("spot-use")
            let box=(tableView.makeView(withIdentifier:id,owner:nil) as? NSButton) ?? NSButton(checkboxWithTitle:"",target:self,action:#selector(toggleUsed(_:)))
            box.identifier=id;box.tag=number;box.state=row.used ? .on:.off
            box.setAccessibilityLabel("Use "+row.name+" in the average")
            return box
        }
        func color(_ lab:Lab?)->NSColor? {lab.flatMap{TableColorSpace.lab(.d50).color([$0.l,$0.a,$0.b])}}
        func number(_ value:Double?)->String {value.map{String(format:"%.1f",$0)} ?? ""}
        let cell:SwatchCell
        switch key {
        case "earlier":cell=SwatchCell.render(in:tableView,text:"",color:color(row.earlier),hint:row.wanted ? "Wanted color":"Earlier reading",font:nil)
        case "now":cell=SwatchCell.render(in:tableView,text:"",color:color(row.now),hint:"Color-managed Lab preview",font:nil)
        case "name":cell=SwatchCell.render(in:tableView,text:row.name,color:nil,hint:nil,font:.systemFont(ofSize:size,weight:row.average ? .semibold:.regular))
        default:
            let value=["l":row.now?.l,"a":row.now?.a,"b":row.now?.b,"difference":row.difference][key] ?? nil
            cell=SwatchCell.render(in:tableView,text:number(value),color:nil,hint:nil,font:.monospacedDigitSystemFont(ofSize:size,weight:row.average ? .semibold:.regular),alignment:.right)
        }
        // A reading left out of its average is still there, shown faintly.
        cell.textField?.textColor=row.used ? .labelColor:.tertiaryLabelColor;cell.chip.alphaValue=row.used ? 1:0.35
        return cell
    }
    @objc private func toggleUsed(_ sender:NSButton) {
        let number=sender.tag,used=sender.state == .on
        change{$0.setUsed(used,reading:number)}
    }

    // MARK: Settings
    @objc private func surfaceChanged() {
        let brightened=SpotSurface.Brighteners(rawValue:brighteners.indexOfSelectedItem) ?? .unsure
        let textured=SpotSurface.Texture(rawValue:texture.indexOfSelectedItem) ?? .smooth
        let changedBrighteners=brightened != surface.brighteners,changedTexture=textured != surface.texture
        surface.brighteners=brightened;surface.texture=textured
        // Only the answer about brighteners bears on the condition: a change of texture leaves a condition chosen by hand.
        if changedBrighteners,manualCondition==nil,state.reference?.condition==nil {requested=surface.condition}
        let count=surface.readingsPerSample
        if changedTexture && !manualCount {change{$0.perSample=count}}else{update()}
    }
    @objc private func conditionChanged() {requested=conditionMenu.titleOfSelectedItem ?? requested;manualCondition=requested;update()}
    @objc private func perSampleChanged() {
        let count=Int(perSampleMenu.titleOfSelectedItem ?? "") ?? 1
        manualCount=true;change{$0.perSample=count}
    }

    // MARK: Earlier readings
    /// Fills the menu afresh, so projects made or opened since are on offer.
    func listSources() {
        listed=sources()
        let chosen=state.reference?.name
        referenceMenu.removeAllItems();referenceMenu.addItem(withTitle:"Nothing")
        let colours=NSMenuItem(title:SpotReference.wantedName,action:nil,keyEquivalent:"");colours.tag = -3;referenceMenu.menu?.addItem(colours)
        if !listed.isEmpty {referenceMenu.menu?.addItem(.separator())}
        for (index,source) in listed.enumerated() {
            let item=NSMenuItem(title:source.name,action:nil,keyEquivalent:"");item.tag=index+1;referenceMenu.menu?.addItem(item)
        }
        referenceMenu.menu?.addItem(.separator())
        let other=NSMenuItem(title:"Other Readings…",action:nil,keyEquivalent:"");other.tag = -1;referenceMenu.menu?.addItem(other)
        let chart=NSMenuItem(title:"Wanted Colors Chart…",action:nil,keyEquivalent:"");chart.tag = -4;referenceMenu.menu?.addItem(chart)
        // Readings or a chart chosen from a file are not among the projects, so they get an entry of their own.
        if let chosen,state.reference?.wantedList != true,!listed.contains(where:{$0.name==chosen}) {
            let item=NSMenuItem(title:chosen,action:nil,keyEquivalent:"");item.tag = -2;referenceMenu.menu?.insertItem(item,at:1)
        }
        if state.reference?.wantedList==true {referenceMenu.selectItem(withTag:-3)} else {referenceMenu.selectItem(withTitle:chosen ?? "Nothing")}
    }
    @objc private func chooseReference() {
        let tag=referenceMenu.selectedItem?.tag ?? 0
        if tag == -2 {return}
        if tag == -3 {
            // With none yet there is nothing to compare with, so the first is asked for here.
            if wanted.all.isEmpty {listSources();askWanted()} else {showWanted(choosing:nil)}
            return
        }
        if tag == -4 {
            listSources()
            guard let window=view.window else{return}
            let panel=NSOpenPanel();panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.message="Choose the folder of a chart made from wanted colors."
            panel.beginSheetModal(for:window){[weak self] answer in
                guard let self,answer == .OK,let url=panel.url else{return}
                self.compare{try SpotReference(wantedChart:url,owner:self.chartOwner)}
            }
            return
        }
        if tag == -1 {
            listSources()
            guard let window=view.window else{return}
            let panel=NSOpenPanel();panel.allowedContentTypes=[UTType(filenameExtension:"ti3")].compactMap{$0};panel.message="Choose the chart readings to compare with."
            panel.beginSheetModal(for:window){[weak self] answer in
                guard let self,answer == .OK,let url=panel.url else{return}
                self.compare{
                    guard let table=try WorkTable.read(url).first else{throw WorkError("These readings hold no patches.")}
                    return try SpotReference(name:url.lastPathComponent,table:table,condition:nil,key:url.path)
                }
            }
            return
        }
        if tag==0 {compare(nil)} else if listed.indices.contains(tag-1) {compare(listed[tag-1].load)}
    }
    /// Sets what new readings are compared with. Readings already taken keep the patch they were read as.
    func compare(_ load:(()throws->SpotReference)?) {
        do{
            let reference=try load?()
            requested=reference?.condition ?? manualCondition ?? surface.condition
            // The note that a check was saved is about the readings it was compared with.
            chartView.show(reference);saved=nil
            change{$0.reference=reference}
            listSources();chartResized()
        }catch let undecided as Undecided {
            listSources()
            guard let window=view.window else{return}
            let alert=NSAlert();alert.messageText=undecided.message;alert.informativeText="Choose the set to compare with."
            let sets=NSPopUpButton();sets.setAccessibilityLabel("Chart readings")
            sets.addItems(withTitles:undecided.sets.map(\.name))
            alert.accessoryView=sets;sets.sizeToFit();alert.addButton(withTitle:"Compare");alert.addButton(withTitle:"Cancel")
            choosing=(alert,sets)
            alert.beginSheetModal(for:window){[weak self] response in
                guard let self else{return}
                self.choosing=nil
                guard response == .alertFirstButtonReturn,undecided.sets.indices.contains(sets.indexOfSelectedItem) else{return}
                let load=undecided.sets[sets.indexOfSelectedItem].load
                // The sheet is still closing; a set that cannot be read puts up another.
                DispatchQueue.main.async {self.compare(load)}
            }
        }catch{
            listSources()
            if let window=view.window {NSAlert(error:error).beginSheetModal(for:window)}
        }
    }

    // MARK: Wanted colors
    /// Compares new readings with the wanted colors, with one of them chosen as the next to read against.
    private func showWanted(choosing name:String?) {
        guard !wanted.all.isEmpty else{compare(nil);return}
        let reference=SpotReference(wanted:wanted.all)
        compare{reference}
        if let patch=reference.patches.first(where:{$0.name==name}) {change{$0.target=patch}}
    }
    /// The latest color on the page, when it was measured: one from a stand-in would be kept as if real.
    private var latestMeasured:(lab:Lab,condition:String)? {
        guard let sample=state.current,!sample.readings.contains(where:\.simulated),let lab=sample.lab,let condition=sample.readings.last?.condition else{return nil}
        return (lab,condition)
    }
    private func askWanted(editing:Bool=false) {
        guard let window=view.window,window.attachedSheet==nil else{return}
        let old=editing ? wanted.all.first{$0.name==state.target?.name}:nil
        if editing,old==nil {return}
        let form=WantedColorForm(editing:old,latest:latestMeasured){[weak self] color in
            guard let self else{return}
            let kept=try old.map{try self.wanted.replace($0.name,with:color)} ?? self.wanted.add(color)
            if let old,old.lab==kept.lab,old.condition==kept.condition {self.change{$0.renameWanted(old,to:kept.name)}}
            self.showWanted(choosing:kept.name)
        } remove:{[weak self] in
            guard let self,let old else{return}
            try self.wanted.delete(old.name);self.showWanted(choosing:nil)
        }
        if state.current?.readings.contains(where:\.simulated)==true {form.useLatest.toolTip="Readings from a simulated instrument are not kept as wanted colors"}
        wantedForm=form
        window.beginSheet(form.sheet){[weak self] _ in self?.wantedForm=nil}
    }

    private func askChart() {
        guard let window=view.window,window.attachedSheet==nil,state.reference?.wantedList==true else{return}
        let form=WantedChartForm(colors:wanted.all,profiles:chartProfiles()){[weak self] profile,rows in
            // Once laid out and saved, the chart is what the next readings are compared with.
            self?.layOutChart?(profile,rows){folder in self?.compare{try SpotReference(wantedChart:folder,owner:self?.chartOwner)}}
        }
        chartForm=form
        window.beginSheet(form.sheet){[weak self] _ in self?.chartForm=nil}
    }

    // MARK: Commands
    func runPrimary() {
        guard primary.isEnabled else{return}
        switch primary.title {
        case "Connect":connect()
        case "Reconnect":endSession();reconnecting=session != nil
        default:session?.read()
        }
    }
    func connect() {
        guard session==nil else{return}
        do{
            // A stand-in reads -c's number as a file name, so it is never given one.
            let made=try SpotReadSession(state:idle,condition:requested,executable:instrument,simulating:simulated,port:simulated==nil && instrument==nil ? try port():nil){[weak self] state,status in
                guard let self else{return}
                let unasked = !self.asked,again=self.reconnecting
                self.idle=state;self.session=nil;self.asked=false;self.reconnecting=false
                self.update()
                if again {self.connect()}
                // spotread ending by itself would otherwise leave the page disconnected without a word.
                else if unasked,let window=self.view.window {
                    let words=self.console.lastWords
                    NSAlert(error:WorkError("The instrument session ended"+(status==0 ? ".":" with status \(status).")+(words.isEmpty ? "":"\n\n"+words))).beginSheetModal(for:window)
                }
            }
            made.onOutput={[weak self] in self?.console.append($0)}
            made.onChange={[weak self] in self?.update()}
            session=made;update()
            view.window?.makeFirstResponder(view)
        }catch{
            if let window=view.window {NSAlert(error:error).beginSheetModal(for:window)}
        }
    }
    /// Ends the session by spotread's own key, and by force if it has not left soon after.
    func endSession() {
        guard let session else{return}
        // Asked to end for its own sake: a reconnection waiting on an earlier ending is called off.
        asked=true;reconnecting=false;session.quit()
        DispatchQueue.main.asyncAfter(deadline:.now()+1.5){[weak session] in session?.stop()}
    }
    private func saveToProject() {
        let state=state
        guard saveCheck.isEnabled,let reference=state.reference,let found=state.comparison(reference:reference.key),let save else{return}
        let unit=reference.wanted ? (found.count==1 ? "color":"colors"):(found.count==1 ? "patch":"patches")
        do{saved=("Saved \(found.count) "+unit+" to "+(try save(reference,state.export(reference:reference.key),found)),state.readings);update()}
        catch{if let window=view.window {NSAlert(error:error).beginSheetModal(for:window)}}
    }
    private func askExport() {
        guard let window=view.window,window.attachedSheet==nil else{return}
        let panel=NSSavePanel();panel.allowedContentTypes=[.commaSeparatedText];panel.nameFieldStringValue="Spot readings.csv"
        let text=state.csv
        panel.beginSheetModal(for:window){answer in
            guard answer == .OK,let url=panel.url else{return}
            do{try Data(text.utf8).write(to:url,options:.atomic)}catch{NSAlert(error:error).beginSheetModal(for:window)}
        }
    }
    /// The page is going away for good: the instrument is released and the console window goes with it.
    func close() {
        NotificationCenter.default.removeObserver(self)
        asked=true;reconnecting=false;session?.stop();console.close()
    }
}
