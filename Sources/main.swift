import AppKit
import CryptoKit
import ScreenCaptureKit
import UniformTypeIdentifiers

private let testRun=CommandLine.arguments.contains("--verify") || CommandLine.arguments.contains("--layout-proof")
private let verificationDirectory:URL?={
    guard testRun,let i=CommandLine.arguments.firstIndex(of:"--verification-directory"),i+1<CommandLine.arguments.count else{return nil}
    return URL(fileURLWithPath:CommandLine.arguments[i+1],isDirectory:true)
}()
/// Where a verification run keeps its preferences: a file in the run's own folder, which the launches of one run
/// share and which goes when the folder does. Nothing of a run is written to ~/Library/Preferences.
let verificationPreferences:URL?=testRun ? (verificationDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("LightpressPrinterProfiler-Preferences-"+UUID().uuidString)).appendingPathComponent("Preferences"):nil
let appPreferences:UserDefaults={
    guard let file=verificationPreferences else{return .standard}
    try? FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
    // A suite named by a path is kept at that path, with .plist added.
    return UserDefaults(suiteName:file.path)!
}()

// The demo uses a synthetic paper response to make the difference between a
// device recipe, its prediction and its reading visible without an ICC or printer.
struct Lab:Hashable,Codable {
    var l, a, b: Double
    var label: String { String(format: "%.1f   %.1f   %.1f", l,a,b) }
    func distance(_ other: Lab) -> Double { hypot(l-other.l, hypot(a-other.a,b-other.b)) }
}
struct Patch:Codable {
    let slot: Int, rgb: [Int], kind: String
    let prediction: Lab, reading: Lab
    var originalSlot:Int?=nil
    /// Row letter and column number, eight to a row: A1 to Z8, then AA1, as a spreadsheet letters its columns.
    var id: String {
        var row=slot/8,letters=""
        repeat {letters=String(UnicodeScalar(UInt8(65+row%26)))+letters;row=row/26-1} while row>=0
        return letters+String(slot%8+1)
    }
    var color: NSColor { NSColor(srgbRed: Double(rgb[0])/255, green: Double(rgb[1])/255, blue: Double(rgb[2])/255, alpha: 1) }
    var error: Double { prediction.distance(reading) }
}
func predictLab(_ rgb:[Int]) -> Lab {
    let linear = rgb.map { n -> Double in let c = Double(n)/255; return c <= 0.04045 ? c/12.92 : pow((c+0.055)/1.055,2.4) }
    let (r,g,b) = (linear[0],linear[1],linear[2])
    func f(_ v: Double) -> Double { v > 0.008856 ? cbrt(v) : 7.787*v + 16.0/116 }
    let x = f((0.4124564*r+0.3575761*g+0.1804375*b)/0.95047)
    let y = f(0.2126729*r+0.7151522*g+0.072175*b)
    let z = f((0.0193339*r+0.119192*g+0.9503041*b)/1.08883)
    return Lab(l: 9+0.86*(116*y-16),a: 360*(x-y),b: 145*(y-z))
}
func patchRank(_ slot:Int, _ size:Int)->Int {
    let start=slot/48*48
    let length=min(48,size-start)
    return start+(length==48 ? slot%48*29%48 : length-1-slot%48)
}
/// The device level of one of the planner's gray patches. Four are the levels the planner has always used, so a
/// plan left at four generates the recipes it did before; any other count is spread evenly between the ends.
func plannerGray(_ index:Int,of count:Int)->Int {
    count==4 ? [25,90,160,230][index]:Int((Double(index+1)*255/Double(count+1)).rounded())
}
/// The planner's white and black patches. Four of each is targen's own default for an RGB chart (`-e`, `-B`);
/// colprof cannot fit a chart with no white patch, so on a build smaller than eight white comes first.
func plannerEnds(build:Int)->(white:Int,black:Int) {let white=min(4,build);return (white,min(4,build-white))}
func recipe(_ slot: Int, _ count: Int, _ size:Int=48, grays:Int=4) -> Patch {
    let rank = patchRank(slot,size)
    var rgb = [0,1,2].map { c in 30 + ((rank * [71,107,43][c] + [82,149,36][c]) % 196) }
    if rank>=48 {
        let face=rank%6, axis=face/2, sequence=(rank/6*8191)%(254*254)
        rgb[(axis+1)%3]=1+sequence%254
        rgb[(axis+2)%3]=1+sequence/254
        rgb[axis]=1+(rank*47+rank/254)%254
    }
    var kind = "Interior"
    let ends=plannerEnds(build:size),firstEnd=size-ends.white-ends.black
    if rank>=firstEnd {
        rgb=Array(repeating:rank<firstEnd+ends.white ? 255:0,count:3)
        kind="White, black"
    } else if rank < grays {
        rgb = Array(repeating: plannerGray(rank,of:grays),count:3)
        kind = "Neutral check"
    } else if rank < count+grays {
        rgb[(rank/2)%3] = rank.isMultiple(of:2) ? 0 : 255
        kind = "Boundary"
    }
    let p = predictLab(rgb)
    let t = Double(rank+1)
    let drift = kind == "Boundary" ? 4.8 : 1.7
    let m = Lab(l:p.l+sin(t)*1.2,a:p.a+cos(t*1.3)*drift,b:p.b+sin(t*0.9)*drift)
    return Patch(slot:slot,rgb:rgb,kind:kind,prediction:p,reading:m)
}
func validationCandidate(_ index:Int)->[Int] {
    let bits=(index*0x9e3779+0x376f41)&0xffffff
    return [bits>>16,(bits>>8)&255,bits&255]
}
func repeatOriginal(_ index:Int,build:Int,repeats:Int)->Int {index*build/repeats}

let baseline = 12
func label(_ s:String, _ size:CGFloat=13, _ weight:NSFont.Weight = .regular) -> NSTextField {
    let l=NSTextField(labelWithString:s); l.font = .systemFont(ofSize:size,weight:weight); return l
}
func inspectorHeading(_ title:String)->NSTextField {
    let heading=NSTextField(labelWithString:title)
    heading.font = .preferredFont(forTextStyle:.headline)
    heading.setAccessibilityRole(NSAccessibility.Role(rawValue:"AXHeading"))
    return heading
}
func line(_ a:NSPoint,_ b:NSPoint,_ color:NSColor,_ width:CGFloat=1) {
    let p=NSBezierPath(); p.move(to:a); p.line(to:b); p.lineWidth=width; color.setStroke();p.stroke()
}
func dot(_ p:NSPoint,_ r:CGFloat,_ color:NSColor,_ fill:Bool) {
    let path=NSBezierPath(ovalIn:NSRect(x:p.x-r,y:p.y-r,width:2*r,height:2*r))
    if fill {color.setFill();path.fill()} else {color.setStroke();path.lineWidth=1.5;path.stroke()}
}
func write(_ s:String,_ point:NSPoint,_ size:CGFloat=10,_ color:NSColor = .secondaryLabelColor) {
    (s as NSString).draw(at:point,withAttributes:[.font:NSFont.systemFont(ofSize:size),.foregroundColor:color])
}
func suggestedReserves(_ total:Int)->(validation:Int,repeats:Int) {
    ((total*4+17)/35,(total+17)/35)
}

/// The white and black patches a full-spread target asks targen for, beside its spread. The ledger and the
/// command both read them here.
enum ArgyllSpread {
    static func ends(build:Int)->(white:Int,black:Int) {(1,build==1 ? 0:1)}
    /// The gray-axis steps targen adds between the ends. Its count takes in white and black, which are printed
    /// already, so two steps add nothing and each one past two adds a patch.
    static func graysBetween(_ steps:Int)->Int {max(0,steps-2)}
    /// The steps asked of targen for a count: no more than the build holds, and none where it cannot hold two.
    static func graySteps(_ asked:Int,build:Int)->Int {let steps=min(asked,build);return steps>=2 ? steps:0}
    static func arguments(build:Int,graySteps asked:Int)->[String] {
        let ends=ends(build:build),steps=graySteps(asked,build:build)
        return ["-v","-d2","-e\(ends.white)","-B\(ends.black)"]+(steps>0 ? ["-g\(steps)"]:[])+["-f\(build)"]
    }
}
final class Allocation: NSView {
    static let plannerNames=["Boundary","Interior","Neutral","White, black","Validation","Repeats"]
    /// The groups shown, and those that are counts only, with no patches of their own to pick out on the sheet.
    var names=Allocation.plannerNames {didSet {
        if !buttons.isEmpty && buttons.count != names.count {
            for b in buttons {b.removeFromSuperview()}
            buttons.removeAll();makeInteractive();needsLayout=true
        }
        needsDisplay=true
    }}
    var countsOnly=Set<Int>()
    var onChoose:((Int)->Void)?
    private(set) var buttons=[NSButton]()
    func makeInteractive(){
        for (index,name) in names.enumerated() {
            let button=NSButton(title:name,target:self,action:#selector(choose(_:)))
            button.tag=index;button.isBordered=false;button.setButtonType(.toggle)
            button.font = .systemFont(ofSize:11);button.alignment = .left
            button.toolTip="Highlight \(name.lowercased()) patches. Click again to clear."
            buttons.append(button);addSubview(button)
        }
    }
    @objc private func choose(_ sender:NSButton){onChoose?(sender.tag)}
    func updateButtons(selected:Int?){
        for b in buttons {
            b.title="\(names[b.tag])  \(values[b.tag])"
            b.state=selected==b.tag ? .on:.off
            b.isEnabled=values[b.tag]>0 && !countsOnly.contains(b.tag)
            b.contentTintColor=selected==b.tag ? .controlAccentColor:.labelColor
        }
    }
    override func layout(){
        super.layout()
        let width=(bounds.width-36)/CGFloat(names.count)
        for b in buttons {b.frame=NSRect(x:29+CGFloat(b.tag)*width,y:10,width:max(1,width-13),height:23)}
    }
    override func mouseDown(with event:NSEvent){
        let point=convert(event.locationInWindow,from:nil),width=bounds.width-36
        guard onChoose != nil,width>0,point.x>=18,point.x<18+width else{return}
        if point.y>=10 {
            let i=Int((point.x-18)/(width/CGFloat(names.count)))
            if values[i]>0,!countsOnly.contains(i) {onChoose?(i)}
        } else {
            let slot=Int((point.x-18)/width*CGFloat(values.reduce(0,+)))
            var end=0
            for i in values.indices {end+=values[i];if slot<end {if !countsOnly.contains(i) {onChoose?(i)};break}}
        }
    }
    var values=[12,24,4,8,0,0], reference=[12,24,4,8,0,0]
    override var isFlipped:Bool {true}
    override func draw(_ dirty:NSRect){
        let colors:[String:NSColor]=["Boundary":.systemOrange,"Full spread":.systemOrange,"Interior":.systemIndigo,"Gray axis":.systemIndigo,
                                     "Neutral":.systemGray,"White, black":.systemTeal,"Validation":.systemBlue,"Repeats":.systemPurple]
        let usable=bounds.width-36, column=usable/CGFloat(names.count)
        let total=max(1,values.reduce(0,+))
        var left:CGFloat=18
        for i in values.indices {
            let fraction=CGFloat(values[i])/CGFloat(total)
            let color=colors[names[i]] ?? .systemGray
            color.setFill(); NSRect(x:left,y:3,width:usable*fraction,height:5).fill()
            left+=usable*fraction
            let x=18+CGFloat(i)*column
            color.setFill();NSRect(x:x,y:17,width:7,height:7).fill()
            if !buttons.isEmpty {continue}
            write(names[i],.init(x:x+12,y:13),11)
            let delta=values[i]-reference[i]
            let change=delta==0 ? "" : String(format:"   (%+d)",delta)
            write("\(values[i])"+change,.init(x:x,y:30),NSFont.preferredFont(forTextStyle:.body).pointSize,.labelColor)
        }
    }
}
// Navigation is per canvas so inspecting one space preserves the others' framing.
class NavigationCanvas: NSView {
    private(set) var zoom: CGFloat = 1
    private(set) var offset = NSPoint.zero
    private var start = NSPoint.zero
    private var previous = NSPoint.zero
    private var dragging = false
    private var panDrag = false
    var rotates: Bool { false }
    var navigationExtent:NSRect? {nil}
    var fitScale: CGFloat {
        guard let r=navigationExtent,bounds.width>0,bounds.height>0 else{return 1}
        return min(1,bounds.width/max(1,r.width),bounds.height/max(1,r.height))
    }
    func constrainNavigation(){
        guard let r=navigationExtent,bounds.width>0,bounds.height>0 else{return}
        zoom=max(fitScale,zoom)
        func offsetFor(_ current:CGFloat,_ start:CGFloat,_ length:CGFloat,_ viewport:CGFloat)->CGFloat{
            let extra=viewport-length*zoom
            if rotates && zoom>fitScale {
                let center=extra/2-start*zoom
                let travel=max(-extra/2,viewport/2*(1-fitScale/zoom))
                return min(center+travel,max(center-travel,current))
            }
            // A fitted span can round one ULP past the viewport when multiplied back.
            if extra >= -viewport.ulp {return extra/2-start*zoom}
            return min(-start*zoom,max(current,extra-start*zoom))
        }
        offset.x=offsetFor(offset.x,r.minX,r.width,bounds.width)
        offset.y=offsetFor(offset.y,r.minY,r.height,bounds.height)
    }
    override func setFrameSize(_ newSize:NSSize){
        super.setFrameSize(newSize)
        constrainNavigation()
    }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    func rotate(dx: CGFloat, dy: CGFloat) {}
    func pick(at point: NSPoint) {}

    func displayed(_ point: NSPoint) -> NSPoint {
        NSPoint(x: point.x*zoom+offset.x, y: point.y*zoom+offset.y)
    }
    func pan(dx: CGFloat, dy: CGFloat) {
        offset.x += dx; offset.y += dy
        constrainNavigation();needsDisplay = true
    }
    func zoomBy(_ factor: CGFloat, around anchor: NSPoint) {
        let next = min(8,max(navigationExtent == nil ? min(0.25,fitScale):fitScale,zoom*factor))
        let ratio = next/zoom
        offset = NSPoint(x: anchor.x+(offset.x-anchor.x)*ratio, y: anchor.y+(offset.y-anchor.y)*ratio)
        zoom = next; constrainNavigation();needsDisplay = true
    }
    @objc func fitView() {
        zoom = fitScale; offset = NSPoint(x: bounds.midX*(1-zoom),y: bounds.midY*(1-zoom))
        constrainNavigation()
        needsDisplay = true
    }
    override func magnify(with event: NSEvent) {
        zoomBy(1+event.magnification,around:convert(event.locationInWindow,from:nil))
    }
    override func smartMagnify(with event: NSEvent) {
        if zoom > fitScale*1.05 { fitView() }
        else { zoomBy(2,around:convert(event.locationInWindow,from:nil)) }
    }
    override func scrollWheel(with event: NSEvent) {
        let point=convert(event.locationInWindow,from:nil)
        if !event.hasPreciseScrollingDeltas || event.modifierFlags.contains(.command) {
            zoomBy(exp(max(-1,min(1,event.scrollingDeltaY*(event.hasPreciseScrollingDeltas ? 0.015 : 0.10)))),around:point)
        } else {
            pan(dx:event.scrollingDeltaX,dy:event.scrollingDeltaY)
        }
    }
    override func resetCursorRects() {super.resetCursorRects();addCursorRect(bounds,cursor:.openHand)}
    override func rightMouseDown(with event:NSEvent) {
        window?.makeFirstResponder(self)
        previous=convert(event.locationInWindow,from:nil)
    }
    override func rightMouseDragged(with event:NSEvent) {
        let point=convert(event.locationInWindow,from:nil)
        pan(dx:point.x-previous.x,dy:point.y-previous.y)
        previous=point
        NSCursor.closedHand.set()
    }
    override func rightMouseUp(with event:NSEvent) {NSCursor.openHand.set()}
    override func mouseDown(with event:NSEvent) {
        window?.makeFirstResponder(self)
        start=convert(event.locationInWindow,from:nil);previous=start;dragging=false
        panDrag = !rotates || event.modifierFlags.contains(.shift)
    }
    override func mouseDragged(with event:NSEvent) {
        let point=convert(event.locationInWindow,from:nil)
        guard dragging || hypot(point.x-start.x,point.y-start.y)>3 else{return}
        dragging=true;NSCursor.closedHand.set()
        let dx=point.x-previous.x, dy=point.y-previous.y
        if panDrag {pan(dx:dx,dy:dy)} else {rotate(dx:dx,dy:dy)}
        previous=point;needsDisplay=true
    }
    override func mouseUp(with event:NSEvent) {
        NSCursor.openHand.set()
        if !dragging {
            if event.clickCount==2 {fitView()} else {pick(at:convert(event.locationInWindow,from:nil))}
        }
    }
    override func keyDown(with event:NSEvent) {
        let center=NSPoint(x:bounds.midX,y:bounds.midY)
        switch event.charactersIgnoringModifiers {
        case "+","=": zoomBy(1.25,around:center)
        case "-": zoomBy(0.8,around:center)
        case "0": fitView()
        default:
            switch event.keyCode {
            case 123: pan(dx:-24,dy:0)
            case 124: pan(dx:24,dy:0)
            case 125: pan(dx:0,dy:24)
            case 126: pan(dx:0,dy:-24)
            default: super.keyDown(with:event)
            }
        }
    }
}

final class RecipeCube: NavigationCanvas {
    weak var owner: Explorer?
    var imported:[(id:String,rgb:[CGFloat],color:NSColor)]=[]
    var importedSelection=0 {didSet{needsDisplay=true}}
    var chooseImported:((Int)->Void)?
    override var isFlipped: Bool { true }
    private var yaw = CGFloat.pi/4, pitch = CGFloat.pi/6
    override var rotates:Bool { true }
    private var motion: Timer?
    private var start = Date(), startRGB = [CGFloat](), endRGB = [CGFloat]()
    private var movingSlot: Int?
    private func unscaled(_ rgb: [CGFloat]) -> NSPoint {
        let scale = max(1,min(bounds.width-72,bounds.height-40))/sqrt(3)
        let r=rgb[0]/255-0.5, g=rgb[1]/255-0.5, b=rgb[2]/255-0.5
        let horizontal=r*cos(yaw)-g*sin(yaw)
        let vertical=b*cos(pitch)+(r*sin(yaw)+g*cos(yaw))*sin(pitch)
        return NSPoint(x:bounds.midX+scale*horizontal,y:bounds.midY-scale*vertical)
    }
    override var navigationExtent:NSRect? {
        var extent=NSRect.null
        for r:CGFloat in [0,255] {for g:CGFloat in [0,255] {for b:CGFloat in [0,255] {
            extent=extent.union(NSRect(origin:unscaled([r,g,b]),size:.zero))
        }}}
        return extent.insetBy(dx:-30,dy:-17)
    }
    private func project(_ rgb:[CGFloat])->NSPoint {displayed(unscaled(rgb))}
    func position(_ rgb:[Int])->NSPoint { project(rgb.map { CGFloat($0) }) }
    private func displayedRGB() -> [CGFloat] {
        let t=min(1,max(0,Date().timeIntervalSince(start)/0.42))
        let smooth=CGFloat(t*t*(3-2*t))
        return zip(startRGB,endRGB).map { $0+($1-$0)*smooth }
    }
    func animate(_ old:Patch,_ new:Patch) {
        let origin = movingSlot==old.slot && motion != nil ? displayedRGB() : old.rgb.map { CGFloat($0) }
        motion?.invalidate(); motion=nil; movingSlot=nil
        guard old.rgb != new.rgb, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else{return}
        startRGB=origin;endRGB=new.rgb.map { CGFloat($0) };movingSlot=new.slot;start=Date()
        let timer=Timer(timeInterval:1.0/60,repeats:true) { [weak self] t in
            guard let self else {t.invalidate();return}
            self.needsDisplay=true
            if Date().timeIntervalSince(self.start)>=0.42 {t.invalidate();self.motion=nil;self.movingSlot=nil}
        }
        motion=timer;RunLoop.main.add(timer,forMode:.common)
    }

    override func draw(_ dirty: NSRect) {
        NSColor.textBackgroundColor.setFill(); bounds.fill()
        if !imported.isEmpty {
            drawAxes()
            for patch in imported {dot(project(patch.rgb),2.5,patch.color,true)}
            let patch=imported[importedSelection],p=project(patch.rgb)
            dot(p,6,.systemBlue,false);write(patch.id,.init(x:p.x+8,y:p.y-14),12,.labelColor)
            return
        }
        guard let o = owner else { return }
        let selected = o.patches[o.selected]
        let previous = o.selected<o.buildCount ? recipe(o.selected,selected.kind == "Boundary" ? 0:o.buildCount,o.buildCount,grays:o.plannerGrays):selected
        let axis = (0..<3).first { selected.rgb[$0] != previous.rgb[$0] }
        if let axis = axis {
            let fixed = selected.kind == "Boundary" ? selected.rgb[axis] : previous.rgb[axis]
            let other = (0..<3).filter { $0 != axis }
            let face = NSBezierPath()
            for (i,pair) in [[0,0],[255,0],[255,255],[0,255]].enumerated() {
                var corner = [0,0,0]; corner[axis] = fixed
                corner[other[0]] = pair[0]; corner[other[1]] = pair[1]
                if i == 0 { face.move(to:position(corner)) } else { face.line(to:position(corner)) }
            }
            face.close(); NSColor.systemOrange.withAlphaComponent(0.15).setFill(); face.fill()
            NSColor.systemOrange.withAlphaComponent(0.8).setStroke(); face.stroke()
        }
        drawAxes()
        for patch in o.patches {
            let rank=patch.slot<o.buildCount ? patchRank(patch.slot,o.buildCount):0,grays=o.plannerGrays
            if patch.slot<o.buildCount && patch.slot != selected.slot && rank>=grays && (rank<o.previousCount+grays) != (rank<o.count+grays) {
                let prior=recipe(patch.slot,o.previousCount,o.buildCount,grays:o.plannerGrays)
                line(position(prior.rgb),position(patch.rgb),.systemOrange.withAlphaComponent(0.32))
            }
            if patch.slot == selected.slot {continue}
            dot(position(patch.rgb),3.4,patch.color,true)
            dot(position(patch.rgb),3.4,.secondaryLabelColor.withAlphaComponent(0.5),false)
        }
        let from = position(previous.rgb), to = position(selected.rgb)
        if axis != nil {
            line(from,to,.systemOrange,1.8); dot(from,5,.systemOrange,false)
        }
        let marker=movingSlot == selected.slot ? project(displayedRGB()) : to
        dot(marker,4,selected.color,true);dot(marker,7,.systemBlue,false)
        write(selected.id,.init(x:marker.x+8,y:marker.y-14),12,.labelColor)
    }
    private func drawAxes(){
        for r in [0,255] {for g in [0,255] {for b in [0,255] {
            let corner=[r,g,b]
            for axis in 0..<3 where corner[axis]==0 {
                var end=corner;end[axis]=255
                line(position(corner),position(end),.secondaryLabelColor.withAlphaComponent(0.55))
            }
        }}}
        for (i,name) in ["R","G","B"].enumerated() {
            var corner=[0,0,0];corner[i]=255
            let p=position(corner)
            write(name+(imported.isEmpty ? " 255":" 100%"),.init(x:p.x+(i==1 ? -28:3),y:p.y+2))
        }
    }
    override func rotate(dx:CGFloat,dy:CGFloat) {
        yaw+=dx*0.012;pitch=min(.pi/2-0.02,max(-.pi/2+0.02,pitch+dy*0.012))
        constrainNavigation()
    }
    override func pick(at click:NSPoint) {
        if !imported.isEmpty {
            var nearest:CGFloat=12,index:Int?
            for (i,patch) in imported.enumerated(){
                let p=project(patch.rgb),distance=hypot(p.x-click.x,p.y-click.y)
                if distance<nearest{nearest=distance;index=i}
            }
            if let index{chooseImported?(index)}
            return
        }
        guard let o=owner else{return}
        func distance(_ p:Patch)->CGFloat {let q=position(p.rgb);return hypot(q.x-click.x,q.y-click.y)}
        if let p=o.patches.min(by:{distance($0)<distance($1)}),distance(p)<12 {o.select(p.slot)}
    }
}

struct GamutFacet {
    let vertices: [Lab]
    let tint: NSColor
}
// Sample the same forward model used for patch predictions on all six device faces.
let demoSurface: [GamutFacet] = {
    var facets: [GamutFacet] = []
    let n = 8
    for fixed in 0..<3 {
        let free = (0..<3).filter { $0 != fixed }
        for limit in [0,255] {
            for i in 0..<n { for j in 0..<n {
                let colors = [[i,j],[i+1,j],[i+1,j+1],[i,j+1]].map { pair -> [Int] in
                    var rgb = [0,0,0]
                    rgb[fixed] = limit
                    for k in 0..<2 { rgb[free[k]] = pair[k]*255/n }
                    return rgb
                }
                let labs = colors.map(predictLab)
                let tint = NSColor(srgbRed:CGFloat(colors[0][0])/255,green:CGFloat(colors[0][1])/255,blue:CGFloat(colors[0][2])/255,alpha:1)
                for tri in [[0,1,2],[0,2,3]] {
                    facets.append(GamutFacet(vertices:tri.map { labs[$0] },tint:tint))
                }
            }}
        }
    }
    return facets
}()

final class LabView: NavigationCanvas {
    var checks:[CheckReading]=[]
    var selection=0
    var sliced = false
    var level = 50.0
    private var yaw = -0.57, pitch = 0.32
    override var rotates:Bool { !sliced }
    override var isFlipped: Bool { true }
    private var projectionScale:CGFloat {
        max(0,min((bounds.width-42)/190,(bounds.height-20)/(sliced ? 180 : 145)))
    }
    private func projection(_ p: Lab) -> (point:NSPoint, depth:Double) {
        let x = sliced ? p.a : p.a*cos(yaw)-p.b*sin(yaw)
        let z = p.a*sin(yaw)+p.b*cos(yaw)
        let y = sliced ? p.b : (p.l-50)*cos(pitch)-z*sin(pitch)
        let scale = projectionScale
        return (NSPoint(x:bounds.midX+x*scale,y:bounds.midY-y*scale),z*cos(pitch)+(p.l-50)*sin(pitch))
    }
    func coordinates(_ p:Lab)->(point:NSPoint,depth:Double){
        let raw=projection(p)
        return (displayed(raw.point),raw.depth)
    }
    override var navigationExtent:NSRect? {
        if !sliced {
            // Fit and pan must keep the same pivot as the asymmetric surface turns.
            let radius=Self.orbitRadius*projectionScale
            return NSRect(x:bounds.midX-radius,y:bounds.midY-radius,width:2*radius,height:2*radius).insetBy(dx:-28,dy:-18)
        }
        var extent=NSRect.null
        for vertex in Self.extentSamples {
            extent=extent.union(NSRect(origin:projection(vertex).point,size:.zero))
        }
        return extent.insetBy(dx:-28,dy:-18)
    }
    private static let extentSamples:[Lab]={
        var points=[Lab(l:0,a:0,b:0),Lab(l:100,a:0,b:0),Lab(l:50,a:-80,b:0),Lab(l:50,a:82,b:0),Lab(l:50,a:0,b:-80),Lab(l:50,a:0,b:82)]
        points.append(contentsOf:Set(demoSurface.flatMap(\.vertices)))
        return points
    }()
    private static let orbitRadius=extentSamples.reduce(0.0){max($0,hypot($1.l-50,hypot($1.a,$1.b)))}
    func inBand(_ lab:Lab)->Bool { !sliced || abs(lab.l-level)<=3 }
    func section(_ triangle:[Lab])->[Lab] {
        var result:[Lab]=[]
        for i in 0..<3 {
            let a=triangle[i], b=triangle[(i+1)%3]
            guard (a.l <= level) != (b.l <= level) else {continue}
            let t=(level-a.l)/(b.l-a.l)
            result.append(Lab(l:level,a:a.a+t*(b.a-a.a),b:a.b+t*(b.b-a.b)))
        }
        return result
    }
    override func draw(_ rect:NSRect) {
        NSColor.textBackgroundColor.setFill();bounds.fill()
        guard checks.indices.contains(selection) else{return}
        func pos(_ lab:Lab)->NSPoint { coordinates(lab).point }
        let axes = [(Lab(l:50,a:-80,b:0),Lab(l:50,a:82,b:0),"a*"),(Lab(l:50,a:0,b:-80),Lab(l:50,a:0,b:82),"b*")]
        for (a,b,name) in axes {
            line(pos(a),pos(b),.separatorColor);write(name,pos(b))
        }
        if sliced {
            for facet in demoSurface {
                let segment=section(facet.vertices)
                if segment.count==2 { line(pos(segment[0]),pos(segment[1]),.secondaryLabelColor,1.4) }
            }
        } else {
            let sorted=demoSurface.map { facet in
                (facet,facet.vertices.reduce(0){$0+coordinates($1).depth})
            }.sorted { $0.1 < $1.1 }
            for (facet,_) in sorted {
                let path=NSBezierPath()
                path.move(to:pos(facet.vertices[0]));path.line(to:pos(facet.vertices[1]));path.line(to:pos(facet.vertices[2]));path.close()
                facet.tint.withAlphaComponent(0.17).setFill();path.fill()
                NSColor.secondaryLabelColor.withAlphaComponent(0.12).setStroke();path.lineWidth=0.45;path.stroke()
            }
            let bottom=pos(Lab(l:0,a:0,b:0)), top=pos(Lab(l:100,a:0,b:0))
            line(bottom,top,.tertiaryLabelColor);write("L* 100",top)
        }
        let patch=checks[selection]
        for (index,p) in checks.enumerated() where index != selection {
            if inBand(p.prediction){dot(pos(p.prediction),2.4,.secondaryLabelColor,false)}
            if inBand(p.first){dot(pos(p.first),1.8,.tertiaryLabelColor,true)}
        }
        let a=pos(patch.prediction), b=pos(patch.first)
        let showP=inBand(patch.prediction), showM=inBand(patch.first)
        if showP && showM {line(a,b,.labelColor,1.7)}
        if showP {dot(a,6,.systemBlue,false)}
        if showM {dot(b,3.4,.systemOrange,true)}
        if showP || showM {
            let pt=showP ? a : b
            write("V\(selection+1)",.init(x:pt.x+8,y:pt.y-14),12,.labelColor)
        } else {write("V\(selection+1) lies outside this slice",.init(x:8,y:6),12)}
    }
    override func rotate(dx:CGFloat,dy:CGFloat) {
        // Increasing yaw moves the nearest surface toward screen-left.
        yaw-=dx*0.012
        pitch=min(1.45,max(-1.45,pitch+dy*0.012))
    }
}

final class Plot: NavigationCanvas {
    weak var owner: Explorer?

    override var isFlipped:Bool {true}
    var field:NSRect { bounds.insetBy(dx:37,dy:25) }
    func columns(_ width: CGFloat) -> Int { max(1, Int((width-12)/55)) }
    func gridCell(_ slot: Int, width: CGFloat? = nil) -> NSRect {
        let available = width ?? bounds.width
        let cols = columns(available)
        let step = max(1, (available-12)/CGFloat(cols))
        let height = min(42,max(23,step*0.54))
        return NSRect(x:6+CGFloat(slot%cols)*step, y:6+CGFloat(slot/cols)*(height+4), width:max(1,step-4), height:height)
    }
    override var navigationExtent:NSRect? {
        let last=max(0,(owner?.patches.count ?? 1)-1)
        let right=gridCell(min(last,columns(bounds.width)-1)).maxX+6
        return NSRect(x:0,y:0,width:right,height:gridCell(last).maxY+6)
    }
    func cell(_ slot:Int)->NSRect {
        let rect=gridCell(slot)
        return NSRect(origin:displayed(rect.origin),size:NSSize(width:rect.width*zoom,height:rect.height*zoom))
    }
    func reveal(_ slot:Int) {
        let r=cell(slot)
        guard !bounds.intersects(r) else {return}
        pan(dx:bounds.midX-r.midX,dy:bounds.midY-r.midY)
    }
    override func draw(_ dirty:NSRect){
        guard let o=owner else{return}
        NSColor.textBackgroundColor.setFill();bounds.fill()
            for p in o.patches {
                let box=cell(p.slot);guard box.intersects(dirty) else {continue};p.color.setFill();NSBezierPath(roundedRect:box,xRadius:2,yRadius:2).fill()
                if box.width>=33 && box.height>=18 {
                    let textSize=(p.id as NSString).size(withAttributes:[.font:NSFont.systemFont(ofSize:10)])
                    if textSize.width+10<=box.width {
                        let badge=NSRect(x:box.minX+3,y:box.minY+3,width:textSize.width+6,height:14)
                        NSColor.black.withAlphaComponent(0.60).setFill();NSBezierPath(roundedRect:badge,xRadius:3,yRadius:3).fill()
                        write(p.id,NSPoint(x:badge.minX+3,y:badge.minY),10,.white)
                    }
                }
                if o.changed(p.slot) && min(box.width,box.height)>=14 {
                    let corner=NSBezierPath();corner.move(to:NSPoint(x:box.maxX-11,y:box.minY));corner.line(to:NSPoint(x:box.maxX,y:box.minY));corner.line(to:NSPoint(x:box.maxX,y:box.minY+11));corner.close()
                    NSColor.systemOrange.setFill();corner.fill()
                }
                if let role=o.activeRole {
                    if !o.roleMatches(p) {
                        NSColor.textBackgroundColor.withAlphaComponent(0.79).setFill();box.fill()
                    } else {
                        let outline=NSBezierPath(roundedRect:box.insetBy(dx:1,dy:1),xRadius:2,yRadius:2)
                        outline.lineWidth=(p.slot==o.patches[o.selected].originalSlot || p.originalSlot==o.selected) ? 4:2
                        if role==o.ledger.count-1 && p.originalSlot==nil {
                            outline.setLineDash([3,2],count:2,phase:0)
                        }
                        (role==o.ledger.count-1 ? NSColor.systemPurple:NSColor.controlAccentColor).setStroke();outline.stroke()
                    }
                }
                if p.slot==o.selected {
                    let outline=NSBezierPath(roundedRect:box.insetBy(dx:1.6,dy:1.6),xRadius:3,yRadius:3);NSColor.white.setStroke();outline.lineWidth=3;outline.stroke()
                    let outer=NSBezierPath(roundedRect:box.insetBy(dx:-1,dy:-1),xRadius:3,yRadius:3);NSColor.systemBlue.setStroke();outer.lineWidth=2;outer.stroke()
                }
            }
    }
    override func pick(at location:NSPoint) {
        guard let o=owner else{return}
        if let p=o.patches.first(where:{cell($0.slot).contains(location)}) {o.select(p.slot)}
    }
}
struct CheckReading {
    let rgb: [Int], prediction: Lab, first: Lab, reread: Lab, reprint: Lab
    var residual: Double { prediction.distance(reread) }
}
final class MeasurementReview:NSObject,NSTableViewDataSource,NSTableViewDelegate {
    let view=NSView(),table=SortableDataTable()
    var didMeasure:(()->Void)?
    var loadTarget:(()->Void)?,importMeasurements:(()->Void)?
    private(set) var commands=[(button:NSButton,title:String,primary:Bool)]()
    func restore(_ samples:[Patch],_ repeated:[Int:Lab]){
        readings=samples;repeats=repeated;table.reloadData()
    }
    private let state=label("",13),scan=NSButton(),repeatRead=NSButton()
    private(set) var readings:[Patch]=[],repeats:[Int:Lab]=[:]
    private var design:[Patch]=[],preferredRow=0
    override init(){
        super.init()
        scan.title="Simulate scan";scan.target=self;scan.action=#selector(simulate)
        repeatRead.title="Simulate reread";repeatRead.target=self;repeatRead.action=#selector(reread)
        let load=WorkButton("Import Target…"){[weak self] in self?.loadTarget?()}
        let readings=WorkButton("Import Measurements…"){[weak self] in self?.importMeasurements?()}
        let imports=workStack([load,readings]),simulation=workStack([scan,repeatRead,state])
        let actions=workStack([imports,simulation],vertical:true)
        // The workspace lifts these into its toolbar and hides them here; the rows then close up around the status text.
        for row in [imports,simulation,actions] {row.detachesHiddenViews=true}
        commands=[(load,"Import Target…",false),(readings,"Import…",false),(repeatRead,"Simulate Reread",false),(scan,"Simulate Scan",true)]
        let scroll=NSScrollView();scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true
        for (id,title,width) in [("id","Patch",65),("rgb","Device RGB",142),("first","First reading · Lab",165),("repeat","Reread · Lab",165),("delta","Repeat ΔE76",100)] {
            if ["rgb","first","repeat"].contains(id){table.addSwatchColumn(before:id,description:title)}
            let column=NSTableColumn(identifier:.init(id));column.title=title;column.width=CGFloat(width);table.addTableColumn(column)
        }
        table.style = .fullWidth;table.usesAlternatingRowBackgroundColors=true;table.rowHeight=24
        table.sortValue={ [weak self] row,key in
            guard let self else{return nil}
            let patch=self.readings[row]
            return key=="id" ? patch.id:self.repeats[row].map{String(patch.reading.distance($0))}
        }
        for column in table.tableColumns where ["rgb","first","repeat"].contains(column.identifier.rawValue){column.sortDescriptorPrototype=nil}
        table.delegate=self;table.dataSource=self;scroll.documentView=table
        for child in [actions,scroll] as [NSView] {view.addSubview(child);child.translatesAutoresizingMaskIntoConstraints=false}
        NSLayoutConstraint.activate([actions.leadingAnchor.constraint(equalTo:view.leadingAnchor,constant:16),actions.topAnchor.constraint(equalTo:view.topAnchor,constant:8),scroll.topAnchor.constraint(equalTo:actions.bottomAnchor,constant:12),scroll.leadingAnchor.constraint(equalTo:view.leadingAnchor),scroll.trailingAnchor.constraint(equalTo:view.trailingAnchor),scroll.bottomAnchor.constraint(equalTo:view.bottomAnchor)])
    }
    func prepare(_ patches:[Patch],selection:Int){
        let changedSelection=selection != preferredRow
        design=patches;preferredRow=selection
        let matches = !readings.isEmpty && readings.elementsEqual(design,by:{$0.rgb==$1.rgb && $0.kind==$1.kind && $0.originalSlot==$1.originalSlot})
        scan.isEnabled = !matches
        scan.title=readings.isEmpty || matches ? "Simulate scan":"Simulate revised scan"
        state.stringValue=matches ? "\(readings.count) simulated readings":readings.isEmpty ? "\(design.count) patches ready":"Showing the previous scan"
        if matches && (changedSelection || table.selectedRow<0) {select(selection)}
        repeatRead.isEnabled=table.selectedRow>=0
    }
    private func select(_ row:Int){
        guard readings.indices.contains(row) else{return}
        table.selectSourceRow(row)
    }
    @objc func simulate(){
        readings=design;repeats.removeAll();table.reloadData();select(preferredRow);prepare(design,selection:preferredRow);didMeasure?()
    }
    @objc func reread(){
        let index=table.selectedSourceRow
        guard readings.indices.contains(index) else{return}
        let p=readings[index],t=Double(p.slot+1)
        repeats[index]=Lab(l:p.reading.l+0.23*sin(t),a:p.reading.a+0.38*cos(t),b:p.reading.b+0.31*sin(t*2))
        didMeasure?()
        table.resort()
    }
    func tableViewSelectionDidChange(_ note:Notification){repeatRead.isEnabled=table.selectedRow>=0}
    func tableView(_ tableView:NSTableView,sortDescriptorsDidChange old:[NSSortDescriptor]){table.resort()}
    func numberOfRows(in tableView:NSTableView)->Int {readings.count}
    func tableView(_ tableView:NSTableView,viewFor column:NSTableColumn?,row:Int)->NSView?{
        let index=table.sourceRow(row),p=readings[index],second=repeats[index]
        switch column?.identifier.rawValue {
        case "id":return SwatchCell.render(in:tableView,text:p.id,color:nil,hint:nil,font:.systemFont(ofSize:12))
        case "swatch-rgb":return SwatchCell.render(in:tableView,text:"",color:p.color,hint:TableColorSpace.rgb(255).hint,font:nil)
        case "rgb":return SwatchCell.render(in:tableView,text:p.rgb.map(String.init).joined(separator:"  "),color:nil,hint:nil,font:.systemFont(ofSize:12))
        case "first","repeat","swatch-first","swatch-repeat":
            let key=column!.identifier.rawValue,reading=key.hasSuffix("first") ? p.reading:second
            if !key.hasPrefix("swatch-"){return SwatchCell.render(in:tableView,text:reading?.label ?? "—",color:nil,hint:nil,font:.systemFont(ofSize:12))}
            let space=TableColorSpace.lab(.d65)
            return SwatchCell.render(in:tableView,text:"",color:reading.flatMap{space.color([$0.l,$0.a,$0.b])},hint:space.hint,font:.systemFont(ofSize:12))
        default:return SwatchCell.render(in:tableView,text:second.map{String(format:"%.2f",p.reading.distance($0))} ?? "—",color:nil,hint:nil,font:.systemFont(ofSize:12))
        }
    }
}

final class ValidationDemo:NSObject {
    lazy var window:NSWindow={
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:890,height:600),styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
        window.title="Independent validation";window.subtitle="Simulated second sheet · Unused device RGB recipes"
        window.isReleasedWhenClosed=false;window.minSize=NSSize(width:780,height:500)
        window.contentView=scroll;window.center()
        return window
    }()
    let chooser=NSSegmentedControl(labels:["Red midtones 1","Saturated reds","Red midtones 2"],trackingMode:.selectOne,target:nil,action:nil)
    let scroll=NSScrollView()
    let plot=LabView(), slice=LabView()
    private let chartMode=NSSegmentedControl(labels:["3D Lab gamut","Lightness slice"],trackingMode:.selectOne,target:nil,action:nil)
    private let checkPicker=NSPopUpButton(),lightness=NSSlider(value:50,minValue:0,maxValue:100,target:nil,action:nil)
    private let report=NSStackView(),comparison=label("",12)
    let training:[Patch]
    var checks:[CheckReading]=[]
    init(training:[Patch]) {
        self.training=training
        super.init()
        scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true
        let document=InspectorDocument();scroll.documentView=document
        report.orientation = .vertical;report.alignment = .leading;report.spacing=9
        document.addSubview(report);report.translatesAutoresizingMaskIntoConstraints=false
        document.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([document.widthAnchor.constraint(equalTo:scroll.contentView.widthAnchor),document.topAnchor.constraint(equalTo:scroll.contentView.topAnchor),
            report.leadingAnchor.constraint(equalTo:document.leadingAnchor,constant:22),report.trailingAnchor.constraint(equalTo:document.trailingAnchor,constant:-22),
            report.topAnchor.constraint(equalTo:document.topAnchor,constant:18),report.bottomAnchor.constraint(equalTo:document.bottomAnchor,constant:-22)])
        chooser.target=self;chooser.action=#selector(refresh);chooser.selectedSegment=0
        chartMode.target=self;chartMode.action=#selector(updateChart);chartMode.selectedSegment=0
        checkPicker.target=self;checkPicker.action=#selector(selectCheck)
        lightness.target=self;lightness.action=#selector(updateChart);lightness.setAccessibilityLabel("Slice lightness")
        checkPicker.setAccessibilityLabel("Validation patch")
        slice.sliced=true;plot.clipsToBounds=true;slice.clipsToBounds=true
        refresh()
    }
    @objc private func selectCheck(){
        lightness.doubleValue=checks[max(0,checkPicker.indexOfSelectedItem)].prediction.l;updateChart()
    }
    @objc private func updateChart(){
        let index=max(0,checkPicker.indexOfSelectedItem)
        let sample=checks[index]
        comparison.stringValue="V\(index+1)   Predicted Lab  \(sample.prediction.label)   ·   First reading  \(sample.first.label)\nSame-spot reread  \(sample.reread.label)   ·   Separate print  \(sample.reprint.label)"
        for canvas in [plot,slice] {canvas.selection=index;canvas.needsDisplay=true}
        slice.level=lightness.doubleValue;slice.isHidden=chartMode.selectedSegment==0
        plot.isHidden = !slice.isHidden;lightness.isHidden=slice.isHidden
    }
    @objc private func fitChart(){(plot.isHidden ? slice:plot).fitView()}
    func text(_ s:String,_ size:CGFloat=13,_ weight:NSFont.Weight = .regular) {
        let l=NSTextField(wrappingLabelWithString:s);l.font = .systemFont(ofSize:size,weight:weight)
        report.addArrangedSubview(l);l.widthAnchor.constraint(equalTo:report.widthAnchor).isActive=true
    }
    @objc func refresh(){
        for v in report.arrangedSubviews {report.removeArrangedSubview(v);v.removeFromSuperview()}
        report.addArrangedSubview(inspectorHeading("Example measurements"))
        chooser.setAccessibilityLabel("Example reading set")
        report.addArrangedSubview(NSStackView(views:[label("Reading set"),chooser]))
        let scenario=chooser.selectedSegment
        let candidates = scenario==1 ? [[228,6,6],[245,6,6],[255,6,6],[92,94,90],[57,105,166]] :
                                  [[175,31,58],[191,35,62],[205,40,68],[92,94,90],[57,105,166]]
        let trainingCodes=Set(training.map(\.rgb))
        var assigned=trainingCodes
        let inputs=candidates.map { candidate -> [Int] in
            var color=candidate
            while !assigned.insert(color).inserted {
                color[2]=(color[2]+1)%256
                if color[2]==candidate[2] {color[1]=(color[1]+1)%256}
            }
            return color
        }
        checks=inputs.enumerated().map { i,rgb in
            let p=predictLab(rgb)
            let bias = scenario==2 && i<3 ? Double([5,7,6][i]) : 0.0
            let sample=Lab(l:p.l+0.1,a:p.a+0.1+bias,b:p.b-0.1-bias*0.28)
            var first=sample
            if scenario==0 && i==1 {first.l+=4;first.a-=9}
            return CheckReading(rgb:rgb,prediction:p,first:first,reread:Lab(l:sample.l+0.12,a:sample.a-0.09,b:sample.b),
                reprint:Lab(l:sample.l-0.18,a:sample.a+0.15,b:sample.b+0.1))
        }
        text("Five simulated device recipes held out of the fit. Differences below are ΔE76.")
        let headings=["Printer RGB","First vs. model","Reread vs. model","First vs. reread","Reprint vs. reread"]
        let rows=checks.map{c in
            [c.rgb.map(String.init).joined(separator:"  ")]+[c.first.distance(c.prediction),c.residual,c.first.distance(c.reread),c.reread.distance(c.reprint)].map{String(format:"%.2f",$0)}
        }
        let headers=headings.map{label($0,12,.semibold)}
        let cells=[headers]+rows.map{$0.map{label($0,12)}}
        let table=NSGridView(views:cells)
        for column in headers.indices {
            table.column(at:column).width=ceil(cells.map{$0[column].intrinsicContentSize.width}.max() ?? 0)
        }
        table.columnSpacing=16;table.rowSpacing=4
        report.addArrangedSubview(table)
        checkPicker.removeAllItems();checkPicker.addItems(withTitles:checks.indices.map{"V\($0+1)   RGB "+checks[$0].rgb.map(String.init).joined(separator:" ")})
        let controls=NSStackView(views:[chartMode,checkPicker,NSButton(title:"Fit",target:self,action:#selector(fitChart)),lightness,SettingInfoButton(.view,"Validation plot")]);report.addArrangedSubview(controls)
        let canvasHost=NSView();report.addArrangedSubview(canvasHost)
        canvasHost.widthAnchor.constraint(equalTo:report.widthAnchor).isActive=true
        let plotHeight=canvasHost.heightAnchor.constraint(equalTo:scroll.contentView.heightAnchor,multiplier:0.44)
        plotHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([plotHeight,canvasHost.heightAnchor.constraint(greaterThanOrEqualToConstant:200),
            canvasHost.heightAnchor.constraint(lessThanOrEqualToConstant:420)])
        for canvas in [plot,slice] {
            canvas.checks=checks;canvas.frame=canvasHost.bounds;canvas.autoresizingMask=[.width,.height];canvasHost.addSubview(canvas)
        }
        comparison.cell?.wraps=true;report.addArrangedSubview(comparison);comparison.widthAnchor.constraint(equalTo:report.widthAnchor).isActive=true;selectCheck()
        text("Blue ring  Prediction     Orange dot  First reading",11)
        scroll.layoutSubtreeIfNeeded()
        scroll.documentView?.scroll(.zero)
    }
}

final class WorkflowSidebar:NSScrollView,NSTableViewDataSource,NSTableViewDelegate {
    let table=NSTableView()
    private var updatingRows=false
    private typealias Row=(title:String,symbol:String?,stage:Int?)
    private var rows:[Row]
    private let projectRow:Int,profilesStage:Int
    private let choose:(Int)->Void
    /// The project being worked in, named on the Project row. With none, the row offers to choose one.
    var projectTitle:String? {
        didSet {
            guard oldValue != projectTitle else{return}
            rows[projectRow].title=projectTitle ?? "No Project"
            table.reloadData(forRowIndexes:IndexSet(integer:projectRow),columnIndexes:IndexSet(integer:0))
        }
    }

    /// Every row is listed whether or not a project is open: a tool with no project works in its own area, and the
    /// Project row asks for a project when it needs one.
    init(stages:[(title:String,symbol:String)],tools:Int,overview:Int,choose:@escaping (Int)->Void){
        self.choose=choose;profilesStage=stages.count+1
        var items:[Row]=[("Library",nil,nil),("Projects","folder",stages.count),("Profiles","paintpalette",stages.count+1),
                         ("Printers","printer",stages.count+4),("Papers","doc",stages.count+5),
                         ("Project",nil,nil),("No Project","flag",overview),("Tools",nil,nil)]
        projectRow=6
        for (index,stage) in stages.prefix(tools).enumerated(){items.append((stage.title,stage.symbol,index))}
        items.append(("Spot Read","eyedropper",stages.count+3))
        rows=items
        super.init(frame:.zero)
        table.addTableColumn(NSTableColumn(identifier:.init("stage")))
        table.headerView=nil;table.style = .sourceList;table.rowSizeStyle = .medium
        table.delegate=self;table.dataSource=self;table.allowsEmptySelection=false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        hasVerticalScroller=true;autohidesScrollers=true;documentView=table
        table.setAccessibilityLabel("Library, project and tools")
    }
    required init?(coder:NSCoder){fatalError()}
    func numberOfRows(in tableView:NSTableView)->Int {rows.count}
    func tableView(_ tableView:NSTableView,isGroupRow row:Int)->Bool {rows[row].stage==nil}
    func tableView(_ tableView:NSTableView,shouldSelectRow row:Int)->Bool {rows[row].stage != nil}
    func tableView(_ tableView:NSTableView,viewFor column:NSTableColumn?,row:Int)->NSView?{
        let item=rows[row],cell=NSTableCellView()
        let text=NSTextField(labelWithString:item.title)
        text.lineBreakMode = .byTruncatingTail
        cell.textField=text;cell.addSubview(text);text.translatesAutoresizingMaskIntoConstraints=false
        if item.stage==nil {text.font = .systemFont(ofSize:11,weight:.semibold);text.textColor = .secondaryLabelColor}
        if row==projectRow {cell.toolTip=projectTitle ?? "Choose a project or start one. The tools work without a project."}
        var leading=text.leadingAnchor.constraint(equalTo:cell.leadingAnchor,constant:4)
        if let symbol=item.symbol,let image=NSImage(systemSymbolName:symbol,accessibilityDescription:nil){
            let icon=NSImageView(image:image)
            cell.imageView=icon;cell.addSubview(icon);icon.translatesAutoresizingMaskIntoConstraints=false
            leading=text.leadingAnchor.constraint(equalTo:icon.trailingAnchor,constant:6)
            NSLayoutConstraint.activate([icon.leadingAnchor.constraint(equalTo:cell.leadingAnchor,constant:2),icon.centerYAnchor.constraint(equalTo:cell.centerYAnchor),icon.widthAnchor.constraint(equalToConstant:20)])
        }
        NSLayoutConstraint.activate([leading,text.centerYAnchor.constraint(equalTo:cell.centerYAnchor),text.trailingAnchor.constraint(lessThanOrEqualTo:cell.trailingAnchor)])
        return cell
    }
    /// The titles of the rows that open a page, in order.
    var pageTitles:[String] {rows.filter{$0.stage != nil}.map(\.title)}
    func select(_ stage:Int){
        // A project's revisions are compared on the Profiles page, which has the one row.
        let shown=stage==8 ? profilesStage:stage
        guard let row=rows.firstIndex(where:{$0.stage==shown}) else{return}
        // Selecting a row opens its page, except where the row stands in for the page already shown.
        updatingRows=shown != stage;table.selectRowIndexes(IndexSet(integer:row),byExtendingSelection:false);updatingRows=false
    }
    func tableViewSelectionDidChange(_ notification:Notification){
        let row=table.selectedRow
        if !updatingRows,rows.indices.contains(row),let index=rows[row].stage {choose(index)}
    }
}

private final class WorkspaceWindow:WorkDropWindow {
    // A verification run stays in the background, where no window is key. Its window answers as key, so the
    // controls in it take clicks and keys as they do for a person using the app.
    override var isKeyWindow:Bool {testRun || super.isKeyWindow}
    override var isMainWindow:Bool {testRun || super.isMainWindow}
    override func sendEvent(_ event:NSEvent){
        if event.type == .leftMouseDown,let editor=firstResponder as? NSTextView,editor.isFieldEditor,
           let field=editor.delegate as? NSTextField,let content=contentView,let parent=content.superview,
           let hit=content.hitTest(parent.convert(event.locationInWindow,from:nil)),
           hit !== field && !hit.isDescendant(of:field) && hit !== editor && !hit.isDescendant(of:editor) {
            makeFirstResponder(nil)
        }
        super.sendEvent(event)
    }
}

private func verifyClick(in view:NSView,at location:NSPoint){
        let window=view.window!
        let point=view.convert(location,to:nil)
        for type in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
            window.sendEvent(NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1)!)
        }
}

private enum SetupScope:String,CaseIterable {
    case setup,printer,paper
    var label:String {rawValue.capitalized}
    /// The fields a saved printer or paper holds, in the order its page lists them.
    static func fieldTitles(_ scope:SetupScope)->[(key:String,title:String)] {
        switch scope {
        case .printer:return [("printerModel","Printer model"),("printerUnit","Printer unit"),("inkSet","Ink set"),("printerCalibration","Calibration"),("firmware","Firmware"),("driverVersion","Driver / media database")]
        case .paper:return [("paperName","Paper"),("paperSide","Printable side")]
        case .setup:return []
        }
    }
    func includes(_ key:String)->Bool {
        switch self {
        case .setup:return true
        case .printer:return ["printerModel","printerUnit","inkSet","printerCalibration","firmware","driverVersion"].contains(key)
        case .paper:return ["paperName","paperSide"].contains(key)
        }
    }
}

private final class PrinterSetup:NSObject,NSTextFieldDelegate {
    let view=NSView()
    private let defaults:UserDefaults
    /// The workspace shows this command in its toolbar.
    fileprivate var continueButton:NSButton?
    private let key="printerSetup.draft.v1"
    private let details=InspectorForm()
    private var menus=[SetupScope:NSPopUpButton]()
    private var library:[String:[String:[String:String]]]
    private let libraryKey="printerSetup.library.v1"
    private var chosen:[String:String]
    var setupNames:[String] {(library["setup"] ?? [:]).keys.sorted{$0.localizedStandardCompare($1) == .orderedAscending}}
    var hasUnsavedDraft:Bool {!record.isEmpty && !(library["setup"] ?? [:]).values.contains(record)}
    private var fields=[String:NSTextField]()
    private(set) var record:[String:String]
    var changed:(()->Void)?
    var renamed:((SetupScope,String,String)->Void)?
    var selectedNames:[String:String] {chosen}
    func restoreProject(_ values:[String:String],names:[String:String]){
        record=values;chosen=names
        for (key,field) in fields {field.stringValue=values[key] ?? ""}
        defaults.set(record,forKey:key);persistSelection();refreshMenus()
    }
    private let proceed:()->Void
    private let disclosure=NSButton()
    init(defaults:UserDefaults,proceed:@escaping ()->Void){
        self.defaults=defaults;self.proceed=proceed
        library=defaults.dictionary(forKey:libraryKey) as? [String:[String:[String:String]]] ?? [:]
        record=defaults.dictionary(forKey:key) as? [String:String] ?? [:]
        chosen=defaults.dictionary(forKey:"printerSetup.selection.v1") as? [String:String] ?? [:]
        super.init()
        if defaults.object(forKey:"printerSetup.selection.v1")==nil {matchComponents(SetupScope.allCases)}
        let scroll=NSScrollView(),document=InspectorDocument(),body=NSStackView(),main=InspectorForm()
        scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true;scroll.drawsBackground=false
        scroll.documentView=document;view.addSubview(scroll);document.addSubview(body)
        for stack in [body,main,details] {stack.orientation = .vertical;stack.alignment = .leading;stack.spacing=10}
        for element in [scroll,document,body] {element.translatesAutoresizingMaskIntoConstraints=false}
        func field(_ form:InspectorForm,_ name:String,_ topic:SettingHelp){
            let field=NSTextField(string:record[topic.rawValue] ?? "")
            field.identifier = .init(topic.rawValue);field.delegate=self
            form.addSetting(name,control:field,help:SettingInfoButton(topic,name))
            fields[topic.rawValue]=field
        }
        let saved=NSStackView();saved.spacing=10;saved.alignment = .top
        for scope in SetupScope.allCases {
            let menu=NSPopUpButton(frame:.zero,pullsDown:true)
            menu.setAccessibilityLabel("Saved "+scope.rawValue);menus[scope]=menu
            let caption=label(scope.label,12,.medium);caption.textColor = .secondaryLabelColor
            let group=NSStackView(views:[caption,menu]);group.orientation = .vertical;group.alignment = .leading;group.spacing=4
            saved.addArrangedSubview(group)
            menu.widthAnchor.constraint(equalToConstant:145).isActive=true
            menu.cell?.lineBreakMode = .byTruncatingTail
        }
        body.addArrangedSubview(saved)
        main.addSection("Printer and paper")
        field(main,"Printer model",.printerModel);field(main,"Paper",.paperName);field(main,"Printable side",.paperSide)
        main.addSection("Print settings")
        field(main,"Media setting",.baseMedium);field(main,"Print quality",.qualitySetting)
        details.addSection("Printer details")
        field(details,"Printer unit",.printerUnit);field(details,"Ink set",.inkSet);field(details,"Calibration",.printerCalibration)
        field(details,"Firmware",.firmware);field(details,"Driver / media database",.driverVersion)
        details.addSection("Media and print path")
        field(details,"Ink Usage",.inkUsage);field(details,"Black ink / clear coat",.inkBehavior)
        field(details,"Application / version",.printApp);field(details,"Print direction",.printDirection)
        field(details,"Color correction",.colorBypass)
        InspectorForm.alignLabels(in:[main,details])
        disclosure.title="Additional settings";disclosure.setButtonType(.toggle)
        disclosure.isBordered=false;disclosure.image=NSImage(systemSymbolName:"chevron.right",accessibilityDescription:nil)
        disclosure.alternateImage=NSImage(systemSymbolName:"chevron.down",accessibilityDescription:nil);disclosure.imagePosition = .imageLeading
        disclosure.target=self;disclosure.action=#selector(toggleDetails)
        disclosure.setAccessibilityLabel("Additional settings")
        for item in [main,disclosure,details] as [NSView] {body.addArrangedSubview(item)}
        body.setCustomSpacing(20,after:disclosure)
        details.isHidden=true;refreshMenus()
        let next=NSButton(title:"Design patches →",target:self,action:#selector(continueDesign));continueButton=next
        view.addSubview(next);next.translatesAutoresizingMaskIntoConstraints=false
        let preferred=body.widthAnchor.constraint(equalToConstant:600);preferred.priority = .defaultHigh
        NSLayoutConstraint.activate([scroll.leadingAnchor.constraint(equalTo:view.leadingAnchor),scroll.trailingAnchor.constraint(equalTo:view.trailingAnchor),scroll.topAnchor.constraint(equalTo:view.topAnchor),scroll.bottomAnchor.constraint(equalTo:next.topAnchor,constant:-12),next.trailingAnchor.constraint(equalTo:view.trailingAnchor,constant:-20),next.bottomAnchor.constraint(equalTo:view.bottomAnchor,constant:-16),
            document.widthAnchor.constraint(equalTo:scroll.contentView.widthAnchor),document.topAnchor.constraint(equalTo:scroll.contentView.topAnchor),body.leadingAnchor.constraint(equalTo:document.leadingAnchor,constant:20),body.trailingAnchor.constraint(lessThanOrEqualTo:document.trailingAnchor,constant:-16),body.topAnchor.constraint(equalTo:document.topAnchor,constant:8),body.bottomAnchor.constraint(equalTo:document.bottomAnchor,constant:-16),preferred,main.widthAnchor.constraint(equalTo:body.widthAnchor),details.widthAnchor.constraint(equalTo:body.widthAnchor)])
    }
    private func refreshMenus(){
        defer {changed?()}
        for (scope,popup) in menus {
            let values=record.filter{scope.includes($0.key)}
            let entries=library[scope.rawValue] ?? [:]
            let names=entries.keys.sorted{$0.localizedStandardCompare($1) == .orderedAscending}
            let match=chosen[scope.rawValue].flatMap{entries[$0] == nil ? nil:$0}
            let edited=match.map{entries[$0] != values} ?? false
            popup.removeAllItems()
            popup.addItem(withTitle:match.map{$0+(edited ? " (edited)":"")} ?? (values.isEmpty ? "Choose \(scope.rawValue)…":"Not saved"))
            guard let menu=popup.menu else{continue}
            menu.autoenablesItems=false
            for name in names {
                let item=menu.addItem(withTitle:name,action:#selector(recallItem(_:)),keyEquivalent:"")
                item.target=self;item.representedObject=scope.rawValue;item.state=name==match ? .on:.off
            }
            if !names.isEmpty {menu.addItem(.separator())}
            func action(_ title:String,_ selector:Selector,enabled:Bool=true){
                let item=menu.addItem(withTitle:title,action:selector,keyEquivalent:"")
                item.target=self;item.representedObject=scope.rawValue;item.isEnabled=enabled
            }
            if let match {action("Update “\(match)”",#selector(updateItem(_:)),enabled:edited && !values.isEmpty)}
            // With nothing saved under these values, one choice adds them as typed; a copy of a saved record is named.
            let typed=typedName(scope)
            if match==nil {action(typed.isEmpty ? "Add what you type as a new \(scope.rawValue)":"Add “\(typed)” to \(scope.rawValue.capitalized)s",#selector(addTyped(_:)),enabled:!typed.isEmpty)}
            else {action("Save as new \(scope.rawValue)…",#selector(nameItem(_:)),enabled:!values.isEmpty)}
            if let match {
                menu.addItem(.separator())
                action("Rename “\(match)”…",#selector(renameItem(_:)))
                action("Delete “\(match)”…",#selector(deleteItem(_:)))
            }
            popup.toolTip=match ?? "Choose a saved \(scope.rawValue), or add what you have typed as a new one."
        }
    }
    @objc private func recallItem(_ item:NSMenuItem){
        guard let raw=item.representedObject as? String,let scope=SetupScope(rawValue:raw),let saved=library[raw]?[item.title] else{return}
        recall(scope,name:item.title,values:saved)
    }
    private func matchComponents(_ scopes:[SetupScope]){
        for scope in scopes {
            let values=record.filter{scope.includes($0.key)}
            let entries=library[scope.rawValue] ?? [:]
            if let name=chosen[scope.rawValue],entries[name]==values {continue}
            chosen[scope.rawValue]=entries.keys.sorted().first{entries[$0]==values}
        }
    }
    private func persistSelection(){defaults.set(chosen,forKey:"printerSetup.selection.v1")}
    private func recall(_ scope:SetupScope,name:String,values saved:[String:String]){
        view.window?.makeFirstResponder(nil)
        chosen[scope.rawValue]=name
        record=record.filter{!scope.includes($0.key)}.merging(saved){_,new in new}
        if scope == .setup {matchComponents([.printer,.paper])}
        persistSelection()
        for (key,field) in fields where scope.includes(key) {field.stringValue=record[key] ?? ""}
        defaults.set(record,forKey:key);refreshMenus()
    }
    private func saveItem(_ scope:SetupScope,name:String){
        chosen[scope.rawValue]=name;persistSelection()
        library[scope.rawValue,default:[:]][name]=record.filter{scope.includes($0.key)}
        defaults.set(library,forKey:libraryKey);refreshMenus()
    }
    func records(_ scope:SetupScope)->[(name:String,values:[String:String])] {
        (library[scope.rawValue] ?? [:]).map{(name:$0.key,values:$0.value)}.sorted{$0.name.localizedStandardCompare($1.name) == .orderedAscending}
    }
    /// What stops `name` being a record's name: nil when it can be, nothing to say while it is empty, or the
    /// sentence for a name another record has.
    func nameProblem(_ scope:SetupScope,_ name:String,replacing old:String?)->String? {
        guard !name.isEmpty else{return ""}
        let taken=library[scope.rawValue]?.keys.contains{$0.caseInsensitiveCompare(name) == .orderedSame && $0 != old}==true
        return taken ? "Another \(scope.rawValue) is already named “\(name)”.":nil
    }
    /// Adds a record, or replaces the one being edited. False when the name is empty or already taken.
    @discardableResult func storeRecord(_ scope:SetupScope,name:String,values:[String:String],replacing old:String?)->Bool {
        let raw=scope.rawValue
        guard nameProblem(scope,name,replacing:old)==nil else{return false}
        if let old,old != name {changeName(scope,from:old,to:name)}
        library[raw,default:[:]][name]=values
        defaults.set(library,forKey:libraryKey);refreshMenus();return true
    }
    func removeRecord(_ scope:SetupScope,name:String){changeName(scope,from:name,to:nil)}
    /// The name a new record takes from what has been typed: the printer model, the paper, or the three that name a setup.
    private func typedName(_ scope:SetupScope)->String {
        let keys:[String]
        switch scope {
        case .setup:keys=["printerModel","paperName","qualitySetting"]
        case .printer:keys=["printerModel","printerUnit"]
        case .paper:keys=["paperName","paperSide"]
        }
        return keys.compactMap{record[$0]}.joined(separator:" · ")
    }
    /// Saves what is typed as a new record at once, under the name it was typed with, so adding a printer or a paper
    /// never means leaving the page.
    @objc private func addTyped(_ item:NSMenuItem){
        guard let raw=item.representedObject as? String,let scope=SetupScope(rawValue:raw) else{return}
        view.window?.makeFirstResponder(nil)
        let base=typedName(scope);guard !base.isEmpty else{return}
        var name=base,copy=2
        while library[raw]?.keys.contains(where:{$0.caseInsensitiveCompare(name) == .orderedSame})==true {name=base+" \(copy)";copy+=1}
        saveItem(scope,name:name)
    }
    func startSetup(named name:String?){
        if let name {
            guard let saved=library["setup"]?[name] else{return}
            recall(.setup,name:name,values:saved)
        } else {
            chosen.removeAll();record.removeAll()
            for field in fields.values {field.stringValue=""}
            defaults.set(record,forKey:key);persistSelection();refreshMenus()
        }
    }
    @objc private func updateItem(_ item:NSMenuItem){
        guard let raw=item.representedObject as? String,let scope=SetupScope(rawValue:raw),let name=chosen[raw] else{return}
        saveItem(scope,name:name)
    }
    private func changeName(_ scope:SetupScope,from old:String,to new:String?){
        let raw=scope.rawValue
        guard let saved=library[raw]?.removeValue(forKey:old) else{return}
        if let new {library[raw]?[new]=saved}
        if chosen[raw]==old {chosen[raw]=new;persistSelection()}
        defaults.set(library,forKey:libraryKey)
        if let new {renamed?(scope,old,new)}
        refreshMenus()
    }
    @objc private func deleteItem(_ item:NSMenuItem){
        guard let raw=item.representedObject as? String,let scope=SetupScope(rawValue:raw),let name=chosen[raw],let window=view.window else{return}
        let alert=NSAlert();alert.messageText="Delete “\(name)” from saved \(raw)s?"
        alert.informativeText="Your current form values will stay in the draft."
        alert.addButton(withTitle:"Cancel");alert.addButton(withTitle:"Delete").hasDestructiveAction=true
        alert.beginSheetModal(for:window){response in
            if response == .alertSecondButtonReturn {self.changeName(scope,from:name,to:nil)}
        }
    }
    @objc private func renameItem(_ item:NSMenuItem){promptForName(item,renaming:true)}
    @objc private func nameItem(_ item:NSMenuItem){promptForName(item,renaming:false)}
    private func promptForName(_ item:NSMenuItem,renaming:Bool){
        guard let raw=item.representedObject as? String,let scope=SetupScope(rawValue:raw),let window=view.window else{return}
        let keys:[String]
        switch scope {
        case .setup:keys=["printerModel","paperName","qualitySetting"]
        case .printer:keys=["printerModel","printerUnit"]
        case .paper:keys=["paperName","paperSide"]
        }
        let old=chosen[raw]
        let suggestion=renaming ? old ?? "":old.map{$0+" copy"} ?? keys.compactMap{record[$0]}.joined(separator:" · ")
        let verb=renaming ? "Rename":"Save"
        let alert=NSAlert();alert.messageText="\(verb) \(raw)"
        let input=NSTextField(string:suggestion.isEmpty ? scope.label:suggestion)
        input.setAccessibilityLabel("\(scope.label) name")
        alert.addButton(withTitle:verb);alert.addButton(withTitle:"Cancel")
        alert.fitAccessory(input,relativeTo:window,preferredWidth:320)
        alert.window.initialFirstResponder=input
        alert.beginSheetModal(for:window){response in
            guard response == .alertFirstButtonReturn else{return}
            let name=input.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !name.isEmpty,self.library[raw]?.keys.contains(where:{$0.caseInsensitiveCompare(name) == .orderedSame && !(renaming && $0==old)}) != true else{
                let error=NSAlert();error.messageText="Choose a unique \(raw) name";error.beginSheetModal(for:window);return
            }
            if renaming,let old {self.changeName(scope,from:old,to:name)}
            else {self.saveItem(scope,name:name)}
        }
    }
    @objc private func toggleDetails(){details.isHidden=disclosure.state != .on}
    @objc private func continueDesign(){proceed()}
    func controlTextDidChange(_ note:Notification){
        guard let field=note.object as? NSTextField,let id=field.identifier?.rawValue else{return}
        let value=field.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        record[id]=value.isEmpty ? nil:value
        defaults.set(record,forKey:key);refreshMenus()
    }
    func verifyTyped(_ values:[String:String]){
        for (key,value) in values {
            let field=fields[key]!;field.stringValue=value;controlTextDidChange(Notification(name:NSControl.textDidChangeNotification,object:field))
        }
    }
    func verifyDraft(){
        let input=fields["printerModel"]!
        view.window!.makeFirstResponder(input)
        let editor=input.currentEditor() as! NSTextView
        editor.selectAll(nil);editor.insertText("Test printer",replacementRange:editor.selectedRange())
        precondition((defaults.dictionary(forKey:key)?["printerModel"] as? String)=="Test printer")
        verifyClick(in:view,at:NSPoint(x:view.bounds.maxX-8,y:8))
        precondition(input.currentEditor()==nil)
        let add=menus[.printer]!.menu!.items.first{$0.action == #selector(addTyped(_:))}!
        precondition(add.title=="Add “Test printer” to Printers" && add.isEnabled && menus[.printer]!.title=="Not saved","A printer that is typed and not saved can be added from its own menu: \(add.title)")
        addTyped(add)
        precondition(library["printer"]?["Test printer"]?["printerModel"]=="Test printer" && chosen["printer"]=="Test printer" && menus[.printer]!.title=="Test printer","Adding saves what was typed under its own name and selects it, with no name to ask for")
        removeRecord(.printer,name:"Test printer")
        saveItem(.printer,name:"Studio")
        func edit(_ key:String,_ value:String){
            let field=fields[key]!;field.stringValue=value;controlTextDidChange(Notification(name:NSControl.textDidChangeNotification,object:field))
        }
        edit("paperName","Matte");edit("qualitySetting","High")
        saveItem(.paper,name:"Matte stock");saveItem(.setup,name:"Matte proof")
        edit("paperName","Gloss");edit("paperSide","Back");edit("printerModel","Second printer");edit("qualitySetting","Standard")
        recallItem(menus[.paper]!.item(withTitle:"Matte stock")!)
        precondition(record["paperSide"]==nil && record["paperName"]=="Matte" && record["printerModel"]=="Second printer" && record["qualitySetting"]=="Standard")
        recallItem(menus[.printer]!.item(withTitle:"Studio")!)
        precondition(record["printerModel"]=="Test printer" && record["qualitySetting"]=="Standard")
        let restored=PrinterSetup(defaults:defaults,proceed:{})
        restored.recallItem(restored.menus[.setup]!.item(withTitle:"Matte proof")!)
        precondition(restored.record["qualitySetting"]=="High")
        recallItem(menus[.setup]!.item(withTitle:"Matte proof")!)
        for scope in SetupScope.allCases {
            let field=scope == .paper ? "paperName":scope == .printer ? "printerModel":"qualitySetting"
            let raw=scope.rawValue,original=chosen[raw]!,before=record[field]!
            edit(field,"Changed")
            let action=menus[scope]!.menu!.items.first{$0.action == #selector(updateItem(_:))}!
            precondition(action.isEnabled && menus[scope]!.title.contains("(edited)"))
            updateItem(action);precondition(library[raw]?[original]?[field]=="Changed")
            edit(field,before);saveItem(scope,name:"Copy")
            precondition(library[raw]?[original]?[field]=="Changed")
            edit(field,"Draft only");changeName(scope,from:"Copy",to:"Renamed")
            precondition(library[raw]?["Renamed"]?[field]==before && record[field]=="Draft only")
            changeName(scope,from:"Renamed",to:nil);precondition(library[raw]?["Renamed"]==nil && chosen[raw]==nil)
            edit(field,before);saveItem(scope,name:original)
        }
        disclosure.performClick(nil);precondition(!details.isHidden)
        disclosure.performClick(nil);precondition(details.isHidden)
        continueDesign()
    }
}

struct ProjectRevision:Codable,Equatable {
    let id:UUID, name:String, added:Date
    var keptWork:UUID?,occurrence:UUID?
    var profileDescription:String?
    var basis:ProfileBasis?
    var title:String {profileDescription?.isEmpty==false ? profileDescription! : name}
}
struct ProfileProject:Codable,Equatable {
    let id:UUID
    var name:String?,condition:[String:String]=[:],chosen:[String:String]=[:]
    var stage=0,completed=false,modified=Date()
    var total=48,validation=0,repeats=0,boundary=12,source=0,automatic=false,selected=0
    /// Gray-axis patches for each patch source. A project saved before the count existed has none recorded.
    var grays:[Int]?
    var baseline=[12,24,4,8,0,0],layout:TargetPreset?,scenario=0
    /// A plan saved before the White, black group recorded five counts and had no white or black patches.
    var groupBaseline:[Int] {baseline.count==5 ? Array(baseline.prefix(3))+[0]+baseline.suffix(2):baseline}
    var layoutTab:Int?,layoutPage:Int?,layoutPresetName:String?,layoutLastTotal:Int?
    var targets:[URL]=[],revisions:[ProjectRevision]=[]
    var chart:ProjectChart?
    var chartCompanions:[WorkFile]?
    var printJobs:[PrintJobSnapshot]?
    var activeTarget:String?,measurementSelection:[String:String]?,extraReadings:[WorkFile]?
    var readingTargets:[String:String]?
    /// The light and observer last chosen in this project's Build sheet.
    var buildBasis:ProfileBasis?
    var spotChecks:[SpotCheck]?
    /// The working area the tools use when no project is open. It is saved like a project so nothing made in it is
    /// lost, but it is not listed under Projects until it is kept as one.
    var unfiled:Bool?
    var goal:ProjectGoal?
    var created:Date?
    var title:String {
        if unfiled==true {return "Work not in a project"}
        if let name{return name}
        let parts=["printerModel","paperName","qualitySetting"].compactMap{condition[$0]}
        return parts.isEmpty ? "Untitled project":parts.joined(separator:" · ")
    }
}
/// What a project is for. It decides which steps the project's overview lists.
enum ProjectGoal:String,Codable,CaseIterable {
    case create,improve,monitor
    var title:String {
        switch self {
        case .create:return "Make a new profile"
        case .improve:return "Improve a profile I have"
        case .monitor:return "Keep a profile in check"
        }
    }
}
struct ProjectScan:Codable {let readings:[Patch],repeats:[Int:Lab]}
private final class ProjectTable:SortableDataTable {
    var deleteSelection:(()->Void)?
    override func keyDown(with event:NSEvent) {
        let modifiers=event.modifierFlags.intersection([.command,.control,.option,.shift])
        // Delete alone and ⌘Delete both ask before moving the selected project to the Trash.
        if modifiers.subtracting(.command).isEmpty,event.charactersIgnoringModifiers=="\u{7F}",selectedRow>=0 {deleteSelection?();return}
        if modifiers.isEmpty,["\r","\u{3}"].contains(event.charactersIgnoringModifiers ?? ""),selectedRow>=0 {
            sendAction(doubleAction,to:target)
            return
        }
        super.keyDown(with:event)
    }

    override func validateProposedFirstResponder(_ responder:NSResponder,for event:NSEvent?)->Bool {
        if responder is WorkButton {return true}
        return super.validateProposedFirstResponder(responder,for:event)
    }
    override func frameOfCell(atColumn column:Int,row:Int)->NSRect {
        var frame=super.frameOfCell(atColumn:column,row:row)
        if tableColumns.indices.contains(column),tableColumns[column].identifier.rawValue=="delete" {
            let columnFrame=rect(ofColumn:column)
            frame.origin.x=columnFrame.minX
            frame.size.width=columnFrame.width
        }
        return frame
    }
}

private final class ProjectList:NSObject,NSTableViewDataSource,NSTableViewDelegate {
    let table=ProjectTable(),scroll=NSScrollView()
    private let trashImage=NSImage(systemSymbolName:"trash",accessibilityDescription:nil)!
    private let openImage=NSImage(systemSymbolName:"chevron.forward",accessibilityDescription:nil)
    private var conditions=[UUID:String]()
    var rows:[ProfileProject]=[]
    /// Its revisions button lists a project's ICC revisions without opening it.
    var revisions:((UUID)->Void)?
    /// Opening a row shows the project's overview; a project has no other way in from the list.
    var overview:((UUID)->Void)?
    var delete:((ProfileProject)->Void)?
    var duplicate:((ProfileProject)->Void)?
    override init(){
        super.init()
        table.style = .fullWidth
        for (id,title,width) in [("project","Project",250),("status","Status",95),("date","Last activity",140),("icc","ICC revisions",90)] {
            let column=NSTableColumn(identifier:.init(id));column.title=title;column.width=CGFloat(width)
            column.resizingMask=[.autoresizingMask,.userResizingMask]
            table.addTableColumn(column)
        }
        let action=NSTableColumn(identifier:.init("delete"))
        // Padding keeps the icon clear of the row's selection edge.
        let width=ceil(trashImage.size.width)+20
        action.title="";action.minWidth=width;action.maxWidth=width;action.width=width;action.resizingMask=[]
        table.addTableColumn(action)
        table.autoresizingMask = [.width];table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.delegate=self;table.dataSource=self;table.rowHeight=44
        table.allowsColumnReordering=false
        table.target=self;table.doubleAction=#selector(activate);table.setAccessibilityLabel("Profile projects")
        table.deleteSelection={[weak self] in self?.act(on:self?.table.selectedRow ?? -1){self?.delete?($0)}}
        let menu=NSMenu()
        menu.addItem(withTitle:"Open",action:#selector(openClicked),keyEquivalent:"").target=self
        menu.addItem(withTitle:"Duplicate",action:#selector(duplicateClicked),keyEquivalent:"").target=self
        menu.addItem(.separator())
        menu.addItem(withTitle:"Move to Trash…",action:#selector(deleteClicked),keyEquivalent:"").target=self
        table.menu=menu
        table.setAccessibilityHelp("Select a project and press Return to open its overview.")
        table.sortValue={ [weak self] row,key in
            guard let self else{return nil}
            let p=self.rows[row]
            switch key {
            case "project":return p.title
            case "status":return p.completed ? "Completed":"In progress"
            case "date":return String(p.modified.timeIntervalSinceReferenceDate)
            case "icc":return String(p.revisions.count)
            default:return nil
            }
        }
        scroll.documentView=table;scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true
    }
    /// The line under a project's title.
    func detail(_ id:UUID)->String? {conditions[id]}
    func describeConditions(_ projects:[ProfileProject]) {
        let fields=PrintJobSnapshot.fields+PrintJobSnapshot.details
        conditions.removeAll(keepingCapacity:true)
        for group in Dictionary(grouping:projects,by:\.title).values {
            let differences=fields.filter{field in Set(group.map{$0.condition[field.0] ?? ""}).count>1}
            for project in group {
                let fieldsToShow = differences.isEmpty
                    // The printer, paper and quality are added only where the title does not already say them,
                    // so a copy reads as its original does.
                    ? fields.filter{field in
                        if ["baseMedium","inkUsage"].contains(field.0) {return true}
                        guard ["printerModel","paperName","qualitySetting"].contains(field.0),let value=project.condition[field.0] else{return false}
                        return !project.title.localizedCaseInsensitiveContains(value)
                    }
                    : differences
                conditions[project.id]=fieldsToShow.compactMap{key,caption in
                    if let value=project.condition[key],!value.isEmpty {return caption+" "+value}
                    return differences.isEmpty ? nil:caption+" not recorded"
                }.joined(separator:" · ")
            }
        }
    }

    func show(_ projects:[ProfileProject]) {
        let old=table.selectedSourceRow
        let selected=rows.indices.contains(old) ? rows[old].id:nil
        rows=projects
        table.reloadData()
        if let selected,let index=rows.firstIndex(where:{$0.id==selected}) {table.selectSourceRow(index)}
        else {table.deselectAll(nil)}
    }

    func tableView(_ tableView:NSTableView,sortDescriptorsDidChange old:[NSSortDescriptor]){table.resort()}
    @objc private func activate(){let i=table.selectedSourceRow;if rows.indices.contains(i){overview?(rows[i].id)}}
    private func act(on displayed:Int,_ action:(ProfileProject)->Void){
        guard displayed>=0,displayed<table.numberOfRows else{return}
        action(rows[table.sourceRow(displayed)])
    }
    @objc private func openClicked(){act(on:table.clickedRow){overview?($0.id)}}
    @objc private func deleteClicked(){act(on:table.clickedRow){delete?($0)}}
    @objc private func duplicateClicked(){act(on:table.clickedRow){duplicate?($0)}}
    /// Selects a project's row and brings it into view.
    func select(_ id:UUID){if let index=rows.firstIndex(where:{$0.id==id}) {table.selectSourceRow(index)}}
    func numberOfRows(in tableView:NSTableView)->Int {rows.count}
    func tableView(_ tableView:NSTableView,viewFor column:NSTableColumn?,row:Int)->NSView? {
        let p=rows[table.sourceRow(row)],content:NSView,cell=NSTableCellView()
        switch column?.identifier.rawValue {
        case "project":
            let field=label(p.title,13,.medium);field.lineBreakMode = .byTruncatingTail;cell.textField=field
            if let detail=conditions[p.id],!detail.isEmpty {
                let detailField=label(detail,11);detailField.textColor = .secondaryLabelColor;detailField.lineBreakMode = .byTruncatingTail
                let lines=workStack([field,detailField],vertical:true);lines.spacing=1
                content=lines;cell.toolTip=p.title+"\n"+detail
            }else{content=field;cell.toolTip=p.title}
        case "status":content=label(p.completed ? "Completed":"In progress",12)
        case "date":content=label(p.modified.formatted(date:.abbreviated,time:.shortened),11)
        case "icc":
            let count=p.revisions.count
            if count==0 {
                let empty=label("0 revisions",11);empty.textColor = .secondaryLabelColor;content=empty
            }else{
                let title="\(count) revision"+(count==1 ? "":"s")
                let button=WorkButton(title){[weak self] in self?.revisions?(p.id)}
                button.bezelStyle = .inline;button.controlSize = .small
                button.setAccessibilityLabel("View "+title+" for "+p.title);content=button
            }
        case "delete":
            let button=WorkButton(""){[weak self] in self?.delete?(p)}
            button.image=trashImage
            button.imagePosition = .imageOnly;button.isBordered=false
            button.bezelStyle = .shadowlessSquare
            button.toolTip="Delete project…";button.setAccessibilityLabel("Delete "+p.title)
            content=button
        default:return nil
        }
        cell.addSubview(content);content.translatesAutoresizingMaskIntoConstraints=false
        if let field=content as? NSTextField{cell.textField=field;field.lineBreakMode = .byTruncatingTail}
        if column?.identifier.rawValue=="delete" {
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo:cell.leadingAnchor),
                content.trailingAnchor.constraint(equalTo:cell.trailingAnchor),
                content.topAnchor.constraint(equalTo:cell.topAnchor),
                content.bottomAnchor.constraint(equalTo:cell.bottomAnchor)
            ])
        } else {
            content.centerYAnchor.constraint(equalTo:cell.centerYAnchor).isActive=true
            content.leadingAnchor.constraint(equalTo:cell.leadingAnchor).isActive=true
            content.trailingAnchor.constraint(lessThanOrEqualTo:cell.trailingAnchor).isActive=true
        }
        return cell
    }
}

final class Explorer:NSObject, NSApplicationDelegate,NSTextFieldDelegate,NSTableViewDataSource,NSTableViewDelegate,NSToolbarDelegate,NSSplitViewDelegate,NSWindowDelegate,NSMenuItemValidation,NSMenuDelegate,NSStackViewDelegate {
    var window:NSWindow!, root=NSStackView(), table=SortableDataTable(), sheet=Plot()
    let allocation=Allocation(), liveAllocation=Allocation()
    let automaticReserves=NSButton(checkboxWithTitle:"Set Validation and Repeats in proportion to the budget",target:nil,action:nil)
    @objc func reserveModeChanged(){
        let automatic=automaticReserves.state == .on
        validationInput.isEnabled = !automatic;repeatInput.isEnabled = !automatic
        applyBudget()
    }
    let patchSource=NSSegmentedControl(labels:["Argyll full spread","Planner RGB colors"],trackingMode:.selectOne,target:nil,action:nil)
    @objc private func sourceChanged(){applyBudget();layoutDraft?.updatePresetLabel()}
    let budgetInput=NSTextField(string:"48"), validationInput=NSTextField(string:"0"), repeatInput=NSTextField(string:"0")
    let comparison=label("",12)
    private let allocationPanel=NSPopover()
    private lazy var allocationButton=NSButton(title:"Allocation…",target:self,action:#selector(showAllocation))
    var totalBudget=48, reservedValidation=0, reservedRepeats=0
    var referenceBoundary=12
    var buildCount:Int {totalBudget-reservedValidation-reservedRepeats}
    /// Gray-axis patches asked for, one count for each patch source: targen's steps for a full spread, which take
    /// in white and black, and the planner's own gray patches. Each starts at what that source made before.
    var grayCounts=[0,4]
    var grayCount:Int {grayCounts[argyllSpread ? 0:1]}
    var plannerGrays:Int {min(grayCounts[1],buildCount-plannerEndCount)}
    var plannerEndCount:Int {let e=plannerEnds(build:buildCount);return e.white+e.black}
    let grayInput=NSTextField(string:"0")
    /// The field shows the count for one source. When the source has changed since it was last read, it is
    /// filled in again before anything is taken from it.
    private var grayFieldSource=0
    private func syncGrayField(){
        guard grayFieldSource != patchSource.selectedSegment else{return}
        grayFieldSource=patchSource.selectedSegment;grayInput.integerValue=grayCount
    }
    private func restoreGrays(_ counts:[Int]?){grayCounts=counts?.count==2 ? counts!:[0,4];grayFieldSource = -1;syncGrayField()}
    var maxBoundary:Int {max(0,buildCount-plannerGrays-plannerEndCount)}
    /// Whether targen spreads the patches itself. The planner's boundary, interior and neutral split is then not
    /// what is generated, and the ledger lists what targen is asked for.
    var argyllSpread:Bool {patchSource.selectedSegment==0}
    /// The saved point other planner mixes are compared with. A full spread has no mix, so it is compared with nothing.
    var plannerBaseline=[12,24,4,8,0,0]
    var plannerLedger:[Int] {[count,maxBoundary-count,plannerGrays,plannerEndCount,reservedValidation,reservedRepeats]}
    var ledger:[Int] {
        guard argyllSpread else{return plannerLedger}
        let ends=ArgyllSpread.ends(build:buildCount),between=ArgyllSpread.graysBetween(ArgyllSpread.graySteps(grayCounts[0],build:buildCount))
        return [max(0,buildCount-ends.white-ends.black-between),between,ends.white+ends.black,reservedValidation,reservedRepeats]
    }
    static let placeholderColors="With Argyll full spread, the patch grid, RGB cube and recipe table show placeholder colors; ArgyllCMS chooses the printed colors when the target is generated."
    static let allocationPurpose="With both reserves at zero, every characterization reading goes into the fit. A count in Validation holds that many patches out of the fit, and a count in Repeats prints that many extra copies of build colors on this sheet. Validate can also generate a separate verification chart. With the box above checked, Validation is 4/35 of the patch budget and Repeats 1/35, each rounded to the nearest whole patch: 350 patches give 40 and 10."
    @objc private func showAllocation(){
        if allocationPanel.isShown {allocationPanel.close();return}
        if allocationPanel.contentViewController==nil {
            let title=inspectorHeading("Patch allocation")
            let reserves=stack([label("Validation"),validationInput,SettingInfoButton(.validation,"Validation reserve"),label("Repeats"),repeatInput,SettingInfoButton(.repeats,"Repeat reserve"),
                                label("Gray steps"),grayInput,SettingInfoButton(.gray,"Gray steps")],horizontal:true,spacing:8)
            let baseline=stack([NSButton(title:"Set baseline",target:self,action:#selector(savePlan)),reset,SettingInfoButton(.baseline,"Allocation baseline")],horizontal:true)
            let rule=NSBox();rule.boxType = .separator
            let purpose=NSTextField(wrappingLabelWithString:Self.allocationPurpose)
            purpose.font = .preferredFont(forTextStyle:.callout);purpose.textColor = .secondaryLabelColor
            let body=stack([title,automaticReserves,reserves,purpose,rule,allocation,phaseText,baseline],spacing:12)
            stretch(purpose,body)
            for view in [rule,allocation,phaseText] as [NSView] {stretch(view,body)}
            allocation.heightAnchor.constraint(equalToConstant:54).isActive=true
            allocationPanel.setPaddedContent(body,width:520,on:window.screen)
            allocationPanel.behavior = .transient
        }
        allocationPanel.show(relativeTo:allocationButton.bounds,of:allocationButton,preferredEdge:.maxY)
    }
    @objc func savePlan(){plannerBaseline=plannerLedger;referenceBoundary=count;refresh()}
    private var budgetEdit:(fraction:Double,selection:Int)?
    private var boundaryFraction:Double {maxBoundary>0 ? Double(count)/Double(maxBoundary):0.25}
    func controlTextDidBeginEditing(_ notification:Notification){
        budgetEdit=(boundaryFraction,selected)
    }
    func controlTextDidChange(_ notification:Notification){
        updateBudget(whileTyping:true)
    }
    func controlTextDidEndEditing(_ notification:Notification){budgetEdit=nil}
    @objc func applyBudget(){updateBudget(whileTyping:false)}
    private func updateBudget(whileTyping:Bool){
        syncGrayField()
        if automaticReserves.state == .on,let total=Int(budgetInput.stringValue),(1...100_000).contains(total) {
            let counts=suggestedReserves(total)
            validationInput.integerValue=counts.validation;repeatInput.integerValue=counts.repeats
        }
        guard let total=Int(budgetInput.stringValue), (1...100_000).contains(total),
              let v=Int(validationInput.stringValue), let r=Int(repeatInput.stringValue),let g=Int(grayInput.stringValue),
              v>=0,r>=0,v<total,r<total-v,(0...100_000).contains(g),!(argyllSpread && g==1) else {
            comparison.stringValue="Enter 1–100,000 patches and leave at least one for profiling. A full spread takes no gray steps or at least two."
            comparison.isHidden=whileTyping && budgetInput.stringValue.isEmpty
            if whileTyping {return}
            NSSound.beep();budgetInput.stringValue=String(totalBudget);validationInput.stringValue=String(reservedValidation);repeatInput.stringValue=String(reservedRepeats);grayInput.stringValue=String(grayCount);return
        }
        comparison.isHidden=true
        if whileTyping && total==totalBudget && v==reservedValidation && r==reservedRepeats && g==grayCount {return}
        grayCounts[argyllSpread ? 0:1]=g
        let fraction=whileTyping ? budgetEdit?.fraction ?? boundaryFraction:boundaryFraction
        totalBudget=total;reservedValidation=v;reservedRepeats=r
        count=Int((fraction*Double(maxBoundary)).rounded());previousCount=count
        slider.maxValue=Double(max(1,maxBoundary));slider.integerValue=count
        let index=min(whileTyping ? budgetEdit?.selection ?? selected:selected,totalBudget-1)
        rebuildRecipes()
        selected=index;refresh();layoutDraft?.updatePresetLabel()
    }
    let phaseText=label("",12), measurement=MeasurementReview()
    var validation:ValidationDemo?
    let split=NSSplitView(),plannerPanes=NSSplitView(),cube=RecipeCube()
    var previousCount=baseline
    var slider=NSSlider(), coverage=label(""), summary=label(""), status=label(""), detail=label(""), reset=NSButton()
    var patches=(0..<48).map{recipe($0,baseline)}, count=baseline, selected=0
    /// Full spread's groups before White, black are counts only and are never chosen.
    private var roles:[String] {(argyllSpread ? ["Full spread","Gray axis"]:["Boundary","Interior","Neutral check"])+["White, black","Validation","Repeat"]}
    var activeRole:Int?
    var originalSlots=Set<Int>()
    private lazy var pairButton=NSButton(title:"",target:self,action:#selector(showPair))
    @objc private func showPair(){select(pairButton.tag)}
    func roleMatches(_ p:Patch)->Bool {
        guard let activeRole else{return true}
        return p.kind==roles[activeRole] || (activeRole==ledger.count-1 && originalSlots.contains(p.slot))
    }
    func chooseRole(_ role:Int){
        activeRole = activeRole==role || ledger[role]==0 ? nil:role
        liveAllocation.updateButtons(selected:activeRole)
        if activeRole != nil,let first=patches.first(where:{$0.kind==roles[role]}){
            select(first.slot)
        } else {highlight()}
    }
    private func rebuildRecipes(){
        patches=(0..<buildCount).map{recipe($0,count,buildCount,grays:plannerGrays)}
        var occupied=Set(patches.map(\.rgb)),candidate=0
        originalSlots.removeAll()
        while patches.count<buildCount+reservedValidation {
            let rgb=validationCandidate(candidate);candidate+=1
            guard occupied.insert(rgb).inserted else{continue}
            let predicted=predictLab(rgb)
            let t=Double(patches.count+1)
            let reading=Lab(l:predicted.l+sin(t),a:predicted.a+cos(t),b:predicted.b+sin(2*t))
            patches.append(Patch(slot:patches.count,rgb:rgb,kind:"Validation",prediction:predicted,reading:reading))
        }
        for index in 0..<reservedRepeats {
            let source=repeatOriginal(index,build:buildCount,repeats:reservedRepeats),original=patches[source]
            originalSlots.insert(source)
            let t=Double(patches.count+1),r=original.reading
            patches.append(Patch(slot:patches.count,rgb:original.rgb,kind:"Repeat",prediction:original.prediction,reading:Lab(l:r.l+sin(t),a:r.a+cos(t),b:r.b+sin(2*t)),originalSlot:source))
        }
    }
    /// A slot changed when its role differs from the baseline's: which gray level, a boundary patch, or interior.
    /// The same role always gives the same recipe, so this marks exactly the recipes that differ without making them.
    func changed(_ slot:Int)->Bool {
        guard slot<buildCount else{return false};let rank=patchRank(slot,buildCount)
        func role(_ b:Int,_ g:Int)->Int {rank<g ? -1-plannerGray(rank,of:g):rank<b+g ? 1:0}
        return role(count,plannerGrays) != role(referenceBoundary,min(plannerBaseline[2],buildCount))
    }
    func stack(_ views:[NSView],horizontal:Bool=false,spacing:CGFloat=8)->NSStackView {
        let s=NSStackView(views:views);s.orientation=horizontal ? .horizontal:.vertical;s.alignment=horizontal ? .centerY:.leading;s.spacing=spacing;return s
    }
    func stretch(_ v:NSView,_ s:NSStackView){v.widthAnchor.constraint(equalTo:s.widthAnchor).isActive=true}
    func splitView(_ view:NSSplitView,constrainMinCoordinate proposedMinimumPosition:CGFloat,ofSubviewAt dividerIndex:Int)->CGFloat {
        if view === plannerPanes {return max(proposedMinimumPosition,160)}
        return max(proposedMinimumPosition,min(175,view.bounds.width*0.35))
    }
    func splitView(_ view:NSSplitView,constrainMaxCoordinate proposedMaximumPosition:CGFloat,ofSubviewAt dividerIndex:Int)->CGFloat {
        if view === plannerPanes {return min(proposedMaximumPosition,view.bounds.height-135)}
        return min(proposedMaximumPosition,view.bounds.width-min(330,view.bounds.width*0.55))
    }
    func panel(_ title:String,_ hint:String,_ plot:NavigationCanvas)->NSView {
        let pane=NSView(frame:NSRect(x:0,y:0,width:510,height:314))
        pane.clipsToBounds=true
        let frame=NSBox(frame:pane.bounds.insetBy(dx:6,dy:7))
        frame.boxType = .custom;frame.titlePosition = .noTitle;frame.cornerRadius=6
        frame.fillColor = .controlBackgroundColor;frame.borderColor = .separatorColor;frame.borderWidth=1
        frame.contentViewMargins = .zero;frame.autoresizingMask=[.width,.height];pane.addSubview(frame)
        frame.layoutSubtreeIfNeeded()
        let host=frame.contentView!
        let isSheet=plot === sheet
        let nav=NSSegmentedControl(labels:["−","+","Fit"],trackingMode:.momentary,target:self,action:#selector(navigate(_:)))
        nav.tag=isSheet ? 1:2;nav.controlSize = .small
        nav.setToolTip("Zoom out",forSegment:0);nav.setToolTip("Zoom in",forSegment:1);nav.setToolTip("Fit content",forSegment:2)
        let heading=stack([inspectorHeading(title),NSView(),nav],horizontal:true)
        let viewport=NSView();viewport.clipsToBounds=true
        plot.clipsToBounds=true;plot.toolTip=hint;viewport.addSubview(plot)
        plot.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([plot.leadingAnchor.constraint(equalTo:viewport.leadingAnchor),plot.trailingAnchor.constraint(equalTo:viewport.trailingAnchor),plot.topAnchor.constraint(equalTo:viewport.topAnchor),plot.bottomAnchor.constraint(equalTo:viewport.bottomAnchor)])
        let help=label(hint,11);help.textColor = .secondaryLabelColor
        let contents=stack([heading,help,viewport],spacing:5)
        if !isSheet {
            status.stringValue="Blue ring: selected recipe   ·   Orange: move to face"
            status.font = .systemFont(ofSize:11);status.textColor = .secondaryLabelColor
            status.lineBreakMode = .byTruncatingTail;status.toolTip=status.stringValue
            summary.textColor = .secondaryLabelColor;summary.font = .systemFont(ofSize:11)
            for text in [summary,status] {text.lineBreakMode = .byTruncatingTail;contents.addArrangedSubview(text);stretch(text,contents)}
        }
        for view in [heading,viewport] {stretch(view,contents)}
        contents.translatesAutoresizingMaskIntoConstraints=false;host.addSubview(contents)
        NSLayoutConstraint.activate([contents.leadingAnchor.constraint(equalTo:host.leadingAnchor,constant:10),contents.trailingAnchor.constraint(equalTo:host.trailingAnchor,constant:-10),contents.topAnchor.constraint(equalTo:host.topAnchor,constant:8),contents.bottomAnchor.constraint(equalTo:host.bottomAnchor,constant:-8)])
        return pane
    }
    @objc func navigate(_ sender:NSSegmentedControl) {
        let canvas:NavigationCanvas = sender.tag==1 ? sheet : cube
        switch sender.selectedSegment {
        case 0,1: canvas.zoomBy(sender.selectedSegment==0 ? 0.8 : 1.25,around:NSPoint(x:canvas.bounds.midX,y:canvas.bounds.midY))
        default: canvas.fitView()
        }
        window.makeFirstResponder(canvas)
    }
    func applicationDidFinishLaunching(_ notification:Notification){
        if CommandLine.arguments.contains("--target-io-proof") {setupDefaults.set(["printerModel":"Test printer"],forKey:"printerSetup.draft.v1")}
        let menu=NSMenu(),appItem=NSMenuItem(),actions=NSMenu()
        menu.addItem(appItem);appItem.submenu=actions
        actions.addItem(withTitle:"About Lightpress Printer Profiler",action:#selector(showAbout),keyEquivalent:"").target=self
        actions.addItem(.separator())
        let settings=actions.addItem(withTitle:"Settings…",action:#selector(showSettings),keyEquivalent:",")
        settings.target=self;actions.addItem(.separator())
        actions.addItem(withTitle:"Hide Lightpress Printer Profiler",action:#selector(NSApplication.hide(_:)),keyEquivalent:"h")
        actions.addItem(withTitle:"Hide Others",action:#selector(NSApplication.hideOtherApplications(_:)),keyEquivalent:"h").keyEquivalentModifierMask=[.command,.option]
        actions.addItem(withTitle:"Show All",action:#selector(NSApplication.unhideAllApplications(_:)),keyEquivalent:"")
        actions.addItem(.separator())
        actions.addItem(withTitle:"Quit Lightpress Printer Profiler",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        func submenu(_ title:String)->NSMenu {
            let item=NSMenuItem(),child=NSMenu(title:title)
            menu.addItem(item);item.submenu=child;item.title=title;return child
        }
        let file=submenu("File");file.delegate=self
        file.addItem(withTitle:"New Project",action:#selector(newSetup),keyEquivalent:"n").target=self
        file.addItem(withTitle:"Import Project or Files…",action:#selector(importInContext),keyEquivalent:"o").target=self
        file.addItem(withTitle:"Import Target…",action:#selector(loadWorkflowTarget),keyEquivalent:"").target=self
        file.addItem(.separator())
        file.addItem(withTitle:"Add Files to Library…",action:#selector(addImportedFiles),keyEquivalent:"").target=self
        file.addItem(withTitle:"Export Project Folder…",action:#selector(exportProjectFolder),keyEquivalent:"").target=self
        file.addItem(.separator())
        file.addItem(withTitle:"Keep Work as a Project",action:#selector(keepWorkAsProject),keyEquivalent:"").target=self
        file.addItem(withTitle:"Discard Work Not in a Project…",action:#selector(discardUnfiledWork),keyEquivalent:"").target=self
        file.addItem(withTitle:"Close Project",action:#selector(closeProject),keyEquivalent:"").target=self
        file.addItem(.separator())
        file.addItem(withTitle:"Close Window",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        let edit=submenu("Edit")
        edit.addItem(withTitle:"Undo",action:Selector(("undo:")),keyEquivalent:"z")
        edit.addItem(withTitle:"Redo",action:Selector(("redo:")),keyEquivalent:"Z")
        edit.addItem(.separator())
        for (name,key,action) in [("Cut","x",#selector(NSText.cut(_:))),("Copy","c",#selector(NSText.copy(_:))),("Paste","v",#selector(NSText.paste(_:))),("Select All","a",#selector(NSText.selectAll(_:)))] {
            edit.addItem(withTitle:name,action:action,keyEquivalent:key)
        }
        edit.addItem(.separator())
        edit.addItem(withTitle:"Find Project",action:#selector(findProject),keyEquivalent:"f").target=self
        let view=submenu("View")
        let rail=view.addItem(withTitle:"Show Sidebar",action:#selector(toggleWorkflowSidebar),keyEquivalent:"s")
        rail.keyEquivalentModifierMask=[.command,.control];rail.target=self
        let inspector=view.addItem(withTitle:"Show Inspector",action:#selector(toggleProjectInspector),keyEquivalent:"i")
        inspector.keyEquivalentModifierMask=[.command,.option];inspector.target=self
        let profiles=view.addItem(withTitle:"Show Profile List",action:#selector(toggleProfileList),keyEquivalent:"l")
        profiles.keyEquivalentModifierMask=[.command,.option];profiles.target=self
        let proof=submenu("Proof")
        for (index,title) in ProfileBrowser.proofCommands.enumerated() {
            if index==2 {proof.addItem(.separator())}
            let item=proof.addItem(withTitle:title,action:#selector(ProfileBrowser.runProofCommand(_:)),keyEquivalent:title=="Edit Marks…" ? "M":"");item.target=profileBrowser;item.tag=index
        }
        let go=submenu("Go")
        let back=go.addItem(withTitle:"Back",action:#selector(goBackInInspection),keyEquivalent:"[");back.target=self
        go.addItem(.separator())
        let home=go.addItem(withTitle:"Projects",action:#selector(goToStage),keyEquivalent:"h")
        home.keyEquivalentModifierMask=[.command,.shift];home.target=self;home.tag=stages.count
        let library=go.addItem(withTitle:"Profiles",action:#selector(goToStage),keyEquivalent:"");library.target=self;library.tag=stages.count+1
        let printers=go.addItem(withTitle:"Printers",action:#selector(goToStage),keyEquivalent:"");printers.target=self;printers.tag=stages.count+4
        let papers=go.addItem(withTitle:"Papers",action:#selector(goToStage),keyEquivalent:"");papers.target=self;papers.tag=stages.count+5
        go.addItem(.separator())
        let overview=go.addItem(withTitle:"Project Overview",action:#selector(goToStage),keyEquivalent:"0");overview.target=self;overview.tag=overviewStage
        go.addItem(.separator())
        for (index,stage) in stages.prefix(toolCount).enumerated(){
            let item=go.addItem(withTitle:stage.0,action:#selector(goToStage),keyEquivalent:String(index+1))
            item.target=self;item.tag=index
        }
        let spot=go.addItem(withTitle:"Spot Read",action:#selector(goToStage),keyEquivalent:"");spot.target=self;spot.tag=stages.count+3
        go.addItem(.separator())
        go.addItem(withTitle:"Focus Sidebar",action:#selector(showWorkflow),keyEquivalent:"").target=self
        submenu("Actions").delegate=self
        let windows=submenu("Window")
        windows.addItem(withTitle:"Minimize",action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m")
        windows.addItem(withTitle:"Zoom",action:#selector(NSWindow.performZoom(_:)),keyEquivalent:"")
        windows.addItem(.separator())
        windows.addItem(withTitle:"Bring All to Front",action:#selector(NSApplication.arrangeInFront(_:)),keyEquivalent:"")
        NSApp.windowsMenu=windows
        let help=submenu("Help")
        help.addItem(withTitle:"Lightpress Printer Profiler Concepts",action:#selector(showConcepts),keyEquivalent:"").target=self
        help.addItem(withTitle:WorkflowHelp.guideTitle,action:#selector(openPrintedSheetGuide),keyEquivalent:"").target=self
        help.addItem(withTitle:"Set Up ArgyllCMS…",action:#selector(showArgyllSetup),keyEquivalent:"").target=self
        help.addItem(withTitle:"ArgyllCMS Documentation",action:#selector(openArgyllDocumentation),keyEquivalent:"").target=self
        NSApp.helpMenu=help;NSApp.mainMenu=menu
        NSApp.registerUserInterfaceItemSearchHandler(helpMenuSearch)
        // A full-size content view lets the sidebar and inspector run the full height of the window, under the toolbar.
        window=WorkspaceWindow(contentRect:NSRect(origin:.zero,size:AppWindowSizing.workspaceContent),styleMask:[.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView],backing:.buffered,defer:false)
        (window as? WorkDropWindow)?.openURLs={[weak self] in self?.openWork($0)}
        window.isReleasedWhenClosed=false
        window.title="Lightpress Printer Profiler";window.subtitle="Target design · Simulated data";window.minSize=NSSize(width:780,height:590)
        // The bar shares the content's background with no dividing line, so the window reads as one surface.
        window.toolbarStyle = .unifiedCompact;window.titlebarAppearsTransparent=true;window.titlebarSeparatorStyle = .none
        // One workspace window holds every stage; only inspection windows gather as tabs.
        window.tabbingMode = .disallowed
        root=stack([],spacing:0);let content=plannerContent;root.translatesAutoresizingMaskIntoConstraints=false;content.addSubview(root)
        NSLayoutConstraint.activate([root.leftAnchor.constraint(equalTo:content.leftAnchor),root.rightAnchor.constraint(equalTo:content.rightAnchor),root.topAnchor.constraint(equalTo:content.topAnchor),root.bottomAnchor.constraint(equalTo:content.bottomAnchor)])
        func add(_ v:NSView){root.addArrangedSubview(v);stretch(v,root)}
        func divide(){let b=NSBox();b.boxType = .separator;add(b)}
        slider=NSSlider(value:Double(baseline),minValue:0,maxValue:44,target:self,action:#selector(adjust));slider.isContinuous=true;slider.setAccessibilityLabel("Boundary patch count")
        slider.widthAnchor.constraint(equalToConstant:185).isActive=true
        coverage.font = .monospacedDigitSystemFont(ofSize:13,weight:.semibold)
        reset=NSButton(title:"Restore boundary mix",target:self,action:#selector(restore));reset.bezelStyle = .rounded
        for (field,name) in [(budgetInput,"Total patch slots (1–100,000)"),(validationInput,"Slots reserved for validation"),(repeatInput,"Slots reserved for repeats"),(grayInput,"Gray-axis patches")] {
            field.widthAnchor.constraint(equalToConstant:66).isActive=true
            field.target=self;field.action=#selector(applyBudget);(field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing=true;field.setAccessibilityLabel(name);field.toolTip=name
        }
        budgetInput.delegate=self
        patchSource.selectedSegment=0;patchSource.target=self;patchSource.action=#selector(sourceChanged)
        patchSource.setAccessibilityLabel("Patch source")
        func fieldGroup(_ name:String,_ topic:SettingHelp,_ control:NSView)->NSStackView {
            let caption=label(name,12,.medium);caption.textColor = .secondaryLabelColor
            let heading=stack([caption,SettingInfoButton(topic,name)],horizontal:true,spacing:4)
            return stack([heading,control],spacing:4)
        }
        let budget=fieldGroup("Patch budget",.total,stack([budgetInput,allocationButton],horizontal:true,spacing:6))
        let source=fieldGroup("Patch source",.source,patchSource)
        let primary=stack([budget,source],horizontal:true,spacing:28)
        primary.alignment = .top
        let mix=stack([label("Boundary mix",12,.medium),slider,coverage,SettingInfoButton(.boundary,"Boundary mix")],horizontal:true,spacing:9)
        coverage.font = .monospacedDigitSystemFont(ofSize:12,weight:.regular)
        let designControls=stack([primary,mix,comparison],spacing:12)
        designControls.edgeInsets=NSEdgeInsets(top:4,left:18,bottom:5,right:18)
        comparison.textColor = .systemRed;comparison.isHidden=true
        add(designControls)
        liveAllocation.makeInteractive();liveAllocation.onChoose={ [weak self] in self?.chooseRole($0) }
        liveAllocation.setAccessibilityElement(false);liveAllocation.setAccessibilityLabel("Patch allocation")
        add(liveAllocation);liveAllocation.heightAnchor.constraint(equalToConstant:34).isActive=true
        divide()
        sheet.owner=self;cube.owner=self
        split.isVertical=true;split.dividerStyle = .thin;split.delegate=self
        split.addSubview(panel("Patch grid","Drag to pan · Double-click to fit",sheet))
        split.addSubview(panel("RGB cube","Drag to rotate · Shift-drag to pan · Double-click to fit",cube))
        plannerPanes.dividerStyle = .thin;plannerPanes.delegate=self;plannerPanes.isVertical=false
        plannerPanes.addArrangedSubview(split);add(plannerPanes)
        let recipePane=stack([],spacing:0);recipePane.frame.size=NSSize(width:800,height:190)
        plannerPanes.addArrangedSubview(recipePane)
        let header=stack([inspectorHeading("Recipe table"),NSView(),detail,pairButton],horizontal:true);detail.textColor = .secondaryLabelColor
        header.edgeInsets=NSEdgeInsets(top:10,left:18,bottom:8,right:18);recipePane.addArrangedSubview(header);stretch(header,recipePane)
        for (key,name,width) in [("id","Patch",58),("kind","Purpose",106),("rgb","Device RGB",137),("change","Plan change",96)]{
            if key=="rgb"{table.addSwatchColumn(before:key,description:name)}
            let c=NSTableColumn(identifier:.init(key));c.title=name;c.width=CGFloat(width);table.addTableColumn(c)
        }
        table.tableColumns.first{$0.identifier.rawValue=="rgb"}?.sortDescriptorPrototype=nil
        table.sortValue={ [weak self] row,key in self?.recipeText(row,key) }
        table.usesAlternatingRowBackgroundColors=true;table.rowHeight=24;table.delegate=self;table.dataSource=self;table.style = .fullWidth;table.allowsEmptySelection=false
        let scroll=NSScrollView();scroll.hasVerticalScroller=false;scroll.hasHorizontalScroller=false;scroll.documentView=table;recipePane.addArrangedSubview(scroll);stretch(scroll,recipePane);scroll.heightAnchor.constraint(greaterThanOrEqualToConstant:85).isActive=true
        automaticReserves.target=self;automaticReserves.action=#selector(reserveModeChanged);automaticReserves.state = .off
        reserveModeChanged();savePlan()
        installWorkflow();restoreWorkspaceFrame();window.delegate=self;window.makeKeyAndOrderFront(nil)
        // A verification run stays in the background: it takes no focus, and its checks need none.
        // A run's log is a file: written line by line, it still holds what passed when a check stops the run.
        if !testRun {NSApp.activate(ignoringOtherApps:true)} else {setlinebuf(stdout)}
        window.contentView?.layoutSubtreeIfNeeded()
        if !pendingWork.isEmpty {openWork(pendingWork);pendingWork=[]}
        if !testRun && !ArgyllInstallation.current().complete {showArgyllSetup()}
        if CommandLine.arguments.contains("--setup") {navigate(to:0)}
        if CommandLine.arguments.contains("--layout") {navigate(to:2)}
        if CommandLine.arguments.contains("--workflow") {showWorkflow()}
        if CommandLine.arguments.contains("--settings") {showSettings()}
        if CommandLine.arguments.contains("--verify"),!CommandLine.arguments.contains("--work-interactive") {
            Timer.scheduledTimer(withTimeInterval:0.02,repeats:false){_ in
                if CommandLine.arguments.contains("--home-check"){
                    do{try self.verifyHomeResume();NSApp.terminate(nil)}catch{fputs(error.localizedDescription+"\n",stderr);exit(1)}
                }
                else if CommandLine.arguments.contains("--window-check"){
                    do{try self.verifyWindows();NSApp.terminate(nil)}catch{fputs(error.localizedDescription+"\n",stderr);exit(1)}
                }
                else if CommandLine.arguments.contains("--guide-check"){
                    Task { @MainActor in do{
                        guard let root=verificationDirectory,let i=CommandLine.arguments.firstIndex(of:"--verify-icc"),i+1<CommandLine.arguments.count else{throw WorkError("Guide capture requires a disposable project and an RGB printer ICC.")}
                        guard #available(macOS 14.4,*) else{throw WorkError("Guide capture requires macOS 14.4 or later.")}
                        try await self.capturePrintedSheetGuide(printer:URL(fileURLWithPath:CommandLine.arguments[i+1]),in:root)
                        print("Verified printed-sheet guide sequence.");NSApp.terminate(nil)
                    }catch{fputs(error.localizedDescription+"\n",stderr);exit(1)} }
                }
                else if CommandLine.arguments.contains("--proof-check"){
                    do{
                        guard let root=verificationDirectory,let i=CommandLine.arguments.firstIndex(of:"--verify-icc"),i+1<CommandLine.arguments.count else{throw WorkError("Verification requires a temporary library and an RGB printer ICC.")}
                        let printer=URL(fileURLWithPath:CommandLine.arguments[i+1])
                        try self.verifyCompareStage(printer:printer)
                        try self.verifyProjectCopies(profile:printer)
                        try self.verifyWorkMerge()
                        try self.verifyKeepSheet()
                        try verifyProofWorkflow(printer:printer,in:root)
                        NSApp.terminate(nil)
                    }catch{fputs(error.localizedDescription+"\n",stderr);exit(1)}
                }
                else if CommandLine.arguments.contains("--profiling-check"){self.verifyProfiling()}
                else if CommandLine.arguments.contains("--relaunch-check"){self.verifyRelaunch()}
                else{self.verify()}
            }
        }
    }
    private let qualityOptions=[(45,"Fast"),(90,"Balanced"),(150,"Detailed")]
    private var qualityButtons=[NSButton]()
    private var settingsWindow:NSWindow?
    private let argyllSetup=ArgyllSetupPane()
    @objc private func showArgyllSetup(){
        showSettings()
        if let tabs=settingsWindow?.contentViewController as? NSTabViewController,let index=tabs.tabViewItems.firstIndex(where:{$0.label=="ArgyllCMS"}){
            tabs.selectedTabViewItemIndex=index
        }
    }
    @objc private func showAbout(){
        let credits=NSMutableAttributedString(string:ArgyllInstallation.credit+"\n\n"+ArgyllInstallation.thanks+"\n\n")
        let links:[(String,URL)]=[
            ("Install ArgyllCMS on macOS",ArgyllInstallation.installationGuide),
            ("Donate to ArgyllCMS",ArgyllInstallation.donation),
            ("Graeme Gill’s ArgyllCMS",URL(string:"https://www.argyllcms.com/")!)
        ]
        for (title,url) in links {
            credits.append(NSAttributedString(string:title,attributes:[.link:url]))
            credits.append(NSAttributedString(string:"\n"))
        }
        credits.append(NSAttributedString(string:"\nThe app adds a project library, guided scans and side-by-side comparisons.\n\nLightpress Printer Profiler is licensed under the "+ArgyllInstallation.license+". You may share and modify it under that license. It comes without warranty.\n\n"))
        if let license=Bundle.main.url(forResource:"LICENSE",withExtension:"txt",subdirectory:"Help"){
            credits.append(NSAttributedString(string:"Read the license",attributes:[.link:license]))
        }
        NSApp.orderFrontStandardAboutPanel(options:[.credits:credits])
    }
    private let qualityDefaults=appPreferences
    var previewDPI:Int {
        let saved=qualityDefaults.integer(forKey:"previewDPI")
        return qualityOptions.first { $0.0==saved }?.0 ?? 45
    }
    @objc func showSettings(){
        if settingsWindow==nil {
            let window=NSWindow(contentRect:NSRect(x:0,y:0,width:544,height:370),styleMask:[.titled,.closable],backing:.buffered,defer:false)
            window.title="Settings";window.isReleasedWhenClosed=false
            let cards=NSStackView();cards.spacing=16
            for (dpi,name) in qualityOptions {
                let choice=NSButton(radioButtonWithTitle:"\(name) · \(dpi) dpi",target:self,action:#selector(changeQuality(_:)))
                choice.tag=dpi;qualityButtons.append(choice)
                let sample=NSButton()
                sample.isBordered=false;sample.imagePosition = .imageOnly;sample.imageScaling = .scaleAxesIndependently
                sample.tag=dpi;sample.target=self;sample.action=#selector(changeQuality(_:))
                if let url=Bundle.main.url(forResource:"quality-\(dpi)",withExtension:"png") {sample.image=NSImage(contentsOf:url)}
                sample.setAccessibilityLabel("Select \(name), \(dpi) dpi. Sample shows row 1 and its first patch.")
                sample.widthAnchor.constraint(equalToConstant:118).isActive=true
                sample.heightAnchor.constraint(equalToConstant:245).isActive=true
                let card=stack([sample,choice],spacing:8);card.alignment = .centerX
                cards.addArrangedSubview(card)
            }
            let note=NSTextField(wrappingLabelWithString:"Compare the number 1 and the edge of the blue patch at the same zoom. This choice controls the canvas preview. Output → TIFF resolution sets the detail in the file you print.")
            note.font = .preferredFont(forTextStyle:.callout);note.textColor = .secondaryLabelColor
            let body=stack([inspectorHeading("Preview quality"),cards,note],spacing:12)
            let host=NSView();host.addSubview(body);body.translatesAutoresizingMaskIntoConstraints=false
            NSLayoutConstraint.activate([body.leadingAnchor.constraint(equalTo:host.leadingAnchor,constant:20),
                body.trailingAnchor.constraint(equalTo:host.trailingAnchor,constant:-20),body.centerYAnchor.constraint(equalTo:host.centerYAnchor),
                note.widthAnchor.constraint(equalTo:body.widthAnchor)])
            let width=max(544,ceil(cards.fittingSize.width)+40)
            note.preferredMaxLayoutWidth=width-40
            host.layoutSubtreeIfNeeded()
            let tabs=SettingsTabs();tabs.tabStyle = .toolbar
            func pane(_ title:String,_ symbol:String,_ content:NSView,_ size:NSSize) {
                let controller=NSViewController();controller.view=content;controller.title=title;controller.preferredContentSize=size
                let item=NSTabViewItem(viewController:controller);item.label=title
                item.image=NSImage(systemSymbolName:symbol,accessibilityDescription:nil);tabs.addTabViewItem(item)
            }
            let opening=NSSize(width:width,height:ceil(body.fittingSize.height)+40)
            pane("Preview","eye",host,opening)
            let measuring=measuringSettings(width:width)
            pane("Measuring","ruler",measuring,NSSize(width:width,height:ceil(measuring.fittingSize.height)))
            argyllSetup.onChange={[weak self] in
                self?.layoutDraft?.previewQualityChanged()
                self?.refreshInstrumentPorts()
            }
            let setup=argyllSetup.makeView(width:width)
            pane("ArgyllCMS","wrench.and.screwdriver",setup,setup.fittingSize)
            window.contentViewController=tabs;window.toolbarStyle = .preference
            window.fitOpeningContent(opening)
            settingsWindow=window
        }
        for button in qualityButtons {button.state=button.tag==previewDPI ? .on:.off}
        let policy=scanPolicy,counts=[policy.misread,policy.wrongStrip,policy.unexpected]
        for menu in scanRetryMenus {menu.selectItem(at:counts[menu.tag])}
        simulationMenu.selectItem(at:simulatedInstrument.flatMap(SimulatedInstrument.all.firstIndex(of:)).map{$0+2} ?? 0)
        argyllSetup.refresh();refreshInstrumentPorts()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
    private func refreshInstrumentPorts(){
        // The list changes as devices come and go. A stored port not listed now stays on show.
        let ports=(try? InstrumentPort.usage(of:"chartread")).map(InstrumentPort.listed) ?? [],stored=instrumentPort
        portMenu.removeAllItems();portMenu.addItems(withTitles:["First listed"]+ports+(stored.map{ports.contains($0) ? []:[$0]} ?? []))
        portMenu.selectItem(at:stored.map{portMenu.indexOfItem(withTitle:$0)} ?? 0)
    }
    private let scanRetryKinds=[("misread","A row could not be read"),("wrongStrip","A different row was scanned"),("unexpected","A patch is far from its expected color")]
    private var scanRetryMenus=[NSPopUpButton]()
    /// How often each scan problem is answered for the person. A misread costs nothing to try again, so it is
    /// retried unless told otherwise; the other two can be right as read, so they ask.
    var scanPolicy:ScanRetryPolicy {
        func count(_ kind:String,_ unset:Int)->Int {(qualityDefaults.object(forKey:"scan.retries."+kind) as? Int).map{min(3,max(0,$0))} ?? unset}
        return ScanRetryPolicy(misread:count("misread",3),wrongStrip:count("wrongStrip",0),unexpected:count("unexpected",0))
    }
    /// The stand-in both measuring pages run in place of an instrument, for trying them with none attached.
    var simulatedInstrument:SimulatedInstrument? {
        qualityDefaults.string(forKey:"measuring.simulatedInstrument").flatMap{id in SimulatedInstrument.all.first{$0.id==id}}
    }
    /// The port chartread and spotread are told to use, as they list it; nil leaves them on the first listed.
    var instrumentPort:String? {qualityDefaults.string(forKey:"measuring.instrumentPort")}
    let portMenu=NSPopUpButton()
    @objc private func changePort(_ sender:NSPopUpButton){
        if sender.indexOfSelectedItem>0,let title=sender.titleOfSelectedItem {qualityDefaults.set(title,forKey:"measuring.instrumentPort")} else {qualityDefaults.removeObject(forKey:"measuring.instrumentPort")}
    }
    let simulationMenu=NSPopUpButton()
    @objc private func changeSimulation(_ sender:NSPopUpButton){
        let chosen=SimulatedInstrument.all.indices.contains(sender.indexOfSelectedItem-2) ? SimulatedInstrument.all[sender.indexOfSelectedItem-2]:nil
        if let chosen {qualityDefaults.set(chosen.id,forKey:"measuring.simulatedInstrument")} else {qualityDefaults.removeObject(forKey:"measuring.simulatedInstrument")}
        // A scan or a connection under way keeps the instrument it began with; the pages say what comes next.
        spotRead.simulated=chosen
        if activeStage==4,scan==nil {navigate(to:4,refresh:true)}
    }
    private func measuringSettings(width:CGFloat)->NSView {
        let rows=scanRetryKinds.enumerated().map{index,kind->[NSView] in
            let menu=NSPopUpButton();menu.addItems(withTitles:["Ask each time","Retry once","Retry twice","Retry three times"])
            menu.tag=index;menu.target=self;menu.action=#selector(changeScanRetries(_:));menu.setAccessibilityLabel(kind.1)
            scanRetryMenus.append(menu)
            return [label(kind.1),menu]
        }
        let grid=NSGridView(views:rows);grid.rowSpacing=10;grid.columnSpacing=12;grid.column(at:0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        let note=NSTextField(wrappingLabelWithString:"A retry answers the instrument for you: the page says what went wrong and you scan the row again. When the retries are used, or when set to ask, the scan waits for a key. A reading is never kept for you.")
        note.font = .preferredFont(forTextStyle:.callout);note.textColor = .secondaryLabelColor;note.preferredMaxLayoutWidth=width-40
        simulationMenu.addItem(withTitle:"Off");simulationMenu.menu?.addItem(.separator());simulationMenu.addItems(withTitles:SimulatedInstrument.all.map(\.name))
        simulationMenu.target=self;simulationMenu.action=#selector(changeSimulation(_:));simulationMenu.setAccessibilityLabel("Simulated instrument")
        let simulation=NSGridView(views:[[label("Simulated instrument"),simulationMenu]]);simulation.columnSpacing=12;simulation.rowAlignment = .firstBaseline
        let caution=NSTextField(wrappingLabelWithString:"For trying the measuring pages with no instrument attached. A stand-in prints what ArgyllCMS prints for that instrument and returns made-up colors. While one is chosen every measuring page says so. A chart it scans is kept with the project and listed as simulated; no profile is built from it and no check against it is saved. Its spot readings are not saved to a project.")
        caution.font = .preferredFont(forTextStyle:.callout);caution.textColor = .secondaryLabelColor;caution.preferredMaxLayoutWidth=width-40
        portMenu.addItem(withTitle:"First listed");portMenu.target=self;portMenu.action=#selector(changePort(_:));portMenu.setAccessibilityLabel("Instrument port")
        let port=NSGridView(views:[[label("Port"),portMenu]]);port.columnSpacing=12;port.rowAlignment = .firstBaseline
        let body=stack([inspectorHeading("Instrument port"),port,inspectorHeading("When a scan has a problem"),grid,note,inspectorHeading("Testing without an instrument"),simulation,caution],spacing:12),host=NSView()
        host.addSubview(body);body.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([body.leadingAnchor.constraint(equalTo:host.leadingAnchor,constant:20),body.trailingAnchor.constraint(equalTo:host.trailingAnchor,constant:-20),
            body.topAnchor.constraint(equalTo:host.topAnchor,constant:20),body.bottomAnchor.constraint(equalTo:host.bottomAnchor,constant:-20),
            note.widthAnchor.constraint(equalTo:body.widthAnchor),caution.widthAnchor.constraint(equalTo:body.widthAnchor),host.widthAnchor.constraint(equalToConstant:width)])
        return host
    }
    @objc private func changeScanRetries(_ sender:NSPopUpButton){
        qualityDefaults.set(sender.indexOfSelectedItem,forKey:"scan.retries."+scanRetryKinds[sender.tag].0)
        scan?.page.session?.setPolicy(scanPolicy)
    }
    @objc private func changeQuality(_ sender:NSButton){
        qualityDefaults.set(sender.tag,forKey:"previewDPI")
        for button in qualityButtons {button.state=button.tag==sender.tag ? .on:.off}
        layoutDraft?.previewQualityChanged()
    }
    func verifyQuality(_ dpi:Int) {
        showSettings();qualityButtons.first(where:{$0.tag==dpi})!.performClick(nil)
        if let i=CommandLine.arguments.firstIndex(of:"--layout-proof"),let view=settingsWindow?.contentView {
            view.layoutSubtreeIfNeeded();view.displayIfNeeded()
            if let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds) {
                view.cacheDisplay(in:view.bounds,to:bitmap)
                let url=URL(fileURLWithPath:CommandLine.arguments[i+1]).appendingPathComponent("preview-quality.png")
                try! bitmap.representation(using:.png,properties:[:])!.write(to:url)
            }
        }
        settingsWindow?.close()
    }
    /// Resizes Settings to the pane it shows, holding the title bar where it is.
    private final class SettingsTabs:NSTabViewController {
        override func tabView(_ tabView:NSTabView,didSelect item:NSTabViewItem?) {
            super.tabView(tabView,didSelect:item)
            guard let window=view.window,let size=item?.viewController?.preferredContentSize,size.width>0 else{return}
            let wanted=window.frameRect(forContentRect:NSRect(origin:.zero,size:size)).size
            var frame=window.frame;frame.origin.y+=frame.height-wanted.height;frame.size=wanted
            window.setFrame(frame,display:true,animate:window.isVisible)
        }
    }
    private let stages=[
        ("Printer setup","Record the printer, ink, paper, media settings and quality used for this condition."),
        ("Design patches","Choose the patch count and color mix. Reserve patches on this chart for checking the profile or measuring print variation."),
        ("Target layout","Choose the reader, lay out sheets or roll cuts, and save the printable charts and measurement references."),
        ("Print & inspect","Print at actual size with color correction bypassed. Inspect marks and patches before scanning."),
        ("Measure & review","Read a printed chart or import its measurements. Compare repeat readings of the same printer RGB."),
        ("Build profile","Build a general-purpose ICC with relative colorimetric support and source-based perceptual mapping."),
        ("Validate","Compare profile predictions with patch measurements, rereads and repeat prints."),
        ("Refine","See a built profile's error by region, print more patches, and build a new revision from both rounds."),
        ("Compare profiles","Choose profiles and compare their gamuts, numbers and proofs of the same image."),
        ("Project overview","The project's goal, its steps, where it stands, and everything done so far.")
    ]
    private lazy var printerSetup=PrinterSetup(defaults:setupDefaults){[weak self] in self?.navigate(to:1)}
    private let setupDefaults=appPreferences
    var printCondition:[String:String] {printerSetup.record}
    private let workspace=NSSplitViewController(), detailController=NSViewController()
    private let plannerContent=NSView(), stageToolbar=NSToolbar(identifier:"stage-tools")
    private var sidebar:WorkflowSidebar!
    private let sidebarFiles=NSStackView()
    fileprivate var projectID:UUID? {project?.id}
    private var project:ProfileProject?,pendingProjectSave:DispatchWorkItem?,restoringProject=false
    private var knownProjects=[ProfileProject]()
    private let projectList=ProjectList(),projectFilter=NSSegmentedControl(labels:["All","In progress","Completed"],trackingMode:.selectOne,target:nil,action:nil)
    private let projectSearch=NSSearchField()
    private let emptyList=label("",13)
    private lazy var projectRoot:URL={
        if let verificationDirectory {return verificationDirectory.appendingPathComponent(CommandLine.arguments.contains("--portable") ? "Second Library/Projects":"Projects")}
        if testRun {
            return FileManager.default.temporaryDirectory.appendingPathComponent("LightpressPrinterProfiler-Projects-"+UUID().uuidString)
        }
        return FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("Lightpress Printer Profiler/Projects")
    }()
    private var placedPlanner=false
    private var activeStage = -1
    /// The stages listed under Tools. Compare profiles is the Profiles page and the overview is the Project row.
    private let toolCount=8
    private let overviewStage=9
    private var printersIndex:Int {stages.count+4}
    private var papersIndex:Int {stages.count+5}
    /// The project being worked in. It stays chosen while a Library page is shown, so the tools return to it.
    private var currentProjectID:UUID?
    /// Work done with no project chosen. See `ProfileProject.unfiled`.
    private var unfiledWork:ProfileProject?
    private var filedProject:ProfileProject? {project.flatMap{$0.unfiled==true ? nil:$0}}
    private var currentProjectTitle:String? {
        filedProject?.title ?? currentProjectID.flatMap{id in knownProjects.first{$0.id==id}?.title}
    }
    var layoutDraft:LayoutDraft?

    private func installWorkflow(){
        let symbols=["printer","swatchpalette","square.grid.3x3","doc.viewfinder","ruler","hammer","checkmark.seal","slider.horizontal.3","square.split.2x1","square.and.arrow.up"]
        sidebar=WorkflowSidebar(stages:zip(stages,symbols).map{(title:$0.0.0,symbol:$0.1)},tools:toolCount,overview:overviewStage) { [weak self] index in self?.navigate(to:index) }
        sidebarFiles.edgeInsets = .init(top:2,left:8,bottom:8,right:8)
        let navigation=NSViewController(),railContent=stack([sidebar,sidebarFiles],spacing:0)
        railContent.alignment = .centerX;stretch(sidebar,railContent);navigation.view=railContent
        let rail=NSSplitViewItem(sidebarWithViewController:navigation)
        rail.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        rail.minimumThickness=190;rail.maximumThickness=240;rail.preferredThicknessFraction=0.15
        workspace.addSplitViewItem(rail)
        detailController.view=NSView()
        workspace.addSplitViewItem(NSSplitViewItem(viewController:detailController))
        window.contentViewController=workspace
        stageToolbar.delegate=self
        projectFilter.selectedSegment=0;projectFilter.target=self;projectFilter.action=#selector(filterProjects)
        projectSearch.placeholderString="Search projects";projectSearch.setAccessibilityLabel("Search projects")
        projectSearch.toolTip="Find a project by name, printer, paper or print setting."
        projectSearch.sendsSearchStringImmediately=true;projectSearch.target=self;projectSearch.action=#selector(filterProjects)
        let searchWidth=projectSearch.widthAnchor.constraint(equalToConstant:220)
        searchWidth.priority = .defaultHigh;searchWidth.isActive=true
        projectList.delete={[weak self] in self?.confirmDeleteProject($0)}
        projectList.duplicate={[weak self] in self?.duplicate($0.id)}
        projectList.revisions={[weak self] id in self?.openProject(id,revisions:true)}
        projectList.overview={[weak self] id in self?.openProject(id,at:self?.overviewStage)}
        printerSetup.changed={[weak self] in self?.queueProjectSave()}
        printerSetup.renamed={[weak self] in self?.followRename($0,from:$1,to:$2)}
        measurement.didMeasure={[weak self] in self?.saveScan()}
        measurement.loadTarget={[weak self] in self?.pickChartFile(target:true)}
        measurement.importMeasurements={[weak self] in self?.pickChartFile(target:false)}
        navigate(to:stages.count)
    }
    @objc func showWorkflow(){
        workspace.splitViewItems[0].isCollapsed=false
        window.makeFirstResponder(sidebar.table)
    }
    private func directory(_ id:UUID)->URL {projectRoot.appendingPathComponent(id.uuidString,isDirectory:true)}
    private func loadProject(_ id:UUID)throws->ProfileProject {
        try JSONDecoder().decode(ProfileProject.self,from:Data(contentsOf:directory(id).appendingPathComponent("project.json")))
    }
    fileprivate func curveFolder()->URL? {projectID.map(directory)}
    private func folderExport(_ p:ProfileProject)throws->ProjectFolderExport{
        ProjectFolderExport(source:directory(p.id),name:p.title,imports:try linkedImports(p),
            targets:p.targets,revisions:p.revisions.map{($0.name,revisionURL($0,in:p.id))},referenced:p.layout?.calibration.map{[URL(fileURLWithPath:$0)]} ?? []){targets,referenced in
            var record=p;record.targets=targets;if !referenced.isEmpty {record.layout?.calibration=referenced[0]}
            let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
            return try encoder.encode(record)
        }
    }
    @objc private func exportProjectFolder(){
        guard window.attachedSheet==nil,project != nil else{return}
        let picker=NSOpenPanel();picker.title="Export project folder";picker.prompt="Export here"
        picker.canChooseFiles=false;picker.canChooseDirectories=true;picker.canCreateDirectories=true
        picker.message="Choose where to create a folder containing this project and its files."
        picker.beginSheetModal(for:window){[weak self] result in
            guard let self,result == .OK,let parent=picker.url,self.saveProject(),let p=self.project else{return}
            let export:ProjectFolderExport
            do{export=try self.folderExport(p)}catch{self.reportProjectError(error);return}
            let progress=NSAlert();progress.messageText="Exporting "+p.title
            let spinner=NSProgressIndicator(frame:.init(x:0,y:0,width:240,height:16))
            spinner.isIndeterminate=true;spinner.startAnimation(nil);progress.accessoryView=spinner
            progress.addButton(withTitle:"Exporting…").isEnabled=false
            progress.beginSheetModal(for:self.window)
            DispatchQueue.global(qos:.userInitiated).async {
                let result=Result{try export.write(in:parent)}
                DispatchQueue.main.async {
                    self.window.endSheet(progress.window)
                    switch result{
                    case .success(let url) where !export.missingReferences.isEmpty:
                        // Export never stops for a missing file; it says which ones the folder lacks before showing it.
                        let missing=export.missingReferences,alert=NSAlert()
                        alert.messageText="Exported without "+ListFormatter.localizedString(byJoining:missing.map(\.lastPathComponent))
                        alert.informativeText="Not found when the project was exported:\n"+missing.map(\.path).joined(separator:"\n")+"\n\nThe layout in the exported folder records the name only."
                        alert.beginSheetModal(for:self.window){_ in NSWorkspace.shared.activateFileViewerSelecting([url]);self.reportUnreadableImports()}
                    case .success(let url):NSWorkspace.shared.activateFileViewerSelecting([url]);self.reportUnreadableImports()
                    case .failure(let error):self.reportProjectError(error)
                    }
                }
            }
        }
    }
    private func writeProject(_ p:ProfileProject)throws {
        let folder=directory(p.id);try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        try JSONEncoder().encode(p).write(to:folder.appendingPathComponent("project.json"),options:.atomic)
        // Undo Add to Project puts back the whole record, so the offer ends once the project is changed: nothing done since is dropped.
        if let added=addedWork,added.merge.destination==p.id {var same=p;same.modified=added.merge.after.modified;if same != added.merge.after {added.expiry.perform()}}
    }
    /// Records and projects are linked by name, so saved projects follow a rename. The open project is left to its own save,
    /// which writes the form's selection; rewriting its file here would be overwritten by that save.
    private func followRename(_ scope:SetupScope,from old:String,to new:String){
        reloadLibrary()
        var unwritten=[String](),written=false
        for var p in knownProjects+[unfiledWork].compactMap({$0}) where p.id != project?.id && p.chosen[scope.rawValue]==old {
            p.chosen[scope.rawValue]=new
            do {try writeProject(p);written=true} catch {unwritten.append(p.title+": "+error.localizedDescription)}
        }
        if project?.chosen[scope.rawValue]==old {project?.chosen[scope.rawValue]=new}
        if written {reloadLibrary()}
        if !unwritten.isEmpty {reportProjectError(WorkError("These projects could not be changed and still name “\(old)”:\n"+unwritten.joined(separator:"\n")))}
    }
    private func reportProjectError(_ error:Error){let alert=NSAlert(error:error);alert.beginSheetModal(for:window)}
    fileprivate func queueProjectSave(){
        guard !restoringProject,project != nil else{return}
        pendingProjectSave?.cancel()
        let task=DispatchWorkItem{[weak self] in self?.saveProject()}
        pendingProjectSave=task;DispatchQueue.main.asyncAfter(deadline:.now()+0.35,execute:task)
    }
    @discardableResult private func saveProject(onFailure:((Error)->Void)?=nil)->Bool {
        pendingProjectSave?.cancel()
        guard !restoringProject,var p=project else{return true}
        p.condition=printCondition;p.chosen=printerSetup.selectedNames
        p.total=totalBudget;p.validation=reservedValidation;p.repeats=reservedRepeats;p.automatic=automaticReserves.state == .on
        p.source=patchSource.selectedSegment;p.boundary=count;p.selected=selected;p.baseline=plannerBaseline
        // A plan left at the counts each source began with records none, so a project that never set them is unchanged.
        if p.grays != nil || grayCounts != [0,4] {p.grays=grayCounts}
        if let layoutDraft {
            p.layout=layoutDraft.capturePreset();p.layoutTab=layoutDraft.selectedTab;p.layoutPage=layoutDraft.visiblePage
            p.layoutPresetName=layoutDraft.appliedPresetName;p.layoutLastTotal=layoutDraft.lastPlannerTotal
        }
        if let validation {p.scenario=validation.chooser.selectedSegment}
        do {
            if p != project || !FileManager.default.fileExists(atPath:directory(p.id).appendingPathComponent("project.json").path) {p.modified=Date()}
            try writeProject(p);project=p;return true
        } catch {(onFailure ?? reportProjectError)(error);return false}
    }
    private func saveScan(){
        guard let id=projectID else{return}
        do {
            let scan=ProjectScan(readings:measurement.readings,repeats:measurement.repeats)
            try JSONEncoder().encode(scan).write(to:directory(id).appendingPathComponent("scan.json"),options:.atomic)
            project?.modified=Date();saveProject()
        } catch {reportProjectError(error)}
    }
    fileprivate func recordTarget(_ url:URL,for id:UUID?){
        guard let id else{return}
        let managed=directory(id).appendingPathComponent(".restored-targets/"+UUID().uuidString).appendingPathComponent(url.lastPathComponent)
        do {
            var p=try loadProject(id)
            try FileManager.default.createDirectory(at:managed.deletingLastPathComponent(),withIntermediateDirectories:true)
            try FileManager.default.copyItem(at:url,to:managed)
            let charts=try ChartAssets.designs(in:managed,project:id,index:p.targets.count)
            guard let first=charts.first else{throw WorkError("The generated folder has no TI2 chart.")}
            p.targets.append(managed);p.modified=Date()
            // A chart just generated, or one that adds patches to a profile, is made to be printed and measured next, so
            // it becomes the chart those stages act on. A verification chart or diagnostic strip is read on the Profiles page instead.
            let plain = !FileManager.default.fileExists(atPath:managed.appendingPathComponent("target-purpose.json").path)
            if plain || chartPurpose(first)?.purpose == .characterization {p.activeTarget=first.file.digest}
            try writeProject(p)
            if projectID==id {project?.targets=p.targets;project?.activeTarget=p.activeTarget;project?.modified=p.modified}
            // The draft that made it is done: Design patches and Target layout show the new chart with its Chart menu.
            if projectID==id,plain {draftingTarget=nil}
            if activeStage==stages.count {reloadLibrary()}
            else if projectID==id,(plain ? 1...6:3...6).contains(activeStage) {navigate(to:activeStage,refresh:true)}
        } catch {try? FileManager.default.removeItem(at:managed.deletingLastPathComponent());reportProjectError(error)}
    }
    /// Readings imported from an app-made chart folder bring that folder's chart, so their patch roles resolve at Build.
    private func adoptChart(beside source:URL,readings:WorkTable,into p:inout ProfileProject)throws->URL? {
        let fm=FileManager.default
        let urls=try fm.contentsOfDirectory(at:source.deletingLastPathComponent(),includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey],options:[.skipsHiddenFiles])
        guard ChartAssets.requiresRoles(urls.map(\.lastPathComponent)) else{return nil}
        let charts=urls.filter{$0.pathExtension.lowercased()=="ti2"}
        let unit=directory(p.id).appendingPathComponent(".restored-targets/"+UUID().uuidString)
        let copy=unit.appendingPathComponent(source.deletingLastPathComponent().lastPathComponent)
        do {
            try fm.createDirectory(at:copy,withIntermediateDirectories:true)
            for url in urls where charts.contains(url) || ChartAssets.sidecars.contains(url.lastPathComponent) || charts.contains(where:{ChartAssets.printedPage(url,for:$0)}) {
                let values=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
                guard values.isRegularFile==true,values.isSymbolicLink != true else{throw WorkError("Invalid chart attachment "+url.lastPathComponent)}
                try fm.copyItem(at:url,to:copy.appendingPathComponent(url.lastPathComponent))
            }
            let matches=try ChartAssets.designs(in:copy,project:p.id,index:p.targets.count).filter{
                guard let chart=try WorkTable.read($0.url,indexOnly:true).first else{return false}
                return ChartMatch.assess(readings,chart).verified
            }
            guard matches.count==1,let digest=matches[0].file.digest else{
                throw WorkError("No single TI2 in the chart folder beside these readings matches them, so their patch roles cannot be resolved. Import them from their own chart’s folder.")
            }
            p.targets.append(copy);p.activeTarget=digest
            return unit
        } catch {try? fm.removeItem(at:unit);throw error}
    }
    private func reloadLibrary(){
        knownProjects=[];unfiledWork=nil
        do {
            let fm=FileManager.default
            let folders=fm.fileExists(atPath:projectRoot.path) ? try fm.contentsOfDirectory(at:projectRoot,includingPropertiesForKeys:nil):[]
            for folder in folders {
                if let id=UUID(uuidString:folder.lastPathComponent) {
                    do {
                        let p=try loadProject(id)
                        if p.unfiled != true {knownProjects.append(p)}
                        else if unfiledWork.map({$0.modified<p.modified}) ?? true {unfiledWork=p}
                    } catch {reportProjectError(error)}
                }
            }
        } catch {reportProjectError(error)}
        knownProjects.sort{$0.modified>$1.modified}
        projectList.describeConditions(knownProjects);filterProjects()
    }
    @objc private func filterProjects(){
        let terms=projectSearch.stringValue.split(whereSeparator:\.isWhitespace)
        let status=projectFilter.selectedSegment
        projectList.show(knownProjects.filter{p in
            guard status==0 || p.completed==(status==2) else{return false}
            guard !terms.isEmpty else{return true}
            let text=([p.title]+Array(p.condition.values)).joined(separator:" ")
            return terms.allSatisfy{text.localizedStandardContains(String($0))}
        })
        emptyList.isHidden = !projectList.rows.isEmpty
        if !terms.isEmpty {emptyList.stringValue="No projects match this search."}
        else if status==2 {emptyList.stringValue="No completed projects"}
        else if status==1 {emptyList.stringValue="No in-progress projects"}
        else {emptyList.stringValue="No projects yet"}
    }
    @objc private func findProject(){
        if let concepts,concepts.window===commandWindow {concepts.focusFilter();return}
        window.makeFirstResponder(projectSearch);projectSearch.selectText(nil)
    }
    private func confirmDeleteProject(_ p:ProfileProject){
        let alert=NSAlert()
        alert.messageText="Move “\(p.title)” to the Trash?"
        alert.informativeText="This moves the project folder, including its saved scans and local ICC revisions, to the Trash. Linked imports will appear under Unassigned imports on the Projects page."
        alert.addButton(withTitle:"Cancel")
        alert.addButton(withTitle:"Move to Trash").hasDestructiveAction=true
        alert.beginSheetModal(for:window){[weak self] response in
            guard response == .alertSecondButtonReturn,let self else{return}
            do{try self.trashProject(p.id)}catch{self.reportProjectError(error)}
        }
    }
    /// The project last moved to the Trash, for the ten seconds its Undo is offered.
    private var trashedProject:(id:UUID,title:String,at:URL,expiry:DispatchWorkItem)?
    /// How long an Undo is offered after a project is moved to the Trash.
    var undoDeleteInterval:TimeInterval=10
    @discardableResult private func trashProject(_ id:UUID)throws->NSURL? {
        var trashed:NSURL?
        let title=(try? loadProject(id))?.title ?? "the project"
        try FileManager.default.trashItem(at:directory(id),resultingItemURL:&trashed)
        if currentProjectID==id {currentProjectID=nil}
        for inspector in inspectors where inspector.work.record.project==id {
            inspector.work.record.project=nil;inspector.work.record.projectName=nil
        }
        trashedProject?.expiry.cancel();trashedProject=nil
        if let at=trashed as URL? {
            // The offer goes with the toolbar command that makes it, which is rebuilt without it when the time is up.
            let expiry=DispatchWorkItem{[weak self] in
                guard let self,self.trashedProject?.id==id else{return}
                self.trashedProject=nil
                if self.activeStage==self.stages.count {self.stageCommands.removeAll{$0.title=="Undo Delete"};self.syncStageCommands()}
            }
            trashedProject=(id,title,at,expiry);DispatchQueue.main.asyncAfter(deadline:.now()+undoDeleteInterval,execute:expiry)
        }
        // A deleted project's condition is not a draft for the next work.
        if project==nil {printerSetup.startSetup(named:nil)}
        navigate(to:stages.count,refresh:true)
        return trashed
    }
    /// Puts the project last moved to the Trash back where it was. The macOS Trash is the only trash there is.
    @objc private func undoDeleteProject(){
        guard let trashed=trashedProject else{return}
        trashed.expiry.cancel();trashedProject=nil
        do{
            try FileManager.default.moveItem(at:trashed.at,to:directory(trashed.id))
            navigate(to:stages.count,refresh:true);projectList.select(trashed.id)
        }catch{navigate(to:stages.count,refresh:true);reportProjectError(error)}
    }
    /// A full copy of a project under a new identity, named for the original: its folder, and each import kept with
    /// it. The copy is put together apart and read back before any of it joins the Library.
    @discardableResult private func duplicateProject(_ id:UUID)throws->UUID {
        if projectID==id,!saveProject() {throw WorkError("The project could not be saved before it was copied.")}
        let fm=FileManager.default,original=try loadProject(id),copyID=UUID(),from=directory(id).standardizedFileURL.path+"/"
        let stage=projectRoot.appendingPathComponent(".duplicate-"+UUID().uuidString),local=stage.appendingPathComponent("Project")
        try fm.createDirectory(at:stage,withIntermediateDirectories:true)
        defer{try? fm.removeItem(at:stage)}
        try ProjectFolderExport.copyTree(directory(id),to:local)
        // A project has its identity in its record alone; everything else in its folder is found from there.
        guard var object=try JSONSerialization.jsonObject(with:JSONEncoder().encode(original)) as? [String:Any] else{throw WorkError("The project record could not be copied.")}
        object["id"]=copyID.uuidString
        var copy=try JSONDecoder().decode(ProfileProject.self,from:JSONSerialization.data(withJSONObject:object))
        // A second copy of the same project is numbered, so no two rows carry one name.
        let taken=Set(knownProjects.map(\.title)),base=original.title+" copy"
        var name=base,number=2
        while taken.contains(name) {name=base+" \(number)";number+=1}
        copy.name=name
        copy.created=Date();copy.modified=Date()
        // A target kept in the project's folder is the copy's own; one kept elsewhere is shared, as it was.
        copy.targets=original.targets.map{url in
            let path=url.standardizedFileURL.path
            return path.hasPrefix(from) ? directory(copyID).appendingPathComponent(String(path.dropFirst(from.count))):url
        }
        // So is a calibration curve: one a Restore brought into the folder is the copy's own, one kept elsewhere is the same file.
        if let cal=original.layout?.calibration,case let path=URL(fileURLWithPath:cal).standardizedFileURL.path,path.hasPrefix(from) {
            copy.layout?.calibration=directory(copyID).appendingPathComponent(String(path.dropFirst(from.count))).path
        }
        var packages=[UUID:UUID](),staged=[URL]()
        for (url,record) in try linkedImports(original) {
            guard let old=UUID(uuidString:url.deletingPathExtension().lastPathComponent) else{continue}
            let new=UUID(),package=stage.appendingPathComponent(new.uuidString+".lightpresswork")
            try ProjectFolderExport.copyTree(url,to:package)
            var linked=record;linked.project=copyID;linked.projectName=copy.title
            try JSONEncoder().encode(linked).write(to:package.appendingPathComponent("work.json"),options:.atomic)
            guard try OpenWork.package(package).record.files.count==record.files.count else{throw WorkError("The copy of “\(record.name)” could not be read back.")}
            packages[old]=new;staged.append(package)
        }
        copy.revisions=original.revisions.map{revision in var made=revision;made.keptWork=revision.keptWork.flatMap{packages[$0] ?? $0};return made}
        try JSONEncoder().encode(copy).write(to:local.appendingPathComponent("project.json"),options:.atomic)
        // Read back as the Library will read it: the record, and each profile revision the copy holds itself.
        let read=try JSONDecoder().decode(ProfileProject.self,from:Data(contentsOf:local.appendingPathComponent("project.json")))
        let ownTargets=original.targets.map(\.standardizedFileURL.path).filter{$0.hasPrefix(from)}.map{String($0.dropFirst(from.count))}
        guard read.id==copyID,read.targets.map(\.path)==copy.targets.map(\.path),read.revisions==copy.revisions,
              ownTargets.allSatisfy({fm.fileExists(atPath:local.appendingPathComponent($0).path)}),
              read.revisions.filter({$0.keptWork==nil}).allSatisfy({fm.isReadableFile(atPath:local.appendingPathComponent("Revisions/"+$0.id.uuidString+"/"+$0.name).path)}) else{
            throw WorkError("The copy of the project could not be read back.")
        }
        try fm.createDirectory(at:keptRoot,withIntermediateDirectories:true)
        var installed=[URL]()
        do {
            for package in staged {
                let target=keptRoot.appendingPathComponent(package.lastPathComponent)
                try fm.moveItem(at:package,to:target);installed.append(target)
            }
            try fm.moveItem(at:local,to:directory(copyID))
        }catch{
            for url in installed {try? fm.removeItem(at:url)}
            throw error
        }
        return copyID
    }
    /// Duplicates a project and shows the copy in the Library.
    private func duplicate(_ id:UUID){
        guard window.attachedSheet==nil else{return}
        do{let copy=try duplicateProject(id);showInLibrary(copy);reportUnreadableImports()}catch{reportProjectError(error)}
    }
    @objc private func duplicateCurrentProject(){if let id=filedProject?.id {duplicate(id)}}
    /// Opens Projects with one project selected, whatever the list was filtered to.
    private func showInLibrary(_ id:UUID){
        guard saveProject() else{return}
        projectFilter.selectedSegment=0;projectSearch.stringValue=""
        navigate(to:stages.count,refresh:true);projectList.select(id)
    }
    @objc private func showCurrentProjectInLibrary(){if let id=filedProject?.id {showInLibrary(id)}}
    private var revisionFigures=[String:[String]]()
    /// A revision's row on the overview. The figures come from the measurements the profile stores, when it stores
    /// any, and are kept once read: a revision's file does not change.
    private func revisionRow(_ revision:ProjectRevision,_ index:Int,in id:UUID)->[String] {
        let url=revisionURL(revision,in:id),key=url.path
        let figures=revisionFigures[key] ?? {
            let found=(try? WorkICC(url)).flatMap{ProfileMeasurements($0,training:$0.training,basis:revision.basis ?? .standard)}
            let made=[found.map{$0.patches.formatted(.number.grouping(.automatic))} ?? "Not stored",found?.fit.map{String(format:"%.2f",$0.median)} ?? "–",found?.fit.map{String(format:"%.2f",$0.worst)} ?? "–"]
            revisionFigures[key]=made;return made
        }()
        return ["r\(index+1) · "+revision.title+" · "+(revision.basis ?? .standard).label,revision.added.formatted(date:.abbreviated,time:.shortened)]+figures
    }
    private func openProject(_ id:UUID,revisions:Bool=false,at stage:Int?=nil){
        do {
            let p=try loadProject(id)
            if revisions {inspectRevisions(p);return}
            guard stages.indices.contains(p.stage) else{throw WorkError("The saved project contains an unrecognized workflow stage.")}
            let scanURL=directory(id).appendingPathComponent("scan.json")
            let scan=FileManager.default.fileExists(atPath:scanURL.path) ? try JSONDecoder().decode(ProjectScan.self,from:Data(contentsOf:scanURL)):nil
            // Work that is not in a project has no overview to resume at.
            let saved=p.unfiled==true && p.stage==overviewStage ? 0:p.stage
            navigate(to:stage ?? saved,refresh:true,opening:(p,scan))
        } catch {reportProjectError(error)}
    }
    /// Opens a tool when nothing is loaded: in the project being worked in, or else in the area kept for work that
    /// is not in a project, so no tool waits for a project to be made.
    private func openWorkArea(at index:Int){
        reloadLibrary()
        if let id=currentProjectID,knownProjects.contains(where:{$0.id==id}) {openProject(id,at:index);return}
        currentProjectID=nil
        if let work=unfiledWork {openProject(work.id,at:index);return}
        // With no project yet, a print condition typed earlier is still the one in hand. After a project has been
        // open the form holds that project's condition, which is not this work's.
        if !knownProjects.isEmpty {printerSetup.startSetup(named:nil)}
        var p=ProfileProject(id:UUID());p.unfiled=true;p.created=Date()
        p.condition=printCondition;p.chosen=printerSetup.selectedNames
        restoreProjectState(p,scan:nil);navigate(to:index)
    }
    private var overview:ProjectOverviewPage?
    /// The steps the overview is showing.
    private var overviewSteps=[ProjectOverviewFacts.Stage]()
    private func overviewFacts(_ p:ProfileProject)->ProjectOverviewFacts {
        let fm=FileManager.default,folder=directory(p.id)
        func changed(_ url:URL)->Date? {(try? fm.attributesOfItem(atPath:url.path))?[.modificationDate] as? Date}
        // Each kept package is read once here and handed to the lookups that would otherwise read them all again.
        let kept=keptEntries(),packages=kept.filter{$0.1.project==p.id},linked=packages.map(\.1)
        let measured=try? projectMeasurements(p,packages:packages),sets=measured?.sets ?? []
        let readings = !sets.isEmpty || p.chart?.sessions.isEmpty==false || p.extraReadings?.isEmpty==false
        let designs=designSources(for:p,packages:packages),target = !p.targets.isEmpty || p.chart != nil || !designs.isEmpty
        let condition=["printerModel","paperName","qualitySetting"].compactMap{p.condition[$0]}.filter{!$0.isEmpty}
        let checks=p.spotChecks ?? [],goal=p.goal ?? .create
        func short(_ data:ProjectMeasurements,_ set:ProjectMeasurements.Input)->String? {
            set.table.simulated ? "simulated instrument":data.isComplete(set) ? nil:"\(set.table.rows.count) of \(data.target?.table.rows.count ?? set.table.rows.count) patches read"
        }
        // Measure & review is about characterization charts, whichever chart is chosen: a refinement or verification
        // chart's readings belong to Refine and Validate. A refinement chart's target-purpose.json says characterization,
        // so only a chart without one counts. Readings with no chart in the project stand on their own.
        let characterization=designs.isEmpty ? [measured].compactMap{$0}:designs.filter{chartPurpose($0)==nil}.compactMap{design in
            var asked=p;asked.activeTarget=design.file.digest;return try? projectMeasurements(asked,packages:packages)
        }
        let instrument=characterization.flatMap{data in data.sets.filter{!$0.table.simulated}.map{(data,$0)}}
        let readChart=(complete:instrument.contains{$0.0.isComplete($0.1)},detail:instrument.max{$0.1.table.rows.count<$1.1.table.rows.count}.flatMap{short($0.0,$0.1)})
        let refined=p.revisions.contains{revision in
            guard let package=revision.keptWork,let occurrence=revision.occurrence,
                  let record=kept.first(where:{$0.0.deletingPathExtension().lastPathComponent==package.uuidString})?.1 else{return false}
            return record.buildInputs[occurrence.uuidString].flatMap{record.roundMerges?[$0.uuidString]} != nil
        }
        var events=[ProjectOverviewFacts.Event]()
        if let created=p.created {events.append(.init(date:created,what:"Project started",detail:goal.title))}
        for url in p.targets {events.append(.init(date:changed(url),what:"Target added",detail:url.lastPathComponent))}
        if let chart=p.chart {events.append(.init(date:changed(OpenWork.member(chart.target,folder)),what:"Target imported",detail:chart.target.name))}
        for job in p.printJobs ?? [] {events.append(.init(date:job.printed,what:"Print recorded",detail:job.name))}
        for session in p.chart?.sessions ?? [] {
            events.append(.init(date:changed(OpenWork.member(session.file,folder)),what:"Chart read",detail:"\(session.count) patches · "+session.file.name))
        }
        // Scans made in the app are kept packages. A resumed scan's package repeats the earlier attempts, so each is listed once.
        var scanned=Set<UUID>()
        for attempt in linked.flatMap({$0.acquisitionAttempts ?? []}) where attempt.usable && scanned.insert(attempt.id).inserted {
            events.append(.init(date:attempt.date,what:"Chart read",detail:"\(attempt.observations) of \(attempt.expected) patches · "+attempt.mode))
        }
        for file in p.extraReadings ?? [] {events.append(.init(date:changed(OpenWork.member(file,folder)),what:"Readings added",detail:file.name))}
        for (index,revision) in p.revisions.enumerated() {
            events.append(.init(date:revision.added,what:"Profile revision \(index+1)",detail:revision.title))
        }
        for check in checks {
            events.append(.init(date:check.date,what:"Spot check",detail:String(format:"%@ · average %.1f ΔE00 · largest %.1f (%@)",check.patches==1 ? "1 patch":"\(check.patches) patches",check.mean,check.largest,check.largestPatch)))
        }
        // Checks saved from Readings are kept as the project's linked packages. Build packages hold computed checks
        // too, so only a package Save Check to Library dated is listed.
        var readingsCheck:(date:Date,detail:String)?
        for record in linked {
            let date=record.checked
            let legacy=record.files.first{$0.id==record.evidence}.map{record.name=="Check · "+$0.name} ?? false
            guard date != nil || legacy else{continue}
            for check in record.checks ?? [] {
                let profile=p.revisions.firstIndex{($0.occurrence ?? $0.id)==check.profile}.map{"r\($0+1)"} ?? record.files.first{$0.id==check.profile}?.name
                let groups=check.populations ?? []
                // Mixed evidence has no single median or worst, so a check without groups states its relationship and count.
                let figures=groups.isEmpty ? ["\(check.relationship) · "+(check.count==1 ? "1 patch":"\(check.count) patches")]
                    :groups.map{$0.population.label+" · "+($0.count==1 ? "1 patch":"\($0.count) patches")+String(format:" · median %.2f · worst %.2f ΔE00",$0.median,$0.maximum)}
                let detail=([profile].compactMap{$0}+figures).joined(separator:" · ")
                events.append(.init(date:date,what:"Readings check",detail:detail))
                if let date,readingsCheck.map({date>$0.date}) ?? true {readingsCheck=(date,detail)}
            }
        }
        events.sort{($0.date ?? .distantPast)>($1.date ?? .distantPast)}
        let checked=(checks.map(\.date)+[readingsCheck?.date].compactMap{$0}).max()
        let steps=ProjectOverviewFacts.stages(goal:goal,names:stages.map{(title:$0.0,about:$0.1)},condition:!condition.isEmpty,target:target,printed:p.printJobs?.isEmpty==false,
                                              readChart:readChart,checked:checked,refined:refined,revisions:p.revisions.count,undatedCheck:events.contains{$0.what=="Readings check" && $0.date==nil})
        let profile=p.revisions.last.map{$0.title+" · revision \(p.revisions.count), "+$0.added.formatted(date:.abbreviated,time:.omitted)} ?? "None yet"
        let latest=readingsCheck.flatMap{r in checks.last.map{$0.date>=r.date}==true ? nil:"Readings check, "+r.date.formatted(date:.abbreviated,time:.omitted)+" · "+r.detail}
            ?? checks.last.map{String(format:"Spot check, %@ · average %.1f ΔE00 · largest %.1f",$0.date.formatted(date:.abbreviated,time:.omitted),$0.mean,$0.largest)} ?? events.first(where:{$0.what=="Readings check" && $0.date==nil}).map{"Readings check · date not recorded · "+$0.detail} ?? "Not yet checked"
        let standing=[("Print condition",condition.isEmpty ? "Not recorded":condition.joined(separator:" · ")),("Current profile",profile),
                      ("Readings",measured.flatMap{data in
                        let simulated=sets.filter{$0.table.simulated}.count
                        return sets.isEmpty ? nil:sets.count==1 ? "1 measurement set"+(short(data,sets[0]).map{" · "+$0} ?? "")
                            :"\(sets.count) measurement sets · \(sets.filter{data.isComplete($0)}.count) complete"+(simulated>0 ? " · \(simulated) from a simulated instrument":"")
                      } ?? (readings ? "Recorded":"None yet")),("Latest check",latest)]
        return ProjectOverviewFacts(title:p.title,goal:goal,completed:p.completed,standing:standing,stages:steps,events:events,
                                    revisions:p.revisions.enumerated().map{revisionRow($1,$0,in:p.id)},checked:checked)
    }
    /// Target layout as it opens. saveProject stores a layout as soon as the page is opened, so only a layout that
    /// differs from this is work. Its planner part is the project's plan, which hasWork tests on its own.
    private lazy var untouchedLayout=LayoutDraft(owner:self).capturePreset()
    private func hasWork(_ p:ProfileProject)->Bool {
        let blank=ProfileProject(id:p.id)
        // [12,32,4,0,0,0] is the untouched baseline from before the White, black group.
        let planned=[p.total,p.validation,p.repeats,p.boundary,p.source] != [blank.total,blank.validation,blank.repeats,blank.boundary,blank.source]
            || p.automatic != blank.automatic || ![blank.baseline,[12,32,4,0,0,0]].contains(p.groupBaseline) || (p.grays.map{$0 != [0,4]} ?? false)
        let laidOut=p.layout.map{l in
            var fields=untouchedLayout.fields;fields["total"]=String(p.total)
            let places={(m:[String:Int]) in m.filter{!["autoReserve","source"].contains($0.key)}}
            return l.fields != fields || places(l.menus) != places(untouchedLayout.menus) || l.rulerSpan != untouchedLayout.rulerSpan
                || l.manualSpan != untouchedLayout.manualSpan || l.calibration != untouchedLayout.calibration
        } ?? false
        return !p.condition.isEmpty || !p.targets.isEmpty || !p.revisions.isEmpty || p.chart != nil || p.printJobs?.isEmpty==false || p.extraReadings?.isEmpty==false
            || FileManager.default.fileExists(atPath:directory(p.id).appendingPathComponent("scan.json").path) || planned || laidOut
    }
    /// A project's name in a menu. Two projects can share a title, so a shared one is followed by what tells them
    /// apart on the Projects page: the line under the title where it differs, or else the date modified.
    func menuTitle(_ p:ProfileProject)->String {
        let twins=knownProjects.filter{$0.title==p.title && $0.id != p.id}
        guard !twins.isEmpty else{return p.title}
        let detail=projectList.detail(p.id) ?? ""
        if !detail.isEmpty,twins.allSatisfy({(projectList.detail($0.id) ?? "") != detail}) {return p.title+" · "+detail}
        return p.title+" · "+p.modified.formatted(date:.abbreviated,time:.shortened)
    }
    /// The Project row with no project chosen: the page it leads to needs one, so it offers the choice here.
    private func chooseProject(){
        guard window.attachedSheet==nil,saveProject() else{return}
        reloadLibrary()
        let loose=project?.unfiled==true ? project:unfiledWork
        let alert=NSAlert();alert.messageText="Choose a project"
        alert.informativeText="A project keeps a goal, a history and each revision of a profile together. The tools work without one."
        let picker=NSPopUpButton()
        for p in knownProjects {picker.menu?.addItem(withTitle:menuTitle(p),action:nil,keyEquivalent:"").representedObject=p.id}
        picker.setAccessibilityLabel("Project")
        if !knownProjects.isEmpty {alert.accessoryView=picker;picker.sizeToFit();alert.addButton(withTitle:"Open")}
        alert.addButton(withTitle:"New Project")
        let keeps=loose.map(hasWork)==true
        if keeps {alert.addButton(withTitle:"Keep Current Work as a Project")}
        alert.addButton(withTitle:"Cancel")
        alert.beginSheetModal(for:window){[weak self] response in
            guard let self else{return}
            let titles=alert.buttons.map(\.title)
            let index=response.rawValue-NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            guard titles.indices.contains(index) else{return}
            // The sheet is still closing; the page it leads to is shown once it has gone.
            DispatchQueue.main.async {
                switch titles[index] {
                case "Open":if let id=picker.selectedItem?.representedObject as? UUID {self.openProject(id,at:self.overviewStage)}
                case "New Project":self.newSetup();if self.filedProject != nil {self.navigate(to:self.overviewStage)}
                case "Keep Current Work as a Project":self.keepWorkAsProject()
                default:self.sidebar.select(self.activeStage)
                }
            }
        }
    }
    /// Keeps the work done with no project: as a project of its own, or, when there are projects, in one of them.
    @objc private func keepWorkAsProject(){
        guard window.attachedSheet==nil,saveProject() else{return}
        reloadLibrary()
        guard let work=project?.unfiled==true ? project:unfiledWork else{return}
        guard !knownProjects.isEmpty else{keepWorkAsNewProject();return}
        let alert=NSAlert();alert.messageText="Keep the work that is not in a project"
        alert.informativeText="As a new project it becomes a project of its own. Added to a project, its targets, readings, profiles and checks join that project, which keeps its own print condition and patch plan."
        let picker=NSPopUpButton()
        // Items are added to the menu itself: two projects can share a title, and a pop-up keeps one item per title.
        picker.menu?.addItem(withTitle:"As a New Project",action:nil,keyEquivalent:"");picker.menu?.addItem(.separator())
        for p in knownProjects {picker.menu?.addItem(withTitle:"Add to “\(menuTitle(p))”",action:nil,keyEquivalent:"").representedObject=p.id}
        picker.setAccessibilityLabel("Where to keep the work")
        alert.accessoryView=picker;picker.sizeToFit();alert.addButton(withTitle:"Keep");alert.addButton(withTitle:"Cancel")
        alert.beginSheetModal(for:window){[weak self] response in
            guard let self,response == .alertFirstButtonReturn else{return}
            let chosen=picker.selectedItem?.representedObject as? UUID
            // The sheet is still closing; what follows may put up another.
            DispatchQueue.main.async {if let chosen {self.askToAdd(work,to:chosen)} else {self.keepWorkAsNewProject()}}
        }
    }
    /// The print condition fields the work records with another value than the project: (caption, the work's, the project's).
    static func differingCondition(_ work:[String:String],_ project:[String:String])->[(String,String,String)] {
        func value(_ record:[String:String],_ key:String)->String {(record[key] ?? "").trimmingCharacters(in:.whitespacesAndNewlines)}
        return (PrintJobSnapshot.fields+PrintJobSnapshot.details).compactMap{key,caption in
            let mine=value(work,key),theirs=value(project,key)
            // What the work leaves blank it says nothing about.
            return mine.isEmpty || mine==theirs ? nil:(caption,mine,theirs.isEmpty ? "Not recorded":theirs)
        }
    }
    /// Adds the work to a project. A project describes one print condition, so where the work records another the
    /// fields that differ are shown, each side's value beside the other's, before anything is moved.
    private func askToAdd(_ work:ProfileProject,to id:UUID){
        do{
            let p=try loadProject(id),differing=Self.differingCondition(work.condition,p.condition)
            guard !differing.isEmpty else{addWork(work,to:id);return}
            let alert=NSAlert();alert.messageText="The work and “\(p.title)” record different print conditions"
            alert.informativeText="A project describes one print condition. These fields differ; the project keeps its own."
            func cell(_ text:String,_ weight:NSFont.Weight = .regular)->NSTextField {let field=label(text,12,weight);field.lineBreakMode = .byTruncatingTail;field.toolTip=text;return field}
            let grid=NSGridView(views:[[cell(""),cell("The work",.semibold),cell("The project",.semibold)]]+differing.map{[cell($0.0),cell($0.1),cell($0.2)]})
            grid.columnSpacing=14;grid.rowSpacing=4;grid.setAccessibilityLabel("Print condition fields that differ")
            alert.fitAccessory(grid,relativeTo:window,preferredWidth:480)
            alert.addButton(withTitle:"Keep as a New Project");alert.addButton(withTitle:"Add to Project Anyway");alert.addButton(withTitle:"Cancel")
            alert.beginSheetModal(for:window){[weak self] response in
                DispatchQueue.main.async {
                    if response == .alertFirstButtonReturn {self?.keepWorkAsNewProject()}
                    else if response == .alertSecondButtonReturn {self?.addWork(work,to:id)}
                }
            }
        }catch{reportProjectError(error)}
    }
    /// What adding the work to a project changed, kept for the ten seconds it can be undone.
    struct WorkMerge {
        let work:UUID,destination:UUID
        /// The project's record as it was, the files and folders the merge put in its folder, each kept import's
        /// record as it was, where the work's folder lies in the Trash, and the project's record with the work in it.
        let before:Data,added:[(url:URL,digest:String?)],imports:[(url:URL,before:Data)],trashed:URL,after:ProfileProject
    }
    private var addedWork:(merge:WorkMerge,expiry:DispatchWorkItem)?
    private func addWork(_ work:ProfileProject,to id:UUID){
        do{
            if project?.id==work.id || project?.id==id {pendingProjectSave?.cancel();project=nil}
            let merge=try addUnfiledWork(work,to:id)
            unfiledWork=nil;addedWork?.expiry.cancel()
            let expiry=DispatchWorkItem{[weak self] in
                guard let self,self.addedWork?.merge.work==work.id else{return}
                self.addedWork=nil
                self.stageCommands.removeAll{$0.title=="Undo Add to Project"};self.syncStageCommands()
            }
            addedWork=(merge,expiry);DispatchQueue.main.asyncAfter(deadline:.now()+undoDeleteInterval,execute:expiry)
            openProject(id,at:overviewStage)
        }catch{reloadLibrary();navigate(to:stages.count,refresh:true);reportProjectError(error)}
    }
    /// Takes the work back out of the project it was added to, and puts both back as they were.
    @objc private func undoAddWork(){
        guard let added=addedWork else{return}
        if let scan,scan.page.isRunning {scan.page.askStop();return}
        added.expiry.cancel();addedWork=nil
        do{
            // The open record holds the work; saved on the way to the overview, it would replace the one put back.
            if project?.id==added.merge.destination {pendingProjectSave?.cancel();project=nil}
            try undo(added.merge)
            openProject(added.merge.destination,at:overviewStage)
        }catch{navigate(to:stages.count,refresh:true);reportProjectError(error)}
    }
    func undo(_ merge:WorkMerge)throws {
        let fm=FileManager.default
        try fm.moveItem(at:merge.trashed,to:directory(merge.work))
        try merge.before.write(to:directory(merge.destination).appendingPathComponent("project.json"),options:.atomic)
        for item in merge.imports {try item.before.write(to:item.url,options:.atomic)}
        let root=directory(merge.destination)
        for item in merge.added.reversed() {
            if let expected=item.digest {
                if ProjectFolderExport.regularMember(item.url,in:root),(try? OpenWork.stream(item.url).digest)==expected {try fm.removeItem(at:item.url)}
            }else if item.url.resolvingSymlinksInPath().standardizedFileURL.path==item.url.standardizedFileURL.path {
                // rmdir is atomic and only removes an empty directory.
                _=rmdir(item.url.path)
            }
        }
    }
    /// Moves everything the work holds into a project. The copies are made apart and read back before any joins the
    /// project, the project and each kept import are put back if a later step fails, and the work's own folder goes
    /// to the Trash only once the project reads back with everything in it.
    func addUnfiledWork(_ work:ProfileProject,to destination:UUID)throws->WorkMerge {
        let fm=FileManager.default,from=directory(work.id),to=directory(destination),inside=from.standardizedFileURL.path+"/"
        var p=try loadProject(destination)
        let before=try Data(contentsOf:to.appendingPathComponent("project.json")),hadChart=p.chart != nil
        let stage=projectRoot.appendingPathComponent(".merge-"+UUID().uuidString)
        try fm.createDirectory(at:stage,withIntermediateDirectories:true)
        defer{try? fm.removeItem(at:stage)}
        // Each unit is a file or folder, named by its place in a project's folder, that is moved in whole.
        var units=[String]()
        func carry(_ file:WorkFile)throws {
            let unit="Files/"+file.id.uuidString
            try ProjectFolderExport.copyTree(from.appendingPathComponent(unit),to:stage.appendingPathComponent(unit));units.append(unit)
            if let digest=file.digest,try OpenWork.stream(OpenWork.member(file,stage)).digest != digest {throw WorkError(file.name+" has changed since it was added to the work.")}
        }
        for url in work.targets {
            // A target kept outside the work's folder stays where it is.
            guard url.standardizedFileURL.path.hasPrefix(inside) else{p.targets.append(url);continue}
            let unit=".restored-targets/"+UUID().uuidString
            try ProjectFolderExport.copyTree(url,to:stage.appendingPathComponent(unit).appendingPathComponent(url.lastPathComponent));units.append(unit)
            p.targets.append(to.appendingPathComponent(unit).appendingPathComponent(url.lastPathComponent))
        }
        for revision in work.revisions {
            if revision.keptWork==nil {
                let unit="Revisions/"+revision.id.uuidString
                try ProjectFolderExport.copyTree(from.appendingPathComponent(unit),to:stage.appendingPathComponent(unit));units.append(unit)
            }
            p.revisions.append(revision)
        }
        var extra=p.extraReadings ?? [],assigned=p.readingTargets ?? [:],preferred=p.measurementSelection ?? [:]
        for (key,value) in work.readingTargets ?? [:] where assigned[key]==nil {assigned[key]=value}
        for (key,value) in work.measurementSelection ?? [:] where preferred[key]==nil {preferred[key]=value}
        // In the work, readings tied to no chart were offered for whichever of its charts they fit. In the project
        // they are tied to that chart, so they are not also offered for charts the project already had.
        let charts=designSources(for:work).compactMap{design in (try? WorkTable.read(design.url,indexOnly:true))?.first.map{(digest:design.file.digest,table:$0)}}
        for file in work.extraReadings ?? [] {
            try carry(file);extra.append(file)
            if assigned[file.id.uuidString]==nil,let table=(try? WorkTable.read(OpenWork.member(file,from)))?.first,
               let home=charts.first(where:{ChartMatch.assess(table,$0.table).verified})?.digest {assigned[file.id.uuidString]=home}
        }
        if let chart=work.chart {
            if !hadChart {
                for file in [chart.target]+chart.sessions.map(\.file)+(work.chartCompanions ?? []) {try carry(file)}
                p.chart=chart;p.chartCompanions=work.chartCompanions
            }else{
                // A project holds one imported chart. The work's becomes a target folder, and each session's readings
                // stay tied to it; whether they are complete is read from their rows, as for any other readings.
                let unit=".restored-targets/"+UUID().uuidString,name=(chart.target.name as NSString).deletingPathExtension
                for file in [chart.target]+(work.chartCompanions ?? []) {
                    try ProjectFolderExport.copyTree(OpenWork.member(file,from),to:stage.appendingPathComponent(unit).appendingPathComponent(name).appendingPathComponent(file.name))
                }
                units.append(unit);p.targets.append(to.appendingPathComponent(unit).appendingPathComponent(name))
                for session in chart.sessions {
                    try carry(session.file);extra.append(session.file)
                    if let digest=chart.target.digest {assigned[session.file.id.uuidString]=digest}
                }
                if let digest=chart.target.digest,preferred[digest]==nil,let last=chart.sessions.last?.file.digest {preferred[digest]=last}
            }
        }
        if !extra.isEmpty {p.extraReadings=extra};if !assigned.isEmpty {p.readingTargets=assigned};if !preferred.isEmpty {p.measurementSelection=preferred}
        if let jobs=work.printJobs,!jobs.isEmpty {p.printJobs=(p.printJobs ?? [])+jobs}
        var checks=p.spotChecks ?? []
        for check in work.spotChecks ?? [] {
            // A file of the same name is already a check of the project's: both are kept, the one arriving under a numbered name.
            var name=check.file,number=1
            let base=(check.file as NSString).deletingPathExtension,ext=(check.file as NSString).pathExtension
            while fm.fileExists(atPath:to.appendingPathComponent("Spot checks/"+name).path) || units.contains("Spot checks/"+name) {
                number+=1;name=base+" "+String(number)+(ext.isEmpty ? "":"."+ext)
            }
            try ProjectFolderExport.copyTree(from.appendingPathComponent("Spot checks/"+check.file),to:stage.appendingPathComponent("Spot checks/"+name));units.append("Spot checks/"+name)
            checks.append(SpotCheck(id:check.id,date:check.date,file:name,condition:check.condition,patches:check.patches,mean:check.mean,largest:check.largest,largestPatch:check.largestPatch,reference:check.reference,referenceSHA256:check.referenceSHA256))
        }
        if !checks.isEmpty {p.spotChecks=checks}
        if p.activeTarget==nil,!hadChart {p.activeTarget=work.activeTarget}
        p.modified=Date()
        // Read back before anything joins the project: the record, and every unit it now names.
        let record=try JSONEncoder().encode(p),after=try JSONDecoder().decode(ProfileProject.self,from:record)
        guard after.revisions==p.revisions,
              units.allSatisfy({fm.fileExists(atPath:stage.appendingPathComponent($0).path) && !fm.fileExists(atPath:to.appendingPathComponent($0).path)}) else{
            throw WorkError("The copy of the work could not be read back, so nothing was added to the project.")
        }
        var added=[(url:URL,digest:String?)]()
        func inventory(_ url:URL,at dest:URL)throws {
            if try url.resourceValues(forKeys:[.isDirectoryKey]).isDirectory==true {
                added.append((dest,nil))
                for child in try fm.contentsOfDirectory(at:url,includingPropertiesForKeys:nil){try inventory(child,at:dest.appendingPathComponent(child.lastPathComponent))}
            }else{added.append((dest,try OpenWork.stream(url).digest))}
        }
        var moved=[URL](),rewritten=[(url:URL,before:Data)]()
        do {
            for unit in units {
                let place=to.appendingPathComponent(unit),parent=place.deletingLastPathComponent()
                // A folder made to hold what arrives is part of what arrived, and goes with it if this is undone.
                if !fm.fileExists(atPath:parent.path) {try fm.createDirectory(at:parent,withIntermediateDirectories:false);moved.append(parent);added.append((parent,nil))}
                try inventory(stage.appendingPathComponent(unit),at:place)
                try fm.moveItem(at:stage.appendingPathComponent(unit),to:place);moved.append(place)
            }
            for (url,kept) in keptEntries() where kept.project==work.id {
                let manifest=url.appendingPathComponent("work.json"),old=try Data(contentsOf:manifest)
                var linked=kept;linked.project=destination;linked.projectName=p.title
                rewritten.append((manifest,old))
                try JSONEncoder().encode(linked).write(to:manifest,options:.atomic)
                _=try OpenWork.package(url)
            }
            try record.write(to:to.appendingPathComponent("project.json"),options:.atomic)
            _=try loadProject(destination)
            var trashed:NSURL?
            try fm.trashItem(at:from,resultingItemURL:&trashed)
            guard let at=trashed as URL? else{throw WorkError("The work’s folder could not be moved to the Trash.")}
            return WorkMerge(work:work.id,destination:destination,before:before,added:added,imports:rewritten,trashed:at,after:after)
        }catch{
            for url in moved {try? fm.removeItem(at:url)}
            for item in rewritten {try? item.before.write(to:item.url,options:.atomic)}
            try? before.write(to:to.appendingPathComponent("project.json"),options:.atomic)
            throw error
        }
    }
    /// Turns the work done with no project into a project, with everything in it.
    private func keepWorkAsNewProject(){
        guard saveProject() else{return}
        reloadLibrary()
        guard var p=project?.unfiled==true ? project:unfiledWork else{return}
        p.unfiled=nil;p.goal=p.goal ?? .create;p.modified=Date()
        do {
            try writeProject(p)
            if project?.id==p.id {project=p}
            currentProjectID=p.id;reloadLibrary()
            if project?.id==p.id {navigate(to:overviewStage,refresh:true)} else {openProject(p.id,at:overviewStage)}
        } catch {reportProjectError(error)}
    }
    /// Leaves the project: the tools then work outside any project until one is chosen again.
    @objc private func closeProject(){
        guard window.attachedSheet==nil,saveProject() else{return}
        currentProjectID=nil
        if filedProject != nil || activeStage==overviewStage {navigate(to:stages.count,refresh:true)}
        else {sidebar.projectTitle=nil}
    }
    @objc private func discardUnfiledWork(){
        guard window.attachedSheet==nil,saveProject() else{return}
        reloadLibrary()
        guard let work=project?.unfiled==true ? project:unfiledWork else{return}
        let alert=NSAlert();alert.messageText="Move the work that is not in a project to the Trash?"
        alert.informativeText="This removes its targets, readings and profiles from the tools. You can put the folder back from the Trash."
        alert.addButton(withTitle:"Cancel");alert.addButton(withTitle:"Move to Trash").hasDestructiveAction=true
        alert.beginSheetModal(for:window){[weak self] response in
            guard response == .alertSecondButtonReturn,let self else{return}
            do {try self.discardWork(work)} catch {self.reportProjectError(error)}
        }
    }
    @discardableResult private func discardWork(_ work:ProfileProject)throws->NSURL? {
        let stage=activeStage,inTool=project?.id==work.id
        if inTool {pendingProjectSave?.cancel();project=nil}
        var trashed:NSURL?
        try FileManager.default.trashItem(at:directory(work.id),resultingItemURL:&trashed);unfiledWork=nil
        // The form still holds the discarded condition, which would seed the next work and Resume draft. An open
        // project's form is that project's.
        if project==nil {printerSetup.startSetup(named:nil)}
        // The tool stays open, on a clean area.
        if inTool {activeStage = -1;navigate(to:stage)}
        else if stage==stages.count {navigate(to:stages.count,refresh:true)}
        return trashed
    }
    private func restoreProjectState(_ p:ProfileProject,scan:ProjectScan?){
        restoringProject=true;defer{restoringProject=false}
        pendingProjectSave?.cancel();project=p;layoutDraft=nil;validation=nil;activeRole=nil;draftingTarget=nil
        if p.unfiled != true {currentProjectID=p.id}
        printerSetup.restoreProject(p.condition,names:p.chosen)
        patchSource.selectedSegment=p.source;restoreGrays(p.grays)
        automaticReserves.state = .off
        budgetInput.integerValue=p.total;validationInput.integerValue=p.validation;repeatInput.integerValue=p.repeats;reserveModeChanged()
        automaticReserves.state=p.automatic ? .on:.off
        validationInput.isEnabled = !p.automatic;repeatInput.isEnabled = !p.automatic
        count=min(p.boundary,maxBoundary);previousCount=count;slider.integerValue=count
        patchSource.selectedSegment=p.source;referenceBoundary=p.baseline[0];plannerBaseline=p.groupBaseline
        rebuildRecipes();selected=min(p.selected,patches.count-1);refresh()
        measurement.restore(scan?.readings ?? [],scan?.repeats ?? [:])
        sheet.fitView();cube.fitView()
    }
    private func revisionURL(_ revision:ProjectRevision,in id:UUID)->URL {
        if let work=revision.keptWork,let occurrence=revision.occurrence{
            return keptRoot.appendingPathComponent(work.uuidString+".lightpresswork").appendingPathComponent("Files").appendingPathComponent(occurrence.uuidString).appendingPathComponent(revision.name)
        }
        return directory(id).appendingPathComponent("Revisions").appendingPathComponent(revision.id.uuidString).appendingPathComponent(revision.name)
    }
    private func addRevision(from url:URL)throws {
        guard var p=project else{return}
        let data=try Data(contentsOf:url)
        guard data.count>=128,data[12..<16].elementsEqual("prtr".utf8),data[36..<40].elementsEqual("acsp".utf8),NSColorSpace(iccProfileData:data) != nil else {
            throw NSError(domain:"Lightpress Printer Profiler",code:1,userInfo:[NSLocalizedDescriptionKey:"Choose an ICC printer output profile."])
        }
        let revision=ProjectRevision(id:UUID(),name:url.lastPathComponent,added:Date(),profileDescription:try? WorkICC(url).name)
        let file=revisionURL(revision,in:p.id),folder=file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        do {
            try data.write(to:file,options:.withoutOverwriting)
            p.revisions.append(revision);p.modified=Date();try writeProject(p);project=p
        } catch {try? FileManager.default.removeItem(at:folder);throw error}
    }
    @objc private func importRevision(){
        let destination=activeStage==6 ? 6:5
        let panel=NSOpenPanel();panel.title="Import ICC revision";panel.prompt="Import"
        panel.allowedContentTypes=["icc","icm"].compactMap{UTType(filenameExtension:$0)}
        panel.beginSheetModal(for:window){[weak self] result in
            guard let self,result == .OK,let url=panel.url else{return}
            do {try self.addRevision(from:url);self.navigate(to:destination,refresh:true)} catch {self.reportProjectError(error)}
        }
    }
    @objc private func changeCompletion(){
        guard var p=project else{return}
        p.completed.toggle();p.modified=Date()
        do {try writeProject(p);project=p;navigate(to:activeStage,refresh:true)} catch {reportProjectError(error)}
    }
    @objc private func renameProject(){
        guard var p=project else{return}
        let alert=NSAlert();alert.messageText="Rename project";let field=NSTextField(string:p.title)
        alert.addButton(withTitle:"Save");alert.addButton(withTitle:"Cancel")
        alert.fitAccessory(field,relativeTo:window,preferredWidth:310)
        alert.window.initialFirstResponder=field
        alert.beginSheetModal(for:window){[weak self] result in
            guard let self,result == .alertFirstButtonReturn else{return}
            let name=field.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
            p.name=name.isEmpty ? nil:name;p.modified=Date()
            do {try self.writeProject(p);self.project=p;self.navigate(to:self.activeStage,refresh:true)} catch {self.reportProjectError(error)}
        }
    }
    @objc private func showRevision(_ sender:NSButton){
        guard let p=inspectedProject ?? project,p.revisions.indices.contains(sender.tag) else{return}
        inspectInProfiles(p,[p.revisions[sender.tag]])
    }
    /// The project revision a listed profile is, when it is one, from the open project as it is now.
    private func revision(for profile:CatalogProfile)->(project:ProfileProject,revision:ProjectRevision)? {
        profile.source == .project ? revision(at:profile.url):nil
    }
    /// The one project these listed profiles are all revisions of, with those revisions.
    private func oneProject(_ chosen:[CatalogProfile])->(project:ProfileProject,revisions:[ProjectRevision])? {
        let known=chosen.compactMap(revision(for:))
        return known.count==chosen.count && Set(known.map(\.project.id)).count==1 ? (known[0].project,known.map(\.revision)):nil
    }
    /// The project revision kept at this address, looking in the open project first: it may have gained revisions
    /// since the list of projects was read.
    private func revision(at url:URL)->(project:ProfileProject,revision:ProjectRevision)? {
        for candidate in [project].compactMap({$0})+knownProjects.filter({$0.id != project?.id}) {
            if let found=candidate.revisions.first(where:{revisionURL($0,in:candidate.id).standardizedFileURL==url.standardizedFileURL}) {return (candidate,found)}
        }
        return nil
    }
    /// A project's profiles are inspected on the Profiles page, in this window, with the chosen ones selected.
    private func inspectInProfiles(_ p:ProfileProject,_ revisions:[ProjectRevision]){
        if let sheet=window.attachedSheet {window.endSheet(sheet);inspectedProject=nil}
        navigate(to:profilesIndex)
        if !profileBrowser.inspect(revisions.map{revisionURL($0,in:p.id)},view:0) {
            reportProjectError(WorkError("The profile file for "+revisions.map(\.title).joined(separator:" and ")+" could not be read."))
        }
    }
    @objc private func showTarget(_ sender:NSButton){
        guard let p=project,p.targets.indices.contains(sender.tag) else{return}
        let url=p.targets[sender.tag]
        if FileManager.default.fileExists(atPath:url.path){NSWorkspace.shared.activateFileViewerSelecting([url])}
        else {reportProjectError(NSError(domain:"Lightpress Printer Profiler",code:2,userInfo:[NSLocalizedDescriptionKey:"The target folder could not be found.",NSFilePathErrorKey:url.path]))}
    }
    private var inspectedProject:ProfileProject?
    private func inspectRevisions(_ p:ProfileProject){
        guard window.attachedSheet==nil else{return}
        inspectedProject=p
        let panel=NSPanel(contentRect:NSRect(x:0,y:0,width:740,height:320),styleMask:[.titled,.resizable],backing:.buffered,defer:false)
        panel.title=p.title
        panel.contentMinSize=NSSize(width:380,height:140)
        let done=NSButton(title:"Done",target:self,action:#selector(closeRevisionSheet))
        done.keyEquivalent="\r"
        let history=revisionView(p,readOnly:true),body=stack([history,done])
        body.alignment = .trailing;body.edgeInsets = .init(top:12,left:0,bottom:14,right:14)
        panel.contentView=body;history.widthAnchor.constraint(equalTo:body.widthAnchor,constant:-14).isActive=true
        let font=NSFont.systemFont(ofSize:13,weight:.medium)
        let textWidth=p.revisions.flatMap{[$0.title,$0.name]}.map{($0 as NSString).size(withAttributes:[.font:font]).width}.max() ?? 0
        let width=min(1080,max(440,ceil(textWidth)+240))
        panel.fitOpeningContent(NSSize(width:width,height:320),relativeTo:window)
        panel.layoutIfNeeded()
        let rowsHeight=history.documentView?.fittingSize.height ?? 0
        let height=ceil(rowsHeight+body.bounds.height-history.bounds.height)
        panel.fitOpeningContent(NSSize(width:width,height:height),relativeTo:window)
        window.beginSheet(panel){[weak self] _ in self?.inspectedProject=nil}
    }
    @objc private func closeRevisionSheet(){if let sheet=window.attachedSheet {window.endSheet(sheet);inspectedProject=nil}}
    @objc private func loadWorkflowTarget(){window.makeKeyAndOrderFront(nil);pickChartFile(target:true)}
    private func pickChartFile(target:Bool) {
        let id=projectID,panel=NSOpenPanel()
        let destination=importDestination(target:target)
        panel.title=target ? "Import target":"Import measurements";panel.prompt="Import"
        if id==nil {panel.prompt="Create Project";panel.message="The selected file will start a new project."}
        panel.allowedContentTypes=[UTType(filenameExtension:target ? "ti2":"ti3")!]
        panel.beginSheetModal(for:window){[weak self] result in
            guard result == .OK,let url=panel.url else{return}
            do{try self?.importChartFile(url,target:target,projectID:id,destination:destination)}catch{self?.reportProjectError(error)}
        }
    }

    private func importDestination(target:Bool)->Int {(target ? 1...3:5...6).contains(activeStage) ? activeStage:4}

    private func importChartFile(_ url:URL,target:Bool,projectID id:UUID?,destination:Int=4)throws {
        var failure:Error?
        guard saveProject(onFailure:{failure=$0}) else{throw failure!}
        var p=try id.map(loadProject) ?? ProfileProject(id:UUID())
        if id==nil {p.name=url.deletingPathExtension().lastPathComponent;p.created=Date()}
        let folder=directory(p.id)
        var file=WorkFile(id:UUID(),path:url.lastPathComponent)
        var companions=[WorkFile](),adopted:URL?
        let local=OpenWork.member(file,folder),parent=local.deletingLastPathComponent(),fm=FileManager.default
        try fm.createDirectory(at:parent,withIntermediateDirectories:true)
        do {
            try Data(contentsOf:url).write(to:local,options:.withoutOverwriting)
            guard let table=try WorkTable.read(local,indexOnly:target).first else{throw WorkError("Empty chart file.")}
            file.digest=table.sourceDigest
            if target {
                if let current=p.chart {
                    guard current.target.digest==file.digest else{throw WorkError("This project already has a different target. Use File → Import Target from the Projects page to start a separate project.")}
                    try fm.removeItem(at:parent)
                }else{
                    p.chart=try ProjectChart(file:file,chart:table)
                    companions=try ChartAssets.copyCompanions(from:url,to:folder)
                    p.chartCompanions=companions
                }
            } else {
                if activeDesign(p)==nil {adopted=try adoptChart(beside:url,readings:table,into:&p)}
                let design=activeDesign(p)
                if var chart=p.chart,chart.target.digest==design?.file.digest {
                    if chart.sessions.contains(where:{$0.file.digest==file.digest}) {try fm.removeItem(at:parent)}
                    else{try chart.importReadings(file,table:table,folder:folder);p.chart=chart}
                }else{
                    let source=try design.map{try ProjectMeasurements.Input($0.file,$0.url,indexOnly:true)}
                    try ProjectChart.check(table,against:source?.table)
                    if p.extraReadings?.contains(where:{$0.digest==file.digest})==true {try fm.removeItem(at:parent)}
                    else{
                        p.extraReadings=(p.extraReadings ?? [])+[file]
                        if let digest=design?.file.digest {
                            if p.readingTargets==nil{p.readingTargets=[:]}
                            p.readingTargets?[file.id.uuidString]=digest
                        }
                    }
                }
                if p.measurementSelection==nil{p.measurementSelection=[:]}
                p.measurementSelection?[design?.file.digest ?? "no-target"]=file.digest
            }
            if target && chosenChartMissing(p) {p.activeTarget=file.digest}
            p.stage=destination;p.modified=Date();try writeProject(p)
        } catch {
            ChartAssets.remove(companions,from:folder)
            if let adopted {try? fm.removeItem(at:adopted)}
            try? fm.removeItem(at:id==nil ? folder:parent)
            throw error
        }
        if projectID==p.id {project=p;navigate(to:destination,refresh:true)}
        else {openProject(p.id)}
    }

    private func projectMeasurements(_ p:ProfileProject,packages linked:[(URL,WorkRecord)]?=nil)throws->ProjectMeasurements? {
        let packages=linked ?? keptEntries().filter{$0.1.project==p.id}
        let design=activeDesign(p,packages:packages)
        if let expected=p.activeTarget,design?.file.digest != expected {throw WorkError("The project's chosen chart is no longer among its files. Print & inspect shows the charts left.")}
        let target=try design.map{try ProjectMeasurements.Input($0.file,$0.url)}
        var result=ProjectMeasurements(target:target)
        let attempts=packages.flatMap{$0.1.acquisitionAttempts ?? []}.filter{target==nil || $0.targetSHA256==target?.file.digest}
        result.unfinishedScans=AcquisitionAttempt.unfinishedHashes(attempts)
        result.patchFiles=design?.companions ?? [];result.rolesRequired=design?.requiresRoles ?? false
        let direct=p.chart?.target.digest==target?.file.digest ? p.chart?.sessions.map(\.file) ?? []:[]
        for file in direct+(p.extraReadings ?? []) {
            if let digest=p.readingTargets?[file.id.uuidString],digest != target?.file.digest {continue}
            result.include(file,OpenWork.member(file,directory(p.id)))
        }
        for (folder,record) in packages {
            for file in record.files {
                if file.ext=="ti3" {
                    if let target,let assigned=record.targets[file.id.uuidString],
                       record.files.first(where:{$0.id.uuidString==assigned})?.digest != target.file.digest {continue}
                    result.include(file,OpenWork.member(file,folder))
                }else if file.isProfile,file.digest==CandidateBuild.mappingReferenceDigest {
                    result.reference=(file,OpenWork.member(file,folder))
                }
            }
        }
        guard target != nil || !result.sets.isEmpty || !result.issues.isEmpty else{return nil}
        let preferred=p.measurementSelection?[result.key] ?? p.chart?.sessions.last?.file.digest
        result.selection=result.sets.count==1 ? result.sets[0]:result.sets.first{$0.file.digest==preferred}
        return result
    }

    private func projectDetails(_ opened:ProfileProject,readings:ProjectMeasurements?,pane:ContextInspector,files:Bool){
        // The pane is filled each time it is shown, with the project as it is now: a spot check saved since the
        // page opened belongs in the list.
        let p=project?.id==opened.id ? project!:opened
        if files{
            if let target=readings?.target{pane.field("Target",target.file.name)}
            if let input=readings?.selection{pane.field("Measurements",input.file.name)}
            let linked=keptEntries().filter{$0.1.project==p.id}
            for (url,record) in linked{
                let open=WorkButton(record.name){[weak self] in self?.openWork([url],showingFiles:true)}
                open.lineBreakMode = .byTruncatingMiddle;open.toolTip=record.name;pane.add(open,full:true)
            }
            for (i,url) in p.targets.enumerated(){
                let open=NSButton(title:url.lastPathComponent,target:self,action:#selector(showTarget(_:)));open.tag=i
                open.lineBreakMode = .byTruncatingMiddle;pane.add(open,full:true)
            }
            for (i,check) in (p.spotChecks ?? []).enumerated(){
                let open=NSButton(title:check.title,target:self,action:#selector(revealSpotCheck(_:)));open.tag=i
                // The figures are the recorded ones; only the button depends on the readings file still being there.
                open.isEnabled=ProjectFolderExport.regularMember(directory(p.id).appendingPathComponent("Spot checks/"+check.file),in:directory(p.id))
                if !open.isEnabled {open.title+=" · Missing "+check.file}
                let sha:String=check.referenceSHA256.map{" ("+String($0.prefix(8))+")"} ?? "",against:String=check.reference.map{" · compared with "+$0+sha} ?? ""
                open.lineBreakMode = .byTruncatingMiddle;open.toolTip=String(format:"%@ · largest %.1f ΔE00 (%@) · %@%@. ",check.title,check.largest,check.largestPatch,check.condition,against)+(open.isEnabled ? "Shows the saved readings in the Finder.":"The readings file is not in the project’s folder.")
                pane.add(open,full:true)
            }
            if linked.isEmpty && p.targets.isEmpty && readings?.target==nil && readings?.selection==nil && (p.spotChecks ?? []).isEmpty{pane.field("Project files","No source files yet.")}
        }else{
            pane.field("Project",p.title);pane.field("Status",p.completed ? "Completed":"In progress")
            pane.field("ICC revisions",String(p.revisions.count))
            pane.add(NSButton(title:"Rename project…",target:self,action:#selector(renameProject)))
            pane.add(NSButton(title:p.completed ? "Reopen project":"Mark completed",target:self,action:#selector(changeCompletion)))
        }
    }
    private func rule()->NSBox{let line=NSBox();line.boxType = .separator;return line}
    private func measurementControls(_ data:ProjectMeasurements)->NSStackView {
        let group=stack([],spacing:6)
        if let p=project,let picker=targetPicker(designSources(for:p)){group.addArrangedSubview(picker)}
        if data.sets.count>1 {
            let picker=NSPopUpButton();picker.setAccessibilityLabel("Measurement set")
            picker.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
            picker.cell?.lineBreakMode = .byTruncatingMiddle
            picker.addItem(withTitle:"Select measurement set…")
            let records=project.map{p in keptEntries().filter{$0.1.project==p.id}.map(\.1)} ?? []
            let names=data.sets.map{WorkRecord.readingsTitle($0.file,among:records)},repeated=Dictionary(grouping:names,by:{$0})
            for (input,name) in zip(data.sets,names) {
                var title="\(name) · \(input.table.rows.count) patches"
                if let total=data.target?.table.rows.count,!data.isComplete(input) {title+=" · "+ScanCoverage(read:input.table.rows.count,total:total).title.lowercased()}
                if repeated[name]!.count>1,let digest=input.file.digest{title+=" · "+digest.prefix(8)}
                if input.table.simulated {title+=" · simulated"}
                let item=NSMenuItem(title:title,action:nil,keyEquivalent:"")
                item.representedObject=input.file.digest;picker.menu?.addItem(item)
                if input.file.digest==data.selection?.file.digest{picker.select(item)}
            }
            picker.target=self;picker.action=#selector(selectMeasurement(_:))
            picker.identifier=NSUserInterfaceItemIdentifier(data.key)
            group.addArrangedSubview(picker)
        }
        if let s=data.selection {
            let count=s.table.rows.count
            let read=s.table.simulated ? "simulated":"measured"
            let coverage=data.target.map{"\(count) of \($0.table.rows.count) patches \(read)"} ?? "\(count) \(read) patches"
            if let total=data.target?.table.rows.count,!data.isComplete(s) {
                // An unfinished scan says how far it got, where the command that continues it is in reach.
                let covered=ScanCoverage(read:count,total:total)
                let meter=NSProgressIndicator();meter.isIndeterminate=false;meter.style = .bar;meter.minValue=0;meter.maxValue=1;meter.doubleValue=covered.fraction
                meter.setAccessibilityLabel("Chart read");meter.setAccessibilityValue("\(covered.percent) percent")
                let detail=label(covered.detail,13);detail.textColor = .secondaryLabelColor;detail.lineBreakMode = .byTruncatingTail
                detail.setContentCompressionResistancePriority(.defaultLow,for:.horizontal);detail.toolTip=s.file.name
                let status=stack([label(covered.title,13,.semibold),meter,detail],horizontal:true,spacing:10)
                meter.widthAnchor.constraint(equalToConstant:160).isActive=true
                status.setAccessibilityLabel("Scan status");group.addArrangedSubview(status)
            }else{
                let summary=label(coverage,13,.medium);summary.toolTip=s.file.name
                group.addArrangedSubview(summary)
            }
        }else if data.sets.contains(where:{!data.isComplete($0)}) {
            // Nothing is chosen, so nothing above says a scan is waiting: the list marks which.
            let waiting=label("An unfinished scan is in the list above, marked partly scanned. Select it to continue scanning.",13);waiting.textColor = .secondaryLabelColor
            group.addArrangedSubview(waiting)
        }else if data.sets.isEmpty {
            group.addArrangedSubview(label(data.issues.first ?? "No measurements saved for this target.",13))
        }
        return group
    }
    @objc private func selectMeasurement(_ sender:NSPopUpButton){
        guard var p=project,let key=sender.identifier?.rawValue else{return}
        p.measurementSelection=p.measurementSelection ?? [:]
        p.measurementSelection?[key]=sender.selectedItem?.representedObject as? String
        project=p;navigate(to:activeStage,refresh:true)
    }
    /// The scan in progress. It outlives the page, which is rebuilt whenever the stage refreshes.
    private var scan:(page:ScanPage,project:UUID,keeper:WorkInspector)?
    private var scanMessage:(project:UUID,target:String?,text:String)?
    /// The record a finished scan is being copied into the library by, until the copy is done.
    private weak var savingScan:WorkInspector?
    private func startScan(_ p:ProfileProject,data:ProjectMeasurements,resume:Bool){
        guard scan==nil,let target=data.target else{return}
        do {
            let keeper=try inspector(try projectWork(p,data:data),shown:false);keeper.kept=true
            runScan(keeper,project:p.id,target:target.file,reading:resume ? data.selection?.file:nil,pages:activeDesign(p)?.pages ?? [],settled:nil,simulating:simulatedInstrument)
        }catch{reportProjectError(error)}
    }
    private func runScan(_ keeper:WorkInspector,project:UUID,target:WorkFile,reading:WorkFile?,pages:[URL],settled:(job:PrintJobSnapshot?,mode:String)?,simulating:SimulatedInstrument?){
        let port:Int?
        // A stand-in reads -c's number as a file name, so it is never given one.
        do{port=simulating==nil ? try InstrumentPort.number(of:instrumentPort,tool:"chartread"):nil}catch{reportProjectError(error);return}
        keeper.prepareScan(target,reading,settled:settled,simulating:simulating,port:port){[weak self] acquisition in
            guard let self,self.scan==nil else{return}
            // The questions before a scan are sheets; the page they were asked on must still be the one showing.
            guard self.activeStage==4,self.projectID==project else{self.reportProjectError(WorkError("Open this project’s Measure & review page to scan its chart."));return}
            do {
                let chart=ScanChart(acquisition.target,pageCount:pages.count)
                var read=Set<String>()
                if reading != nil,let prior=try WorkTable.read(acquisition.raw).first {read=chart.rowsRead(in:prior)}
                let page=ScanPage(chart:chart,pages:pages.filter{["tif","tiff"].contains($0.pathExtension.lowercased())},name:target.name,simulated:acquisition.simulating)
                let progress=ScanProgress(rows:chart.rows.map(\.name),patches:Dictionary(uniqueKeysWithValues:chart.rows.map{($0.name,$0.patches)}),starts:chart.starts,read:read,policy:self.scanPolicy)
                let session=try ScanSession(acquisition:acquisition,progress:progress){[weak self] result in
                    guard let self else{return}
                    let again=page.recalibrating,unasked = !page.stopped && !again,words=page.lastWords
                    let title=page.title.stringValue
                    func status(_ text:String){
                        self.scanMessage=(project,target.digest,text)
                        if self.activeStage==4,self.projectID==project {self.navigate(to:4,refresh:true)}
                    }
                    page.close();self.scan=nil;self.savingScan=keeper
                    status("Saving scan results to the library…")
                    keeper.retainScan(result,acquisition:acquisition,target:target,reading:reading,didFail:{error in
                        status("Scan results could not be saved to the library. "+error.localizedDescription)
                    }){attempt,saved in
                        status(title+" · "+attempt.message)
                        // What was just scanned is what the page shows next, and what Resume picks up.
                        if saved != nil,let readings=attempt.rawSHA256,self.projectID==project,self.scan==nil,var p=self.project {
                            p.measurementSelection=p.measurementSelection ?? [:];p.measurementSelection?[attempt.targetSHA256]=readings
                            self.project=p;if self.activeStage==4 {self.navigate(to:4,refresh:true)}
                        }
                        // Calibrate… ends the scan only to open it again on what it saved.
                        if again {self.runScan(keeper,project:project,target:target,reading:saved ?? reading,pages:pages,settled:(acquisition.job,acquisition.mode),simulating:acquisition.simulating)}
                        // chartread ending by itself with nothing to use would otherwise close the page without a word.
                        else if !attempt.usable,attempt.outcome != .unchanged,unasked {self.reportProjectError(WorkError("The scan ended without usable readings. "+attempt.message+(words.isEmpty ? "":"\n\n"+words)))}
                    }
                }
                page.attach(session)
                page.onProgress={[weak self,weak page] in
                    guard let self,let page,self.activeStage==4,self.scan?.page===page else{return}
                    self.window.subtitle=[self.project?.title,page.subtitle].compactMap{$0}.filter{!$0.isEmpty}.joined(separator:"  ·  ")
                }
                self.scan=(page,project,keeper)
                self.navigate(to:4,refresh:true)
                // A scan no one can see or stop must not run.
                guard page.view.window != nil else{page.stop.isEnabled=false;session.stop();return}
                self.window.makeFirstResponder(page.view)
            }catch{self.reportProjectError(error)}
        }
    }
    private func chartReview(_ p:ProfileProject,data:ProjectMeasurements)->NSView {
        if let scan,scan.project==p.id {
            // While a chart is being scanned, the page is the scan.
            for command in scan.page.commands {_=toolbarCommand(command.button,command.title)}
            return scan.page.view
        }
        let load=WorkButton(data.sets.isEmpty ? "Import Measurements…":"Import Other Measurements…"){[weak self] in self?.pickChartFile(target:false)}
        let next=WorkButton("Continue to Build profile"){[weak self] in self?.navigate(to:5)}
        next.isEnabled=data.ready
        let group=stack([],spacing:10)
        group.edgeInsets=NSEdgeInsets(top:6,left:16,bottom:12,right:16)
        func wide(_ v:NSView){group.addArrangedSubview(v);v.widthAnchor.constraint(equalTo:group.widthAnchor,constant:-32).isActive=true}
        // Said before anything is scanned, and again of readings a stand-in made, whatever Settings says now.
        if let simulated=simulatedInstrument {wide(SimulationNotice(simulated.notice))}
        if data.simulated {wide(SimulationNotice(SimulatedInstrument.refusal))}
        // A scan adds only to readings of its own kind, so Continue and Reread wait for Settings to match them.
        let resumable=data.simulated==(simulatedInstrument != nil)
        if data.selection != nil,!resumable {wide(SimulationNotice(SimulatedInstrument.mismatch(data.simulated)))}
        if let message=scanMessage,message.project==p.id,message.target==data.target?.file.digest {
            wide(NSTextField(wrappingLabelWithString:message.text))
        }
        wide(measurementControls(data))
        if let load=toolbarCommand(load,"Import…") {group.addArrangedSubview(load)}
        wide(rule())
        if data.target != nil {
            func scan(_ resume:Bool) {self.startScan(p,data:data,resume:resume)}
            // Once every patch is read, continuing is the likely next step; until then it is scanning.
            let buttons=stack([],horizontal:true)
            if resumable,data.selection.map({!data.isComplete($0)}) ?? false {
                // A partly read chart is continued, not begun again: that is the page's first command.
                if let fresh=toolbarCommand(WorkButton("Scan from the start…"){scan(false)},"Scan From Start…") {buttons.addArrangedSubview(fresh)}
                if let resume=toolbarCommand(WorkButton("Continue scanning…"){scan(true)},"Continue Scanning…",primary:true) {buttons.addArrangedSubview(resume)}
            }else{
                if let start=toolbarCommand(WorkButton("Start chart scan…"){scan(false)},"Scan Chart…",primary:!data.ready) {buttons.addArrangedSubview(start)}
                if data.selection != nil,resumable,let reread=toolbarCommand(WorkButton("Reread rows…"){scan(true)},"Reread Rows…") {buttons.addArrangedSubview(reread)}
            }
            if !buttons.arrangedSubviews.isEmpty {wide(buttons)}
        }
        if let readings=data.selection {
            wide(earlierPicker(p,data:data))
            let earlier=reviewEarlier.flatMap{$0.project==p.id ? (shown:WorkRecord.readingsTitle(readings.file,among:keptEntries().filter{$0.1.project==p.id}.map(\.1)),name:$0.name,table:$0.source.table,conditions:(now:condition(of:readings.file,table:readings.table,in:p.id),earlier:$0.source.condition)):nil}
            let currentPrecision=earlier==nil ? nil:precision(readings.file,in:data,project:p.id)
            let review=MeasurementDifferencesView(readings:readings.table,target:data.target?.table,earlier:earlier,precision:currentPrecision,earlierPrecision:reviewEarlier?.source.precision)
            if let comparison=review.comparison,let prior=reviewEarlier,let earlier {
                let export=p.unfiled==true,title=export ? "Export Comparison…":"Save Comparison"
                let save=WorkButton(title){[weak self] in
                    self?.keepDriftComparison(p,current:readings,prior:prior.source,names:[earlier.shown,earlier.name],conditions:earlier.conditions,precisions:[currentPrecision,prior.source.precision],comparison:comparison,export:export)
                }
                if let button=toolbarCommand(save,title){group.addArrangedSubview(button)}
            }
            group.addArrangedSubview(review)
            review.widthAnchor.constraint(equalTo:group.widthAnchor,constant:-32).isActive=true
        }else if let table=data.target?.table {
            let fields=["SAMPLE_ID","SAMPLE_LOC"]+rgbFields+(table.indices(labFields)==nil ? xyzFields:labFields)
            let columns=fields.compactMap{table.fields.firstIndex(of:$0)}
            let names=columns.map{table.fields[$0]}
            let grid=WorkGrid(names,table.rows.map{row in columns.map{row[$0]}},title:"Target patches and measurements",swatches:SwatchColumn.standard(names,white:.reference(for:table)))
            group.addArrangedSubview(grid)
            grid.widthAnchor.constraint(equalTo:group.widthAnchor,constant:-32).isActive=true
        }
        if let next=toolbarCommand(next,"Continue",primary:data.ready) {wide(rule());wide(stack([NSView(),next],horizontal:true))}
        return group
    }

    private func keepDriftComparison(_ project:ProfileProject,current:ProjectMeasurements.Input,prior:EarlierReading,names:[String],conditions:(now:String?,earlier:String?),precisions:[PatchPrecision?],comparison:SharedPatches,export:Bool){
        do {
            var work=OpenWork(record:WorkRecord(name:"Drift comparison · "+names.joined(separator:" / ")))
            if !export {work.record.project=project.id;work.record.projectName=project.title}
            let records=keptEntries().map(\.1)
            var inputs=[DriftComparisonReceipt.Input]()
            for (index,source) in [current.url,prior.url].enumerated(){
                let expected=index==0 ? current.table.sourceDigest:prior.table.sourceDigest
                let digest=try OpenWork.stream(source).digest
                guard digest==expected else{throw WorkError("A readings file changed. Select it again before saving the comparison.")}
                let original=index==0 ? current.file:prior.file
                let file=WorkFile(id:original?.id ?? UUID(),path:source.lastPathComponent,digest:digest)
                work.record.files.append(file);work.urls[file.id]=source
                let owner=index==0 ? project.id:prior.project
                let related=records.filter{owner != nil && $0.project==owner}
                let matching=related.flatMap{$0.acquisitionAttempts ?? []}.filter{$0.rawSHA256==digest && $0.usable}
                let identified=matching.filter{$0.rawFile==file.id},attempts=identified.isEmpty ? matching:identified
                let attempt=Set(attempts.map(\.id)).count==1 ? attempts.first:nil
                let job=attempt?.printJobID.flatMap{id in related.lazy.flatMap{$0.printJobs ?? []}.first{$0.id==id}}
                inputs.append(.init(name:names[index],occurrence:file.id,sha256:digest,condition:index==0 ? conditions.now:conditions.earlier,precision:precisions[index],attempt:attempt,printJob:job))
            }
            let keeper=try inspector(work,shown:false),receipt=keeper.scratch.appendingPathComponent("Drift comparison.json")
            let report=DriftComparisonReceipt(date:Date(),inputs:inputs,matching:comparison.matching,summary:comparison.summary(conditions:conditions),pairs:comparison.pairs,simulated:current.table.simulated || prior.table.simulated)
            let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys,.prettyPrinted]
            try encoder.encode(report).write(to:receipt)
            let reportFile=keeper.work.add(receipt)
            keeper.work.depend(reportFile,on:work.record.files)
            keeper.work.record.selected=reportFile.id;keeper.work.record.mode="File"
            if export {
                let panel=NSSavePanel();panel.nameFieldStringValue="Drift comparison.lightpresswork"
                panel.beginSheetModal(for:window){result in
                    guard result == .OK,let url=panel.url else{return}
                    let stage=url.deletingLastPathComponent().appendingPathComponent(".comparison-"+UUID().uuidString)
                    defer{try? FileManager.default.removeItem(at:stage)}
                    do{try keeper.work.keep(to:url,staging:stage,progress:Progress())}catch{self.reportProjectError(error)}
                }
            }else{keeper.save(to:keptRoot.appendingPathComponent(UUID().uuidString+".lightpresswork"))}
        }catch{reportProjectError(error)}
    }
    private func projectWork(_ p:ProfileProject,data:ProjectMeasurements?)throws->OpenWork {
        var work=OpenWork(record:WorkRecord(name:p.title))
        if let data,data.selection != nil {work=try data.work(for:p.id)}
        else if let data {
            for input in [data.target].compactMap({$0})+data.sets {
                work.record.files.append(input.file);work.urls[input.file.id]=input.url
            }
            for (file,url) in data.patchFiles where work.urls[file.id]==nil {work.record.files.append(file);work.urls[file.id]=url}
            if let target=data.target {
                work.depend(target.file,on:data.patchFiles.map{$0.0})
                if data.rolesRequired{work.record.requiredRoleTargets=[target.file.id]}
            }
        }
        work.record.project=p.id;work.record.printJobs=p.printJobs
        let packages=keptEntries().filter{$0.1.project==p.id}
        var attempts=[AcquisitionAttempt](),jobs=p.printJobs ?? []
        for (_,record) in packages {
            for item in record.acquisitionAttempts ?? [] where !attempts.contains(where:{$0.id==item.id}) {attempts.append(item)}
            for job in record.printJobs ?? [] where !jobs.contains(where:{$0.id==job.id}) {jobs.append(job)}
        }
        work.record.acquisitionAttempts=attempts;work.record.printJobs=jobs
        if let selection=data?.selection {
            for (folder,record) in packages where record.acquisition(for:selection.file) != nil {
                guard let attempt=record.acquisition(for:selection.file),let raw=record.files.first(where:{$0.id==attempt.rawFile}) else{continue}
                for file in record.files where work.urls[file.id]==nil {
                    work.record.files.append(file);work.urls[file.id]=OpenWork.member(file,folder)
                }
                let links=record.files.filter{raw.dependencies?.contains($0.id)==true}
                if let i=work.record.files.firstIndex(where:{$0.id==selection.file.id}) {
                    work.record.files[i].dependencies=Array(Set((work.record.files[i].dependencies ?? [])+links.map(\.id)))
                }
            }
        }
        return work
    }
    private func buildFromChart(_ p:ProfileProject,data:ProjectMeasurements)throws {
        if let design=activeDesign(p),try JoinedCutBundle.names(in:design).count>1 {
            let bundle=try JoinedCutBundle(design),sources=designSources(for:p)
            let cutData=try bundle.names.map{name->ProjectMeasurements in
                guard let source=sources.first(where:{$0.file.digest==bundle.targets[name] && $0.file.name==name+".ti2"}) else{
                    throw WorkError("Missing "+name+".ti2. Add the complete target bundle to this project.")
                }
                var selected=p;selected.activeTarget=source.file.digest
                guard let data=try projectMeasurements(selected) else{throw WorkError("No readings recorded for "+name)}
                return data
            }
            try JoinedCuts.choose(cutData,bundle:bundle,window:window){[weak self] inputs,mode,evidence in
                guard let self else{return}
                do{
                    let cuts=try zip(bundle.names,inputs).map{name,data->JoinedCuts.Cut in
                        guard let target=data.target,let raw=data.selection else{throw WorkError("Choose the readings for "+name)}
                        return JoinedCuts.Cut(name:name,work:try self.projectWork(p,data:data),target:target.file,raw:raw.file)
                    }
                    let w=try self.inspector(OpenWork(record:WorkRecord(name:"Joined characterization cuts")))
                    let progress=NSAlert();progress.messageText="Checking and joining characterization cuts";progress.addButton(withTitle:"Preparing…").isEnabled=false
                    progress.beginSheetModal(for:self.window)
                    let folder=w.scratch.appendingPathComponent(UUID().uuidString)
                    DispatchQueue.global(qos:.userInitiated).async{
                        let result=Result{try JoinedCuts.assemble(cuts,bundle:bundle,mode:mode,evidence:evidence,folder:folder)}
                        DispatchQueue.main.async{
                            self.window.endSheet(progress.window)
                            do{let (work,input)=try result.get();w.work=work;w.kept=true;w.start()
                                guard let table=try w.tableList(input).first else{throw WorkError("Unreadable joined TI3.")}
                                w.buildDialog(input,table)
                            }catch{w.close();self.reportProjectError(error)}
                        }
                    }
                }catch{self.reportProjectError(error)}
            }
            return
        }
        guard data.ready,let session=data.selection else{throw WorkError("Choose a complete measurement set.")}
        let work=try projectWork(p,data:data)
        let w=try inspector(work)
        w.kept=true
        w.parsed[session.file.id] = .success([session.table])
        w.start();w.buildDialog(session.file,session.table)
    }
    func verifyJoinedCutRoute(in fixture:URL)throws {
        var p=ProfileProject(id:UUID());p.targets=[fixture];p.name="Multiple cuts fixture"
        let fm=FileManager.default,folder=directory(p.id)
        defer{try? fm.removeItem(at:folder)}
        let designs=try ChartAssets.designs(in:fixture,project:p.id,index:0)
        p.extraReadings=[];p.readingTargets=[:]
        for design in designs{
            let url=design.url.deletingPathExtension().appendingPathExtension("ti3")
            let f=WorkFile(id:UUID(),path:url.lastPathComponent,digest:try OpenWork.stream(url).digest)
            let dest=OpenWork.member(f,folder);try fm.createDirectory(at:dest.deletingLastPathComponent(),withIntermediateDirectories:true)
            try fm.copyItem(at:url,to:dest);p.extraReadings?.append(f);p.readingTargets?[f.id.uuidString]=design.file.digest
        }
        p.activeTarget=designs.first?.file.digest
        guard let data=try projectMeasurements(p),data.ready else{throw WorkError("Missing project cut readings.")}
        let page=revisionView(p,data:data)
        guard let build=descendants(page,NSButton.self).first(where:{$0.title=="Build from all cuts…"}) else{throw WorkError("No complete-bundle Build action.")}
        build.performClick(nil)
        guard let sheet=window.attachedSheet,let form=sheet.contentView,
              let ticket=descendants(form,NSTextField.self).first(where:{$0.placeholderString=="Job or setup records for unrecorded settings"}) else{throw WorkError("Missing cut selection form.")}
        ticket.stringValue="Disposable acquisition ticket"
        window.endSheet(sheet,returnCode:.alertFirstButtonReturn)
        let limit=Date().addingTimeInterval(5)
        while !inspectors.contains(where:{$0.work.record.project==p.id && $0.window.attachedSheet != nil}),Date()<limit{
            RunLoop.current.run(until:Date().addingTimeInterval(0.02))
        }
        guard let w=inspectors.last(where:{$0.work.record.project==p.id}),let review=w.window.attachedSheet,let view=review.contentView,
              let counts=descendants(view,NSTextField.self).first(where:{$0.stringValue=="42 fit · 5 held out · 1 printed control."}),
              let handling=descendants(view,LivePopUpButton.self).first(where:{$0.itemTitles.contains("Refit all 48 observations in a new revision")})
        else{throw WorkError("The normal build action did not hand the joined roles to candidate construction.")}
        handling.selectItem(withTitle:"Refit all 48 observations in a new revision");handling.changed?()
        guard counts.stringValue.hasPrefix("48 fit · 0 held out · 0 reserved controls.") else{throw WorkError("Refitting the whole sheet still shows a holdout.")}
        handling.selectItem(at:0);handling.changed?()
        guard counts.stringValue=="42 fit · 5 held out · 1 printed control." else{throw WorkError("Restoring the original partition lost its control or holdouts.")}
        guard descendants(view,NSTextField.self).contains(where:{$0.stringValue.contains("computed from spectra under the light and observer below")}) else{throw WorkError("The Build sheet for spectral cut readings should say “computed from spectra under the light and observer below”.")}
        func basisControls(_ view:NSView)throws->(light:LivePopUpButton,observer:LivePopUpButton,note:NSTextField) {
            let popUps=descendants(view,LivePopUpButton.self)
            guard let light=popUps.first(where:{$0.itemTitles.first=="D50 (ICC standard)"}) else{throw WorkError("The Build sheet for spectral readings should hold a Viewing light pop-up starting at “D50 (ICC standard)”; it holds \(popUps.map(\.itemTitles)).")}
            guard light.itemTitles.prefix(6)==["D50 (ICC standard)","D65","A","F5","F8","F10"],light.itemTitles.last=="Measured Light File (.sp)…" else{throw WorkError("The Viewing light pop-up offers \(light.itemTitles).")}
            guard let observer=popUps.first(where:{$0.itemTitles==["1931 2° (ICC standard)","1964 10°","2015 2°","2015 10°"]}) else{throw WorkError("The Build sheet for spectral readings should hold an Observer pop-up; it holds \(popUps.map(\.itemTitles)).")}
            guard let note=descendants(view,NSTextField.self).first(where:{$0.stringValue.hasPrefix("A profile built under another light or observer is not a standard ICC profile.")}) else{throw WorkError("The Build sheet should hold the note on profiles built under another light or observer.")}
            return (light,observer,note)
        }
        let basis=try basisControls(view)
        guard basis.light.titleOfSelectedItem=="D50 (ICC standard)" else{throw WorkError("With no remembered choice, Viewing light should open on “D50 (ICC standard)”, found “\(basis.light.titleOfSelectedItem ?? "")”.")}
        guard basis.observer.titleOfSelectedItem=="1931 2° (ICC standard)" else{throw WorkError("With no remembered choice, Observer should open on “1931 2° (ICC standard)”, found “\(basis.observer.titleOfSelectedItem ?? "")”.")}
        guard basis.note.isHidden else{throw WorkError("The note on nonstandard profiles should be hidden under D50 and 1931 2°.")}
        basis.light.selectItem(withTitle:"D65");basis.light.changed?()
        guard !basis.note.isHidden else{throw WorkError("Choosing D65 should show the note on nonstandard profiles.")}
        basis.light.selectItem(withTitle:"D50 (ICC standard)");basis.observer.selectItem(withTitle:"1931 2° (ICC standard)");basis.observer.changed?()
        guard basis.note.isHidden else{throw WorkError("Choosing D50 and 1931 2° again should hide the note on nonstandard profiles.")}
        let surfaceTitles=["Choose paper surface","Matte (−Zm)","Not matte: recorded as glossy (colprof default)"]
        guard descendants(view,NSPopUpButton.self).contains(where:{$0.itemTitles==surfaceTitles}) else{throw WorkError("The Build sheet's paper-surface pop-up should offer \(surfaceTitles); it offers \(descendants(view,NSPopUpButton.self).map(\.itemTitles)).")}
        guard descendants(view,NSTextField.self).contains(where:{$0.stringValue=="Paper surface"}) else{throw WorkError("The Build sheet should label its surface row “Paper surface”.")}
        guard let surface=descendants(view,LivePopUpButton.self).first(where:{$0.itemTitles==surfaceTitles}),
              let confirmBuild=descendants(view,NSButton.self).first(where:{$0.title=="Build profile"}) else{throw WorkError("The Build sheet should hold a live paper-surface pop-up and a Build profile button.")}
        guard !confirmBuild.isEnabled else{throw WorkError("The Build sheet on “Choose paper surface”, expected Build profile off, got it on.")}
        surface.selectItem(at:1);surface.sendAction(surface.action,to:surface.target)
        guard confirmBuild.isEnabled else{throw WorkError("The Build sheet with Matte chosen, expected Build profile on, got it off.")}
        guard descendants(view,NSTextField.self).contains(where:{$0.stringValue.contains("same either way")}) else{throw WorkError("The Build sheet should say the color tables are the “same either way”.")}
        let sheetStrings=descendants(view,NSTextField.self).map(\.stringValue)+descendants(view,NSPopUpButton.self).flatMap(\.itemTitles)
        if let stale=sheetStrings.first(where:{$0.localizedCaseInsensitiveContains("attribute")}){throw WorkError("No Build sheet string should say “attribute”; found “\(stale)”.")}
        w.window.endSheet(review,returnCode:.alertSecondButtonReturn);RunLoop.current.run(until:Date().addingTimeInterval(0.02))
        var remembering=p;remembering.buildBasis=ProfileBasis(illuminant:"D65",observer:"1964_10");try writeProject(remembering)
        guard let joined=w.work.record.joinedCuts?.keys.first.flatMap({UUID(uuidString:$0)}).flatMap({w.file($0)}),let joinedTable=try w.tableList(joined).first else{throw WorkError("The joined cut readings are missing from the inspection.")}
        w.buildDialog(joined,joinedTable)
        guard let again=w.window.attachedSheet,let againView=again.contentView else{throw WorkError("Build profile did not open a second time on the joined readings.")}
        let reopened=try basisControls(againView)
        guard reopened.light.titleOfSelectedItem=="D65" else{throw WorkError("With D65 · 10° remembered in the project, Viewing light should open on D65, found “\(reopened.light.titleOfSelectedItem ?? "")”.")}
        guard reopened.observer.titleOfSelectedItem=="1964 10°" else{throw WorkError("With D65 · 10° remembered in the project, Observer should open on 1964 10°, found “\(reopened.observer.titleOfSelectedItem ?? "")”.")}
        guard !reopened.note.isHidden else{throw WorkError("A sheet opening on D65 · 10° should show the note on nonstandard profiles.")}
        w.window.endSheet(again,returnCode:.alertSecondButtonReturn);RunLoop.current.run(until:Date().addingTimeInterval(0.02))
        w.window.close();window.makeKeyAndOrderFront(nil)
        print("Verified the Build profile action selects and joins both saved cuts and presents the candidate with 42 fit, five holdout and one control.")
        // The fixture folder holds readings but no project.json, so the Library reloads below would report it as a broken project.
        try? fm.removeItem(at:folder)
        func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Readings import from a chart folder: "+detail)}}
        func plan(_ opened:ProfileProject)throws->(ProjectMeasurements,PatchPlan) {
            guard let data=try projectMeasurements(opened),let selection=data.selection else{throw WorkError("Readings import from a chart folder: the imported readings are not the project's selected measurements.")}
            return (data,try data.work(for:opened.id).patchPlan(selection.file,table:selection.table))
        }
        func close(_ id:UUID){navigate(to:stages.count,refresh:true);try? fm.removeItem(at:directory(id))}
        let final=fixture.appendingPathComponent("target-final.ti3")
        try importChartFile(final,target:false,projectID:nil)
        guard let adopted=project,adopted.id != p.id else{throw WorkError("Readings import from a chart folder: importing target-final.ti3 opened no new project.")}
        do {
            try check(adopted.targets.count==1,"one target folder expected, found \(adopted.targets.map(\.path))")
            try check(adopted.targets[0].path.hasPrefix(directory(adopted.id).path+"/.restored-targets/"),"the target folder should be the project's own copy, found \(adopted.targets[0].path)")
            try check(adopted.targets[0].lastPathComponent==fixture.lastPathComponent,"the copy should keep the folder name \(fixture.lastPathComponent), found \(adopted.targets[0].lastPathComponent)")
            try check(activeDesign(adopted)?.file.name=="target-final.ti2","the active target should be target-final.ti2, found \(activeDesign(adopted)?.file.name ?? "none")")
            let (data,roles)=try plan(adopted)
            try check(roles.fitCount==18,"18 fit expected, found \(roles.fitCount)")
            try check(roles.holdoutCount==5,"5 held out expected, found \(roles.holdoutCount)")
            try check(roles.controlCount==1,"1 printed control expected, found \(roles.controlCount)")
            try check(roles.individualCutOf==2,"one cut of 2 expected, found \(roles.individualCutOf)")
            try check(data.ready,"the imported readings should be ready to build")
            try check(descendants(revisionView(adopted,data:data),NSButton.self).contains{$0.title=="Build from all cuts…"},"Build profile should offer Build from all cuts…")
        } catch {close(adopted.id);throw error}
        close(adopted.id)
        let lone=fixture.deletingLastPathComponent().appendingPathComponent("Lone cut readings"),beside=fixture.deletingLastPathComponent().appendingPathComponent("Cut readings beside another chart")
        defer{try? fm.removeItem(at:lone);try? fm.removeItem(at:beside)}
        try fm.createDirectory(at:lone,withIntermediateDirectories:true);try fm.copyItem(at:final,to:lone.appendingPathComponent(final.lastPathComponent))
        try importChartFile(lone.appendingPathComponent(final.lastPathComponent),target:false,projectID:nil)
        guard let alone=project,alone.id != adopted.id,alone.id != p.id else{throw WorkError("Readings import from a chart folder: importing the lone TI3 opened no new project.")}
        do {
            try check(alone.targets.isEmpty,"readings copied alone should bring no target, found \(alone.targets.map(\.path))")
            let roles=try plan(alone).1
            try check(roles.fitCount==24,"readings copied alone should fit all 24 rows, found \(roles.fitCount)")
        } catch {close(alone.id);throw error}
        close(alone.id)
        try fm.createDirectory(at:beside,withIntermediateDirectories:true)
        for name in ["target-final.ti3","patch-roles.csv","target-full.ti2"] {try fm.copyItem(at:fixture.appendingPathComponent(name),to:beside.appendingPathComponent(name))}
        let projects=Set(try fm.contentsOfDirectory(atPath:projectRoot.path))
        var refusal=""
        do{try importChartFile(beside.appendingPathComponent("target-final.ti3"),target:false,projectID:nil)}catch{refusal=error.localizedDescription}
        if refusal.isEmpty,let made=project {close(made.id)}
        try check(refusal.hasPrefix("No single TI2 in the chart folder beside these readings matches them"),"readings beside only another cut's TI2 should be refused, found “\(refusal)”")
        try check(Set(try fm.contentsOfDirectory(atPath:projectRoot.path))==projects,"a refused import should leave no project folder")
        print("Verified readings imported from an app-made chart folder bring their chart and resolve 18 fit, five holdout and one control; alone they fit all 24; beside only another cut's chart they are refused.")
    }
    @discardableResult private func openRevisions(_ p:ProfileProject,_ revisions:[ProjectRevision],mode:String,data:ProjectMeasurements?,prepare:((WorkInspector)throws->Void)?=nil)throws->WorkInspector {
        let w=try revisionWork(p,revisions,mode:mode,data:data)
        do{try prepare?(w)}catch{w.close();throw error}
        w.kept=true;w.start();return w
    }
    /// A project's revisions with its targets and readings, as a record nothing shows yet.
    private func revisionWork(_ p:ProfileProject,_ revisions:[ProjectRevision],mode:String,data:ProjectMeasurements?,shown:Bool=true)throws->WorkInspector {
        var work=try projectWork(p,data:data)
        work.record.evidence=data?.selection?.file.id;work.record.mode=mode
        let packages=keptEntries()
        for (i,revision) in revisions.enumerated(){
            let url=revisionURL(revision,in:p.id)
            let profile=WorkFile(id:revision.occurrence ?? revision.id,path:revision.name,digest:try OpenWork.stream(url).digest)
            if work.urls[profile.id]==nil {work.record.files.append(profile);work.urls[profile.id]=url}
            if let basis=revision.basis {
                if work.record.profileBases==nil {work.record.profileBases=[:]}
                work.record.profileBases?[profile.id.uuidString]=basis
            }
            if let package=revision.keptWork,let folder=packages.first(where:{$0.0.deletingPathExtension().lastPathComponent==package.uuidString})?.0 {
                try work.inheritFit(for:profile,from:OpenWork.package(folder))
            }
            if i==0{work.record.a=profile.id;work.record.selected=profile.id}else{work.record.b=profile.id}
        }
        work.record.name=revisions.map(\.title).joined(separator:" + ")
        return try inspector(work,shown:shown)
    }
    @available(macOS 14.4,*)
    @MainActor private func capturePrintedSheetGuide(printer:URL,in root:URL)async throws {
        guard root==verificationDirectory else{throw WorkError("Guide captures require a disposable library.")}
        let fm=FileManager.default
        var p=ProfileProject(id:UUID());p.name="Print trial";p.goal = .monitor
        let revision=ProjectRevision(id:UUID(),name:"Printer RGB.icc",added:Date(),profileDescription:"Printer profile · revision 1")
        p.revisions=[revision];try writeProject(p)
        let dest=revisionURL(revision,in:p.id)
        try fm.createDirectory(at:dest.deletingLastPathComponent(),withIntermediateDirectories:true)
        try fm.copyItem(at:printer,to:dest)
        let rgb=[[17,22,25],[28,46,71],[43,41,39],[62,39,28],[72,74,69],[91,84,65]]
        let predicted=try WorkICC(printer).predict(rgb.flatMap{$0.map{Float($0)/100}},absolute:true)
        var targets=[String](),readings=[String]()
        for (i,lab) in predicted.enumerated(){
            let recipe="\(i+1) A\(i+1) "+rgb[i].map(String.init).joined(separator:" ")
            targets.append(recipe)
            readings.append(recipe+String(format:" %.4f %.4f %.4f",lab.l+(i==2 ? 4:0.5),lab.a,lab.b))
        }
        func input(_ name:String,_ type:String,_ fields:String,_ rows:[String])throws->(WorkFile,WorkTable) {
            var file=WorkFile(id:UUID(),path:name,digest:nil)
            let url=OpenWork.member(file,directory(p.id))
            try fm.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
            let columns="SAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B"+fields
            let contents="\(type)\nDEVICE_CLASS \"OUTPUT\"\nNUMBER_OF_FIELDS \(columns.split(separator:" ").count)\nBEGIN_DATA_FORMAT\n\(columns)\nEND_DATA_FORMAT\nNUMBER_OF_SETS \(rows.count)\nBEGIN_DATA\n"+rows.joined(separator:"\n")+"\nEND_DATA\n"
            try Data(contents.utf8).write(to:url)
            guard let table=try WorkTable.read(url).first else{throw WorkError("Missing guide table.")}
            file.digest=table.sourceDigest;return (file,table)
        }
        let (target,chart)=try input("Sheet 02.ti2","CTI2","",targets)
        let (file,table)=try input("Sheet 02.ti3","CTI3"," LAB_L LAB_A LAB_B",readings)
        var imported=try ProjectChart(file:target,chart:chart)
        try imported.importReadings(file,table:table,folder:directory(p.id));p.chart=imported
        try writeProject(p)
        NSApp.appearance=NSAppearance(named:.aqua)
        window.setFrame(NSRect(x:30,y:30,width:1280,height:740),display:true)
        NSApp.activate(ignoringOtherApps:true);window.makeKeyAndOrderFront(nil)
        openProject(p.id,at:6)
        func picture(_ name:String,_ frame:NSWindow,cropTo sheet:NSWindow?=nil)async throws {
            frame.layoutIfNeeded();frame.displayIfNeeded()
            try await Task.sleep(nanoseconds:500_000_000)
            let own=try await SCShareableContent.currentProcess
            guard let visible=own.windows.first(where:{$0.windowID==CGWindowID(frame.windowNumber)}) else{throw WorkError("The guide window is unavailable for "+name)}
            let filter=SCContentFilter(desktopIndependentWindow:visible),config=SCStreamConfiguration()
            config.width=Int(visible.frame.width*frame.backingScaleFactor);config.height=Int(visible.frame.height*frame.backingScaleFactor)
            config.showsCursor=false;config.ignoreShadowsSingleWindow=true;config.includeChildWindows=true
            var image=try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
            if let sheet {
                let scale=CGFloat(image.width)/frame.frame.width
                let rect=CGRect(x:(sheet.frame.minX-frame.frame.minX)*scale,y:(frame.frame.maxY-sheet.frame.maxY)*scale,
                                width:sheet.frame.width*scale,height:sheet.frame.height*scale)
                guard let dialog=image.cropping(to:rect.integral) else{throw WorkError("The source dialog falls outside the guide window.")}
                image=dialog
            }
            guard let png=NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:]) else{throw WorkError("Cannot encode guide image "+name)}
            try png.write(to:root.appendingPathComponent(name+".png"))
        }
        guard let compare=stageCommands.first(where:{$0.title=="Compare with Readings"}),compare.button.isEnabled else{throw WorkError("The guide sheet cannot be compared.")}
        try await picture("select-sheet",window)
        compare.button.performClick(nil)
        guard let keeper=profileBrowser.readingsShown?.keeper else{throw WorkError("Compare with Readings did not open the guide sheet.")}
        func command(_ title:String)throws {
            guard let item=profileBrowser.readingsMenu.item(withTitle:title),item.isEnabled,let action=item.action,
                  NSApp.sendAction(action,to:item.target,from:item) else{throw WorkError("Unavailable guide command: "+title)}
        }
        try command("Record Source for A…")
        guard let sheet=keeper.window.attachedSheet,let content=sheet.contentView,
              let origin=descendants(content,LivePopUpButton.self).first,let ticket=descendants(content,LiveTextField.self).first,
              let record=descendants(content,NSButton.self).first(where:{$0.title=="Record source"}) else{throw WorkError("Missing source sheet.")}
        origin.selectItem(withTitle:PatchOrigin.Kind.separate.rawValue)
        ticket.stringValue="Print trial · sheet 02";origin.changed?()
        try await picture("record-source",keeper.window,cropTo:sheet)
        record.performClick(nil)
        let end=Date().addingTimeInterval(5)
        while keeper.window.attachedSheet != nil && Date()<end {try await Task.sleep(nanoseconds:30_000_000)}
        guard let check=profileBrowser.readingsShown?.check,check.rows.count==rgb.count,
              check.lines.joined().contains(where:{$0.text.contains("Independent check") || $0.text.contains("Separate print")}),
              let grid=descendants(profileBrowser.view,WorkGrid.self).first(where:{$0.rows==check.rows}) else{throw WorkError("Missing classified results for the guide sheet.")}
        profileList.isCollapsed=true;projectInspector.item.isCollapsed=true;window.layoutIfNeeded()
        grid.table.selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false)
        try await picture("inspect-patch",window)
        try command("Save Check to Library…")
        let limit=Date().addingTimeInterval(30)
        while keeper.job != nil && Date()<limit {try await Task.sleep(nanoseconds:50_000_000)}
        guard let saved=project,overviewFacts(saved).events.contains(where:{$0.what=="Readings check"}) else{throw WorkError("The saved check did not reach project history.")}
        navigate(to:overviewStage);try await picture("saved-check",window)
    }
    func verifyCompareStage(printer:URL)throws {
        guard verificationDirectory != nil else{throw WorkError("The compare check requires a temporary library.")}
        var p=ProfileProject(id:UUID());p.name="Compare stage verification";p.stage=8;p.activeTarget="unavailable chart"
        let revision=ProjectRevision(id:UUID(),name:printer.lastPathComponent,added:Date())
        p.revisions=[revision];try writeProject(p)
        defer{navigate(to:stages.count,refresh:true);try? FileManager.default.removeItem(at:directory(p.id))}
        let icc=revisionURL(revision,in:p.id),fm=FileManager.default
        try fm.createDirectory(at:icc.deletingLastPathComponent(),withIntermediateDirectories:true)
        try fm.copyItem(at:printer,to:icc)
        let before=inspectors.count
        openProject(p.id);window.layoutIfNeeded()
        guard activeStage==8,projectID==p.id,profileBrowser.view.window===window,inspectors.count==before,
              profileBrowser.selected.count==1,profileBrowser.selected[0].url.standardizedFileURL==icc.standardizedFileURL else{
            throw WorkError("The project's Compare profiles stage did not open the Profiles page on its revision · stage \(activeStage), in window \(profileBrowser.view.window===window), inspectors \(inspectors.count-before), selected \(profileBrowser.selected.map(\.url.path)), listed \(profileBrowser.profiles.filter{$0.url.lastPathComponent==icc.lastPathComponent}.map(\.url.path)), wanted \(icc.path)")
        }
        let titles=(descendants(detailController.view,NSButton.self)+stageButtons).map(\.title)
        guard !titles.contains(where:{$0.contains("rendering intents") || $0=="Use reference ramps" || $0=="Compare profiles"}),
              stageCommands.map(\.title)==["Import…"] else{
            throw WorkError("The Compare profiles stage still offers a command that opens another page to compare: \(titles).")
        }
        let tabs=projectInspector.tabs
        guard (0..<tabs.segmentCount).map({tabs.label(forSegment:$0) ?? ""})==["Compare","Details"],tabs.selectedSegment==0,!projectInspector.item.isCollapsed else{
            throw WorkError("The Profiles page's inspector does not open on Compare and Details.")
        }
        guard workspace.splitViewItems.firstIndex(of:profileList)==1,profileBrowser.table.isDescendant(of:profileList.viewController.view),
              !profileBrowser.table.isDescendant(of:projectInspector.view),!profileList.isCollapsed,profileBrowser.list.frame.width>=220 else{
            throw WorkError("The list of profiles is not a pane of its own beside the sidebar.")
        }
        let toolbarOrder=stageToolbar.items.map(\.itemIdentifier)
        guard let listPlace=toolbarOrder.firstIndex(of:Self.profileListItemID),let edge=toolbarOrder.firstIndex(of:.sidebarTrackingSeparator),listPlace<edge else{
            throw WorkError("The profile list's button is not at the toolbar's leading edge with the sidebar's: \(toolbarOrder.map(\.rawValue)).")
        }
        guard let listButton=stageToolbar.items.first(where:{$0.itemIdentifier==Self.profileListItemID}),!listButton.isHidden else{
            throw WorkError("The profile list has no toolbar button: \(stageToolbar.items.map(\.itemIdentifier.rawValue)).")
        }
        guard let listCommand=NSApp.mainMenu?.item(withTitle:"View")?.submenu?.items.first(where:{$0.action == #selector(toggleProfileList)}) else{
            throw WorkError("The profile list has no View menu command.")
        }
        // Validation also retitles the command; whether it is enabled depends on which window is in front during a check.
        _=validateMenuItem(listCommand)
        guard listCommand.title=="Hide Profile List" else{throw WorkError("The profile list's command reads \(listCommand.title) while the list is showing.")}
        profileList.isCollapsed=true;window.layoutIfNeeded();_=validateMenuItem(listCommand)
        guard !projectInspector.item.isCollapsed,profileBrowser.selected.count==1,listCommand.title=="Show Profile List" else{
            throw WorkError("Hiding the profile list closed the inspector, lost the selection or left its command unchanged.")
        }
        profileList.isCollapsed=false;window.layoutIfNeeded()
        projectInspector.togglePane();window.layoutIfNeeded()
        guard projectInspector.item.isCollapsed,!profileList.isCollapsed else{throw WorkError("Hiding the inspector hid the list of profiles.")}
        projectInspector.togglePane()
        if let verificationDirectory {try? captureWindow(window,to:verificationDirectory.appendingPathComponent("Compare profiles stage.png"))}
        // A revision's readings check follows the set the project chooses now, though the list of projects was read before.
        guard var q=project else{throw WorkError("The compare check lost its open project.")}
        q.activeTarget=nil;q.extraReadings=[]
        for light in [40,60] {
            let raw=fm.temporaryDirectory.appendingPathComponent("Lightpress Printer Profiler compare readings \(light) "+UUID().uuidString+".ti3");defer{try? fm.removeItem(at:raw)}
            try Data("CTI3\nDEVICE_CLASS \"OUTPUT\"\nNUMBER_OF_FIELDS 8\nBEGIN_DATA_FORMAT\nSAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B LAB_L LAB_A LAB_B\nEND_DATA_FORMAT\nNUMBER_OF_SETS 2\nBEGIN_DATA\n1 \"A1\" 0 0 0 20.0 0.0 0.0\n2 \"A2\" 50 50 50 \(light).0 -1.2 6.3\nEND_DATA\n".utf8).write(to:raw)
            let f=WorkFile(id:UUID(),path:"Readings \(light).ti3",digest:try OpenWork.stream(raw).digest)
            let dest=OpenWork.member(f,directory(q.id));try fm.createDirectory(at:dest.deletingLastPathComponent(),withIntermediateDirectories:true)
            try fm.copyItem(at:raw,to:dest);q.extraReadings?.append(f)
        }
        let sets=q.extraReadings!.compactMap(\.digest)
        q.measurementSelection=["no-target":sets[0]];try writeProject(q);project=q
        func checked()->String? {profileBrowser.readingsShown.flatMap{$0.keeper.file($0.keeper.work.record.evidence)?.digest}}
        showInProfiles([icc],view:4)
        guard checked()==sets[0] else{throw WorkError("Readings for a project's revision did not check against the project's chosen set · got \(String(describing:checked())), wanted \(sets[0])")}
        q.measurementSelection?["no-target"]=sets[1];project=q;navigate(to:activeStage,refresh:true)
        guard checked()==sets[1] else{throw WorkError("Readings for a project's revision kept the earlier set after the project chose another · got \(String(describing:checked())), wanted \(sets[1])")}
        if let bytes=try WorkICC(icc).training,let training=try WorkTable.read(bytes).first,CandidateBuild.spectral(training) {
            try addRevision(from:icc)
            guard let duplicate=project?.revisions.last,duplicate.id != revision.id else{throw WorkError("Importing the same ICC twice lost the second revision")}
            var second=ProfileProject(id:UUID());second.name="Second paper test"
            let basis=ProfileBasis(illuminant:"D65",observer:"1964_10")
            let copy=ProjectRevision(id:UUID(),name:revision.name,added:Date(),basis:basis)
            second.revisions=[copy];try writeProject(second)
            defer{try? fm.removeItem(at:directory(second.id))}
            let other=revisionURL(copy,in:second.id)
            try fm.createDirectory(at:other.deletingLastPathComponent(),withIntermediateDirectories:true);try fm.copyItem(at:icc,to:other)
            reloadLibrary()
            let entries=catalogProfiles()
            guard let a=entries.first(where:{$0.url==icc}),let b=entries.first(where:{$0.url==other}),
                  let c=entries.first(where:{$0.occurrence==duplicate.id}),let make=profileBrowser.readingsSession else{throw WorkError("Lost profile occurrences")}
            profileBrowser.show(entries,folders:[])
            let sheets=[revision.id:"First matte sheet",duplicate.id:"Second matte sheet",copy.id:"Other paper trial"]
            let source=directory(second.id).appendingPathComponent("Measured.ti3"),part=directory(second.id).appendingPathComponent("Twelve patches.ti3")
            try bytes.write(to:source);try PatchPlan.writeSubset(source,rows:Set(0..<min(12,training.rows.count)),to:part)
            for order in [[a,c],[c,a],[a,b],[b,a]] {
                let held=try make(order)
                defer{held.finish()}
                let files=[held.file(held.work.record.a),held.file(held.work.record.b)].compactMap{$0}
                guard files.map(\.id)==order.compactMap(\.occurrence) else{throw WorkError("Comparison collapsed identical ICC bytes into one occurrence")}
                let input=held.include(part);held.work.record.evidence=input.id
                guard profileBrowser.check(order.map(\.url),with:held),let shown=profileBrowser.readingsShown,shown.keeper===held,
                      shown.files.count==2,shown.files.map(\.id)==profileBrowser.selected.compactMap(\.occurrence) else{throw WorkError("Readings displayed the wrong occurrence for a selected revision")}
                for (side,file) in shown.files.enumerated(){
                    guard let reference=sheets[file.id],let item=profileBrowser.readingsMenu.itemArray.first(where:{$0.tag==side+2}),
                          item.isEnabled,NSApp.sendAction(item.action!,to:item.target,from:item),let sheet=held.window.attachedSheet,
                          let view=sheet.contentView,let origin=descendants(view,LivePopUpButton.self).first,
                          let field=descendants(view,LiveTextField.self).first,let save=descendants(view,NSButton.self).first(where:{$0.title=="Record source"}) else{throw WorkError("The selected revision has no Record Source command or sheet")}
                    origin.selectItem(withTitle:PatchOrigin.Kind.separate.rawValue)
                    field.stringValue=reference;field.changed?(reference);save.performClick(nil)
                    let key=file.id.uuidString+"/"+input.id.uuidString+"/0",limit=Date().addingTimeInterval(5)
                    while held.work.record.evidenceOrigins?[key]?.reference != reference && Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
                    guard held.work.record.evidenceOrigins?[key]?.reference==reference else{throw WorkError("Record Source assigned the wrong print to revision \(file.id)")}
                }
                let package=directory(second.id).appendingPathComponent(UUID().uuidString+".lightpresswork")
                try held.checkPackage().keep(to:package,staging:directory(second.id).appendingPathComponent(".paired-check"),progress:Progress())
                let reopened=try OpenWork.package(package)
                guard let checks=reopened.record.checks,checks.map(\.profile)==files.map(\.id),checks.compactMap({$0.origin?.reference})==files.compactMap({sheets[$0.id]}) else{throw WorkError("Print source did not follow its profile through save and reopen")}
                if order.contains(c),checks[0].median != checks[1].median {throw WorkError("Identical revisions from one project predicted different results")}
                for ((file,entry),check) in zip(zip(files,order),checks){
                    guard held.work.basis(of:file)==(entry.basis ?? .standard) else{throw WorkError("A selected revision lost its basis")}
                    guard let table=try WorkTable.read(part).first,let map=ColumnMap.standard(table) else{throw WorkError("Missing printer measurements")}
                    let measured=try held.work.measured(input,table:table,index:0,mapping:map,for:file)
                    let single=try ProfileCheck(WorkICC(held.work.url(file)),table:measured.table,mapping:measured.mapping,basis:measured.basis)
                    guard check.count==single.rows.count,check.transform.contains(measured.basis.label),check.median.map({abs($0-single.median)<1e-9})==true else{throw WorkError("Reopened check disagrees with its single-profile basis or count")}
                }
            }
            var loose=try OpenWork.open([other]);let file=loose.record.files[0]
            let fitInput=loose.add(source)
            loose.record.candidateFits=[file.id.uuidString:CandidateFitRecord(source:fitInput.id,actual:fitInput.id,chartSHA256:nil,manifestSHA256:nil,conditionSHA256:nil,precision:PatchPrecision(),fitCount:training.rows.count,holdoutCount:0,controlCount:0,chart:nil,manifest:nil,basis:basis)]
            try fm.createDirectory(at:keptRoot,withIntermediateDirectories:true)
            let kept=keptRoot.appendingPathComponent(UUID().uuidString+".lightpresswork")
            defer{try? fm.removeItem(at:kept)}
            try loose.keep(to:kept,staging:directory(second.id).appendingPathComponent(".unassigned"),progress:Progress())
            guard let entry=catalogProfiles().first(where:{$0.occurrence==file.id}),entry.basis==basis,
                  let unassigned=ProfileMeasurements(try WorkICC(entry.url),training:bytes,basis:entry.basis!),let linked=ProfileMeasurements(try WorkICC(other),training:bytes,basis:basis),
                  unassigned.fit != nil,unassigned.fitLine==linked.fitLine,unassigned.patches==linked.patches else{throw WorkError("Unassigned Numbers lost the retained viewing basis or fit")}
            print("Verified Record Source for A and B keeps separate sheets on identical ICC revisions in one project and across two projects. Both record orders reopened with their expected sources, bases and predictions. Unassigned Numbers matches the project.")
        }
        print("Verified a project's Compare profiles stage is the Profiles page with its revision selected.")
    }
    private var validationRevision=[UUID:UUID]()
    @objc private func selectValidationRevision(_ sender:NSPopUpButton){
        if let project,let id=sender.selectedItem?.representedObject as? UUID {validationRevision[project.id]=id;navigate(to:6,refresh:true)}
    }
    private func projectCheck(_ p:ProfileProject,data:ProjectMeasurements?)->NSView {
        let picker=NSPopUpButton()
        for revision in p.revisions {
            picker.menu?.addItem(withTitle:revision.title,action:nil,keyEquivalent:"").representedObject=revision.id
        }
        picker.target=self;picker.action=#selector(selectValidationRevision(_:))
        picker.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        picker.cell?.lineBreakMode = .byTruncatingMiddle
        picker.setAccessibilityLabel("Profile revision")
        if !p.revisions.isEmpty {picker.selectItem(at:p.revisions.firstIndex{$0.id==validationRevision[p.id]} ?? p.revisions.count-1)}
        let check=WorkButton("Compare predictions with readings"){[weak self] in
            guard let self,p.revisions.indices.contains(picker.indexOfSelectedItem) else{return}
            do{try self.openRevisions(p,[p.revisions[picker.indexOfSelectedItem]],mode:"Check",data:data)}catch{self.reportProjectError(error)}
        }
        check.isEnabled=data?.selection != nil && !p.revisions.isEmpty
        let list=StageChecklist(),measured=data?.selection != nil
        list.add("Measurements",met:measured,measured ? nil:"Import… adds this target's readings.",control:data.map(measurementControls))
        list.add("Profile",met:!p.revisions.isEmpty,p.revisions.isEmpty ? "Build a profile in Build profile, or add one with Import ICC…":nil,control:p.revisions.isEmpty ? nil:picker)
        // A builder reused outside a stage page gets its buttons back and places them under the list.
        var loose=[toolbarCommand(importButton(.measurements),"Import…")]
        if !p.revisions.isEmpty {
            loose.append(toolbarCommand(check,"Compare with Readings",primary:true))
            // These work on the revision's own page: a chart is made from it, or readings are brought to it and
            // then checked on the Profiles page.
            func withCandidate(_ action:(WorkInspector,WorkFile)throws->Void) {
                do{
                    let w=try self.openRevisions(p,[p.revisions[picker.indexOfSelectedItem]],mode:"File",data:data)
                    if let file=w.file(w.work.record.a){try action(w,file)}
                }catch{self.reportProjectError(error)}
            }
            loose+=[toolbarCommand(WorkButton("Generate separate verification chart…"){withCandidate{w,file in self.supplementalChart(w,profile:file,selected:nil)}},"New Verification Chart…"),
                    toolbarCommand(WorkButton("Import verification chart and readings…"){withCandidate{w,_ in w.importVerificationChart()}},"Import Verification…")]
            list.add("Independent check",met:nil,"Optional. New Verification Chart… makes a separate chart to print and measure, with new recipes and shared controls. Import Verification… adds a chart and readings made elsewhere.")
        }else{loose.append(toolbarCommand(importButton(.revision),"Import ICC…"))}
        if let selected=data?.selection,p.revisions.indices.contains(picker.indexOfSelectedItem) {
            let revision=p.revisions[picker.indexOfSelectedItem],id=(revision.occurrence ?? revision.id).uuidString
            let record=revision.keptWork.flatMap{key in keptEntries().first{$0.0.deletingPathExtension().lastPathComponent==key.uuidString}?.1}
            let fit=record?.candidateFits?[id],source=record?.files.first{$0.id==fit?.source}
            if let source {
                list.conclude(selected.file.digest != nil && selected.file.digest==source.digest ? "Selected measurements are the original build sheet. Compare with Readings identifies fitted patches and holdouts.":"Built from "+source.name+". Record the selected sheet’s print source in Readings to establish its relationship.")
            }else{list.conclude("The revision’s build sheet is unknown. Record the selected sheet’s print source in Readings.")}
        }else{list.conclude("Compare with Readings becomes available once both are in place.")}
        let group=stack([list]+loose.compactMap{$0},spacing:10)
        group.alignment = .leading;group.distribution = .gravityAreas
        group.edgeInsets=NSEdgeInsets(top:8,left:20,bottom:12,right:20)
        group.addArrangedSubview(NSView())
        return group
    }

    private func importedStage(_ project:ProfileProject)->NSView {
        let page=NSView(),group=stack([],spacing:14)
        let header=stack([inspectorHeading("Measurements"),NSView()],horizontal:true)
        if let action=toolbarCommand(importButton(.measurements),"Import…") {header.addArrangedSubview(action)}
        group.addArrangedSubview(header);stretch(header,group)
        group.addArrangedSubview(importButton(.revision))
        let entries=keptEntries().filter{$0.1.project==project.id}
        if !entries.isEmpty{let list=keptList(entries);group.addArrangedSubview(list);stretch(list,group)}
        page.addSubview(group);group.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([group.topAnchor.constraint(equalTo:page.topAnchor,constant:18),group.bottomAnchor.constraint(lessThanOrEqualTo:page.bottomAnchor,constant:-18),group.leadingAnchor.constraint(equalTo:page.leadingAnchor,constant:20),group.trailingAnchor.constraint(equalTo:page.trailingAnchor,constant:-20)])
        return page
    }
    private func supplementalChart(_ inspector:WorkInspector,profile:WorkFile,selected:[[Double]]?,refinement:(summary:String,design:SupplementalChartDialog.Design)?=nil) {
        let id=inspector.work.record.project
        do{
            let p=try id.map(loadProject)
            var designs=[ImportedTargetDesign]()
            if let p {
                for (i,folder) in p.targets.enumerated() {designs += try ChartAssets.designs(in:folder,project:p.id,index:i)}
                for source in designSources(for:p) where !designs.contains(where:{$0.file.digest==source.file.digest}) {designs.append(source)}
            }
            try SupplementalChartDialog.present(inspector:inspector,profile:profile,selected:selected,preset:p?.layout,
                condition:p?.condition ?? [:],earlier:designs,refinement:refinement){[weak self] folder in
                guard let self else{return}
                self.recordTarget(folder,for:id)
                if self.activeStage==7,self.projectID==id {self.navigate(to:7,refresh:true)}
            }
        }catch{inspector.error(error)}
    }
    /// Lays out a chart of wanted colors with the dialog every supplemental chart uses. A project in hand takes a
    /// copy, so the chart can be printed from Print & inspect; the folder the person chose is given to `saved`.
    func wantedChart(through url:URL,rows:[WantedChartRow],saved:@escaping(URL)->Void) {
        do{
            let keeper=try inspector(try OpenWork.open([url]),shown:false)
            guard let profile=keeper.work.record.files.first(where:\.isProfile) else{throw WorkError("Choose an ICC profile.")}
            let summary="\(rows.count==1 ? "1 patch":"\(rows.count) patches"), one for each wanted color, at the printer RGB the profile’s absolute colorimetric table gives for it. The patches are checks: none joins a fit. Lay the chart out for the instrument and paper."
            let id=filedProject?.id
            try SupplementalChartDialog.present(inspector:keeper,profile:profile,selected:nil,preset:filedProject?.layout,condition:filedProject?.condition ?? [:],earlier:[],
                wanted:(summary,{_,_,encoding,profileSHA,_ in WantedChart.target(rows,encoding:encoding,profileSHA256:profileSHA)})){[weak self] folder in
                self?.recordTarget(folder,for:id);saved(folder)
            }
        }catch{if window.attachedSheet==nil {NSAlert(error:error).beginSheetModal(for:window)}}
    }
    private func chooseProjectEvidence(_ w:WorkInspector,profile:WorkFile,then:@escaping()->Void) {
        do{
            guard let project=w.work.record.project else{throw WorkError("Open a saved project to choose a retained measured check.")}
            let digest=try OpenWork.stream(w.work.url(profile)).digest
            var choices=[(URL,SavedCheck,String)]()
            for (folder,record) in keptEntries() where record.project==project {
                for check in record.checks ?? [] {
                    guard check.profile==profile.id,record.files.first(where:{$0.id==check.profile})?.digest==digest,let file=record.files.first(where:{$0.id==check.readings}) else{continue}
                    choices.append((folder,check,record.name+" · "+file.name+" · "+check.relationship))
                }
            }
            guard !choices.isEmpty else{throw WorkError("Use Validate to check this ICC against the measured strip, record its print source, and save the result to this project.")}
            w.pick("Measured check for "+profile.name,choices.map{$0.2}){index in
                do{
                    let (folder,check,_)=choices[index],raw=try self.adoptCheck(check,from:OpenWork.package(folder),into:w,as:profile)
                    w.work.record.evidence=raw.id;w.work.record.evidenceTable=check.table
                    then()
                }catch{w.error(error)}
            }
        }catch{w.error(error)}
    }
    /// Brings a check saved in Validate into `w`: its package's files, the fit behind its ICC, and its readings' mapping
    /// and origin, re-keyed under `profile`. Returns the readings; which evidence `w` shows is left to the caller.
    private func adoptCheck(_ check:SavedCheck,from source:OpenWork,into w:WorkInspector,as profile:WorkFile)throws->WorkFile {
        let digest=try OpenWork.stream(w.work.url(profile)).digest
        guard let raw=source.record.files.first(where:{$0.id==check.readings}),
              let savedICC=source.record.files.first(where:{$0.id==check.profile}),
              savedICC.digest==digest else{throw WorkError("The saved check no longer matches this ICC.")}
        for f in source.record.files where w.work.urls[f.id]==nil {w.work.record.files.append(f);w.work.urls[f.id]=try source.url(f)}
        try w.work.inheritFit(for:savedICC,from:source)
        w.work.record.targets.merge(source.record.targets){old,_ in old}
        var attempts=w.work.record.acquisitionAttempts ?? []
        for attempt in source.record.acquisitionAttempts ?? [] where !attempts.contains(where:{$0.id==attempt.id}) {attempts.append(attempt)}
        w.work.record.acquisitionAttempts=attempts
        var jobs=w.work.record.printJobs ?? []
        for job in source.record.printJobs ?? [] where !jobs.contains(where:{$0.id==job.id}) {jobs.append(job)}
        w.work.record.printJobs=jobs
        let tableKey=raw.id.uuidString+"/\(check.table)"
        w.work.record.mappings[tableKey]=check.mapping
        let origin=source.record.evidenceOrigins?[savedICC.id.uuidString+"/"+tableKey] ?? check.origin
        if let origin {
            if w.work.record.evidenceOrigins==nil{w.work.record.evidenceOrigins=[:]}
            w.work.record.evidenceOrigins?[profile.id.uuidString+"/"+tableKey]=origin
        }
        return raw
    }
    // MARK: Refine
    /// What the person has set on the Refine page, kept while the project is open so a redraw does not undo it.
    /// `adding` is nil until a count is changed. Every count starts at zero: the page gives the figures and the
    /// person decides where patches go.
    private struct RefineChoice {
        var project:UUID,revision:UUID,adding:[RefineRegion:Int]?=nil,controls=3,checks=0,note="",mode:String?=nil
    }
    private var refineChoice:RefineChoice?
    private struct RefineContext {
        let keeper:WorkInspector,profile:WorkFile,evidence:RefineEvidence
        /// The newest chart made to add patches to this revision.
        let chart:(design:ImportedTargetDesign,patches:[SupplementalTarget.Impression],printed:Bool)?
        /// What that chart's readings say about merging them, once every patch is measured.
        let review:Result<RoundReview,Error>?
    }
    private var refineCache:(key:String,context:RefineContext)?
    /// The record behind a stage command's sheets, which nothing else keeps alive while they are up.
    private var stageKeeper:WorkInspector?
    private typealias RefineBaseline=(index:Int,revision:ProjectRevision,title:String,digest:String?,parent:String?)
    /// Revisions that patches can be added to: one for each set of fitted measurements. A mapping variant shares
    /// its baseline's and an imported ICC brings none, so neither is listed.
    private func refineBaselines(_ p:ProfileProject)->[RefineBaseline] {
        let packages=keptEntries()
        var fits=Set<String>(),numbers=[String:Int](),found=[RefineBaseline]()
        for (i,revision) in p.revisions.enumerated() {
            guard let package=revision.keptWork,let occurrence=revision.occurrence,
                  let record=packages.first(where:{$0.0.deletingPathExtension().lastPathComponent==package.uuidString})?.1,
                  let fit=record.files.first(where:{$0.id==record.buildInputs[occurrence.uuidString]}) else{continue}
            let digest=record.files.first{$0.id==occurrence}?.digest
            if let digest {numbers[digest]=i+1}
            guard fits.insert(fit.digest ?? fit.id.uuidString).inserted else{continue}
            let merge=record.roundMerges?[fit.id.uuidString]
            var title="r\(i+1) · "+revision.title
            if let merge {title += " · refined from "+(numbers[merge.profileSHA256].map{"r\($0)"} ?? "an earlier revision")+" + \(merge.addedRows) patches"}
            found.append((i,revision,title,digest,merge?.profileSHA256))
        }
        return found
    }
    private func refineContext(_ p:ProfileProject,_ revision:ProjectRevision)throws->RefineContext {
        // Everything the page reads from: a new chart, reading, print job or build changes one of these.
        let key=[p.id.uuidString,revision.id.uuidString,String(p.targets.count),String(p.extraReadings?.count ?? 0),String(p.chart?.sessions.count ?? 0),
                 String(p.printJobs?.count ?? 0),String(keptEntries().count),p.measurementSelection?.description ?? ""].joined(separator:"|")
        if let refineCache,refineCache.key==key {return refineCache.context}
        let digest=try OpenWork.stream(revisionURL(revision,in:p.id)).digest
        let designs=designSources(for:p).map{($0,chartPurpose($0))}
        let made=designs.last{$0.1?.purpose == .characterization && $0.1?.profileSHA256==digest}
        let keeper=try revisionWork(p,[revision],mode:"File",data:nil,shown:false);keeper.kept=true
        guard let profile=keeper.file(keeper.work.record.a) else{throw WorkError("The revision’s file could not be opened.")}
        var retained=[(WorkFile,SavedCheck)]()
        for (folder,record) in keptEntries() where record.project==p.id && folder.deletingPathExtension().lastPathComponent != revision.keptWork?.uuidString {
            let checks=(record.checks ?? []).filter{check in check.profile==profile.id && record.files.first{$0.id==check.profile}?.digest==digest}
            guard !checks.isEmpty else{continue}
            do{
                let source=try OpenWork.package(folder)
                for check in checks {retained.append((try adoptCheck(check,from:source,into:keeper,as:profile),check))}
            }catch{keeper.work.problems.append(record.name+" · "+error.localizedDescription)}
        }
        var round:ProjectMeasurements?
        // Two kinds of chart join the revision's record: its refinement chart, whose readings are merged, and any
        // verification chart, whose readings its fit has not seen. Each is read as the project's chosen chart
        // without changing which chart the project has chosen.
        for (design,purpose) in designs where purpose?.purpose == .verification || design.file.digest==made?.0.file.digest {
            var selected=p;selected.activeTarget=design.file.digest
            let own=design.file.digest==made?.0.file.digest
            guard let data=own ? try projectMeasurements(selected):try? projectMeasurements(selected),let target=data.target else{continue}
            for input in [target]+data.sets where keeper.work.urls[input.file.id]==nil {keeper.work.record.files.append(input.file);keeper.work.urls[input.file.id]=input.url}
            for (file,url) in data.patchFiles where keeper.work.urls[file.id]==nil {keeper.work.record.files.append(file);keeper.work.urls[file.id]=url}
            keeper.work.depend(target.file,on:data.patchFiles.map{$0.0})
            if data.rolesRequired {keeper.work.record.requiredRoleTargets=(keeper.work.record.requiredRoleTargets ?? [])+[target.file.id]}
            for set in data.sets {keeper.work.record.targets[set.file.id.uuidString]=target.file.id.uuidString}
            if own {round=data}
        }
        let evidence=try keeper.refineEvidence(profile,retained:retained)
        var review:Result<RoundReview,Error>?
        if let round,let target=round.target,let complete=round.selection.flatMap({round.isComplete($0) ? $0:nil}) ?? round.sets.last(where:round.isComplete) {
            review=Result{try keeper.reviewRound(baseline:profile,raw:complete.file,target:target.file)}
        }
        let chart=made.map{design,purpose in (design,purpose?.patches ?? [],(p.printJobs ?? []).contains{$0.targetSHA256==design.file.digest})}
        let context=RefineContext(keeper:keeper,profile:profile,evidence:evidence,chart:chart,review:review)
        refineCache=(key,context);return context
    }
    @objc private func chooseRefineBaseline(_ sender:NSPopUpButton){
        guard let id=sender.selectedItem?.representedObject as? UUID,let p=project else{return}
        refineChoice=RefineChoice(project:p.id,revision:id);navigate(to:7,refresh:true)
    }
    @objc private func chooseRefineMode(_ sender:NSPopUpButton){
        refineChoice?.mode=sender.indexOfSelectedItem>0 ? sender.titleOfSelectedItem:nil;navigate(to:7,refresh:true)
    }
    /// Refine on one page: which profile, its error by region and how many patches to add in each, the chart that
    /// carries them, and what its readings say before they are merged. Both commands stay in the toolbar.
    private func refineStage(_ p:ProfileProject)->NSView {
        let list=StageChecklist(),baselines=refineBaselines(p)
        var makeChart:(()->Void)?,buildRefined:(()->Void)?,fromImage:(()->Void)?
        let chart=WorkButton("New refinement chart…"){makeChart?()},build=WorkButton("Build refined profile…"){buildRefined?()}
        // Patches can also come from colors pinned on an image, which is done where the image is proofed.
        let image=WorkButton("Patches from an image…"){fromImage?()}
        chart.isEnabled=false;build.isEnabled=false;image.isEnabled=false
        var measured=false
        if baselines.isEmpty {
            // Navigate reads measurements only for the stages that show them, and Refine can open with no project chart.
            if let data=try? projectMeasurements(p),case let command=buildCommand(p,data:data),command.button.isEnabled {
                list.add("Profile",met:false,"Refine adds measured patches to a profile built from this work’s readings. \(command.title) builds one from them.")
                _=toolbarCommand(command.button,command.title,primary:true)
            }else{
                list.add("Profile",met:false,"Refine adds measured patches to a profile built from this work’s readings; an imported ICC brings no measurements to add to. Build profile lists what a build still needs.")
                _=toolbarCommand(WorkButton("Open Build Profile"){[weak self] in self?.navigate(to:5)},"Open Build Profile",primary:true)
            }
            list.conclude("Refining is optional. It opens once a profile has been built here.")
        }else{
            // A duplicated project keeps its revision IDs, so a choice is its own project's only.
            let stored=refineChoice?.project==p.id ? refineChoice:nil
            let chosen=baselines.first{$0.revision.id==stored?.revision} ?? baselines[baselines.count-1]
            if stored?.revision != chosen.revision.id {refineChoice=RefineChoice(project:p.id,revision:chosen.revision.id)}
            let picker=NSPopUpButton()
            for baseline in baselines {
                let item=NSMenuItem(title:baseline.title,action:nil,keyEquivalent:"")
                item.representedObject=baseline.revision.id;picker.menu?.addItem(item)
                if baseline.index==chosen.index {picker.select(item)}
            }
            picker.setContentCompressionResistancePriority(.defaultLow,for:.horizontal);picker.cell?.lineBreakMode = .byTruncatingMiddle
            picker.setAccessibilityLabel("Profile to refine");picker.target=self;picker.action=#selector(chooseRefineBaseline(_:))
            list.add("Profile",met:true,nil,control:picker)
            let proofed=revisionURL(chosen.revision,in:p.id)
            fromImage={[weak self] in self?.showInProfiles([proofed],view:2)}
            image.isEnabled=true
            do{
                let context=try refineContext(p,chosen.revision),evidence=context.evidence,choice=refineChoice!
                for problem in context.keeper.work.problems {list.add("Unavailable check",met:false,problem)}
                let grid=RefineRegionGrid(evidence,adding:choice.adding ?? [:],controls:choice.controls,checks:choice.checks)
                chart.isEnabled = !grid.additions.isEmpty
                grid.changed={[weak self,weak grid,weak chart] in
                    guard let self,let grid else{return}
                    self.refineChoice?.adding=grid.counts.mapValues(\.value)
                    self.refineChoice?.controls=grid.controls.value;self.refineChoice?.checks=grid.checks.value
                    chart?.isEnabled = !grid.additions.isEmpty
                }
                var caption:String
                if evidence.unseen {
                    let all=evidence.rows.map(\.count).reduce(0,+),separate=all-evidence.heldBack
                    let mix=separate==0 ? "all \(all) held back from a print the fit used":evidence.heldBack==0 ? "all \(all) from separately printed charts"
                        :"\(evidence.heldBack) held back from a print the fit used and \(separate) from separately printed charts"
                    caption="Unseen readings (\(mix))."
                }else{
                    caption="Build fit only. Use a separate verification chart in Validate to check independent prints."
                }
                caption += " Errors are ΔE00 under \(evidence.basis.label)."
                caption += evidence.spread.map{String(format:"\nRepeat spread %.2f ΔE00 across %d repeated recipes (median of each recipe’s largest difference).",$0,evidence.repeated)}
                    ?? "\nRepeat spread unavailable. Each recipe was measured once."
                list.add("Patches to add",met:nil,caption,control:grid)
                image.toolTip="Patches from an Image… opens Proof. Pin colors, choose Inspect Transition…, then Design diagnostic strip… with Local characterization."
                makeChart={[weak self,weak grid] in
                    guard let self,let grid else{return}
                    let adding=grid.additions,shared=grid.controls.value,fresh=grid.checks.value
                    let places=RefineRegion.allCases.compactMap{region in adding[region].map{"\($0) in "+region.rawValue.lowercased()}}
                    let summary="\(adding.values.reduce(0,+)) new patches (\(places.joined(separator:", "))), \(shared) shared controls"+(fresh>0 ? " and \(fresh) held back as a fresh check":"")
                        + ". New recipes avoid everything this project has printed. Lay the chart out for the instrument and paper."
                    self.supplementalChart(context.keeper,profile:context.profile,selected:nil,refinement:(summary,{fit,printed,encoding,profileSHA,fitSHA in
                        let icc=try context.keeper.profile(context.profile)
                        return try .regional(counts:adding,controls:shared,checks:fresh,fit:fit.occupied,avoiding:printed,fitControls:fit.controls,encoding:encoding,
                            seed:Int.random(in:0..<1<<24),profileSHA256:profileSHA,fitSHA256:fitSHA){try icc.predict($0.flatMap{$0}.map(Float.init))}
                    }))
                }
                if let made=context.chart {
                    let roles=Dictionary(grouping:made.patches,by:\.role).mapValues(\.count)
                    let date=(try? made.design.url.resourceValues(forKeys:[.creationDateKey]))?.creationDate.map{" "+DateFormatter.localizedString(from:$0,dateStyle:.medium,timeStyle:.none)} ?? ""
                    var text="Made\(date): \(made.patches.count) patches, \(roles["build"] ?? 0) new and \(roles["control"] ?? 0) shared controls"+((roles["validation"] ?? 0)>0 ? " and \(roles["validation"]!) held back as a fresh check":"")+". "
                    text += p.activeTarget==made.design.file.digest ? "It is the chart Print & inspect and Measure & review now act on. ":"Choose it from the Chart menu in Print & inspect to print it. "
                    text += made.printed ? "A print of it is recorded.":"Print it through the same path as the original chart, with color correction bypassed."
                    list.add("Chart",met:true,text)
                }else{
                    list.add("Chart",met:false,"Not made. New Refinement Chart… lays out the patches above with the shared controls.")
                }
                switch context.review {
                case nil:
                    list.add("Readings",met:false,context.chart==nil ? "Measured after the chart is printed.":"Not fully measured yet. Measure the chart in Measure & review; this row then compares its shared controls with the original print.")
                case .failure(let error):
                    list.add("Readings",met:false,error.localizedDescription)
                case .success(let review):
                    measured=true
                    let round=review.round,mode=review.mode(stated:choice.mode)
                    var text=String(format:"%d shared controls differ from the original print by up to %.2f ΔE00, with a mean shift of L* %+.2f, a* %+.2f, b* %+.2f. ",round.controls.count,round.controls.max() ?? 0,round.shift[0],round.shift[1],round.shift[2])
                    text += String(format:"The profile predicts the %d new patches to a median %.2f ΔE00, against %.2f on its fitted patches",round.fitRows.count,review.newError,evidence.fitted)
                    text += ". "
                    text += review.jobs.isEmpty ? "Print jobs are not recorded for these rounds. ":"Printed as "+review.jobs.map(\.name).joined(separator:" and ")+". "
                    switch (review.baselineMode,review.roundMode) {
                    case let (known?,_?):text += "Both rounds were measured in "+known+"."
                    case let (known?,nil):text += "The profile’s measurements were measured in "+known+"; the refinement chart’s readings do not record a mode."
                    case let (nil,known?):text += "The refinement chart’s readings were measured in "+known+"; the profile’s measurements do not record a mode."
                    case (nil,nil):break
                    }
                    if choice.mode != nil,mode==nil {text += " Rounds measured in different modes are not merged."}
                    let note=LiveTextField(string:choice.note)
                    note.placeholderString="Your note on the shared controls";note.setAccessibilityLabel("Control review")
                    note.widthAnchor.constraint(equalToConstant:380).isActive=true
                    note.changed={[weak self,weak build] text in
                        self?.refineChoice?.note=text
                        build?.isEnabled=mode != nil && !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
                    }
                    note.changed?(choice.note)
                    var fields:[[NSView]]=[[label("Control review"),note]]
                    if review.baselineMode==nil || review.roundMode==nil {
                        // What no record says, the person who measured the rounds does; the rule above decides whether it can be merged.
                        let modes=NSPopUpButton();modes.addItems(withTitles:["Choose…"]+ChartAcquisition.modes.map{$0.0})
                        if let stated=choice.mode {modes.selectItem(withTitle:stated)}
                        modes.setAccessibilityLabel("Measurement mode of "+(review.roundMode != nil ? "the profile’s measurements":review.baselineMode != nil ? "the refinement chart’s readings":"both rounds"));modes.target=self;modes.action=#selector(chooseRefineMode(_:))
                        fields.append([label("Measured in"),modes])
                    }
                    let form=NSGridView(views:fields);form.column(at:0).xPlacement = .trailing;form.rowSpacing=6
                    list.add("Readings",met:true,text,control:form)
                    buildRefined={[weak self] in
                        guard let self,let choice=self.refineChoice,let mode=review.mode(stated:choice.mode) else{return}
                        let keeper=context.keeper,original=keeper.work.record.candidateFits?[context.profile.id.uuidString]?.chartSHA256
                        keeper.showProfiles={[weak self] work,view in
                            guard let self else{return nil}
                            // The refinement chart has done its work: the next build or check starts from the
                            // chart the profile came from, and the page from the new revision.
                            self.refineChoice=nil
                            if let current=self.project,current.id==p.id,current.activeTarget != original,
                               self.designSources(for:current).contains(where:{$0.file.digest==original}) {self.project?.activeTarget=original}
                            return self.handOver(work,view:view,kept:true)
                        }
                        do{try keeper.mergeRound(review,baseline:context.profile,mode:mode,decision:choice.note)}catch{self.reportProjectError(error)}
                    }
                }
                let later=baselines.first{$0.parent != nil && $0.parent==chosen.digest}
                list.conclude(later.map{"r\($0.index+1) was built from this profile and its refinement chart. Choose it above to refine further."}
                    ?? (measured ? "Build Refined Profile… merges the new patches into this profile’s measurements and builds a new revision. This one is kept."
                        :chosen.parent != nil ? "This revision is a refinement. It has not been checked on readings its fit did not see; New Verification Chart… in Validate prints a fresh check."
                        :"Refining is optional."))
            }catch{
                list.add("Patches to add",met:false,error.localizedDescription)
            }
        }
        // The commands are always in the toolbar and turn on as their rows are met.
        let loose=[toolbarCommand(image,"Patches from an Image…"),toolbarCommand(chart,"New Refinement Chart…",primary:!measured && !baselines.isEmpty),toolbarCommand(build,"Build Refined Profile…",primary:measured)]
        let group=stack([list]+loose.compactMap{$0},spacing:10)
        group.alignment = .leading;group.edgeInsets=NSEdgeInsets(top:8,left:20,bottom:16,right:20)
        return inspectorStageViewport(group)
    }
    /// Revisions a mapping variant can start from: built on the Adobe RGB (1998) reference, with the build kept.
    private func mappingBaselines(_ p:ProfileProject)->[(index:Int,revision:ProjectRevision)] {
        let packages=keptEntries()
        return p.revisions.enumerated().compactMap{i,revision in
            guard let package=revision.keptWork,let occurrence=revision.occurrence,
                  let (folder,record)=packages.first(where:{$0.0.deletingPathExtension().lastPathComponent==package.uuidString}),
                  let profile=record.files.first(where:{$0.id==occurrence}),
                  let receipt=record.files.first(where:{$0.name=="build.json" && profile.dependencies?.contains($0.id)==true}),
                  let settings=(try? JSONSerialization.jsonObject(with:Data(contentsOf:OpenWork.member(receipt,folder)))) as? [String:Any],
                  settings["referenceSHA256"] as? String==CandidateBuild.mappingReferenceDigest,
                  (settings["arguments"] as? [String])?.contains("-g")==false else{return nil}
            return (i,revision)
        }
    }
    /// A mapping variant is a build setting, so it is asked for where profiles are built: one sheet, then the build.
    private func mappingVariant(_ p:ProfileProject,_ choices:[(index:Int,revision:ProjectRevision)]){
        MappingVariantDialog.present(on:window,baselines:choices.map{"r\($0.index+1) · "+$0.revision.title}){[weak self] chosen,name,source in
            guard let self else{return}
            do{
                let keeper=try self.revisionWork(p,[choices[chosen].revision],mode:"File",data:nil,shown:false);keeper.kept=true
                keeper.showProfiles={[weak self] work,view in self?.handOver(work,view:view,kept:true)}
                guard let baseline=keeper.file(keeper.work.record.a) else{throw WorkError("The revision’s file could not be opened.")}
                self.stageKeeper=keeper;keeper.buildMappingVariant(baseline,name:name,source:source)
            }catch{self.reportProjectError(error)}
        }
    }
    /// Build profile's build command, also offered by Refine before the project has a built profile.
    private func buildCommand(_ p:ProfileProject,data:ProjectMeasurements)->(button:NSButton,title:String,addition:Bool) {
        let combined=activeDesign(p).map{((try? JoinedCutBundle.names(in:$0).count) ?? 0)>1} ?? false
        let build=WorkButton(combined ? "Build from all cuts…":"Build profile…"){[weak self] in
            do{try self?.buildFromChart(p,data:data)}catch{self?.reportProjectError(error)}
        }
        // A refinement chart holds only the patches added to a profile; alone it would fit a profile to a handful.
        let addition=activeDesign(p).flatMap(chartPurpose)?.purpose == .characterization
        build.isEnabled=(combined || data.ready) && !addition
        return (build,combined ? "Build from All Cuts…":"Build Profile…",addition)
    }
    private func revisionView(_ p:ProfileProject,readOnly:Bool=false,data:ProjectMeasurements?=nil)->NSScrollView {
        let page=NSScrollView(),doc=InspectorDocument(),group=stack([],spacing:12)
        page.hasVerticalScroller=true;page.autohidesScrollers=true;page.drawsBackground=false;page.documentView=doc
        doc.translatesAutoresizingMaskIntoConstraints=false;doc.addSubview(group);group.translatesAutoresizingMaskIntoConstraints=false
        page.allowHorizontalOverflow(of:doc)
        NSLayoutConstraint.activate([doc.topAnchor.constraint(equalTo:page.contentView.topAnchor),doc.leadingAnchor.constraint(equalTo:page.contentView.leadingAnchor),group.leadingAnchor.constraint(equalTo:doc.leadingAnchor,constant:20),group.trailingAnchor.constraint(equalTo:doc.trailingAnchor,constant:-20),group.topAnchor.constraint(equalTo:doc.topAnchor,constant:10),group.bottomAnchor.constraint(equalTo:doc.bottomAnchor,constant:-20)])
        if !readOnly,let data {
            let (build,title,addition)=buildCommand(p,data:data)
            let header=stack([inspectorHeading("Build from measurements"),NSView()],horizontal:true)
            if let build=toolbarCommand(build,title,primary:true) {header.addArrangedSubview(build)}
            group.addArrangedSubview(header);stretch(header,group)
            group.addArrangedSubview(measurementControls(data))
            if addition {
                let note=NSTextField(wrappingLabelWithString:"This chart adds patches to an existing profile. Refine builds from it together with that profile’s measurements. To build from a characterization chart, choose it from the Chart menu.")
                note.font = .preferredFont(forTextStyle:.callout);note.textColor = .secondaryLabelColor
                group.addArrangedSubview(note);note.widthAnchor.constraint(lessThanOrEqualToConstant:520).isActive=true
            }
            let divider=rule();group.addArrangedSubview(divider);stretch(divider,group)
        }
        if !readOnly,data?.sets.isEmpty ?? true {
            let needed=StageChecklist()
            needed.add("Readings",met:false,"A profile is fitted to the measured patches of a printed chart. Import… takes them from a TI3 file; Measure & review reads a chart with an instrument.")
            _=toolbarCommand(importButton(.measurements),"Import…")
            group.addArrangedSubview(needed)
            let divider=rule();group.addArrangedSubview(divider);stretch(divider,group)
        }
        let heading=stack([inspectorHeading("ICC revisions"),NSView()],horizontal:true)
        if !readOnly {
            if let load=toolbarCommand(importButton(.revision),"Import ICC…") {heading.addArrangedSubview(load)}
            let choices=mappingBaselines(p)
            let variant=WorkButton("Build a mapping variant…"){[weak self] in self?.mappingVariant(p,choices)}
            variant.isEnabled = !choices.isEmpty
            variant.toolTip="Rebuild a revision’s perceptual table from another source space. Its measurements and colorimetric tables stay as they are."
            if let variant=toolbarCommand(variant,"Mapping Variant…") {heading.addArrangedSubview(variant)}
        }
        group.addArrangedSubview(heading);stretch(heading,group)
        if p.revisions.isEmpty {
            let empty=label("No ICC revisions yet",12);empty.textColor = .secondaryLabelColor;group.addArrangedSubview(empty)
        }
        for (i,revision) in p.revisions.enumerated().reversed(){
            let reveal=NSButton(title:"Inspect profile",target:self,action:#selector(showRevision(_:)));reveal.tag=i
            reveal.setAccessibilityLabel("Inspect profile, revision \(i+1), "+revision.title)
            let date=DateFormatter.localizedString(from:revision.added,dateStyle:.medium,timeStyle:.short)
            let title=label(revision.title,13,.medium),file=label(revision.name+" · "+date,11)
            let identity=stack([title,file],spacing:2)
            for field in [title,file] {
                field.cell?.wraps=true;field.lineBreakMode = .byCharWrapping
                field.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
                field.toolTip=field.stringValue;stretch(field,identity)
            }
            reveal.setContentCompressionResistancePriority(.required,for:.horizontal)
            reveal.setContentHuggingPriority(.required,for:.horizontal)
            let number=label("r"+String(i+1),13,.semibold)
            number.setContentHuggingPriority(.required,for:.horizontal)
            let row=stack([number,identity,reveal],horizontal:true)
            row.distribution = .fill
            group.addArrangedSubview(row);stretch(row,group)
        }
        return page
    }
    var keptRoot:URL {projectRoot.appendingPathComponent("Kept")}
    private func activeDesign(_ p:ProfileProject,packages:[(URL,WorkRecord)]?=nil)->ImportedTargetDesign? {
        let sources=designSources(for:p,packages:packages)
        return sources.first{$0.file.digest==p.activeTarget} ?? sources.first
    }
    /// The chart the project names as chosen has gone from its files, outside the app; only its checksum is left.
    private func chosenChartMissing(_ p:ProfileProject)->Bool {
        guard let chosen=p.activeTarget else{return false}
        return !designSources(for:p).contains{$0.file.digest==chosen}
    }
    /// `packages` are the project's kept packages when the caller has read them already.
    private func designSources(for p:ProfileProject,packages linked:[(URL,WorkRecord)]?=nil)->[ImportedTargetDesign] {
        let packages=linked ?? keptEntries().filter{$0.1.project==p.id}
        var sources=[ImportedTargetDesign]()
        for (folder,record) in packages {
            for file in record.files where file.ext=="ti2" {
                let source=ImportedTargetDesign(file:file,folder:folder,members:record.files)
                if let index=sources.firstIndex(where:{$0.file.digest != nil && $0.file.digest==file.digest}) {
                    if sources[index].pages.count<source.pages.count {sources[index]=source}
                }else{sources.append(source)}
            }
        }
        if let chart=p.chart {
            let kept=sources.first{$0.file.digest==chart.target.digest}
            let companions=(p.chartCompanions ?? []).map{($0,OpenWork.member($0,directory(p.id)))}
            let pages=companions.filter{$0.0.isPage}.map{$0.1}
            let direct=ImportedTargetDesign(file:chart.target,url:OpenWork.member(chart.target,directory(p.id)),
                pages:pages.isEmpty ? kept?.pages ?? []:pages,companions:companions.isEmpty ? kept?.companions ?? []:companions,
                requiresRoles:ChartAssets.requiresRoles(companions.map{$0.0.name}) || kept?.requiresRoles==true)
            sources.removeAll{$0.file.digest==chart.target.digest};sources.insert(direct,at:0)
        }
        for (index,folder) in p.targets.enumerated() {
            for chart in (try? ChartAssets.designs(in:folder,project:p.id,index:index)) ?? [] {
                if let match=sources.firstIndex(where:{$0.file.digest==chart.file.digest}) {sources[match]=chart}
                else{sources.append(chart)}
            }
        }
        return sources
    }

    private func importedDesignStage(_ sources:[ImportedTargetDesign],layout:Bool)->NSView {
        let source=sources.first{$0.file.digest==project?.activeTarget} ?? sources[0]
        let page=ImportedTargetView(source:source,layout:layout)
        if let picker=targetPicker(sources){page.insertArrangedSubview(picker,at:0)}
        return page
    }
    private func chartPurpose(_ design:ImportedTargetDesign)->SupplementalTarget? {
        design.companions.first{$0.0.name=="target-purpose.json"}.flatMap{try? JSONDecoder().decode(SupplementalTarget.self,from:Data(contentsOf:$0.1))}
    }
    private var chartTitles=[String:String]()
    /// What a chart is for, its size and when it was made. Every chart the app makes is a file named target.ti2.
    private func chartTitle(_ design:ImportedTargetDesign)->String {
        if let digest=design.file.digest,let known=chartTitles[digest] {return known}
        var parts=[chartPurpose(design)?.description ?? design.file.name]
        if let patches=try? WorkTable.read(design.url,indexOnly:true).first?.rows.count {parts.append("\(patches) patches")}
        if let made=try? design.url.resourceValues(forKeys:[.creationDateKey]).creationDate {parts.append(DateFormatter.localizedString(from:made,dateStyle:.medium,timeStyle:.none))}
        let title=parts.joined(separator:" · ")
        if let digest=design.file.digest {chartTitles[digest]=title}
        return title
    }
    /// Which of the project's charts the print, measure and build stages act on, when it has more than one.
    /// The layout for the open work, made from its saved layout the first time it is wanted.
    private func openLayoutDraft()->LayoutDraft {
        if layoutDraft == nil {
            layoutDraft=LayoutDraft(owner:self)
            if let project,let p=project.layout {layoutDraft!.resumeLayout(p,project:project)}
        }
        return layoutDraft!
    }
    /// What a page shows in place of a target the work lacks: the requirement, what supplies it, and the commands
    /// that do, here. Generation is Target layout's own, from the layout as it stands, and the row says what
    /// that is.
    private func targetNeeded(_ p:ProfileProject,on stage:Int,importing:Bool=true,missing:Bool=false)->StageChecklist {
        let list=StageChecklist(),chart=(missing ? missingChart+" ":"")+"A target is the chart to print: its patch recipes and the pages that hold them. "
        let other="Import Target… takes a chart made elsewhere, from its TI2 file."
        if importing {_=toolbarCommand(importButton(.target),"Import Target…")}
        let fresh=layoutDraft==nil,layout=openLayoutDraft()
        // A layout not yet shown in this session works its chart out now, as its own page would.
        if fresh {layout.present()}
        list.add("Target",met:false,chart+"Generate Targets… makes one from Target layout as it stands: "+layout.generationFacts+". "+other)
        let generate=WorkButton("Generate Targets…"){[weak layout] in layout?.generate()}
        generate.isEnabled=layout.canGenerate
        layout.generationChanged={[weak self,weak layout] in
            // The row is rewritten once, when the chart has been worked out and its patch count is known.
            guard let self,let layout,self.activeStage==stage,self.project?.id==p.id,layout.canGenerate else{return}
            layout.generationChanged=nil;self.navigate(to:stage,refresh:true)
        }
        if layout.canGenerate {layout.generationChanged=nil}
        _=toolbarCommand(generate,"Generate Targets…",primary:true)
        return list
    }
    private let missingChart="The project's chosen chart is no longer among its files; the project records it by checksum alone."
    /// `choosing` lists even one chart, under an item that chooses none, for a project whose chosen chart has gone.
    private func targetPicker(_ sources:[ImportedTargetDesign],choosing:Bool=false)->NSView? {
        guard sources.count>1 || choosing && !sources.isEmpty else{return nil}
        let picker=NSPopUpButton()
        if choosing {picker.menu?.addItem(withTitle:"Choose a Chart",action:nil,keyEquivalent:"")}
        picker.setAccessibilityLabel("Chart")
        picker.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        picker.cell?.lineBreakMode = .byTruncatingMiddle
        for candidate in sources {
            let item=NSMenuItem(title:chartTitle(candidate),action:nil,keyEquivalent:"")
            item.representedObject=candidate.file.digest;item.toolTip=candidate.file.path;picker.menu?.addItem(item)
            if candidate.file.digest==project?.activeTarget{picker.select(item)}
        }
        picker.target=self;picker.action=#selector(selectImportedTarget(_:))
        return stack([label("Chart"),picker],horizontal:true)
    }
    @objc private func selectImportedTarget(_ picker:NSPopUpButton){
        guard let target=picker.selectedItem?.representedObject as? String else{return}
        project?.activeTarget=target;navigate(to:activeStage,refresh:true)
    }
    private let projectInspector=ContextInspector()
    private var projectInspectorOpen=false
    private var inspectors:[WorkInspector]=[],pendingWork:[URL]=[]
    private func keptEntries()->[(URL,WorkRecord)] {
        let folders=(try? FileManager.default.contentsOfDirectory(at:keptRoot,includingPropertiesForKeys:nil,options:[.skipsHiddenFiles])) ?? []
        return folders.filter{$0.pathExtension=="lightpresswork"}.compactMap{url in
            guard let data=try? Data(contentsOf:url.appendingPathComponent("work.json")),let record=try? JSONDecoder().decode(WorkRecord.self,from:data) else{return nil}
            return (url,record)
        }.sorted{$0.1.name.localizedStandardCompare($1.1.name) == .orderedAscending}
    }
    /// The imports kept with a project. A revision held in an import whose record cannot be read would leave a copy
    /// pointing at a package it lacks, so the copy is refused instead.
    private func linkedImports(_ p:ProfileProject)throws->[(URL,WorkRecord)] {
        let linked=keptEntries().filter{$0.1.project==p.id},held=Set(linked.map{$0.0.deletingPathExtension().lastPathComponent})
        if let lost=p.revisions.first(where:{$0.keptWork.map{!held.contains($0.uuidString)} ?? false}),let package=lost.keptWork {
            throw WorkError("“\(lost.name)” is kept in Kept/\(package.uuidString).lightpresswork, which could not be read, so the project cannot be copied with it.")
        }
        return linked
    }
    /// Kept imports whose record cannot be read. Which project each belonged to is in that record, so no copy can claim them.
    private func unreadableImports()->[URL] {
        let read=Set(keptEntries().map{$0.0.lastPathComponent})
        let folders=(try? FileManager.default.contentsOfDirectory(at:keptRoot,includingPropertiesForKeys:nil,options:[.skipsHiddenFiles])) ?? []
        return folders.filter{$0.pathExtension=="lightpresswork" && !read.contains($0.lastPathComponent)}.sorted{$0.lastPathComponent<$1.lastPathComponent}
    }
    private func reportUnreadableImports(){
        let lost=unreadableImports();guard !lost.isEmpty else{return}
        let alert=NSAlert();alert.messageText="Some kept imports could not be read"
        alert.informativeText="Any of these that belonged to this project are not in the copy: "+lost.map(\.lastPathComponent).joined(separator:", ")+"."
        alert.beginSheetModal(for:window)
    }
    private func keptList(_ entries:[(URL,WorkRecord)],unassigned:Bool=false)->NSView {
        let title=unassigned ? "Unassigned imports":"Linked imports"
        let grid=WorkGrid(["Import","Files"],entries.map{[$0.1.name,String($0.1.files.count)]},title:title)
        let open=WorkButton("Open selected import"){[weak self,weak grid] in
            if let i=grid?.table.selectedSourceRow,entries.indices.contains(i){self?.openWork([entries[i].0],showingFiles:!unassigned)}
        }
        open.isEnabled=false
        grid.selectionChanged={[weak open,weak grid] in open?.isEnabled=grid.map{entries.indices.contains($0.table.selectedSourceRow)} ?? false}
        grid.heightAnchor.constraint(equalToConstant:110).isActive=true
        let list=stack([stack([inspectorHeading(title),open],horizontal:true),grid])
        stretch(grid,list);return list
    }
    private func updateProjectFiles(){
        for view in sidebarFiles.arrangedSubviews {sidebarFiles.removeArrangedSubview(view);view.removeFromSuperview()}
        let entries=projectID.map{id in keptEntries().filter{$0.1.project==id}} ?? []
        sidebarFiles.isHidden=entries.isEmpty
        guard let first=entries.first else{return}
        if entries.count==1 {
            sidebarFiles.addArrangedSubview(WorkButton("Project files"){[weak self] in self?.openWork([first.0],showingFiles:true)})
        }else{
            let picker=NSPopUpButton(frame:.zero,pullsDown:true)
            picker.addItem(withTitle:"Project files")
            let byName=Dictionary(grouping:entries,by:{$0.1.name})
            for (url,record) in entries {
                var title=record.name
                if (byName[title]?.count ?? 0)>1 {title+=" · "+url.deletingPathExtension().lastPathComponent.prefix(8)}
                let item=picker.menu!.addItem(withTitle:title,action:#selector(openLinkedImport(_:)),keyEquivalent:"")
                item.target=self;item.representedObject=url
            }
            sidebarFiles.addArrangedSubview(picker)
        }
    }
    @objc private func openLinkedImport(_ item:NSMenuItem){
        if let url=item.representedObject as? URL {openWork([url],showingFiles:true)}
    }
    private enum ImportKind:String {
        case projectFiles="Import Project or Files…",target="Import Target…",measurements="Import Measurements…",revision="Import ICC Revision…",profiles="Import ICC Profiles…"
    }
    private func importButton(_ kind:ImportKind)->NSButton {
        WorkButton(kind.rawValue){[weak self] in self?.startImport(kind)}
    }
    private var stageImport:ImportKind {
        guard project != nil else{return .projectFiles}
        switch activeStage {
        case 1...3:return .target
        case 4,6:return .measurements
        case 5:return .revision
        case 8:return .profiles
        default:return .projectFiles
        }
    }
    private func startImport(_ kind:ImportKind){
        switch kind {
        case .target:pickChartFile(target:true)
        case .measurements:pickChartFile(target:false)
        case .revision:importRevision()
        case .profiles,.projectFiles:pickFiles(kind)
        }
    }
    private var commandWindow:NSWindow? {
        NSApp.keyWindow ?? NSApp.orderedWindows.first{$0.isVisible && $0.canBecomeKey}
    }
    /// The inspection the commands act on: the one on this window's page, or the one a scratch window holds.
    private var frontInspector:WorkInspector? {
        if commandWindow===window {return activeStage==inspectionIndex ? hosted:nil}
        return inspectors.first{$0.window===commandWindow}
    }
    @objc private func importInContext(){
        if let w=frontInspector,let action=w.contextImport {action.perform();return}
        startImport(commandWindow===window ? stageImport:.projectFiles)
    }
    private func pickFiles(_ kind:ImportKind){
        let p=NSOpenPanel();p.title=String(kind.rawValue.dropLast());p.prompt="Import"
        p.canChooseDirectories=kind == .projectFiles;p.canChooseFiles=true;p.allowsMultipleSelection=true
        if kind == .profiles {p.allowedContentTypes=["icc","icm"].compactMap{UTType(filenameExtension:$0)}}
        p.beginSheetModal(for:commandWindow ?? window){[weak self] r in self?.finishWorkPicker(r,urls:p.urls)}
    }
    func finishWorkPicker(_ response:NSApplication.ModalResponse,urls:[URL]){if response == .OK && !urls.isEmpty{openWork(urls)}}
    func application(_ application:NSApplication,open urls:[URL]){
        if window==nil{pendingWork += urls}else{openWork(urls)}
    }
    private func restoreFolder(_ folder:URL,recoverIncompleteChecks:Bool=false){
        let root=projectRoot
        DispatchQueue.global(qos:.userInitiated).async {
            let result=Result{try ProjectFolderExport.restore(folder,in:root,recoverIncompleteChecks:recoverIncompleteChecks)}
            DispatchQueue.main.async {
                switch result {
                case .success(let id):self.reloadLibrary();self.openProject(id,at:self.overviewStage);self.window.makeKeyAndOrderFront(nil)
                case .failure(let missing as ProjectFolderExport.IncompleteChecks):
                    let alert=NSAlert();alert.messageText="Restore project with incomplete spot checks?"
                    alert.informativeText=missing.localizedDescription
                    alert.addButton(withTitle:"Restore Remaining Project");alert.addButton(withTitle:"Cancel")
                    alert.beginSheetModal(for:self.window){if $0 == .alertFirstButtonReturn {self.restoreFolder(folder,recoverIncompleteChecks:true)}}
                case .failure(let error):self.reportProjectError(error)
                }
            }
        }
    }
    private func openWork(_ urls:[URL],showingFiles:Bool=false){
        if let folder=urls.first(where:ProjectFolderExport.isExport){
            guard urls.count==1 else{reportProjectError(WorkError("Import one exported project at a time."));return}
            guard saveProject() else{return}
            restoreFolder(folder)
            return
        }
        // Two profiles are opened to be compared, which is what the Profiles page is for.
        if urls.count==2,urls.allSatisfy({["icc","icm"].contains($0.pathExtension.lowercased())}) {
            do{for url in urls {_=try WorkICC(url)}}catch{reportProjectError(error);return}
            showInProfiles(urls,view:2);return
        }
        // A project opened while the files are listed did not choose them, so it is not named for them.
        let origin=projectID
        DispatchQueue.global(qos:.userInitiated).async {
            let result=Result{try OpenWork.open(urls)}
            DispatchQueue.main.async {
                do{var work=try result.get()
                    if work.record.project==nil && urls.first?.pathExtension != "lightpresswork" && origin==self.projectID {work.record.project=origin}
                    let kept=urls.count==1 && urls[0].deletingLastPathComponent().standardizedFileURL==self.keptRoot.standardizedFileURL
                    if kept,let id=work.record.project,!FileManager.default.fileExists(atPath:self.directory(id).path){
                        work.record.project=nil;work.record.projectName=nil
                    }
                    if showingFiles {work.record.mode="Details"}
                    let w=try self.inspector(work)
                    w.kept=kept
                    w.start()
                }catch{self.reportProjectError(error)}
            }
        }
    }
    /// `shown` is false for a record the Profiles page keeps behind one of its views: nothing presents it, so it is
    /// not one of the open inspections that commands and quitting look through.
    func inspector(_ work:OpenWork,shown:Bool=true)throws->WorkInspector{
        let listed:()->[(UUID,String,String)]={[weak self] in guard let self else{return []};return self.knownProjects.map{($0.id,$0.title,self.menuTitle($0))}}
        let keep:(URL,WorkRecord,String?)throws->Void={[weak self] url,record,newName in
            guard let self else{return}
            if let id=record.project,let package=UUID(uuidString:url.deletingPathExtension().lastPathComponent) {
                var p=try newName.map{name in var p=ProfileProject(id:id);p.name=name;p.created=Date();return p} ?? self.loadProject(id)
                for f in record.files where f.isProfile && !p.revisions.contains(where:{($0.occurrence ?? $0.id)==f.id}){
                    let file=OpenWork.member(f,url)
                    guard let profile=try? WorkICC(file),profile.purpose=="Printer output" else{continue}
                    p.revisions.append(ProjectRevision(id:UUID(),name:f.name,added:Date(),keptWork:package,occurrence:f.id,profileDescription:profile.name,basis:record.recordedBasis(of:f)))
                }
                p.modified=Date();try self.writeProject(p)
                if self.projectID==id{self.project?.revisions=p.revisions;self.project?.modified=p.modified}
            }
            if self.activeStage==self.stages.count || self.projectID==record.project{self.navigate(to:self.activeStage,refresh:true)}else{self.reloadLibrary()}
        }
        // The app shows an inspection as a page of this window. The older checks get one in a scratch window.
        let w=try scaffoldInspections ? WorkInspector(work:work,library:keptRoot,projects:listed,didKeep:keep)
                                      : WorkInspector(work:work,library:keptRoot,projects:listed,didKeep:keep,window:window)
        if shown {
            inspectors.append(w);w.onClose={[weak self,weak w] in self?.inspectors.removeAll{$0===w}}
            if !scaffoldInspections {w.present={[weak self] in self?.host($0)}}
            w.showProfiles={[weak self,weak w] work,view in self?.handOver(work,view:view,kept:w?.kept ?? false)}
        }
        w.useTarget={[weak self,weak w] url in
            guard let self,let w else{return}
            try self.importChartFile(url,target:true,projectID:w.work.record.project)
            w.close();self.window.makeKeyAndOrderFront(nil)
        }
        w.onDiagnosticTarget={[weak self,weak w] f,recipes in
            guard let self,let w else{return}
            self.supplementalChart(w,profile:f,selected:recipes)
        }
        if work.record.project != nil {
            w.onChooseProjectEvidence={[weak self,weak w] profile,then in
                guard let self,let w else{return};self.chooseProjectEvidence(w,profile:profile,then:then)
            }
        }
        w.freshProofRows={[weak w] profile,icc,evidence,table,index,map in
            guard let w else{return ([],[:],[],[])}
            let result=try w.work.patchEvidence(profile:profile,icc:icc,evidence:evidence,table:table,index:index,mapping:map)
            if result.populations.contains(.mismatch){throw WorkError("These readings belong to another print or measurement condition.")}
            let delivered=try map.samples(table).map{$0.rgb.map(result.precision.delivered)}
            return (Set(result.populations.indices.filter{result.populations[$0].isIndependentLocalEvidence}),result.controlVariation,delivered,result.independentControls)
        }
        if let id=work.record.project {
            w.measure={[weak self,weak w] target,reading in
                guard let self,let w else{return}
                do {
                    var p=try self.loadProject(id)
                    let chart=try OpenWork.stream(w.work.url(target)).digest
                    guard self.designSources(for:p).contains(where:{$0.file.digest==chart}) else{throw WorkError("Add this target to the project first, with Use target in project.")}
                    p.activeTarget=chart;p.stage=4
                    if let readings=reading?.digest {p.measurementSelection=p.measurementSelection ?? [:];p.measurementSelection?[chart]=readings}
                    try self.writeProject(p);self.openProject(id)
                }catch{self.reportProjectError(error)}
            }
        }
        // Read from the record at use: a joined-cuts inspection receives its project's work after it opens.
        w.projectBasis=(read:{[weak self,weak w] in w?.work.record.project.flatMap{try? self?.loadProject($0).buildBasis}},write:{[weak self,weak w] basis in
            guard let self,let id=w?.work.record.project,var p=try? self.loadProject(id) else{return}
            p.buildBasis=basis;try? self.writeProject(p)
            if self.projectID==id{self.project?.buildBasis=basis}
        })
        w.openRelatedFile={[weak self,weak w] f in
            guard let self,let w else{return}
            var snapshot=w.work;snapshot.record.b=nil;snapshot.record.selected=f.id;snapshot.record.mode="File";snapshot.record.tableIndex=0
            do{let child=try self.inspector(snapshot);child.kept=w.kept;child.start()}catch{w.error(error)}
        }
        (w.window as? WorkDropWindow)?.openURLs={[weak self] in self?.openWork($0)}
        return w
    }
    private func libraryView()->NSView {
        let page=NSView(),new=NSButton(title:"New Project",target:self,action:#selector(newSetup))
        let head=stack([label("Profile projects",22,.semibold),NSView()],horizontal:true)
        for control in [toolbarCommand(new,"New Project",primary:true),toolbarCommand(importButton(.projectFiles),"Import…")] {
            if let control {head.addArrangedSubview(control)}
        }
        if let picker=savedSetupPicker(){head.insertArrangedSubview(picker,at:2)}
        let filters=stack([projectFilter,NSView(),projectSearch],horizontal:true)
        let body=stack([head,filters,emptyList,projectList.scroll],spacing:12)
        let projects=Set(knownProjects.map(\.id))
        let unassigned=keptEntries().filter{entry in entry.1.project.map(projects.contains) != true}
        if !unassigned.isEmpty{let list=keptList(unassigned,unassigned:true);body.addArrangedSubview(list);stretch(list,body)}
        page.addSubview(body);body.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([body.leadingAnchor.constraint(equalTo:page.leadingAnchor,constant:18),body.trailingAnchor.constraint(equalTo:page.trailingAnchor,constant:-18),body.topAnchor.constraint(equalTo:page.topAnchor,constant:8),body.bottomAnchor.constraint(equalTo:page.bottomAnchor,constant:-12)])
        stretch(head,body);stretch(filters,body);stretch(projectList.scroll,body)
        return page
    }
    /// Printers and papers are kept in the Library and chosen by a project, so each is listed and edited here.
    private func setupRecordsPage(_ scope:SetupScope)->NSView {
        reloadLibrary()
        let records=printerSetup.records(scope),fields=SetupScope.fieldTitles(scope),plural=scope == .printer ? "Printers":"Papers"
        let used={(name:String)->String in
            let count=self.projects(using:name,scope).count
            return count==0 ? "None":count==1 ? "1 project":"\(count) projects"
        }
        let grid=WorkGrid(["Name"]+fields.map(\.title)+["Used by"],records.map{record in
            [record.name]+fields.map{record.values[$0.key] ?? "Not recorded"}+[used(record.name)]
        },title:plural)
        grid.fillWidth()
        let chosen={[weak grid] ()->String? in
            guard let row=grid?.table.selectedSourceRow,records.indices.contains(row) else{return nil}
            return records[row].name
        }
        let noun=scope.rawValue
        let edit=WorkButton("Edit…"){[weak self] in if let name=chosen() {self?.editSetupRecord(scope,name:name)}}
        let delete=WorkButton("Delete…"){[weak self] in
            guard let self,let name=chosen() else{return}
            let alert=NSAlert();alert.messageText="Delete “\(name)” from \(plural)?"
            alert.informativeText="Projects that used it keep the settings they recorded."
            alert.addButton(withTitle:"Cancel");alert.addButton(withTitle:"Delete").hasDestructiveAction=true
            alert.beginSheetModal(for:self.window){response in
                guard response == .alertSecondButtonReturn else{return}
                self.printerSetup.removeRecord(scope,name:name);self.navigate(to:self.activeStage,refresh:true)
            }
        }
        edit.isEnabled=false;delete.isEnabled=false
        let users=NSTextField(wrappingLabelWithString:"");users.textColor = .secondaryLabelColor;users.isSelectable=true;users.isHidden=true
        grid.selectionChanged={[weak self,weak edit,weak delete,weak users] in
            let name=chosen(),any=name != nil;edit?.isEnabled=any;delete?.isEnabled=any
            let titles=name.flatMap{self?.projects(using:$0,scope).map(\.title)} ?? []
            users?.stringValue="Used by: "+titles.joined(separator:"; ");users?.isHidden=titles.isEmpty
        }
        _=toolbarCommand(delete,"Delete…");_=toolbarCommand(edit,"Edit…")
        _=toolbarCommand(WorkButton("New \(noun.capitalized)…"){[weak self] in self?.editSetupRecord(scope,name:nil)},"New \(noun.capitalized)…",primary:true)
        let empty=label("No \(plural.lowercased()) saved yet. Add one here, or from Printer setup while you work.",13)
        empty.textColor = .secondaryLabelColor;empty.isHidden = !records.isEmpty;grid.isHidden=records.isEmpty
        let body=stack([label(plural,22,.semibold),empty,grid,users],spacing:12),page=NSView()
        page.addSubview(body);body.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([body.leadingAnchor.constraint(equalTo:page.leadingAnchor,constant:18),body.trailingAnchor.constraint(equalTo:page.trailingAnchor,constant:-18),body.topAnchor.constraint(equalTo:page.topAnchor,constant:8),body.bottomAnchor.constraint(equalTo:page.bottomAnchor,constant:-12)])
        stretch(grid,body);stretch(users,body)
        return page
    }
    /// Records and projects are linked only by name; the Used by count and the line under the table both read this, so they agree.
    private func projects(using name:String,_ scope:SetupScope)->[ProfileProject] {knownProjects.filter{$0.chosen[scope.rawValue]==name}}
    private func editSetupRecord(_ scope:SetupScope,name old:String?){
        guard window.attachedSheet==nil else{return}
        let fields=SetupScope.fieldTitles(scope),values=old.flatMap{name in printerSetup.records(scope).first{$0.name==name}?.values} ?? [:]
        let alert=NSAlert();alert.messageText=old==nil ? "New \(scope.rawValue)":"Edit \(scope.rawValue)"
        alert.informativeText="Only a name is needed. Leave anything you do not know empty."
        let name=LiveTextField(string:old ?? "");name.setAccessibilityLabel("Name")
        let inputs=fields.map{field->NSTextField in
            let input=NSTextField(string:values[field.key] ?? "");input.setAccessibilityLabel(field.title);return input
        }
        let form=NSGridView(views:[[label("Name",12,.medium),name]]+zip(fields,inputs).map{[label($0.title,12,.medium),$1]})
        form.column(at:0).xPlacement = .trailing;form.rowSpacing=6
        for input in [name]+inputs {input.widthAnchor.constraint(equalToConstant:260).isActive=true}
        let confirm=alert.addButton(withTitle:old==nil ? "Add":"Save");alert.addButton(withTitle:"Cancel")
        let title={name.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)}
        let gated=formGate(form,confirm:confirm,watching:[name]){[weak self] in self?.printerSetup.nameProblem(scope,title(),replacing:old)}
        alert.fitAccessory(gated.view,relativeTo:window,preferredWidth:380)
        alert.window.initialFirstResponder=name
        alert.beginSheetModal(for:window){[weak self] response in
            guard response == .alertFirstButtonReturn,let self else{return}
            var record=[String:String]()
            for (field,input) in zip(fields,inputs) {
                let value=input.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
                if !value.isEmpty {record[field.key]=value}
            }
            if self.printerSetup.storeRecord(scope,name:title(),values:record,replacing:old) {self.navigate(to:self.activeStage,refresh:true)}
        }
    }
    private func savedSetupPicker()->NSPopUpButton? {
        guard !printerSetup.setupNames.isEmpty else{return nil}
        let picker=NSPopUpButton(frame:.zero,pullsDown:true);picker.addItem(withTitle:"New from saved setup…")
        for name in printerSetup.setupNames {
            let item=picker.menu!.addItem(withTitle:name,action:#selector(openSavedSetup(_:)),keyEquivalent:"")
            item.target=self
        }
        return picker
    }
    private func homeView()->NSView {
        reloadLibrary()
        if !knownProjects.isEmpty || !keptEntries().isEmpty {return libraryView()}
        let page=NSView(),title=label("No projects yet",26,.semibold)
        let new=NSButton(title:"New Project",target:self,action:#selector(newSetup))
        let actions=stack([new,importButton(.projectFiles)],horizontal:true)
        if !printerSetup.record.isEmpty {
            actions.addArrangedSubview(NSButton(title:"Resume draft",target:self,action:#selector(resumeSetup)))
        }
        // The first screen says what a project is for, and that nothing in the sidebar waits for one.
        let about=NSTextField(wrappingLabelWithString:"Lightpress Printer Profiler makes Graeme Gill’s ArgyllCMS tools accessible on the Mac. A project keeps a goal, a history and each revision of a profile together. Every tool in the sidebar also works without one.")
        about.alignment = .center;about.textColor = .secondaryLabelColor;about.widthAnchor.constraint(equalToConstant:420).isActive=true
        let group=stack([title,about,actions],spacing:16)
        group.alignment = .centerX
        if let picker=savedSetupPicker(){group.addArrangedSubview(picker)}
        page.addSubview(group);group.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([group.centerXAnchor.constraint(equalTo:page.centerXAnchor),group.centerYAnchor.constraint(equalTo:page.centerYAnchor)])
        return page
    }
    @objc private func resumeSetup(){createProject(fromDraft:true,name:nil)}
    @objc private func newSetup(){
        if project != nil {navigate(to:stages.count);guard project==nil else{return}}
        currentProjectID=nil
        window.makeKeyAndOrderFront(nil);beginSetup(named:nil)
    }
    @objc private func openSavedSetup(_ item:NSMenuItem){beginSetup(named:item.title)}
    private func beginSetup(named name:String?){
        createProject(fromDraft:false,name:name)
    }
    private func createProject(fromDraft:Bool,name:String?){
        if !fromDraft && knownProjects.isEmpty && !printerSetup.record.isEmpty {
            var legacy=ProfileProject(id:UUID());legacy.condition=printCondition;legacy.chosen=printerSetup.selectedNames
            do {try writeProject(legacy)} catch {reportProjectError(error);return}
        }
        if !fromDraft {printerSetup.startSetup(named:name)}
        // A project still blank is the new project: it is opened again, and no second untitled one is written.
        if !fromDraft,name==nil {
            reloadLibrary()
            if let blank=knownProjects.first(where:{$0.name==nil && !hasWork($0)}) {openProject(blank.id,at:0);return}
        }
        var p=ProfileProject(id:UUID());p.condition=printCondition;p.chosen=printerSetup.selectedNames
        p.goal = .create;p.created=Date()
        restoreProjectState(p,scan:nil);navigate(to:0)
    }
    @objc private func addImportedFiles(){if let w=frontInspector,w.canAddImport{w.keepDialog()}}
    @objc func showConcepts(){
        if concepts==nil {
            concepts=HelpConcepts(helpConcepts(),openGuide:{[weak self] in self?.openPrintedSheetGuide()},
                                  openSources:{[weak self] in self?.openHelpDocument("sources")})
        }
        concepts?.window.makeKeyAndOrderFront(nil)
    }
    @objc private func openPrintedSheetGuide(){openHelpDocument("printed-sheet")}
    private func openHelpDocument(_ name:String){
        guard let url=Bundle.main.url(forResource:name,withExtension:"html",subdirectory:"Help"),
              NSWorkspace.shared.open(url) else{reportProjectError(WorkError("The help document could not be opened from the app bundle."));return}
    }
    @objc func openArgyllDocumentation(){NSWorkspace.shared.open(URL(string:"https://www.argyllcms.com/doc/ArgyllDoc.html")!)}
    func menuNeedsUpdate(_ menu:NSMenu){
        if menu===inspectionMore.menu {
            menu.removeAllItems()
            for case let button as NSButton in inspectionFooter.arrangedSubviews where button !== inspectionMore && inspectionFooter.detachedViews.contains(button) {
                let item=menu.addItem(withTitle:button.title,action:#selector(runDetachedCommand(_:)),keyEquivalent:"");item.target=self;item.representedObject=button;item.isEnabled=button.isEnabled
            }
            return
        }
        if menu.title=="Actions" {
            // Every toolbar command is also reachable from the menu bar.
            menu.removeAllItems();menuGenerate.isEnabled=layoutDraft?.canGenerate ?? false
            for (index,command) in stageCommands.enumerated() {
                let item=menu.addItem(withTitle:command.title,action:#selector(runStageCommand(_:)),keyEquivalent:"");item.target=self;item.tag=index
            }
            if !stageCommands.isEmpty && !menuOnlyCommands.isEmpty {menu.addItem(.separator())}
            for (index,command) in menuOnlyCommands.enumerated() {
                let item=menu.addItem(withTitle:command.title,action:#selector(runStageCommand(_:)),keyEquivalent:"");item.target=self;item.tag=stageCommands.count+index
            }
            if stageCommands.isEmpty && menuOnlyCommands.isEmpty {menu.addItem(withTitle:"No Commands for This Stage",action:nil,keyEquivalent:"")}
            return
        }
        menu.items.first{$0.action == #selector(addImportedFiles)}?.isHidden=frontInspector?.canAddImport != true
        menu.items.first{$0.action == #selector(exportProjectFolder)}?.isHidden=frontInspector != nil
        menu.items.first{$0.action == #selector(loadWorkflowTarget)}?.isHidden=commandWindow===window && stageImport == .target
    }
    private var profilesIndex:Int {stages.count+1}
    /// Whether a page is the Profiles page: the Library's, or a project's Compare profiles stage.
    private func showsProfiles(_ index:Int)->Bool {index==profilesIndex || index==8}
    /// The page an inspection is shown on when it is hosted in this window.
    private var inspectionIndex:Int {stages.count+2}
    /// Spot Read, under Tools: it needs no project.
    var spotIndex:Int {stages.count+3}
    /// One page for as long as the app runs, so its readings outlive a visit to another page.
    private(set) lazy var spotRead:SpotReadPage={
        let page=SpotReadPage(wanted:WantedColors(defaults:appPreferences))
        page.simulated=simulatedInstrument
        page.sources={[weak self] in self?.spotSources() ?? []}
        page.port={[weak self] in try InstrumentPort.number(of:self?.instrumentPort,tool:"spotread")}
        page.chartProfiles={[weak self] in
            guard let self else{return []}
            // The catalogue is read when the Profiles page is first shown; a chart may be asked for before that.
            if self.profileBrowser.everything.isEmpty {
                self.profileBrowser.show(self.catalogProfiles(),folders:testRun ? Array(ProfileCatalog.colorSyncFolders.prefix(1)):ProfileCatalog.colorSyncFolders)
            }
            return self.profileBrowser.everything
        }
        page.layOutChart={[weak self] profile,rows,saved in self?.wantedChart(through:profile,rows:rows,saved:saved)}
        // The open project first: a chart just laid out was recorded in it.
        page.chartOwner={[weak self] digest in
            guard let self else{return nil}
            return ([self.filedProject].compactMap{$0}+self.knownProjects.filter{$0.id != self.filedProject?.id}).first{self.designSources(for:$0).contains{$0.file.digest==digest}}?.id
        }
        page.save={[weak self] reference,readings,found in
            guard let self,let id=reference.project else{throw WorkError("These earlier readings belong to no project.")}
            // The condition the saved readings were made under, which need not be the one connected now.
            let made=Set(page.state.readings(reference:reference.key).filter{$0.patch != nil}.map(\.condition)).sorted().joined(separator:", ")
            let check=try self.saveSpotCheck(project:id,condition:made,readings:readings,patches:found.count,mean:found.mean,largest:found.largest,reference:reference.name,referenceSHA256:reference.digest)
            // A wanted-colors chart is named for its folder, not the project that holds it.
            return "“"+(([self.project].compactMap{$0}+self.knownProjects).first{$0.id==id}?.title ?? reference.name)+"” as "+check.file
        }
        // Only the toolbar is rebuilt: putting the page up again would take the keyboard from the console's answer field.
        page.onCommands={[weak self,weak page] in
            guard let self,let page,self.activeStage==self.spotIndex else{return}
            self.stageCommands=page.commands;self.syncStageCommands();self.window.toolbar?.validateVisibleItems()
        }
        page.onProgress={[weak self,weak page] in
            guard let self,let page,self.activeStage==self.spotIndex else{return}
            self.window.subtitle=[self.project?.title,page.subtitle].compactMap{$0}.filter{!$0.isEmpty}.joined(separator:"  ·  ")
        }
        return page
    }()
    /// A set of chart readings on offer as the earlier side of a comparison, read only when chosen.
    /// `digest` identifies a file of this project's own, so it can be told from another of the same name.
    private struct EarlierReading {
        let table:WorkTable,condition:String?,url:URL,precision:PatchPrecision?
        let file:WorkFile?,project:UUID?
    }
    private typealias EarlierSource=(name:String,digest:String?,load:()throws->EarlierReading)
    /// The condition a set of readings was measured under: as the scan that made them recorded it, when this
    /// app ran it, or else as the readings themselves declare.
    private func condition(of file:WorkFile,table:WorkTable,in project:UUID)->String? {
        keptEntries().filter{$0.1.project==project}.compactMap{$0.1.acquisition(for:file,sha256:file.digest)?.mode}.first ?? ChartAcquisition.declaredMode(table)
    }
    /// Why a project's readings cannot be compared with as they stand.
    private static func unchosen(_ p:ProfileProject,_ found:ProjectMeasurements?)->String {
        found?.sets.isEmpty==false ? "“\(p.title)” has several sets of chart readings and none is chosen.":"“\(p.title)” has no chart readings yet. Other Readings… compares with readings from a file."
    }
    /// Each project's chosen chart readings.
    private func chosenReadings(except skipped:UUID?=nil)->[EarlierSource] {
        ([project].compactMap{$0}+knownProjects.filter{$0.id != project?.id}).filter{$0.id != skipped}.map{p in
            (p.title,nil,{[weak self] in
                let found=try self?.projectMeasurements(p)
                guard let self,let input=found?.selection else{throw WorkError(Self.unchosen(p,found))}
                guard let table=try WorkTable.read(input.url).first else{throw WorkError(input.file.name+" holds no patches.")}
                return EarlierReading(table:table,condition:self.condition(of:input.file,table:table,in:p.id),url:input.url,precision:self.precision(input.file,in:found,project:p.id),file:input.file,project:p.id)
            })
        }
    }
    private func spotSources()->[SpotReadPage.Source] {
        ([project].compactMap{$0}+knownProjects.filter{$0.id != project?.id}).map{p in
            (p.title,{[weak self] in
                let found=try self?.projectMeasurements(p)
                func reference(_ input:ProjectMeasurements.Input)throws->SpotReference {
                    try SpotReference(name:p.title,table:input.table,condition:self?.condition(of:input.file,table:input.table,in:p.id),project:p.id,key:p.id.uuidString+"/"+(input.table.sourceDigest ?? ""))
                }
                if let input=found?.selection {return try reference(input)}
                // The set picked on Spot Read is not recorded as the project's choice: that choice is what Build uses.
                guard let found,!found.sets.isEmpty else{throw WorkError(Self.unchosen(p,found))}
                let records=self?.keptEntries().filter{$0.1.project==p.id}.map(\.1) ?? []
                throw SpotReadPage.Undecided(message:Self.unchosen(p,found),sets:found.sets.map{input in (WorkRecord.readingsTitle(input.file,among:records)+" · "+(input.file.digest ?? "").prefix(8),{try reference(input)})})
            })
        }
    }
    /// Writes a Spot Read check into a project's folder and records it, so it travels with the project.
    @discardableResult func saveSpotCheck(project id:UUID,condition:String,readings:String,patches:Int,mean:Double,largest:(name:String,value:Double),reference:String?=nil,referenceSHA256:String?=nil,date:Date=Date())throws->SpotCheck {
        var p=try projectID==id ? project!:loadProject(id)
        let folder=directory(id).appendingPathComponent("Spot checks",isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let stamp=DateFormatter();stamp.locale=Locale(identifier:"en_US_POSIX");stamp.dateFormat="yyyy-MM-dd HHmmss"
        let check=SpotCheck(id:UUID(),date:date,file:"Spot check "+stamp.string(from:date)+".csv",condition:condition,patches:patches,mean:mean,largest:largest.value,largestPatch:largest.name,reference:reference,referenceSHA256:referenceSHA256)
        // Never over an earlier check: two saved in the same second are an error, not a replacement.
        try Data(readings.utf8).write(to:folder.appendingPathComponent(check.file),options:.withoutOverwriting)
        p.spotChecks=(p.spotChecks ?? [])+[check];p.modified=Date()
        try writeProject(p)
        if projectID==id {project=p}
        return check
    }
    @objc private func revealSpotCheck(_ sender:NSButton) {
        guard let p=project,let checks=p.spotChecks,checks.indices.contains(sender.tag) else{return}
        NSWorkspace.shared.activateFileViewerSelecting([directory(p.id).appendingPathComponent("Spot checks").appendingPathComponent(checks[sender.tag].file)])
    }
    /// The earlier readings Measure & review is comparing a project's readings with, until another choice or the app quits.
    private var reviewEarlier:(project:UUID,name:String,digest:String?,source:EarlierReading)?
    private var earlierChoices=[EarlierSource]()
    /// What a project's readings can be compared with: its own readings of other charts, then other projects'.
    private func earlierSources(_ p:ProfileProject,data:ProjectMeasurements)->[EarlierSource] {
        var files=[(WorkFile,URL)]()
        for file in (p.chart?.sessions.map(\.file) ?? [])+(p.extraReadings ?? []) {files.append((file,OpenWork.member(file,directory(p.id))))}
        let records=keptEntries().filter{$0.1.project==p.id}
        for (folder,record) in records {
            for file in record.files where file.ext=="ti3" {files.append((file,OpenWork.member(file,folder)))}
        }
        // Everything but the readings on show: another reading of this chart is as fair a comparison as another chart.
        var seen=Set([data.selection?.file.digest].compactMap{$0})
        let kept=files.filter{file,_ in file.digest.map{seen.insert($0).inserted} ?? false}
        // Two imports can share a file name, and two scans a minute, so a title that recurs is told apart by its digest.
        let named=kept.map{file,url in (file,url,WorkRecord.readingsTitle(file,among:records.map(\.1)))}
        let titles=Dictionary(grouping:named,by:{$0.2})
        let own=named.map{file,url,title->EarlierSource in
            (titles[title]!.count>1 ? title+" · "+file.digest!.prefix(8):title,file.digest,{[weak self] in
                guard let table=try WorkTable.read(url).first else{throw WorkError(file.name+" holds no patches.")}
                return EarlierReading(table:table,condition:self?.condition(of:file,table:table,in:p.id),url:url,precision:self?.precision(file,in:data,project:p.id),file:file,project:p.id)
            })
        }
        return own+chosenReadings(except:p.id)
    }
    private func precision(_ file:WorkFile,in data:ProjectMeasurements?,project:UUID)->PatchPrecision? {
        guard var data,let selected=data.sets.first(where:{$0.file.id==file.id}) else{return nil}
        data.selection=selected
        guard let work=try? data.work(for:project),let plan=try? work.patchPlan(file,table:selected.table),
              plan.precision.rasterBits != nil || plan.precision.requestedBits != nil else{return nil}
        return plan.precision
    }
    private func earlierPicker(_ p:ProfileProject,data:ProjectMeasurements)->NSView {
        earlierChoices=earlierSources(p,data:data)
        let picker=NSPopUpButton();picker.setAccessibilityLabel("Compare with")
        picker.setContentCompressionResistancePriority(.defaultLow,for:.horizontal);picker.cell?.lineBreakMode = .byTruncatingMiddle
        picker.addItem(withTitle:"Nothing")
        if !earlierChoices.isEmpty {picker.menu?.addItem(.separator())}
        for (index,source) in earlierChoices.enumerated() {
            let item=NSMenuItem(title:source.name,action:nil,keyEquivalent:"");item.tag=index+1;item.representedObject=source.digest;picker.menu?.addItem(item)
        }
        picker.menu?.addItem(.separator())
        let other=NSMenuItem(title:"Other Readings…",action:nil,keyEquivalent:"");other.tag = -1;picker.menu?.addItem(other)
        if let chosen=reviewEarlier,chosen.project==p.id {
            // A file of the project's own is found again by its digest; anything else has only its name.
            if let item=picker.menu?.items.first(where:{$0.tag>0 && (chosen.digest != nil ? $0.representedObject as? String==chosen.digest:$0.representedObject==nil && $0.title==chosen.name)}) {picker.select(item)}
            else {let item=NSMenuItem(title:chosen.name,action:nil,keyEquivalent:"");item.tag = -2;picker.menu?.insertItem(item,at:1);picker.select(item)}
        }
        picker.target=self;picker.action=#selector(chooseEarlier(_:))
        let name=label("Compare with",13);name.textColor = .secondaryLabelColor
        return stack([name,picker],horizontal:true)
    }
    @objc private func chooseEarlier(_ sender:NSPopUpButton) {
        guard let p=project else{return}
        func show(_ name:String,_ digest:String?,_ load:()throws->EarlierReading) {
            do{let found=try load();try ProjectChart.check(found.table,against:nil);reviewEarlier=(p.id,name,digest,found)}catch{reportProjectError(error)}
            navigate(to:4,refresh:true)
        }
        let tag=sender.selectedItem?.tag ?? 0
        if tag>0,earlierChoices.indices.contains(tag-1) {show(earlierChoices[tag-1].name,earlierChoices[tag-1].digest,earlierChoices[tag-1].load)}
        else if tag==0 {reviewEarlier=nil;navigate(to:4,refresh:true)}
        else if tag == -1 {
            let panel=NSOpenPanel();panel.allowedContentTypes=[UTType(filenameExtension:"ti3")].compactMap{$0};panel.message="Choose the chart readings to compare with."
            panel.beginSheetModal(for:window){[weak self] answer in
                guard let self,self.projectID==p.id else{return}
                guard answer == .OK,let url=panel.url else{self.navigate(to:4,refresh:true);return}
                show(url.lastPathComponent,nil){
                    guard let table=try WorkTable.read(url).first else{throw WorkError(url.lastPathComponent+" holds no patches.")}
                    return EarlierReading(table:table,condition:ChartAcquisition.declaredMode(table),url:url,precision:nil,file:nil,project:nil)
                }
            }
        }
    }
    private var hosted:WorkInspector?
    private var returnStage:Int?
    /// Only a verification run sets this: its older checks need each inspection alone in a scratch window.
    private var scaffoldInspections=testRun
    private lazy var inspectionBack=WorkButton("Back"){[weak self] in self?.hosted?.goBack(nil)}
    @objc private func goBackInInspection(){hosted?.goBack(nil)}
    private lazy var inspectionDone=WorkButton("Done"){[weak self] in self?.leaveInspection()}
    private lazy var menuGenerate=WorkButton("Generate Targets…"){[weak self] in self?.layoutDraft?.generate()}
    /// Whether Design patches and Target layout show the draft rather than the work's saved charts; nil until the
    /// person chooses, for this session only.
    private var draftingTarget:Bool?
    private func showDraft(_ drafting:Bool){draftingTarget=drafting;navigate(to:activeStage,refresh:true)}
    /// Shows an inspection as this window's page, replacing any inspection already there.
    private func host(_ inspection:WorkInspector){
        if let old=hosted,old !== inspection {hosted=nil;old.finish()}
        if activeStage != inspectionIndex {returnStage=activeStage}
        hosted=inspection
        inspection.use(inspector:projectInspector)
        // Only the inspection on the page can take the page away; one that was replaced has already ended.
        inspection.dismiss={[weak self,weak inspection] in
            if let self,let inspection,self.hosted===inspection {self.leaveInspection()}
        }
        inspection.commandsChanged={[weak self,weak inspection] commands in
            guard let self,let inspection,self.hosted===inspection else{return}
            self.showInspectionCommands(commands)
        }
        inspection.placeChanged={[weak self,weak inspection] title,kind in
            guard let self,let inspection,self.hosted===inspection else{return}
            self.window.title=title
            self.window.subtitle=[self.project?.title,kind].compactMap{$0}.filter{!$0.isEmpty}.joined(separator:"  ·  ")
            self.inspectionBack.isEnabled=inspection.canGoBack
        }
        navigate(to:inspectionIndex,refresh:true)
    }
    /// A hosted page's own commands sit in a bar fixed under its scrolling content, so none can scroll out of
    /// reach. Their names are too long for the toolbar, which keeps Back and Done; the Actions menu lists every one,
    /// and those that do not fit are listed under More.
    private let inspectionFooter=NSStackView()
    private lazy var inspectionMore:NSPopUpButton={let menu=NSMenu(title:"More");menu.delegate=self;menu.autoenablesItems=false;return NSPopUpButton(title:"More",pullDownMenu:menu)}()
    private func showInspectionCommands(_ commands:[NSControl]){
        for old in inspectionFooter.arrangedSubviews {inspectionFooter.removeArrangedSubview(old);old.removeFromSuperview()}
        for (index,command) in commands.enumerated() {
            // The stack hides the views it detaches, and a page adds the same buttons again when it is shown again.
            command.isHidden=false;inspectionFooter.addArrangedSubview(command)
            // Distinct priorities falling toward the end detach the commands one at a time from the trailing end.
            inspectionFooter.setVisibilityPriority(.init(rawValue:NSStackView.VisibilityPriority.detachOnlyIfNecessary.rawValue-Float(index)),for:command)
        }
        if !commands.isEmpty {
            inspectionMore.isHidden=true;inspectionFooter.addArrangedSubview(inspectionMore)
            // AppKit calls no willDetach on a stack's first layout, so a bar built too full reads its detached views here.
            inspectionFooter.layoutSubtreeIfNeeded();inspectionMore.isHidden = !inspectionFooter.detachedViews.contains{$0 !== inspectionMore}
        }
        inspectionFooter.superview?.isHidden=commands.isEmpty
        // An inspection whose page navigate refused must not list its commands on the page that stayed.
        if activeStage==inspectionIndex || collectingCommands != nil {menuOnlyCommands=commands.compactMap{($0 as? NSButton).map{($0,$0.title)}}}
    }
    // More's own hiding detaches it too, which must not show it again.
    func stackView(_ stack:NSStackView,willDetach views:[NSView]){if stack===inspectionFooter,views.contains(where:{$0 !== inspectionMore}) {inspectionMore.isHidden=false}}
    func stackView(_ stack:NSStackView,didReattach views:[NSView]){if stack===inspectionFooter {inspectionMore.isHidden = !stack.detachedViews.contains{$0 !== inspectionMore}}}
    private func inspectionPage(_ inspection:WorkInspector)->NSView {
        let page=NSView(),bar=NSView(),rule=NSBox();rule.boxType = .separator
        inspectionFooter.orientation = .horizontal;inspectionFooter.spacing=8;inspectionFooter.delegate=self
        // In a narrow window the bar detaches its last commands into More rather than clip them or push the window wider.
        inspectionFooter.setClippingResistancePriority(.defaultLow,for:.horizontal)
        inspectionFooter.removeFromSuperview();inspection.page.removeFromSuperview()
        for child in [rule,inspectionFooter] as [NSView] {child.translatesAutoresizingMaskIntoConstraints=false;bar.addSubview(child)}
        for child in [inspection.page,bar] as [NSView] {child.translatesAutoresizingMaskIntoConstraints=false;page.addSubview(child)}
        // The bar takes no room while it is hidden, so a page with no commands is all content.
        let content=inspection.page.bottomAnchor.constraint(equalTo:page.bottomAnchor);content.priority = .defaultHigh
        NSLayoutConstraint.activate([
            inspection.page.topAnchor.constraint(equalTo:page.topAnchor),inspection.page.leadingAnchor.constraint(equalTo:page.leadingAnchor),
            inspection.page.trailingAnchor.constraint(equalTo:page.trailingAnchor),content,
            bar.topAnchor.constraint(equalTo:inspection.page.bottomAnchor),bar.leadingAnchor.constraint(equalTo:page.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo:page.trailingAnchor),bar.bottomAnchor.constraint(equalTo:page.bottomAnchor),
            rule.topAnchor.constraint(equalTo:bar.topAnchor),rule.leadingAnchor.constraint(equalTo:bar.leadingAnchor),rule.trailingAnchor.constraint(equalTo:bar.trailingAnchor),
            inspectionFooter.topAnchor.constraint(equalTo:rule.bottomAnchor,constant:10),inspectionFooter.bottomAnchor.constraint(equalTo:bar.bottomAnchor,constant:-12),
            inspectionFooter.leadingAnchor.constraint(equalTo:bar.leadingAnchor,constant:20),inspectionFooter.trailingAnchor.constraint(lessThanOrEqualTo:bar.trailingAnchor,constant:-20)])
        showInspectionCommands(inspection.commands)
        return page
    }
    /// Returns from a hosted inspection to the page it was opened from.
    private func leaveInspection(){
        guard activeStage==inspectionIndex else{return}
        let back=returnStage ?? stages.count
        navigate(to:back<stages.count && project==nil ? stages.count:back)
    }
    lazy var profileBrowser=ProfileBrowser()
    /// Profiles opened from files this session. They are listed on the Profiles page without being added to the Library.
    private var openedProfiles=[URL]()
    /// Takes a record that reached a proof or a check to the Profiles page, which keeps it from then on.
    private func handOver(_ work:OpenWork,view:Int,kept:Bool)->WorkInspector? {
        do{
            let keeper=try inspector(work,shown:false);keeper.kept=kept
            let files=try [work.record.a,work.record.b].compactMap{id in try work.record.files.first{$0.id==id}.map{try work.url($0).standardizedFileURL}}
            guard !files.isEmpty else{throw WorkError("Select a profile.")}
            for url in files where !openedProfiles.contains(url) {openedProfiles.append(url)}
            navigate(to:profilesIndex,refresh:true)
            if view==4 {guard profileBrowser.check(files,with:keeper) else{throw WorkError("The profile could not be listed.")}}
            else if work.record.proofPair != nil {try profileBrowser.proof(keeper)}
            else if !profileBrowser.inspect(files,view:2) {throw WorkError("The profile could not be listed.")}
            return keeper
        }catch{reportProjectError(error);return nil}
    }
    /// Shows these profile files on the Profiles page, selected, in one of its views.
    func showInProfiles(_ urls:[URL],view:Int){
        // The list finds a profile by its exact address, so the one spelling is used to list it and to select it.
        let files=urls.map(\.standardizedFileURL)
        for url in files where !openedProfiles.contains(url) {openedProfiles.append(url)}
        navigate(to:profilesIndex,refresh:true)
        if !profileBrowser.inspect(files,view:view) {
            reportProjectError(WorkError("The profile file "+urls.map(\.lastPathComponent).joined(separator:" and ")+" could not be read."))
        }
    }
    /// Profiles the app itself holds: every project's revisions and every imported ICC file.
    private func catalogProfiles()->[CatalogProfile] {
        var found=[CatalogProfile]()
        // The list of projects is read when Projects is shown; the open project may have gained revisions since.
        for project in (knownProjects+[unfiledWork].compactMap{$0}).filter({$0.id != project?.id})+[project].compactMap({$0}) {
            for revision in project.revisions {
                if let entry=ProfileCatalog.entry(revisionURL(revision,in:project.id),source:.project,origin:project.title,name:revision.title,basis:revision.basis,occurrence:revision.occurrence ?? revision.id){found.append(entry)}
            }
        }
        var listed=Set(found.map{$0.url.standardizedFileURL})
        // The package is not opened: that hashes every member, chart scans included, on each visit. Each profile is
        // read alone and kept only when its bytes still match the record; a resolved path that differs refuses what
        // opening would (a link, a '.' or '..' name, a path outside the package).
        for (folder,record) in keptEntries() {
            let root=folder.resolvingSymlinksInPath().standardizedFileURL
            for file in record.files where file.isProfile {
                let url=OpenWork.member(file,root)
                guard !listed.contains(url.standardizedFileURL),url.resolvingSymlinksInPath().standardizedFileURL.path==url.path,
                      let entry=ProfileCatalog.entry(url,source:.imported,origin:record.name,basis:record.recordedBasis(of:file),occurrence:file.id),entry.digest==file.digest else{continue}
                found.append(entry);listed.insert(url.standardizedFileURL)
            }
        }
        for url in openedProfiles where !listed.contains(url) {
            if let entry=ProfileCatalog.entry(url,source:.imported,origin:"Opened from a file") {found.append(entry);listed.insert(url)}
        }
        return found
    }
    private typealias StageCommand=(button:NSButton,title:String,primary:Bool)
    /// Non-nil only while a stage page is being built.
    private var collectingCommands:[StageCommand]?
    /// A page's commands that the Actions menu lists and the toolbar does not.
    private var menuOnlyCommands=[(button:NSButton,title:String)]()
    private(set) var concepts:HelpConcepts?
    private lazy var helpMenuSearch=HelpMenuSearch(helpConcepts()){[weak self] query,guide in
        guard let self else{return}
        if guide {self.openPrintedSheetGuide();return}
        self.showConcepts();self.concepts?.filter.stringValue=query;self.concepts?.applyFilter()
    }
    private var stageCommands=[StageCommand]()
    private var stageButtons:[NSButton] {stageCommands.map(\.button)}
    private static let commandPrefix="stage-command-"
    /// Lifts a command off the page into the window toolbar while a stage is being built, so no command
    /// can scroll out of reach. A builder reused in another window gets its button back to place itself.
    private func toolbarCommand(_ button:NSButton,_ title:String,primary:Bool=false)->NSButton? {
        guard collectingCommands != nil else{return button}
        collectingCommands!.append((button,title,primary));return nil
    }
    private func syncStageCommands(){
        for index in stageToolbar.items.indices.reversed() where stageToolbar.items[index].itemIdentifier.rawValue.hasPrefix(Self.commandPrefix) {
            stageToolbar.removeItem(at:index)
        }
        // The preferred action goes last so it sits at the trailing edge, beside the inspector button.
        stageCommands=stageCommands.filter{!$0.primary}+stageCommands.filter{$0.primary}
        // Commands stay over the page: they go before the separator that marks where the inspector begins.
        let end=stageToolbar.items.firstIndex{$0.itemIdentifier == .inspectorTrackingSeparator || $0.itemIdentifier==ContextInspector.toolbarID} ?? stageToolbar.items.count
        for index in stageCommands.indices {stageToolbar.insertItem(withItemIdentifier:.init(Self.commandPrefix+String(index)),at:end+index)}
    }
    /// On a page with an inspector, a separator marks where the inspector begins: commands stay over the page and
    /// the inspector button sits over the inspector's far edge. Other pages have neither, so commands reach the
    /// window's edge.
    private func alignToolbar(toInspector present:Bool){
        if let at=stageToolbar.items.firstIndex(where:{$0.itemIdentifier == .inspectorTrackingSeparator}) {
            if stageToolbar.items.indices.contains(at+1),stageToolbar.items[at+1].itemIdentifier == .flexibleSpace {stageToolbar.removeItem(at:at+1)}
            stageToolbar.removeItem(at:at)
        }
        guard present,let button=stageToolbar.items.firstIndex(where:{$0.itemIdentifier==ContextInspector.toolbarID}) else{return}
        stageToolbar.insertItem(withItemIdentifier:.flexibleSpace,at:button)
        stageToolbar.insertItem(withItemIdentifier:.inspectorTrackingSeparator,at:button)
    }
    /// A page can enable or disable its command after it is shown, so the toolbar follows the button.
    @objc func validateToolbarItem(_ item:NSToolbarItem)->Bool {
        guard item.action == #selector(runStageCommand(_:)) else{return true}
        return stageCommands.indices.contains(item.tag) && stageCommands[item.tag].button.isEnabled
    }
    @objc private func runStageCommand(_ sender:Any){
        let all=stageCommands.map(\.button)+menuOnlyCommands.map(\.button)
        guard let index=(sender as? NSToolbarItem)?.tag ?? (sender as? NSMenuItem)?.tag,all.indices.contains(index) else{return}
        let button=all[index]
        if button.isEnabled {_=button.sendAction(button.action,to:button.target)}
    }
    @objc private func runDetachedCommand(_ item:NSMenuItem){if let button=item.representedObject as? NSButton,button.isEnabled {_=button.sendAction(button.action,to:button.target)}}
    @objc private func goToStage(_ sender:NSMenuItem){navigate(to:sender.tag)}
    @objc private func toggleProjectInspector(){projectInspector.togglePane()}
    @objc private func toggleWorkflowSidebar(){workspace.toggleSidebar(nil)}
    @objc private func toggleProfileList(){profileList.animator().isCollapsed.toggle()}
    func validateMenuItem(_ item:NSMenuItem)->Bool {
        if item.action == #selector(runStageCommand(_:)){
            let all=stageCommands.map(\.button)+menuOnlyCommands.map(\.button)
            return all.indices.contains(item.tag) && all[item.tag].isEnabled && commandWindow===window && window.attachedSheet==nil
        }
        if item.action == #selector(goBackInInspection){return activeStage==inspectionIndex && hosted?.canGoBack==true && commandWindow===window && window.attachedSheet==nil}
        if item.action == #selector(goToStage){
            item.state=item.tag==activeStage ? .on:.off
            // Every page opens with or without a project, so none is turned off for want of one.
            return commandWindow===window && window.attachedSheet==nil
        }
        if item.action == #selector(toggleWorkflowSidebar){
            item.title=workspace.splitViewItems[0].isCollapsed ? "Show Sidebar":"Hide Sidebar"
            return commandWindow===window && window.attachedSheet==nil
        }
        if item.action == #selector(toggleProfileList){
            let attached=workspace.splitViewItems.contains(profileList)
            item.title=attached && !profileList.isCollapsed ? "Hide Profile List":"Show Profile List"
            return attached && commandWindow===window && window.attachedSheet==nil
        }
        if item.action == #selector(toggleProjectInspector){
            let attached=workspace.splitViewItems.contains(projectInspector.item)
            item.title=attached && !projectInspector.item.isCollapsed ? "Hide Inspector":"Show Inspector"
            return attached && commandWindow===window && window.attachedSheet==nil
        }
        if item.action == #selector(findProject){
            let inConcepts=concepts.map{$0.window===commandWindow}==true
            item.title=inConcepts ? "Find in Concepts":"Find Project"
            return inConcepts || commandWindow===window && window.attachedSheet==nil && projectSearch.window===window
        }
        if item.action == #selector(exportProjectFolder){return filedProject != nil && commandWindow===window && window.attachedSheet==nil}
        if item.action == #selector(closeProject){return currentProjectID != nil && commandWindow===window && window.attachedSheet==nil}
        if item.action == #selector(keepWorkAsProject) || item.action == #selector(discardUnfiledWork){
            let loose=project?.unfiled==true ? project:unfiledWork
            return loose.map(hasWork)==true && commandWindow===window && window.attachedSheet==nil
        }
        if item.action == #selector(addImportedFiles){return frontInspector?.canAddImport==true}
        if item.action == #selector(importInContext){
            item.title=frontInspector?.contextImport?.title ?? (commandWindow===window ? stageImport:.projectFiles).rawValue
            return (commandWindow===window || frontInspector != nil) && commandWindow?.attachedSheet==nil
        }
        if item.action == #selector(loadWorkflowTarget){
            return commandWindow===window && window.attachedSheet==nil
        }
        return window.attachedSheet == nil
    }
    private func restoreWorkspaceFrame(){
        if let saved=setupDefaults.string(forKey:"workspace.frame"){
            var frame=NSRectFromString(saved)
            let title=NSRect(x:frame.midX-36,y:frame.maxY-20,width:72,height:20)
            if let screen=NSScreen.screens.first(where:{$0.visibleFrame.contains(title)}),frame.width>=780,frame.height>=590 {
                let visible=screen.visibleFrame
                frame.size.width=min(frame.width,visible.width);frame.size.height=min(frame.height,visible.height)
                frame.origin.x=min(max(frame.minX,visible.minX),visible.maxX-frame.width)
                frame.origin.y=min(max(frame.minY,visible.minY),visible.maxY-frame.height)
                window.setFrame(frame,display:false);return
            }
        }
        window.fitOpeningContent(AppWindowSizing.workspaceContent)
    }
    private func storeWorkspaceFrame(){
        if !window.styleMask.contains(.fullScreen) {setupDefaults.set(NSStringFromRect(window.frame),forKey:"workspace.frame")}
    }
    func windowDidMove(_ notification:Notification){storeWorkspaceFrame()}
    func windowDidResize(_ notification:Notification){storeWorkspaceFrame()}
    func windowDidUpdate(_ notification:Notification){if activeStage==2 {layoutDraft?.windowDidUpdate(notification)}}

    private func navigate(to index:Int,refresh force:Bool=false,opening saved:(project:ProfileProject,scan:ProjectScan?)?=nil){
        guard index != activeStage || force else{return}
        // A scan holds its page: leaving would hide the instrument's instructions from the person holding it.
        if let scan,scan.page.isRunning,index != activeStage || saved != nil {sidebar.select(activeStage);scan.page.askStop();return}
        let arriving=index != activeStage
        // The overview belongs to a project, so with none chosen it asks for one in place. Every other stage is a
        // tool, and opens with or without a project.
        if index==overviewStage && saved==nil && filedProject==nil {
            reloadLibrary()
            if let id=currentProjectID,knownProjects.contains(where:{$0.id==id}) {openProject(id,at:index)}
            else {sidebar.select(activeStage);chooseProject()}
            return
        }
        if index<stages.count && project==nil && saved==nil {openWorkArea(at:index);return}
        if activeStage==inspectionIndex,index != inspectionIndex,let leaving=hosted {
            hosted=nil;leaving.finish()
            // Taken off the page at once: left in place while the next page's inspector opens, the command bar
            // would hold the content wide and the window would grow to fit both.
            showInspectionCommands([]);detailController.view.subviews.forEach{$0.removeFromSuperview()}
        }
        window.makeFirstResponder(nil)
        if !saveProject(){return}
        let readings:ProjectMeasurements?
        // Resolve the saved stage's inputs before replacing the project and its editors.
        let missing=(3...6).contains(index) && chosenChartMissing((saved?.project ?? project)!)
        do{readings=(3...6).contains(index) && !missing ? try projectMeasurements((saved?.project ?? project)!) : nil}
        catch{sidebar.select(activeStage);reportProjectError(error);return}
        // Past the last point the move can be called off. Readings stay on the Spot Read page; the instrument is
        // released for whatever page comes next.
        if activeStage==spotIndex,index != spotIndex {spotRead.endSession()}
        if let saved {restoreProjectState(saved.project,scan:saved.scan)}
        if index==stages.count {project=nil;pendingProjectSave?.cancel()}
        // Work that is not in a project returns to the tool last used. A project opens at its overview, so it
        // keeps no place of its own.
        else if project?.unfiled==true,index<stages.count,index != overviewStage,project?.stage != index {project?.stage=index}
        var content:NSView;let toolbar:NSToolbar, subtitle:String
        let charts=(index==1 || index==2) ? designSources(for:project!) : []
        // Until the work holds a chart of its own (generated or imported), these pages open on the draft: a
        // verification, diagnostic or wanted-color chart is not what they design.
        let drafting=draftingTarget ?? !charts.contains{chartPurpose($0)==nil}
        let sources=drafting ? []:charts
        collectingCommands=[];menuOnlyCommands=[]
        switch index {
        case stages.count:
            content=homeView();toolbar=stageToolbar;subtitle=""
            // For ten seconds after a project goes to the Trash, the toolbar offers to put it back, on the first-run
            // page too when it was the last project.
            if let trashed=trashedProject {
                let undo=NSButton(title:"Undo Delete",target:self,action:#selector(undoDeleteProject));undo.toolTip="Put “\(trashed.title)” back from the Trash"
                _=toolbarCommand(undo,"Undo Delete")
            }
        case spotIndex:
            if arriving {spotRead.listSources()}
            for command in spotRead.commands {_=toolbarCommand(command.button,command.title,primary:command.primary)}
            menuOnlyCommands=spotRead.menuCommands
            content=spotRead.view;toolbar=stageToolbar;subtitle=spotRead.subtitle
        case inspectionIndex:
            content=hosted.map(inspectionPage) ?? NSView();toolbar=stageToolbar;subtitle=""
            inspectionBack.isEnabled=hosted?.canGoBack ?? false
            _=toolbarCommand(inspectionBack,"Back")
            _=toolbarCommand(inspectionDone,"Done",primary:true)
        // The project's Compare profiles stage is the Profiles page itself, opened on that project's revisions.
        case profilesIndex,8:
            profileBrowser.proofSession={[weak self] files in
                guard let self else{throw WorkError("The workspace is closing.")}
                // One project's revisions are proofed on that project's record, so a chart made from the proof
                // joins the project and the project's readings are there to check a transition against.
                let known=files.compactMap(self.revision(at:))
                if known.count==files.count,Set(known.map(\.project.id)).count==1 {
                    return try self.revisionWork(known[0].project,known.map(\.revision),mode:"Proof",data:nil,shown:false)
                }
                return try self.inspector(try OpenWork.open(files),shown:false)
            }
            // A project's revision is checked with what the project knows about its readings; any other profile
            // against whatever readings are chosen for it.
            profileBrowser.readingsSession={[weak self] chosen in
                guard let self else{throw WorkError("The workspace is closing.")}
                if let one=self.oneProject(chosen),let data=try self.projectMeasurements(one.project) {
                    let keeper=try self.revisionWork(one.project,one.revisions,mode:"Check",data:data,shown:false)
                    keeper.kept=true;return keeper
                }
                var work=OpenWork(record:WorkRecord(name:chosen.map(\.name).joined(separator:" + ")))
                for entry in chosen {
                    let id=entry.occurrence.flatMap{work.urls[$0]==nil ? $0:nil} ?? UUID()
                    let file=WorkFile(id:id,path:entry.url.lastPathComponent,digest:entry.digest)
                    work.record.files.append(file);work.urls[id]=entry.url
                    if let basis=entry.basis {
                        if work.record.profileBases==nil{work.record.profileBases=[:]}
                        work.record.profileBases?[file.id.uuidString]=basis
                    }
                }
                work.record.a=work.record.files.first?.id;work.record.b=work.record.files.dropFirst().first?.id;work.record.mode="Check"
                return try self.inspector(work,shown:false)
            }
            // Every route that changes which readings a project uses writes its choice or adds readings, so a
            // revision's check is made again when either differs from the one on show.
            profileBrowser.readingsBasis={[weak self] chosen in
                guard let p=self?.oneProject(chosen)?.project else{return ""}
                return [p.id.uuidString,p.activeTarget ?? "",(p.measurementSelection ?? [:]).sorted{$0.key<$1.key}.map{$0.key+"="+$0.value}.joined(separator:","),
                        String(p.extraReadings?.count ?? 0),String(p.chart?.sessions.count ?? 0)].joined(separator:"|")
            }
            profileBrowser.selectionChanged={[weak self] in
                guard let self else{return}
                if !self.projectInspector.item.isCollapsed {self.projectInspector.refresh()}
            }
            // A verification run lists the system's profiles only; the signed-in user's own folder stays unread.
            profileBrowser.show(catalogProfiles(),folders:testRun ? Array(ProfileCatalog.colorSyncFolders.prefix(1)):ProfileCatalog.colorSyncFolders)
            content=profileBrowser.view;toolbar=stageToolbar;subtitle="Inspect"
            _=toolbarCommand(importButton(.projectFiles),"Import…")
        case 0:
            content=printerSetup.view;toolbar=stageToolbar;subtitle="Print condition"
            if let next=printerSetup.continueButton {next.isHidden=toolbarCommand(next,"Continue",primary:true)==nil}
        case 1 where !sources.isEmpty,2 where !sources.isEmpty:
            content=importedDesignStage(sources,layout:index==2);toolbar=stageToolbar;subtitle="Imported target"
            _=toolbarCommand(WorkButton("New Target Draft"){[weak self] in self?.showDraft(true)},"New Target Draft")
        case 1:
            content=plannerContent;toolbar=stageToolbar;subtitle="Recipe preview"
            if !charts.isEmpty {_=toolbarCommand(WorkButton("Saved Charts"){[weak self] in self?.showDraft(false)},"Saved Charts")}
        case 2:
            let layout=openLayoutDraft()
            content=layout.shell;toolbar=layout.toolbar;subtitle="Physical chart preview"
            // The layout's own toolbar holds Generate Targets…, so the Actions menu lists it here.
            menuOnlyCommands=[(menuGenerate,"Generate Targets…"),(WorkButton("Choose Curve…"){layout.selectCalibration()},"Choose Curve…")]
            if !charts.isEmpty {menuOnlyCommands.append((WorkButton("Saved Charts"){[weak self] in self?.showDraft(false)},"Saved Charts"))}
        case 3...6 where missing:
            let left=designSources(for:project!)
            if left.isEmpty {content=targetNeeded(project!,on:index,missing:true)}
            else{
                let list=StageChecklist()
                list.add("Target",met:false,missingChart+" Choose one of the charts it holds.",control:targetPicker(left,choosing:true))
                content=list
            }
            toolbar=stageToolbar;subtitle="Chosen chart missing"
        case 3 where readings?.target==nil:
            content=targetNeeded(project!,on:index);toolbar=stageToolbar;subtitle="No target yet"
        case 3:
            let p=project!,design=activeDesign(p)
            let editor=PrintJobEditor.makeView(target:readings!.target!,condition:p.condition,jobs:p.printJobs ?? [],rasterURLs:design?.pages ?? []){[weak self] job in
                guard let self,var current=self.project,current.id==p.id else{throw WorkError("Open the project for this print job.")}
                var jobs=current.printJobs ?? []
                if let index=jobs.firstIndex(where:{$0.id==job.id}) {jobs[index]=job}else{jobs.append(job)}
                current.printJobs=jobs;current.modified=Date();try self.writeProject(current);self.project=current
            }
            let group=stack([],spacing:6)
            if let picker=targetPicker(designSources(for:p)){group.addArrangedSubview(picker)}
            group.addArrangedSubview(editor);stretch(editor,group)
            content=group;toolbar=stageToolbar;subtitle="Physical print record"
        case 4 where readings != nil:
            content=chartReview(project!,data:readings!);toolbar=stageToolbar
            subtitle=scan.flatMap{$0.project==project!.id ? $0.page.subtitle:nil} ?? "Chart measurements"
        case 4:
            measurement.prepare(patches,selection:selected)
            // With no target the page is a demonstration: its readings come from the planned recipes, and say so.
            let notice=NSTextField(wrappingLabelWithString:"The readings below are calculated from the planned recipes, to show how this page works. They are not measurements, and no profile can be built from them.")
            notice.font = .preferredFont(forTextStyle:.callout)
            let needed=targetNeeded(project!,on:index,importing:false),demonstration=stack([notice,needed,measurement.view],spacing:12)
            demonstration.edgeInsets = .init(top:8,left:0,bottom:0,right:0)
            for inset in [notice,needed] as [NSView] {inset.leadingAnchor.constraint(equalTo:demonstration.leadingAnchor,constant:20).isActive=true}
            notice.widthAnchor.constraint(lessThanOrEqualToConstant:560).isActive=true
            stretch(measurement.view,demonstration)
            content=demonstration;toolbar=stageToolbar;subtitle="Demonstration · no target yet"
            for command in measurement.commands {command.button.isHidden=toolbarCommand(command.button,command.title)==nil}
        case 5:
            content=revisionView(project!,data:readings);toolbar=stageToolbar;subtitle="ICC revisions"
        case 6 where readings != nil || project?.revisions.isEmpty==false:
            content=projectCheck(project!,data:readings);toolbar=stageToolbar;subtitle="Check against measured device recipes"
        case 6 where project?.chart != nil || keptEntries().contains(where:{$0.1.project==projectID}):
            content=importedStage(project!);toolbar=stageToolbar;subtitle="Profile and measurement inputs"
        case 7:
            content=refineStage(project!);toolbar=stageToolbar;subtitle="Add patches by region"
        case overviewStage:
            let p=project!,found=overviewFacts(p)
            overviewSteps=found.stages
            let page=ProjectOverviewPage(found){[weak self] goal in
                // The page is rebuilt once the menu that chose the goal has closed.
                DispatchQueue.main.async {
                    guard let self,self.project?.id==p.id else{return}
                    self.project?.goal=goal;self.navigate(to:self.overviewStage,refresh:true)
                }
            } open:{[weak self] step in
                if let stage=step.stage {self?.navigate(to:stage)} else {self?.importRevision()}
            }
            overview=page
            _=toolbarCommand(NSButton(title:"Close Project",target:self,action:#selector(closeProject)),"Close Project")
            _=toolbarCommand(NSButton(title:"Rename project…",target:self,action:#selector(renameProject)),"Rename…")
            _=toolbarCommand(NSButton(title:"Export project folder…",target:self,action:#selector(exportProjectFolder)),"Export Folder…")
            _=toolbarCommand(NSButton(title:"Duplicate Project",target:self,action:#selector(duplicateCurrentProject)),"Duplicate Project")
            _=toolbarCommand(NSButton(title:"Show in Library",target:self,action:#selector(showCurrentProjectInLibrary)),"Show in Library")

            if p.revisions.count>1 {_=toolbarCommand(WorkButton("Compare Revisions"){[weak self] in self?.navigate(to:8)},"Compare Revisions")}
            content=page.view;toolbar=stageToolbar;subtitle="Overview"
        case printersIndex,papersIndex:
            content=setupRecordsPage(index==printersIndex ? .printer:.paper);toolbar=stageToolbar;subtitle=""
        // The one page left is Validate with nothing to check: every other index has its case above.
        default:
            let training=(measurement.readings.isEmpty ? patches:measurement.readings).filter{$0.kind != "Validation" && $0.originalSlot==nil}
            if validation?.training.map(\.rgb) != training.map(\.rgb) {
                validation=ValidationDemo(training:training);validation!.chooser.selectedSegment=project?.scenario ?? 0;validation!.refresh()
            }
            let imports=stack([toolbarCommand(importButton(.measurements),"Import…"),toolbarCommand(importButton(.revision),"Import ICC…")].compactMap{$0},horizontal:true)
            imports.edgeInsets = .init(top:0,left:20,bottom:0,right:0)
            let needed=StageChecklist()
            needed.add("Profile",met:false,"Validate sends each measured patch’s printer RGB through a profile and compares the prediction with the reading. Import ICC… adds a profile; Build profile makes one from readings.")
            needed.add("Readings",met:false,"The measured patches of a printed chart. Import… takes them from a TI3 file; Measure & review reads a chart with an instrument.")
            needed.conclude("The measurements shown below are an example. They are not from this work.")
            let page=stack([imports,needed,validation!.scroll],spacing:12)
            needed.leadingAnchor.constraint(equalTo:page.leadingAnchor,constant:20).isActive=true
            stretch(validation!.scroll,page)
            content=page;toolbar=stageToolbar;subtitle="Example data"
        }
        if !showsProfiles(activeStage),activeStage != inspectionIndex,workspace.splitViewItems.contains(projectInspector.item){projectInspectorOpen = !projectInspector.item.isCollapsed}
        let hasInspector=showsProfiles(index) || index==inspectionIndex || (project != nil && (index==5 || ([4,6].contains(index) && readings != nil)))
        if hasInspector {
            if !workspace.splitViewItems.contains(projectInspector.item){workspace.addSplitViewItem(projectInspector.item)}
            if showsProfiles(index) {
                // The inspector describes the profiles chosen in the list, so it opens with the page.
                projectInspector.populate={[weak self] pane,files in self?.profileBrowser.inspect(pane,files:files)}
            }else if index==inspectionIndex {
                // The hosted inspection fills the inspector itself, set when it moved into this window.
            }else if let p=project {
                projectInspector.populate={[weak self] pane,files in self?.projectDetails(p,readings:readings,pane:pane,files:files)}
            }
            projectInspector.setTabs(showsProfiles(index) ? ["Compare","Details"]:["Summary","Files"])
            projectInspector.item.isCollapsed = !showsProfiles(index) && !projectInspectorOpen
            if !projectInspector.item.isCollapsed{projectInspector.refresh()}
        }else if workspace.splitViewItems.contains(projectInspector.item){
            workspace.removeSplitViewItem(projectInspector.item)
        }
        if showsProfiles(index) {
            if !workspace.splitViewItems.contains(profileList){workspace.insertSplitViewItem(profileList,at:1)}
        }else if workspace.splitViewItems.contains(profileList){
            workspace.removeSplitViewItem(profileList)
        }
        // For ten seconds after work is added to a project, every page's toolbar offers to take it out again.
        if addedWork != nil {_=toolbarCommand(NSButton(title:"Undo Add to Project",target:self,action:#selector(undoAddWork)),"Undo Add to Project")}
        stageCommands=collectingCommands ?? [];collectingCommands=nil
        // These stages open with little on the page, so say what the stage is for.
        if project != nil,(6...7).contains(index) {
            let text=NSTextField(wrappingLabelWithString:stages[index].1),page=NSView(),body=content
            text.font = .preferredFont(forTextStyle:.body);text.textColor = .secondaryLabelColor
            text.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
            // Validate's one-line purpose does not say how it checks, so the method is a click away.
            let intro=stack(index==6 ? [text,SettingInfoButton(.validate,"how Validate checks a profile")]:[text],horizontal:true,spacing:6)
            // Over a page that scrolls, which has no height of its own, the line keeps to its text's height.
            intro.setHuggingPriority(.required,for:.vertical)
            for view in [intro,body] {view.removeFromSuperview();view.translatesAutoresizingMaskIntoConstraints=false;page.addSubview(view)}
            NSLayoutConstraint.activate([intro.topAnchor.constraint(equalTo:page.topAnchor),intro.leadingAnchor.constraint(equalTo:page.leadingAnchor,constant:20),
                intro.trailingAnchor.constraint(lessThanOrEqualTo:page.trailingAnchor,constant:-20),intro.widthAnchor.constraint(lessThanOrEqualToConstant:640),
                body.topAnchor.constraint(equalTo:intro.bottomAnchor,constant:10),body.leadingAnchor.constraint(equalTo:page.leadingAnchor),
                body.trailingAnchor.constraint(equalTo:page.trailingAnchor),body.bottomAnchor.constraint(equalTo:page.bottomAnchor)])
            content=page
        }
        let host=detailController.view
        if index != activeStage,!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade=CATransition();fade.type = .fade;fade.duration=0.15
            host.wantsLayer=true;host.layer?.add(fade,forKey:"stage")
        }
        activeStage=index;sidebar.projectTitle=currentProjectTitle;sidebar.select(index);updateProjectFiles()
        host.subviews.forEach{$0.removeFromSuperview()}
        content.removeFromSuperview()
        let stage=hasInspector && index != 4 && !showsProfiles(index) && index != inspectionIndex && !(content is NSScrollView) ? inspectorStageViewport(content):content
        host.addSubview(stage);stage.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([stage.leadingAnchor.constraint(equalTo:host.leadingAnchor),stage.trailingAnchor.constraint(equalTo:host.trailingAnchor),stage.topAnchor.constraint(equalTo:host.safeAreaLayoutGuide.topAnchor,constant:12),stage.bottomAnchor.constraint(equalTo:host.bottomAnchor)])

        window.title=index==stages.count ? "Projects":index==profilesIndex ? "Profiles":index==spotIndex ? "Spot Read":index==printersIndex ? "Printers":index==papersIndex ? "Papers":index==inspectionIndex ? (hosted?.work.record.name ?? "Inspection"):stages[index].0
        if toolbar.displayMode != .iconOnly {toolbar.displayMode = .iconOnly}
        window.subtitle=[index<stages.count ? project.map{$0.unfiled==true ? "No project":$0.title}:nil,subtitle].compactMap{$0}.filter{!$0.isEmpty}.joined(separator:"  ·  ")
        // Reassigning the same toolbar makes AppKit rebuild it, which flickers on every stage change.
        if window.toolbar !== toolbar {window.toolbar=toolbar}
        syncStageCommands()
        stageToolbar.items.first{$0.itemIdentifier==ContextInspector.toolbarID}?.isHidden = !hasInspector
        stageToolbar.items.first{$0.itemIdentifier==Self.profileListItemID}?.isHidden = !showsProfiles(index)
        alignToolbar(toInspector:hasInspector)
        // The Profiles page holds a list, a canvas and an open inspector beside the sidebar; narrower than this it cannot lay out.
        // Spot Read holds a chart, a list of readings and its settings side by side.
        window.minSize=NSSize(width:index==2 ? 920:showsProfiles(index) ? 1040:index==spotIndex ? 960:780,height:index==2 ? 660:index==spotIndex ? 680:590)
        if index==2 && sources.isEmpty {layoutDraft!.present()}
        if index==8,arriving,let p=project {profileBrowser.inspect(p.revisions.suffix(2).map{revisionURL($0,in:p.id)},view:0)}
        if index==1 && sources.isEmpty {
            window.layoutIfNeeded()
            if !placedPlanner {
                plannerPanes.setPosition(plannerPanes.bounds.height*0.60,ofDividerAt:0)
                split.setPosition(split.bounds.width/2,ofDividerAt:0);placedPlanner=true
            }
            refresh()
        }
        if project != nil {saveProject()}
    }
    func toolbarAllowedItemIdentifiers(_ toolbar:NSToolbar)->[NSToolbarItem.Identifier]{
        // The list's button sits with the sidebar's at the leading edge, ahead of the separator that ends that edge.
        [Self.sidebarItemID,Self.profileListItemID,.sidebarTrackingSeparator,.flexibleSpace]+stageCommands.indices.map{.init(Self.commandPrefix+String($0))}+[ContextInspector.toolbarID]
    }
    func toolbarDefaultItemIdentifiers(_ toolbar:NSToolbar)->[NSToolbarItem.Identifier]{toolbarAllowedItemIdentifiers(toolbar)}
    fileprivate static let sidebarItemID=NSToolbarItem.Identifier("workflow-sidebar")
    fileprivate static let profileListItemID=NSToolbarItem.Identifier("profile-list")
    /// The list the Profiles page chooses from: a pane of its own beside the sidebar, so it can be hidden without the inspector.
    private(set) lazy var profileList:NSSplitViewItem={
        let controller=NSViewController();controller.view=profileBrowser.list
        let item=NSSplitViewItem(contentListWithViewController:controller)
        item.minimumThickness=220;item.maximumThickness=340;item.canCollapse=true
        item.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        return item
    }()
    private func profileListToolbarItem()->NSToolbarItem {
        let item=NSToolbarItem(itemIdentifier:Self.profileListItemID)
        item.label="Profile List";item.toolTip="Show or hide the list of profiles"
        item.image=NSImage(systemSymbolName:"list.bullet",accessibilityDescription:item.label)
        item.target=self;item.action=#selector(toggleProfileList)
        return item
    }
    fileprivate func sidebarToolbarItem()->NSToolbarItem {
        let item=NSToolbarItem(itemIdentifier:Self.sidebarItemID)
        item.label="Toggle Sidebar";item.toolTip="Show or hide the workflow sidebar"
        item.image=NSImage(systemSymbolName:"sidebar.left",accessibilityDescription:item.label)
        item.target=workspace;item.action=#selector(NSSplitViewController.toggleSidebar(_:))
        return item
    }
    func toolbar(_ toolbar:NSToolbar,itemForItemIdentifier id:NSToolbarItem.Identifier,willBeInsertedIntoToolbar flag:Bool)->NSToolbarItem? {
        if id.rawValue.hasPrefix(Self.commandPrefix),let index=Int(id.rawValue.dropFirst(Self.commandPrefix.count)),stageCommands.indices.contains(index) {
            let command=stageCommands[index],item=NSToolbarItem(itemIdentifier:id)
            item.label=command.title;item.title=command.title;item.toolTip=command.button.toolTip ?? command.button.title
            item.target=self;item.action=#selector(runStageCommand(_:));item.tag=index
            item.isEnabled=command.button.isEnabled;item.isBordered=true
            if command.primary,#available(macOS 26.0,*) {item.style = .prominent}
            // In a window too narrow for every command, the one to use is the last to go to the overflow menu.
            if command.primary {item.visibilityPriority = .high}
            return item
        }
        return id==Self.sidebarItemID ? sidebarToolbarItem():id==Self.profileListItemID ? profileListToolbarItem():id==ContextInspector.toolbarID ? projectInspector.toolbarItem():nil
    }
    @objc func adjust(){
        let next=min(maxBoundary,Int(slider.doubleValue.rounded()))
        guard next != count else { return }
        patchSource.selectedSegment=1
        let old=patches[selected]
        previousCount=count;count=next;slider.integerValue=count
        rebuildRecipes()
        if old.rgb != patches[selected].rgb { cube.animate(old,patches[selected]) }
        refresh();layoutDraft?.updatePresetLabel()
    }
    @objc func restore(){slider.integerValue=min(referenceBoundary,maxBoundary);adjust()}
    func select(_ i:Int){ guard patches.indices.contains(i) else{return};selected=i;table.selectSourceRow(i);highlight();queueProjectSave() }
    func highlight(){
        guard patches.indices.contains(selected) else{return}
        let p=patches[selected]
        if let source=p.originalSlot {
            summary.stringValue="\(p.id) repeats \(patches[source].id)   ·   RGB \(p.rgb)"
        } else if p.kind=="Validation" {
            summary.stringValue="\(p.id)   ·   Held out for validation   ·   RGB \(p.rgb)"
        } else if activeRole==ledger.count-1,originalSlots.contains(p.slot),let copy=patches.first(where:{$0.originalSlot==p.slot}) {
            summary.stringValue="\(p.id)   ·   Original for \(copy.id)   ·   RGB \(p.rgb)"
        } else if p.kind=="Neutral check" || p.kind=="White, black" {
            summary.stringValue="\(p.id) · \(p.kind) · RGB \(p.rgb)"
        } else {
            let threshold=patchRank(selected,buildCount)-plannerGrays+1
            let inside=recipe(selected,0,buildCount,grays:plannerGrays),face=recipe(selected,buildCount,buildCount,grays:plannerGrays)
            let axis=(0..<3).first {inside.rgb[$0] != face.rgb[$0]}!
            let name=["R","G","B"][axis]
            summary.stringValue="\(p.id) reaches the face at \(threshold) boundary patches   ·   \(name) \(inside.rgb[axis]) → \(face.rgb[axis])"
        }
        let partner=p.originalSlot ?? (originalSlots.contains(selected) ? patches.first(where:{$0.originalSlot==selected})?.slot:nil)
        pairButton.isHidden=partner==nil
        if let slot=partner {pairButton.tag=slot;pairButton.title=(p.originalSlot==nil ? "Show repeat ":"Show original ")+patches[slot].id}
        cube.needsDisplay=true;sheet.reveal(selected);sheet.needsDisplay=true;detail.stringValue="\(patches[selected].id) selected · \(patches[selected].kind)"}
    func refresh(){
        if argyllSpread {
            phaseText.stringValue="\(buildCount) build patches   ·   colors chosen by ArgyllCMS at generation";phaseText.toolTip=nil
        } else {
            var codes=Set<Int>(), cells=Set<Int>()
            for p in patches.prefix(buildCount) {
                let c=p.rgb
                codes.insert(c[0]*65536+c[1]*256+c[2])
                cells.insert((c[0]*6/256)*36+(c[1]*6/256)*6+c[2]*6/256)
            }
            phaseText.stringValue="\(buildCount) build patches   ·   \(codes.count) distinct RGB   ·   \(cells.count)/216 RGB cells"
            phaseText.toolTip="Occupied cells in a 6 × 6 × 6 grid of device RGB."
        }
        allocationButton.toolTip="Edit validation and repeat reserves, inspect coverage, and compare allocations."
        allocationButton.title="Allocation…"

        syncGrayField()
        let groups=argyllSpread ? ["Full spread","Gray axis","White, black","Validation","Repeats"]:Allocation.plannerNames,figures=ledger
        if liveAllocation.names != groups {activeRole=nil}
        for bar in [allocation,liveAllocation] {bar.names=groups;bar.countsOnly=argyllSpread ? [0,1,2]:[];bar.values=figures;bar.reference=argyllSpread ? figures:plannerBaseline;bar.needsDisplay=true}
        if let role=activeRole,figures[role]==0 || liveAllocation.countsOnly.contains(role) {activeRole=nil}
        liveAllocation.updateButtons(selected:activeRole)
        liveAllocation.setAccessibilityValue(zip(figures,groups).map{"\($0) \($1.lowercased())"}.joined(separator:", "))
        coverage.stringValue=argyllSpread ? "Placeholders below · ArgyllCMS chooses the colors":"\(count) boundary   ·   \(maxBoundary-count) interior"
        coverage.toolTip=argyllSpread ? Explorer.placeholderColors:nil
        slider.isEnabled=maxBoundary>0;reset.isEnabled=count != min(maxBoundary,referenceBoundary)
        let previousSelection=selected;table.reloadData();select(previousSelection);queueProjectSave()
    }
    func tableView(_ tableView:NSTableView,sortDescriptorsDidChange old:[NSSortDescriptor]){table.resort()}
    private func recipeText(_ row:Int,_ key:String)->String{
        let p=patches[row]
        switch key {
        case "id":return p.id
        case "kind":return p.originalSlot.map{"Repeat of "+patches[$0].id} ?? p.kind
        case "rgb":return p.rgb.map(String.init).joined(separator:"  ")
        default:return changed(row) ? "Replaced":"—"
        }
    }
    func numberOfRows(in tableView:NSTableView)->Int {patches.count}
    func tableViewSelectionDidChange(_ notification:Notification){if table.selectedRow>=0 {selected=table.selectedSourceRow;highlight()}}
    func tableView(_ tableView:NSTableView,viewFor column:NSTableColumn?,row:Int)->NSView? {
        let row=table.sourceRow(row),p=patches[row],key=column?.identifier.rawValue ?? ""
        let text=recipeText(row,key)
        if key=="swatch-rgb"{return SwatchCell.render(in:tableView,text:"",color:p.color,hint:TableColorSpace.rgb(255).hint,font:.monospacedDigitSystemFont(ofSize:12,weight:.regular))}
        return SwatchCell.render(in:tableView,text:text,color:nil,hint:nil,font:.systemFont(ofSize:12))
    }
    private func verifyRelaunch(){
        precondition(activeStage==stages.count && knownProjects.count==3)
        let frame=NSRectFromString(setupDefaults.string(forKey:"expectedFrame")!)
        precondition(window.frame.equalTo(frame))
        let toggle=window.toolbar!.visibleItems!.first{$0.itemIdentifier==Self.sidebarItemID}!
        let rail=workspace.splitViewItems[0],wasCollapsed=rail.isCollapsed
        for expected in [!wasCollapsed,wasCollapsed] {
            NSAnimationContext.runAnimationGroup{context in
                context.duration=0
                precondition(NSApp.sendAction(toggle.action!,to:toggle.target,from:toggle))
            }
            precondition(rail.isCollapsed==expected)
        }
        var disposable=ProfileProject(id:UUID());disposable.name="Library deletion fixture"
        try! writeProject(disposable)
        var linked=try! OpenWork.open([directory(disposable.id).appendingPathComponent("project.json")])
        linked.record.project=disposable.id
        try! FileManager.default.createDirectory(at:keptRoot,withIntermediateDirectories:true)
        for name in ["First import","Second import"] {
            linked.record.name=name
            try! linked.keep(to:keptRoot.appendingPathComponent(UUID().uuidString+".lightpresswork"),staging:keptRoot.appendingPathComponent(".stage"),progress:Progress())
        }
        openProject(disposable.id)
        let choices=sidebarFiles.arrangedSubviews.first as! NSPopUpButton
        precondition(choices.itemArray.dropFirst().map(\.title)==["First import","Second import"])
        navigate(to:stages.count);window.layoutIfNeeded()
        precondition(descendants(detailController.view,WorkGrid.self).isEmpty)
        let row=projectList.rows.firstIndex{$0.id==disposable.id}!,table=projectList.table
        table.scrollRowToVisible(row);window.layoutIfNeeded()
        let centers=table.tableColumns.indices.map{column->CGFloat in
            let cell=table.view(atColumn:column,row:row,makeIfNecessary:true) as! NSTableCellView
            cell.layoutSubtreeIfNeeded()
            let view=cell.subviews.first!
            if table.tableColumns[column].identifier.rawValue=="delete" {
                precondition(abs(view.frame.maxX-cell.bounds.maxX)<=1,"Trash button must align with the trailing edge")
            }
            return view.convert(view.bounds,to:table).midY
        }
        precondition(centers.max()!-centers.min()!<=2,"Project labels, revisions and delete must share the row center")
        let clip=projectList.scroll.contentView
        let deleteColumn=table.column(withIdentifier:.init("delete"))
        var gaps=[CGFloat]()
        for width in [window.minSize.width,CGFloat(1600),CGFloat(1024),frame.width] {
            window.setFrame(NSRect(x:frame.minX,y:frame.minY,width:width,height:frame.height),display:true)
            window.layoutIfNeeded()
            let cell=table.view(atColumn:deleteColumn,row:row,makeIfNecessary:true)!
            cell.layoutSubtreeIfNeeded()
            let button=cell.subviews.first as! NSButton
            let columnWidth=table.rect(ofColumn:deleteColumn).width
            print("Trash column width \(columnWidth), symbol width \(button.image!.size.width)")
            precondition(columnWidth-button.image!.size.width>=16,"Trash symbol must keep clear of the row's selection edge")
            let gap=clip.bounds.maxX-button.convert(button.bounds,to:clip).maxX
            print("Library width \(width), viewport \(clip.bounds.width), trash inset \(gap)")
            gaps.append(gap)
        }
        precondition(gaps.allSatisfy{abs($0)<=1},"Trash must meet the visible right edge during resize")
        let projectSort=table.tableColumns[0].sortDescriptorPrototype!
        table.sortDescriptors=[projectSort];table.selectSourceRow(row)
        precondition(projectList.rows[table.selectedSourceRow].id==disposable.id)
        let selectedName=table.view(atColumn:0,row:table.selectedRow,makeIfNecessary:true) as? NSTableCellView
        precondition(selectedName?.textField?.stringValue==disposable.title)
        table.sortDescriptors=[]
        let trash=try! trashProject(disposable.id)!
        precondition(!projectList.rows.contains{$0.id==disposable.id} && knownProjects.count==3)
        let imports=descendants(detailController.view,WorkGrid.self).first!
        precondition(imports.table.accessibilityLabel()=="Unassigned imports" && imports.rows==[["First import","1"],["Second import","1"]])
        print("Verified multiple linked imports, an empty Projects import section, and recovery as unassigned after project removal.")
        try! FileManager.default.moveItem(at:trash as URL,to:verificationDirectory!.appendingPathComponent("Trashed verification project"))
        print("Verified Library row alignment and recoverable project deletion.")
        let finished=knownProjects.first(where:{$0.completed})!
        projectList.overview?(finished.id)
        precondition(activeStage==overviewStage && projectID==finished.id && finished.revisions.count==2,"After a relaunch the project opens at its overview with its revisions")
        navigate(to:4)
        precondition(activeStage==4 && !measurement.readings.isEmpty,"Its readings are there when Measure & review is opened")
        showSettings()
        // Sent to the window itself: with the run in the background there is no key window for a nil target to find.
        precondition(NSApp.sendAction(#selector(NSWindow.performClose(_:)),to:settingsWindow,from:nil),"Close Window reaches the Settings window")
        precondition(settingsWindow?.isVisible==false && window.isVisible,"Close Window closes Settings and leaves the workspace open")
        print("Verified workspace frame, the Projects page, a project reopened with its readings, ICC history and Close Window on relaunch.")
        NSApp.terminate(nil)
    }

    private func verifyAuxiliaryWindowSizing(_ fixture:ProfileProject)throws {
        showSettings()
        guard let settings=settingsWindow,let host=settings.contentView else{throw WorkError("Settings did not open.")}
        settings.layoutIfNeeded()
        let note=descendants(host,NSTextField.self).first{$0.stringValue.hasPrefix("Compare the number 1")}
        let cards=descendants(host,NSButton.self).filter{$0.image != nil && $0.imagePosition == .imageOnly}
        guard let note,cards.count==3,
              (cards+qualityButtons).allSatisfy({host.bounds.contains($0.convert($0.bounds,to:host))}),
              host.bounds.contains(note.convert(note.bounds,to:host)),note.bounds.height>=note.fittingSize.height-1
        else{throw WorkError("A preview card, its selection or the explanatory text was clipped in Settings.")}
        guard let tabs=settings.contentViewController as? NSTabViewController,tabs.tabViewItems.map(\.label)==["Preview","Measuring","ArgyllCMS"] else{throw WorkError("Settings is missing its Preview, Measuring or ArgyllCMS pane.")}
        if let root=verificationDirectory {
            try verifyArgyllLookup(in:root)
            let missing=root.appendingPathComponent("Absent tools").path
            appPreferences.set(missing,forKey:ArgyllInstallation.preference)
            guard let setup=NSApp.helpMenu?.item(withTitle:"Set Up ArgyllCMS…"),let action=setup.action,
                  NSApp.sendAction(action,to:setup.target,from:setup),tabs.selectedTabViewItemIndex==2 else{throw WorkError("Help did not open ArgyllCMS setup.")}
            settings.layoutIfNeeded()
            let panel=tabs.tabViewItems[2].viewController!.view,buttons=descendants(panel,NSButton.self)
            let local=ArgyllInstallation.current(),fields=descendants(panel,NSTextField.self)
            let visibleButtons=Set(buttons.filter{panel.bounds.contains($0.convert($0.bounds,to:panel))}.map(\.title))
            guard let detail=fields.first(where:{$0.stringValue.contains(missing)}),
                  local.directory.map({detail.stringValue.contains("Using "+$0.path)}) ?? fields.contains(where:{$0.stringValue=="ArgyllCMS tools not found"}),
                  fields.contains(where:{$0.stringValue.contains(ArgyllInstallation.credit) && $0.stringValue.contains(ArgyllInstallation.thanks)}),
                  ["Download ArgyllCMS…","Installation Guide…","Donate to ArgyllCMS…"].allSatisfy(visibleButtons.contains),
                  let automatic=buttons.first(where:{$0.title=="Use Automatic Search"}),automatic.isEnabled else{throw WorkError("Missing installation instructions or setup controls.")}
            automatic.performClick(nil)
            guard appPreferences.string(forKey:ArgyllInstallation.preference)==nil else{throw WorkError("Automatic search did not clear the missing installation.")}
            print("Verified ArgyllCMS setup credit, visible download, installation and donation controls, and recovery from a stale folder.")
        }
        tabs.selectedTabViewItemIndex=1;settings.layoutIfNeeded()
        guard let pane=settings.contentView,scanRetryMenus.count==3,scanRetryMenus.allSatisfy({pane.bounds.contains($0.convert($0.bounds,to:pane)) && $0.numberOfItems==4}),
              descendants(pane,NSTextField.self).filter({!$0.stringValue.isEmpty}).allSatisfy({pane.bounds.contains($0.convert($0.bounds,to:pane))})
        else{throw WorkError("The Measuring pane's choices or its explanation were clipped in Settings.")}
        guard !descendants(pane,NSTextField.self).contains(where:{$0.stringValue.contains("cannot be saved to a project")}) else{
            throw WorkError("The Measuring pane should say a stand-in's chart scan is kept with the project and marked, not that its readings cannot be saved to a project.")
        }
        guard scanPolicy==ScanRetryPolicy(misread:3,wrongStrip:0,unexpected:0),scanRetryMenus.map(\.indexOfSelectedItem)==[3,0,0] else{throw WorkError("Measuring should open retrying misreads and asking about the rest.")}
        scanRetryMenus[1].selectItem(at:2);_=scanRetryMenus[1].sendAction(scanRetryMenus[1].action,to:scanRetryMenus[1].target)
        scanRetryMenus[0].selectItem(at:0);_=scanRetryMenus[0].sendAction(scanRetryMenus[0].action,to:scanRetryMenus[0].target)
        guard scanPolicy==ScanRetryPolicy(misread:0,wrongStrip:2,unexpected:0) else{throw WorkError("A Measuring choice was not kept.")}
        guard simulatedInstrument==nil,simulationMenu.indexOfSelectedItem==0,simulationMenu.numberOfItems==SimulatedInstrument.all.count+2,SimulatedInstrument.all.count==14,
              pane.bounds.contains(simulationMenu.convert(simulationMenu.bounds,to:pane)) else{throw WorkError("Measuring should open with no simulated instrument and offer all fourteen.")}
        simulationMenu.selectItem(withTitle:"X-Rite DTP41");_=simulationMenu.sendAction(simulationMenu.action,to:simulationMenu.target)
        guard simulatedInstrument?.id=="dtp41",spotRead.simulated?.id=="dtp41",spotRead.subtitle=="Simulated instrument, not connected" else{throw WorkError("A simulated instrument chosen in Settings did not reach the measuring pages.")}
        simulationMenu.selectItem(at:0);_=simulationMenu.sendAction(simulationMenu.action,to:simulationMenu.target)
        guard simulatedInstrument==nil,spotRead.simulated==nil,spotRead.notice.isHidden else{throw WorkError("Turning the simulated instrument off left it on.")}
        guard pane.bounds.contains(portMenu.convert(portMenu.bounds,to:pane)) else{throw WorkError("The Instrument port pop-up was clipped in Settings.")}
        guard instrumentPort==nil,portMenu.indexOfSelectedItem==0,portMenu.titleOfSelectedItem=="First listed" else{throw WorkError("Instrument port should open on First listed with nothing stored, got \(portMenu.titleOfSelectedItem ?? "nothing").")}
        if portMenu.numberOfItems>1,let listed=portMenu.item(at:1)?.title {
            portMenu.selectItem(at:1);_=portMenu.sendAction(portMenu.action,to:portMenu.target)
            guard instrumentPort==listed else{throw WorkError("Choosing the port \(listed) should store its text, got \(instrumentPort ?? "nothing").")}
        }
        portMenu.selectItem(at:0);_=portMenu.sendAction(portMenu.action,to:portMenu.target)
        guard instrumentPort==nil else{throw WorkError("Choosing First listed should remove the stored port, got \(instrumentPort ?? "nothing").")}
        tabs.selectedTabViewItemIndex=0
        settings.close();window.makeKeyAndOrderFront(nil)

        for count in [2,36] {
            var project=fixture
            project.revisions=(1...count).map{i in
                ProjectRevision(id:UUID(),name:"Long printer and paper reference with revision \(i) and complete filename.icc",added:Date())
            }
            inspectRevisions(project)
            guard let sheet=window.attachedSheet,let root=sheet.contentView,
                  let list=descendants(root,NSScrollView.self).first,let doc=list.documentView,
                  let done=descendants(root,NSButton.self).first(where:{$0.title=="Done"})
            else{throw WorkError("ICC revision history did not present its list and Done button.")}
            sheet.layoutIfNeeded()
            let rows=descendants(doc,NSButton.self).filter{$0.title=="Inspect profile"}
            guard rows.count==count,let last=rows.last,
                  root.bounds.contains(done.convert(done.bounds,to:root)) else{throw WorkError("ICC revision history clipped its footer.")}
            let names=rows.map{$0.accessibilityLabel() ?? ""}
            if let plain=names.first(where:{!$0.hasPrefix("Inspect profile")}) {
                throw WorkError("Each Inspect profile button should be named starting with Inspect profile, got \"\(plain)\".")
            }
            guard Set(names).count==count else{throw WorkError("Each of the \(count) Inspect profile buttons should have its own name, got \(Set(names).count) distinct: \(names).")}
            if count==2 && list.documentVisibleRect.height+1<doc.bounds.height {
                throw WorkError("Short ICC revision history needs scrolling: \(doc.bounds) in \(list.documentVisibleRect).")
            }
            last.scrollToVisible(last.bounds)
            guard list.documentVisibleRect.insetBy(dx:-1,dy:-1).contains(last.convert(last.bounds,to:doc)) else {
                throw WorkError("The last ICC revision is unreachable.")
            }
            window.endSheet(sheet)
        }
        print("Verified the Settings preview cards and text, plus short and long ICC revision histories with reachable actions.")
    }

    private func verifyWindows() throws {
        guard let output=verificationDirectory else{throw WorkError("Window verification requires a temporary Library.")}
        if let screen=window.screen {
            let saved=window.frame,visible=screen.visibleFrame
            setupDefaults.removeObject(forKey:"workspace.frame");restoreWorkspaceFrame()
            let expected=AppWindowSizing.frame(for:window.frameRect(forContentRect:NSRect(origin:.zero,size:AppWindowSizing.workspaceContent)).size,within:visible)
            guard window.frame.size==expected.size,visible.contains(window.frame) else{throw WorkError("The new workspace did not open at its screen-fitted design size.")}
            let fresh=window.frame.size
            var oversized=visible;oversized.size.width+=400;oversized.origin.x-=200
            setupDefaults.set(NSStringFromRect(oversized),forKey:"workspace.frame");restoreWorkspaceFrame()
            guard visible.contains(window.frame) else{throw WorkError("The restored workspace extended off the current display.")}
            let chosen=saved.insetBy(dx:min(42,max(0,(saved.width-780)/2)),dy:min(29,max(0,(saved.height-590)/2)))
            setupDefaults.set(NSStringFromRect(chosen),forKey:"workspace.frame");restoreWorkspaceFrame()
            guard window.frame==chosen else{throw WorkError("The operator’s saved workspace frame changed.")}
            setupDefaults.set(NSStringFromRect(saved),forKey:"workspace.frame");restoreWorkspaceFrame()
            print("Verified the fresh workspace frame \(fresh), user-sized restoration, and fitting an oversized saved frame to its display.")
        }
        newSetup()
        guard let fixture=project else{throw WorkError("Window verification could not open its test project.")}
        defer{navigate(to:stages.count);try? FileManager.default.removeItem(at:directory(fixture.id))}
        try verifyAuxiliaryWindowSizing(fixture)
        navigate(to:5)
        guard let history=detailController.view.subviews.first as? NSScrollView,history.enclosingScrollView==nil else{
            throw WorkError("ICC revision history should own the Build profile scroll area.")
        }
        navigate(to:8)
        try verifyWindowSizing(workspace:window,library:output){revisions in
            project?.revisions=revisions;navigate(to:8,refresh:true)
        }
        print("Verified workspace, auxiliary windows and inspector sizing.")
    }

    private func verifyHomeResume() throws {
        guard let output=verificationDirectory else{throw WorkError("Projects page verification requires a temporary Library.")}
        let product="Lightpress Printer Profiler",bundle=Bundle.main
        guard bundle.object(forInfoDictionaryKey:"CFBundleDisplayName") as? String==product,
              bundle.bundleIdentifier=="com.lightpressstudios.printerprofiler",
              bundle.executableURL?.lastPathComponent==product,
              let appMenu=NSApp.mainMenu?.items.first?.submenu,
              ["About ","Hide ","Quit "].allSatisfy({appMenu.item(withTitle:$0+product) != nil}),
              NSApp.helpMenu?.item(withTitle:product+" Concepts") != nil else{
            throw WorkError("The app bundle, application menu and Help must identify Lightpress Printer Profiler.")
        }
        var first=ProfileProject(id:UUID()),second=ProfileProject(id:UUID()),missing=ProfileProject(id:UUID())
        first.condition=["printerModel":"Canon PRO-6600","paperName":"Cotton Rag","qualitySetting":"High","baseMedium":"Fine Art","inkUsage":"Standard"]
        second.condition=first.condition;second.condition["inkUsage"]="+1"
        first.stage=3;second.stage=8;missing.name="Missing target fixture";missing.stage=4;missing.activeTarget="missing"
        var fixtures=[first.id,second.id,missing.id]
        defer{for id in fixtures {try? FileManager.default.removeItem(at:directory(id))}}
        for p in [first,second,missing] {try writeProject(p)}
        navigate(to:stages.count,refresh:true)
        let table=projectList.table
        func search(_ text:String){
            projectSearch.stringValue=text
            precondition(projectSearch.sendAction(projectSearch.action,to:projectSearch.target))
            window.layoutIfNeeded()
        }
        func cell(_ column:String,_ row:Int)->NSTableCellView {
            table.view(atColumn:table.column(withIdentifier:.init(column)),row:row,makeIfNecessary:true) as! NSTableCellView
        }
        func key(_ text:String,_ code:UInt16) {
            table.keyDown(with:NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
                windowNumber:window.windowNumber,context:nil,characters:text,charactersIgnoringModifiers:text,isARepeat:false,keyCode:code)!)
        }
        let find=NSApp.mainMenu!.item(withTitle:"Edit")!.submenu!.item(withTitle:"Find Project")!
        window.makeKeyAndOrderFront(nil)
        precondition(validateMenuItem(find) && NSApp.sendAction(find.action!,to:find.target,from:find))
        precondition(projectSearch.currentEditor() != nil)
        projectSearch.currentEditor()!.selectAll(nil)
        (projectSearch.currentEditor() as! NSTextView).insertText("CoTToN high",replacementRange:NSRange(location:NSNotFound,length:0))
        let deadline=Date().addingTimeInterval(2)
        while projectList.rows.count != 2 && Date()<deadline {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
        precondition(Set(projectList.rows.map(\.id))==Set([first.id,second.id]),"Typed search across condition fields")
        window.makeFirstResponder(table)
        search("fine +1")
        precondition(projectList.rows.map(\.id)==[second.id])
        precondition(descendants(cell("project",0),NSTextField.self).contains{$0.stringValue=="Ink Usage +1"})
        precondition(descendants(cell("icc",0),NSButton.self).isEmpty)
        projectFilter.selectedSegment=2;filterProjects()
        precondition(projectList.rows.isEmpty && !emptyList.isHidden)
        projectFilter.selectedSegment=0;filterProjects();search("Cotton Rag")
        let sort=table.tableColumns[table.column(withIdentifier:.init("date"))].sortDescriptorPrototype!
        table.sortDescriptors=[sort.reversedSortDescriptor as! NSSortDescriptor]
        table.selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false);key("\u{f701}",125)
        precondition(activeStage==stages.count && table.selectedRow==1)
        let selected=projectList.rows[table.selectedSourceRow]
        try captureWindow(window,to:output.appendingPathComponent("Projects search.png"))
        key("\r",36)
        guard projectID==selected.id,activeStage==overviewStage,window.title=="Project overview" else{throw WorkError("Return on the selected project opened stage \(activeStage), expected its overview.")}
        navigate(to:stages.count);window.layoutIfNeeded()
        guard projectList.rows.indices.contains(table.selectedSourceRow),projectList.rows[table.selectedSourceRow].id==selected.id else{throw WorkError("Returning to the Projects page lost the selected project.")}
        let other=selected.id==first.id ? second:first
        search("Cotton "+other.condition["inkUsage"]!)
        table.selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false)
        guard table.selectedRow==0,projectList.rows[table.selectedSourceRow].id==other.id else{throw WorkError("The search did not leave the other project to select.")}
        let wired=projectList.delete;var asked:UUID?
        projectList.delete={asked=$0.id}
        table.keyDown(with:NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,context:nil,
            characters:"\u{7F}",charactersIgnoringModifiers:"\u{7F}",isARepeat:false,keyCode:51)!)
        projectList.delete=wired
        guard asked==other.id else{throw WorkError("Delete did not ask to remove the selected project.")}
        table.deselectAll(nil)
        func clickRow(_ count:Int) {
            let frame=table.frameOfCell(atColumn:0,row:0)
            let location=table.convert(NSPoint(x:frame.midX,y:frame.midY),to:nil)
            func event(_ type:NSEvent.EventType)->NSEvent {
                NSEvent.mouseEvent(with:type,location:location,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
                    windowNumber:window.windowNumber,context:nil,eventNumber:count,clickCount:count,pressure:1)!
            }
            let up=event(.leftMouseUp)
            NSApp.postEvent(up,atStart:true)
            table.mouseDown(with:event(.leftMouseDown))
            // AppKit may already have consumed mouse-up in the table's tracking loop.
            if let pending=NSApp.nextEvent(matching:.leftMouseUp,until:.distantPast,inMode:.default,dequeue:false),pending === up {
                _=NSApp.nextEvent(matching:.leftMouseUp,until:.distantPast,inMode:.default,dequeue:true)
                table.mouseUp(with:up)
            }
        }
        clickRow(1)
        guard activeStage==stages.count,table.selectedRow==0 else{throw WorkError("A single click left selection at row \(table.selectedRow) and stage \(activeStage).")}
        clickRow(2)
        guard projectID==other.id,activeStage==overviewStage else{throw WorkError("Double-clicking the project row did not open its overview.")}
        navigate(to:stages.count);search("Missing target fixture")
        projectList.overview?(missing.id)
        guard project?.id==missing.id,activeStage==overviewStage else{throw WorkError("A project whose target is missing still opens at its overview.")}
        // The tool that needs the target opens and says the chosen chart has gone, with what supplies one there.
        navigate(to:4)
        func rows()->[String] {descendants(detailController.view,StageChecklist.self).first?.rows.map{$0.title+" "+$0.state} ?? []}
        guard window.attachedSheet==nil else{throw WorkError("Measure & review with the chosen chart missing, expected no sheet, got one.")}
        guard activeStage==4 else{throw WorkError("Measure & review with the chosen chart missing, expected stage 4, got \(activeStage).")}
        guard rows()==["Target Needed"] else{throw WorkError("Measure & review with no chart left, expected the rows [Target Needed], got \(rows()).")}
        guard descendants(detailController.view,NSTextField.self).contains(where:{$0.stringValue.contains("no longer among")}) else{throw WorkError("Measure & review with the chosen chart missing, expected text saying it is “no longer among” the project's files.")}
        guard stageCommands.map(\.title)==["Import Target…","Generate Targets…"] else{throw WorkError("Measure & review with no chart left, expected the commands [Import Target…, Generate Targets…], got \(stageCommands.map(\.title)).")}
        guard window.subtitle.hasSuffix("Chosen chart missing") else{throw WorkError("Measure & review with the chosen chart missing, expected the subtitle to end “Chosen chart missing”, got “\(window.subtitle)”.")}
        navigate(to:stages.count)
        let after=try loadProject(missing.id)
        guard after.activeTarget=="missing",after.name==missing.name,after.stage==missing.stage else{throw WorkError("Opening a project with a missing target changed what it records.")}
        // A chart made for the project becomes its chosen chart, and the page in view shows it.
        let made=output.appendingPathComponent("Missing chart \(UUID().uuidString)")
        defer{try? FileManager.default.removeItem(at:made)}
        try FileManager.default.createDirectory(at:made,withIntermediateDirectories:true)
        let chartRows=["1 \"A1\" 0 0 0","2 \"A2\" 50 50 50","3 \"A3\" 100 100 100"]
        try Data(("CTI2\nNUMBER_OF_FIELDS 8\nBEGIN_DATA_FORMAT\nSAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B XYZ_X XYZ_Y XYZ_Z\nEND_DATA_FORMAT\nNUMBER_OF_SETS 3\nBEGIN_DATA\n"+chartRows.map{$0+" 20 20 20"}.joined(separator:"\n")+"\nEND_DATA\n").utf8).write(to:made.appendingPathComponent("target.ti2"))
        openProject(missing.id,at:3)
        guard project?.id==missing.id,activeStage==3,window.subtitle.hasSuffix("Chosen chart missing") else{throw WorkError("The missing-chart fixture at Print & inspect, expected stage 3 with a subtitle ending “Chosen chart missing”, got stage \(activeStage) “\(window.subtitle)”.")}
        recordTarget(made,for:missing.id)
        guard let recorded=project.flatMap({designSources(for:$0).first}),let digest=recorded.file.digest else{throw WorkError("A chart recorded for a project whose chosen chart is missing is not among its charts.")}
        guard project?.activeTarget==digest else{throw WorkError("A chart recorded for a project whose chosen chart is missing, expected it to become the chosen chart \(digest), got \(project?.activeTarget ?? "none").")}
        guard window.subtitle.hasSuffix("Physical print record") else{throw WorkError("Print & inspect after a chart was recorded, expected the subtitle to end “Physical print record”, got “\(window.subtitle)”.")}
        // With charts left, the page lists them to choose from, even one.
        project?.activeTarget="missing";navigate(to:3,refresh:true)
        guard let chooser=descendants(detailController.view,NSPopUpButton.self).first(where:{$0.accessibilityLabel()=="Chart"}) else{throw WorkError("Print & inspect with the chosen chart missing and one chart left, expected a Chart picker.")}
        guard chooser.itemTitles.first=="Choose a Chart" else{throw WorkError("The missing-chart picker, expected its first item “Choose a Chart”, got \(chooser.itemTitles).")}
        guard rows()==["Target Needed"] else{throw WorkError("Print & inspect with the chosen chart missing and one chart left, expected the rows [Target Needed], got \(rows()).")}
        chooser.selectItem(at:1);_=chooser.sendAction(chooser.action,to:chooser.target)
        guard project?.activeTarget==digest else{throw WorkError("Choosing the chart left, expected it to become the chosen chart \(digest), got \(project?.activeTarget ?? "none").")}
        guard !rows().contains("Target Needed"),window.subtitle.hasSuffix("Physical print record") else{throw WorkError("Choosing the chart left, expected the Target row gone and the print record shown, got rows \(rows()) and subtitle “\(window.subtitle)”.")}
        navigate(to:stages.count)
        search("Print & inspect")
        guard projectList.rows.isEmpty else{throw WorkError("A project is no longer found by a saved stage.")}
        guard projectSearch.toolTip=="Find a project by name, printer, paper or print setting." else{throw WorkError("The Projects search tooltip, expected “Find a project by name, printer, paper or print setting.”, got “\(projectSearch.toolTip ?? "none")”.")}
        guard projectSearch.toolTip?.contains("stage")==false else{throw WorkError("The Projects search tooltip offers a stage, which search does not match.")}
        search("Cotton Standard")
        guard projectList.rows.map(\.id)==[first.id] else{throw WorkError("Search did not find the healthy project by its print condition.")}
        projectList.overview?(first.id)
        guard projectID==first.id,activeStage==overviewStage else{throw WorkError("A healthy project could not open after a failed opening.")}
        let kept=try loadProject(first.id).stage
        navigate(to:5);navigate(to:stages.count)
        guard try loadProject(first.id).stage==kept else{throw WorkError("Working in a tool changed where the project opens.")}
        navigate(to:stages.count)
        newSetup()
        guard let newID=projectID,activeStage==0 else{throw WorkError("New project is unavailable after a failed opening.")}
        fixtures.append(newID);navigate(to:stages.count)
        print("Verified project search, condition-specific rows, combined filters, keyboard and mouse activation, a project that always opens at its overview, and a missing chosen chart shown on the page with the charts left to choose.")
    }
    /// Every page opens with no project, the Project row asks for one in place, and work done outside a project can
    /// be kept as one. Leaves the Library as empty as it found it.
    private func verifyNavigation(){
        typealias Facts=ProjectOverviewFacts
        let names=stages.map{(title:$0.0,about:$0.1)}
        func steps(_ goal:ProjectGoal,condition:Bool=false,target:Bool=false,printed:Bool=false,read:(Bool,String?)=(false,nil),checked:Date?=nil,refined:Bool=false,revisions:Int=0)->[Facts.Stage] {
            Facts.stages(goal:goal,names:names,condition:condition,target:target,printed:printed,readChart:read,checked:checked,refined:refined,revisions:revisions)
        }
        func caption(_ goal:ProjectGoal,_ list:[Facts.Stage],checked:Date?=nil)->String {Facts(title:"",goal:goal,completed:false,standing:[],stages:list,events:[],checked:checked).caption}
        let fresh=steps(.create),built=steps(.create,condition:true,target:true,read:(true,nil),revisions:1)
        precondition(fresh.map(\.stage)==[0,1,2,3,4,5,6,7] && fresh[0].about==stages[0].1,"A project making a profile lists the eight tools in order, got stages \(fresh.map(\.stage))")
        precondition(fresh.map(\.optional)==[false,true,false,false,false,false,true,true],"Making a profile, expected Design patches, Validate and Refine optional and the rest on the path, got \(fresh.map(\.optional))")
        precondition(fresh.map(\.word)==["Not done","Optional","Not done","Not done","Not done","Not done","Optional","Optional"],"A fresh project making a profile, expected only its path steps Not done, got \(fresh.map(\.word))")
        precondition(caption(.create,fresh)=="Steps · 0 of 5 toward a profile","A fresh project making a profile, expected the caption “Steps · 0 of 5 toward a profile”, got \(caption(.create,fresh))")
        precondition(built.map(\.word)==["Done","Optional","Done","Done · Chart read; no print recorded","Done","Done","Optional","Optional"],
                     "A profile built with no print record, patch design, check or refinement, expected every path step done and no step Not done, got \(built.map(\.word))")
        precondition(caption(.create,built)=="Steps · profile built","A profile built with no print record, expected the caption “Steps · profile built”, got \(caption(.create,built))")
        precondition(steps(.create,printed:true)[3].word=="Done · Print recorded","A recorded print, expected Print & inspect “Done · Print recorded”, got \(steps(.create,printed:true)[3].word)")
        let partly=steps(.create,read:(false,"2 of 3 patches read"))
        precondition(partly[4].word=="Partly done · 2 of 3 patches read" && partly[3].done,"A partly read characterization chart, expected Measure & review “Partly done · 2 of 3 patches read” and Print & inspect done, got \(partly[4].word) and \(partly[3].word)")
        let extras=steps(.create,checked:Date(),refined:true)
        precondition(extras[6].word=="Optional · done" && extras[7].word=="Optional · done","A check and a refined revision, expected Validate and Refine “Optional · done”, got \(extras[6].word) and \(extras[7].word)")
        precondition(steps(.improve).map(\.stage)==[nil,4,6,7] && steps(.improve)[0].done==false && steps(.improve,revisions:1)[0].done==true
                     && steps(.monitor).map(\.stage)==[nil,3,4,6],"A project about an existing profile starts by adding it")
        precondition(steps(.improve).map(\.optional)==[false,false,true,false],"Improving a profile, expected only Validate optional, got \(steps(.improve).map(\.optional))")
        precondition(steps(.monitor).map(\.optional)==[false,false,false,false],"Keeping a profile in check, expected no optional step, got \(steps(.monitor).map(\.optional))")
        let improved=steps(.improve,read:(true,nil),refined:true,revisions:2)
        precondition(caption(.improve,steps(.improve,revisions:1))=="Steps · 1 of 3 toward an improved profile" && caption(.improve,improved)=="Steps · improved profile built",
                     "Improving a profile, expected “Steps · 1 of 3 toward an improved profile” then “Steps · improved profile built”, got \(caption(.improve,steps(.improve,revisions:1))) and \(caption(.improve,improved))")
        let day=Date(timeIntervalSince1970:1_800_000_000),monitored=steps(.monitor,printed:true,read:(true,nil),checked:day,revisions:1)
        precondition(caption(.monitor,steps(.monitor))=="Steps · 0 of 4 toward a check" && caption(.monitor,monitored,checked:day)=="Steps · checked "+day.formatted(date:.abbreviated,time:.omitted),
                     "Keeping a profile in check, expected “Steps · 0 of 4 toward a check” then the date checked, got \(caption(.monitor,steps(.monitor))) and \(caption(.monitor,monitored,checked:day))")
        // A page with nothing to work on says what the work lacks and offers what supplies it, there.
        func needs()->[String] {descendants(detailController.view,StageChecklist.self).first?.rows.map{$0.title+" "+$0.state} ?? []}
        func words()->[String] {descendants(detailController.view,NSTextField.self).map(\.stringValue)}
        func primary()->[String] {stageCommands.filter(\.primary).map(\.title)}
        // Work that has never shown Target layout generates from its opening settings, here.
        // The page itself saves the layout it opens, so the cold state is checked before it opens: new work, with none.
        precondition(project==nil && unfiledWork==nil,"Before Print & inspect, expected no project or earlier work open, got \(String(describing:project?.id))")
        navigate(to:3)
        precondition(needs()==["Target Needed"],"Print & inspect before Target layout was opened, expected the rows [Target Needed], got \(needs())")
        precondition(stageCommands.map(\.title)==["Import Target…","Generate Targets…"],"Print & inspect before Target layout was opened, expected the commands [Import Target…, Generate Targets…], got \(stageCommands.map(\.title))")
        precondition(primary()==["Generate Targets…"],"Print & inspect before Target layout was opened, expected the primary Generate Targets…, got \(primary())")
        precondition(words().contains{$0.contains("Generate Targets… makes one from Target layout as it stands")},"Print & inspect before Target layout was opened, expected text “Generate Targets… makes one from Target layout as it stands”, got \(words().filter{$0.contains("Target")})")
        for tool in 0..<toolCount {
            navigate(to:tool)
            precondition(activeStage==tool && project?.unfiled==true && window.subtitle.hasPrefix("No project") && window.attachedSheet==nil,"Tool \(tool) opens with no project, in the area kept for such work: stage \(activeStage), subtitle \(window.subtitle)")
            precondition(!window.subtitle.dropFirst("No project".count).contains("project"),"Tool \(tool) with no project, expected a subtitle that names no project after “No project”, got \(window.subtitle)")
            if tool==3 {
                precondition(importDestination(target:true)==3,"Import Target… on Print & inspect, expected to stay on stage 3, got \(importDestination(target:true))")
                precondition(importDestination(target:false)==4,"Import Measurements… on Print & inspect, expected Measure & review (4), got \(importDestination(target:false))")
            }
            if tool==4 {
                precondition(importDestination(target:true)==4,"Import Target… on Measure & review, expected to stay on stage 4, got \(importDestination(target:true))")
                precondition(importDestination(target:false)==4,"Import Measurements… on Measure & review, expected to stay on stage 4, got \(importDestination(target:false))")
            }
            if tool==5 {
                precondition(importDestination(target:false)==5,"Import Measurements… on Build profile, expected to stay on stage 5, got \(importDestination(target:false))")
                precondition(importDestination(target:true)==4,"Import Target… on Build profile, expected Measure & review (4), got \(importDestination(target:true))")
            }
            if tool==6 || tool==7 {
                let claims=descendants(detailController.view,NSTextField.self).map(\.stringValue).filter{$0.contains("this project")}
                precondition(claims.isEmpty,"Tool \(tool) with no project, expected no text saying “this project”, got \(claims)")
            }
        }
        precondition(project?.selected==0,"A new project starts at its first patch")
        navigate(to:3)
        precondition(needs()==["Target Needed"] && stageCommands.map(\.title)==["Import Target…","Generate Targets…"] && primary()==["Generate Targets…"]
                     && words().contains{$0.contains("Generate Targets… makes one from Target layout as it stands")},"Print & inspect with no target says so and offers to generate one here: \(needs()) \(stageCommands.map(\.title))")
        let ready=Date().addingTimeInterval(20)
        while stageCommands.first(where:\.primary)?.button.isEnabled != true,Date()<ready {RunLoop.current.run(until:Date().addingTimeInterval(0.05))}
        precondition(stageCommands.first(where:\.primary)?.button.isEnabled==true && words().contains{$0.contains(" patches on ")},"Once the layout is worked out the chart can be generated, and the row says what it will hold: \(words().filter{$0.contains("Target layout")})")
        navigate(to:4)
        precondition(needs()==["Target Needed"] && primary()==["Generate Targets…"] && stageCommands.map(\.title).contains("Simulate Scan") && window.subtitle.hasSuffix("Demonstration · no target yet")
                     && words().contains{$0.contains("calculated from the planned recipes")},"Measure & review with no target is a labeled demonstration under what the work lacks: \(needs()) \(primary()) \(window.subtitle)")
        navigate(to:5)
        precondition(needs()==["Readings Needed"] && stageCommands.map(\.title).contains("Import…"),"Build profile with no readings says so and offers to import them: \(needs()) \(stageCommands.map(\.title))")
        navigate(to:6)
        precondition(needs()==["Profile Needed","Readings Needed"] && words().contains{$0.contains("are an example")},"Validate with nothing to check says what it needs and that what it shows is an example: \(needs())")
        navigate(to:7)
        precondition(needs()==["Profile Needed"],"Refine with no built profile and no readings, expected the rows [Profile Needed], got \(needs())")
        precondition(primary()==["Open Build Profile"],"Refine with no built profile and no readings, expected the one primary command Open Build Profile, got \(primary())")
        let openBuild=stageCommands.first(where:\.primary)!.button
        precondition(openBuild.isEnabled,"Refine with no built profile, expected Open Build Profile enabled, got it disabled")
        openBuild.performClick(nil)
        precondition(activeStage==5,"Open Build Profile on Refine, expected stage 5 (Build profile), got \(activeStage)")
        let loose=project!.id
        navigate(to:stages.count)
        precondition(project==nil && knownProjects.isEmpty && unfiledWork?.id==loose && projectList.rows.isEmpty && sidebar.pageTitles.contains("No Project"),"Work done with no project is kept, and is not listed as a project")
        let keep=NSApp.mainMenu!.item(withTitle:"File")!.submenu!.item(withTitle:"Keep Work as a Project")!
        precondition(!validateMenuItem(keep),"With nothing made yet there is no work to keep")
        navigate(to:overviewStage)
        precondition(activeStage==stages.count && (window.attachedSheet?.contentView).map{descendants($0,NSButton.self).map(\.title)}?.sorted()==["Cancel","New Project"],"The Project row with no project offers one in place: \(String(describing:(window.attachedSheet?.contentView).map{descendants($0,NSButton.self).map(\.title)}))")
        window.endSheet(window.attachedSheet!)
        let discardItem=NSApp.mainMenu!.item(withTitle:"File")!.submenu!.item(withTitle:"Discard Work Not in a Project…")!
        navigate(to:2)
        let opened=layoutDraft!.capturePreset();var margin=opened.fields;margin["margin"]="9"
        func lay(_ fields:[String:String]){
            layoutDraft!.restoreLayout(TargetPreset(fields:fields,menus:opened.menus,rulerSpan:opened.rulerSpan,manualSpan:opened.manualSpan,calibration:opened.calibration,
                plannerTotal:opened.plannerTotal,validation:opened.validation,repeats:opened.repeats,boundary:opened.boundary,gray:opened.gray),name:nil,restorePlanner:false)
        }
        lay(margin);navigate(to:stages.count)
        precondition(validateMenuItem(keep) && validateMenuItem(discardItem),"Work whose only change is the layout's margin can be kept or discarded: margin \(unfiledWork?.layout?.fields["margin"] ?? "none")")
        navigate(to:2);lay(opened.fields);navigate(to:stages.count)
        precondition(!validateMenuItem(keep) && !validateMenuItem(discardItem),"A layout set back to how it opened is not work: margin \(unfiledWork?.layout?.fields["margin"] ?? "none")")
        navigate(to:0);printerSetup.verifyTyped(["printerModel":"Navigation printer","paperName":"Navigation paper"])
        navigate(to:stages.count)
        precondition(validateMenuItem(keep) && unfiledWork?.condition["paperName"]=="Navigation paper","What is typed into a tool with no project is saved and can be kept")
        navigate(to:5)
        precondition(projectID==loose && printCondition["printerModel"]=="Navigation printer","A tool returns to the same work")
        keepWorkAsProject()
        precondition(activeStage==overviewStage && filedProject?.id==loose && filedProject?.goal == .create && knownProjects.map(\.id)==[loose] && unfiledWork==nil
                     && sidebar.pageTitles.contains("Navigation printer · Navigation paper") && window.title=="Project overview","Keeping the work makes it a project and shows its overview: \(sidebar.pageTitles)")
        let links={descendants(self.detailController.view,WorkButton.self).map(\.title)}
        precondition(stageCommands.map(\.title)==["Close Project","Rename…","Export Folder…","Duplicate Project","Show in Library"] && !stageCommands.contains{$0.primary} && links()==stages.prefix(toolCount).map(\.0)
                     && overviewSteps.map(\.word)==["Done","Optional","Not done","Not done","Not done","Not done","Optional","Optional"],"The overview lists every step with what is done and singles none out: \(links()) \(overviewSteps.map(\.word))")
        let stepsCaption=descendants(detailController.view,NSTextField.self).first{$0.stringValue.hasPrefix("Steps · ")}
        precondition(stepsCaption?.stringValue=="Steps · 1 of 5 toward a profile","A project with only its print condition, expected the caption “Steps · 1 of 5 toward a profile”, got \(stepsCaption?.stringValue ?? "none")")
        let longest=label("Steps · 2 of 3 toward an improved profile",12,.medium).fittingSize.width
        precondition(longest<=330,"The longest steps caption fits the 330 pt column untruncated, got \(longest) pt")
        precondition(descendants(detailController.view,NSTextField.self).contains{$0.stringValue=="◌ Optional: a step you can take; a profile does not need it." && !$0.isHidden},"The overview says what the optional mark means under the steps")
        descendants(detailController.view,WorkButton.self)[4].performClick(nil)
        precondition(activeStage==4 && projectID==loose,"A step on the overview opens its tool in the project")
        navigate(to:overviewStage)
        let goals=descendants(detailController.view,NSPopUpButton.self).first{$0.accessibilityLabel()=="Project goal"}!
        goals.selectItem(at:2);_=goals.sendAction(goals.action,to:goals.target)
        RunLoop.current.run(until:Date().addingTimeInterval(0.05))
        precondition(project?.goal == .monitor && links()==["Add the profile",stages[3].0,stages[4].0,stages[6].0],"Changing the goal changes the steps the overview lists: \(links())")
        if let verificationDirectory {try? captureWindow(window,to:verificationDirectory.appendingPathComponent("Project overview.png"))}
        navigate(to:stages.count);navigate(to:4)
        precondition(projectID==loose && filedProject != nil,"After a Library page the tools return to the project being worked in")
        stageCommands.first?.button.window?.makeFirstResponder(nil);closeProject()
        precondition(activeStage==stages.count && project==nil && currentProjectID==nil && sidebar.pageTitles.contains("No Project"),"Closing the project leaves it")
        navigate(to:4)
        precondition(project?.unfiled==true && projectID != loose,"With the project closed, a tool starts work outside it")
        let scratch=project!.id
        precondition(!validateMenuItem(keep) && !validateMenuItem(discardItem),"A fresh work area has no work to keep or discard")
        budgetInput.stringValue="96";applyBudget();saveProject()
        precondition(project?.total==96 && validateMenuItem(keep) && validateMenuItem(discardItem),"Work whose only change is the patch count can be kept or discarded: total \(project?.total ?? 0)")
        precondition(printerSetup.storeRecord(.printer,name:"Studio printer",values:["printerModel":"Canon PRO-6600","inkSet":"LUCIA PRO II"],replacing:nil)
                     && !printerSetup.storeRecord(.printer,name:"studio PRINTER",values:[:],replacing:nil) && !printerSetup.storeRecord(.paper,name:"",values:[:],replacing:nil),"A saved printer needs a name of its own")
        var kept=try! loadProject(loose);kept.chosen["printer"]="Studio printer";try? writeProject(kept)
        navigate(to:printersIndex)
        let printers=descendants(detailController.view,WorkGrid.self).first!
        precondition(window.title=="Printers" && printers.rows==[["Studio printer","Canon PRO-6600","Not recorded","LUCIA PRO II","Not recorded","Not recorded","Not recorded","1 project"]]
                     && stageCommands.map(\.title)==["Delete…","Edit…","New Printer…"],"Printers lists each saved printer with its details: \(printers.rows)")
        let recorded=Dictionary(uniqueKeysWithValues:(PrintJobSnapshot.fields+PrintJobSnapshot.details).map{($0.0,$0.1)})
        precondition((SetupScope.fieldTitles(.printer)+SetupScope.fieldTitles(.paper)).allSatisfy{recorded[$0.key]==$0.title} && recorded["baseMedium"]=="Media setting" && recorded["paperName"]=="Paper","A field has one name: on the setup form, in the Library and in a print record")
        detailController.view.layoutSubtreeIfNeeded()
        precondition(printers.showsEveryColumn && printers.table.effectiveStyle == .fullWidth,"Printers shows every column, Used by included, with plain full-width rows: last column ends at \(printers.table.rect(ofColumn:printers.table.numberOfColumns-1).maxX) of \(printers.contentView.bounds.width)")
        if let verificationDirectory {try? captureWindow(window,to:verificationDirectory.appendingPathComponent("Printers.png"))}
        let pageButton={(title:String) in self.stageCommands.first{$0.title==title}?.button}
        precondition(pageButton("Edit…")?.isEnabled==false && pageButton("Delete…")?.isEnabled==false,"With no printer selected there is nothing to edit or delete")
        precondition(!words().contains{$0.hasPrefix("Used by:")},"With no printer selected, expected no Used by line, got \(words().filter{$0.hasPrefix("Used by:")})")
        printers.table.selectRowIndexes([0],byExtendingSelection:false)
        precondition(pageButton("Edit…")?.isEnabled==true && pageButton("Delete…")?.isEnabled==true,"Selecting a printer turns Edit and Delete on")
        let usedBy=words().filter{$0.hasPrefix("Used by:")}
        precondition(usedBy==["Used by: Navigation printer · Navigation paper"],"Selecting a printer one saved project uses, expected the line “Used by: Navigation printer · Navigation paper”, got \(usedBy)")
        editSetupRecord(.printer,name:nil)
        guard let sheet=window.attachedSheet,let content=sheet.contentView,let typed=descendants(content,LiveTextField.self).first(where:{$0.accessibilityLabel()=="Name"}),
              let add=descendants(content,NSButton.self).first(where:{$0.title=="Add"}),let note=descendants(content,NSTextField.self).first(where:{$0.accessibilityLabel()=="Problem with this form"}) else{
            preconditionFailure("New Printer asks for the name in a sheet that says what is wrong with it")
        }
        func type(_ name:String) {typed.stringValue=name;typed.changed?(name)}
        precondition(!add.isEnabled,"A printer with no name cannot be added")
        type("studio PRINTER")
        precondition(!add.isEnabled && note.stringValue=="Another printer is already named “studio PRINTER”.","A name already taken is said so in the sheet, which stays up: \(note.stringValue)")
        type("Second printer")
        precondition(add.isEnabled && note.stringValue.trimmingCharacters(in:.whitespaces).isEmpty,"A name of its own can be added")
        window.endSheet(sheet,returnCode:.alertSecondButtonReturn)
        let gone=Date().addingTimeInterval(5)
        while window.attachedSheet != nil,Date()<gone {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
        precondition(window.attachedSheet==nil && printerSetup.records(.printer).map(\.name)==["Studio printer"],"Cancel adds nothing")
        var locked=ProfileProject(id:UUID());locked.name="Locked project";locked.chosen=["printer":"Studio printer"]
        try? writeProject(locked)
        try? FileManager.default.setAttributes([.posixPermissions:0o555],ofItemAtPath:directory(locked.id).path)
        let stamp=(try? loadProject(loose))?.modified,studio=["printerModel":"Canon PRO-6600","inkSet":"LUCIA PRO II"]
        let stored=printerSetup.storeRecord(.printer,name:"Renamed printer",values:studio,replacing:"Studio printer")
        let alerted=Date().addingTimeInterval(5)
        while window.attachedSheet==nil,Date()<alerted {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
        // Unlocked before any check: a failed check would leave a folder the next run's cleanup cannot empty.
        try? FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:directory(locked.id).path)
        precondition(stored,"Renaming Studio printer to Renamed printer, expected the Edit sheet's store to succeed")
        let moved=try? loadProject(loose)
        precondition(moved?.chosen["printer"]=="Renamed printer","After renaming Studio printer, expected the saved project that chose it to name “Renamed printer”, got \(moved?.chosen["printer"] ?? "none")")
        precondition(moved?.modified==stamp,"After renaming a printer, expected the saved project's modified date unchanged, got \(String(describing:moved?.modified)) for \(String(describing:stamp))")
        precondition((try? loadProject(locked.id))?.chosen["printer"]=="Studio printer","A project whose folder cannot be written, expected it still to name “Studio printer”, got \((try? loadProject(locked.id))?.chosen["printer"] ?? "none")")
        let alertText=(window.attachedSheet?.contentView).map{descendants($0,NSTextField.self).map(\.stringValue)} ?? []
        precondition(alertText.contains{$0.contains("Locked project")},"A project the rename could not change, expected a sheet naming “Locked project”, got \(alertText)")
        precondition(printerSetup.selectedNames["printer"]==nil,"Renaming a printer the open work did not choose, expected its printer to stay unchosen, got \(printerSetup.selectedNames["printer"] ?? "none")")
        if let sheet=window.attachedSheet {window.endSheet(sheet)}
        navigate(to:printersIndex,refresh:true)
        let renamedGrid=descendants(detailController.view,WorkGrid.self).first!
        precondition(renamedGrid.rows.count==1 && renamedGrid.rows.first?.last=="1 project","After the rename, expected Renamed printer used by 1 project, got \(renamedGrid.rows)")
        renamedGrid.table.selectRowIndexes([0],byExtendingSelection:false)
        let renamedUsers=words().filter{$0.hasPrefix("Used by:")}
        precondition(renamedUsers==["Used by: Navigation printer · Navigation paper"],"After the rename, expected the line “Used by: Navigation printer · Navigation paper”, got \(renamedUsers)")
        printerSetup.restoreProject(printCondition,names:["printer":"Renamed printer"])
        precondition(printerSetup.storeRecord(.printer,name:"Studio printer",values:studio,replacing:"Renamed printer"),"Renaming Renamed printer back to Studio printer, expected the store to succeed")
        saveProject()
        precondition(printerSetup.selectedNames["printer"]=="Studio printer","Renaming the printer the open work chose, expected its choice to follow, got \(printerSetup.selectedNames["printer"] ?? "none")")
        precondition((try? loadProject(scratch))?.chosen["printer"]=="Studio printer","After the open work's save, expected it on disk to name “Studio printer”, got \((try? loadProject(scratch))?.chosen["printer"] ?? "none")")
        precondition((try? loadProject(loose))?.chosen["printer"]=="Studio printer","After renaming back, expected the saved project to name “Studio printer”, got \((try? loadProject(loose))?.chosen["printer"] ?? "none")")
        printerSetup.removeRecord(.printer,name:"Studio printer")
        navigate(to:papersIndex)
        precondition(window.title=="Papers" && descendants(detailController.view,WorkGrid.self).first?.rows.isEmpty==true && stageCommands.last?.title=="New Paper…","Papers opens empty and offers to add one")
        navigate(to:stages.count)
        for id in [loose,scratch,locked.id] {try? FileManager.default.removeItem(at:directory(id))}
        printerSetup.startSetup(named:nil);navigate(to:stages.count,refresh:true)
        precondition(knownProjects.isEmpty && unfiledWork==nil && project==nil)
        let fileMenu=NSApp.mainMenu!.item(withTitle:"File")!.submenu!,discard=fileMenu.item(withTitle:"Discard Work Not in a Project…")!
        navigate(to:0);printerSetup.verifyTyped(["printerModel":"Discarded printer","paperName":"Discarded paper"]);saveProject()
        let discarded=project!.id
        var thrown=[URL]()
        if let at=(try? discardWork(project!)) as URL? {thrown.append(at)}
        precondition(thrown.count==1 && activeStage==0 && project?.unfiled==true && project?.id != discarded && printCondition.isEmpty && project?.condition.isEmpty==true && !validateMenuItem(discard),
                     "Discarding work leaves the tool on a new area with no print condition, and nothing more to discard: stage \(activeStage) condition \(printCondition) discard \(validateMenuItem(discard))")
        printerSetup.verifyTyped(["printerModel":"Deleted printer","paperName":"Deleted paper"])
        keepWorkAsProject();let lone=projectID!
        precondition(filedProject?.id==lone && filedProject?.condition["paperName"]=="Deleted paper","Kept work is a project with the condition typed for it")
        closeProject()
        if let at=(try? trashProject(lone)) as URL? {thrown.append(at)}
        precondition(thrown.count==2 && knownProjects.isEmpty && printCondition.isEmpty && !descendants(detailController.view,NSButton.self).contains{$0.title=="Resume draft"},
                     "Deleting the last project leaves no print condition and no draft to resume: \(printCondition) \(descendants(detailController.view,NSButton.self).map(\.title))")
        navigate(to:0)
        precondition(project?.unfiled==true && project?.condition.isEmpty==true && printCondition.isEmpty,"The next tool opens with no print condition: \(printCondition)")
        let area=project!.id
        navigate(to:stages.count);trashedProject?.expiry.cancel();trashedProject=nil
        for url in [directory(area)]+thrown {try? FileManager.default.removeItem(at:url)}
        navigate(to:stages.count,refresh:true)
        precondition(knownProjects.isEmpty && unfiledWork==nil && project==nil)
        var plain=ProfileProject(id:UUID());plain.condition=["printerModel":"Studio printer","paperName":"Rag","qualitySetting":"High","baseMedium":"Fine art"]
        var copied=plain;copied.name=plain.title+" copy"
        projectList.describeConditions([plain,copied])
        precondition(projectList.detail(plain.id)=="Media setting Fine art" && projectList.detail(copied.id)==projectList.detail(plain.id),"A copy's row reads as its original's does: \(projectList.detail(copied.id) ?? "")")
        newSetup();saveProject()
        let blank=projectID
        navigate(to:stages.count);newSetup();saveProject()
        precondition(blank != nil && projectID==blank,"New Project opens the project that is still blank instead of writing a second one")
        navigate(to:stages.count,refresh:true)
        precondition(knownProjects.filter{$0.title=="Untitled project"}.count<=1,"No second untitled project is listed: \(knownProjects.map(\.title))")
        if let blank {
            // Deleting the last project shows the first-run page, which still offers Undo Delete for its time.
            closeProject();undoDeleteInterval=0.6
            var trash=[URL]()
            func firstRun()->Bool {descendants(detailController.view,NSTextField.self).contains{$0.stringValue=="No projects yet"} && !projectList.scroll.isDescendant(of:detailController.view)}
            if let at=(try? trashProject(blank)) as URL? {trash.append(at)}
            precondition(trash.count==1 && knownProjects.isEmpty && firstRun() && stageCommands.map(\.title)==["Undo Delete"],"Deleting the only project shows the first-run page with Undo Delete as its one command: \(knownProjects.map(\.title)) \(stageCommands.map(\.title))")
            undoDeleteProject()
            precondition(knownProjects.map(\.id)==[blank] && projectList.rows.indices.contains(projectList.table.selectedSourceRow) && projectList.rows[projectList.table.selectedSourceRow].id==blank && !stageCommands.contains{$0.title=="Undo Delete"},"Undo Delete from the first-run page lists the project again and selects it: \(knownProjects.map(\.title)) \(stageCommands.map(\.title))")
            if let at=(try? trashProject(blank)) as URL? {trash.append(at)}
            let limit=Date().addingTimeInterval(3)
            while stageCommands.contains(where:{$0.title=="Undo Delete"}),Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.05))}
            precondition(trash.count==2 && stageCommands.isEmpty && firstRun() && knownProjects.isEmpty,"When its time is up Undo Delete leaves the first-run page with no commands: \(stageCommands.map(\.title))")
            for url in trash {try? FileManager.default.removeItem(at:url)}
            undoDeleteInterval=10
        }
        navigate(to:stages.count,refresh:true)
        precondition(knownProjects.isEmpty && project==nil)
        do{try verifyPreferencesPlace();try verifyProjectCopies(profile:nil);try verifyWorkMerge();try verifyKeepSheet()}catch{fputs(error.localizedDescription+"\n",stderr);exit(1)}
        print("Verified every page opens with no project, the Project row offers one in place, work kept as a project, and the Printers and Papers pages.")
    }
    /// The app's own route from the sheet to the layout dialog: a chart of wanted colors is laid out with the
    /// dialog every supplemental chart uses, which asks only how to lay it out.
    func verifyWantedChartDialog(in folder:URL)throws {
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        guard let bytes=CGColorSpace(name:CGColorSpace.sRGB)?.copyICCData() else{throw WorkError("Wanted chart verification: no RGB profile")}
        let profile=folder.appendingPathComponent("Reference RGB.icc");try (bytes as Data).write(to:profile)
        let rows=try WantedChart.rows([WantedColor(name:"Slate",lab:Lab(l:45,a:-2,b:-8)),WantedColor(name:"Ochre",lab:Lab(l:60,a:20,b:60))],profile:profile)
        wantedChart(through:profile,rows:rows){_ in}
        guard let sheet=NSApp.windows.compactMap(\.attachedSheet).first,let content=sheet.contentView else{throw WorkError("Wanted chart verification: the layout dialog did not open")}
        let words=descendants(content,NSTextField.self).map(\.stringValue),buttons=descendants(content,NSButton.self).map(\.title)
        defer{sheet.sheetParent?.endSheet(sheet,returnCode:.alertSecondButtonReturn)}
        let pair=descendants(content,NSButton.self).filter{["Make Chart…","Cancel"].contains($0.title)}.map{$0.convert($0.bounds,to:nil).midY}
        guard pair.count==2,abs(pair[0]-pair[1])<1 else{throw WorkError("Wanted chart verification: the layout dialog's two buttons sit side by side: \(pair)")}
        guard let paper=descendants(content,LiveTextField.self).first,let go=descendants(content,NSButton.self).first(where:{$0.title=="Make Chart…"}) else{throw WorkError("Wanted chart verification: the layout dialog's fields are checked as they are typed")}
        let was=paper.stringValue;paper.stringValue="wide";paper.changed?("wide")
        let refused = !go.isEnabled
        paper.stringValue=was;paper.changed?(was)
        guard refused,go.isEnabled else{throw WorkError("Wanted chart verification: a paper size that is no number turns the confirm button off, and a number turns it on")}
        let entries=descendants(content,LiveTextField.self)
        guard entries.count>=4,let note=descendants(content,NSTextField.self).first(where:{$0.accessibilityLabel()=="Problem with this form"}) else{throw WorkError("Wanted chart verification: expected width, length, margin and resolution fields and a note labeled “Problem with this form”, got \(entries.count) fields")}
        for (field,typed,line) in [(entries[3],"9601","Resolution is a whole number from 2 to 9,600 dpi."),(entries[2],"51","Margins are 0 to 50 mm."),
                                   (entries[0],"20","Each side must be over \((2*(Double(entries[2].stringValue) ?? .nan)+20).formatted()) mm: twice the margin plus 20 mm.")] {
            let kept=field.stringValue;field.stringValue=typed;field.changed?(typed);content.layoutSubtreeIfNeeded()
            let shown=note.stringValue,off = !go.isEnabled,fits=note.cell.map{$0.cellSize.width<=note.frame.width} ?? false
            field.stringValue=kept;field.changed?(kept)
            guard shown==line else{throw WorkError("Wanted chart verification: typing \(typed) shows “\(line)”, got “\(shown)”")}
            guard off else{throw WorkError("Wanted chart verification: typing \(typed) turns Make Chart… off")}
            guard fits else{throw WorkError("Wanted chart verification: the note for \(typed) fits its \(note.frame.width) pt width untruncated")}
            guard go.isEnabled else{throw WorkError("Wanted chart verification: putting back \(kept) turns Make Chart… on")}
        }
        guard words.contains("New chart from wanted colors"),words.contains(where:{$0.hasPrefix("2 patches, one for each wanted color")}),words.contains("Instrument"),!words.contains("New recipes"),!words.contains("Purpose"),
              buttons.contains("Make Chart…") else{throw WorkError("Wanted chart verification: the layout dialog names the chart, says what its patches are, and asks only for the layout: \(words) \(buttons)")}
        sheet.sheetParent?.endSheet(sheet,returnCode:.alertSecondButtonReturn)
        // The local-strip sheet says what each Purpose does with the readings.
        let keeper=try inspector(try OpenWork.open([profile]),shown:false)
        defer{if let strip=keeper.window.attachedSheet {keeper.window.endSheet(strip,returnCode:.alertSecondButtonReturn)};keeper.window.close()}
        guard let icc=keeper.work.record.files.first(where:\.isProfile) else{throw WorkError("Local strip verification: the opened ICC is not listed as a profile")}
        supplementalChart(keeper,profile:icc,selected:[[0.2,0.4,0.6],[0.7,0.5,0.3]])
        guard let strip=keeper.window.attachedSheet,let stripContent=strip.contentView else{throw WorkError("Local strip verification: the sheet did not open")}
        let stripWords=descendants(stripContent,NSTextField.self).map(\.stringValue)
        guard stripWords.contains("Generate a local patch strip") else{throw WorkError("Local strip verification: expected the title “Generate a local patch strip”, got \(stripWords)")}
        let purposeMenu=descendants(stripContent,NSPopUpButton.self).first(where:{$0.itemTitles.contains("Local characterization")})
        guard purposeMenu?.titleOfSelectedItem=="Diagnostic strip" else{throw WorkError("Local strip verification: expected the Purpose menu on “Diagnostic strip”, got \(String(describing:purposeMenu?.titleOfSelectedItem))")}
        guard stripWords.contains(where:{$0.contains("Local characterization:")}) else{throw WorkError("Local strip verification: expected text saying what “Local characterization:” does with the readings, got \(stripWords)")}
        guard stripWords.contains(where:{$0.contains("Refine")}) else{throw WorkError("Local strip verification: expected text naming Refine, got \(stripWords)")}
        guard !stripWords.contains(where:{$0.contains("repeatable model error")}) else{throw WorkError("Local strip verification: expected no “repeatable model error” advice, got \(stripWords)")}
        print("Verified the layout dialog for a chart of wanted colors.")
    }
    /// Build profile's Mapping Variant sheet offers the gamut of a tagged image as what the perceptual table maps
    /// from, beside the source spaces, and hands the choice on with the baseline and the name.
    func verifyMappingVariantSources()throws {
        var asked:(baseline:Int,name:String,source:Int)?
        MappingVariantDialog.present(on:window,baselines:["r1 · First","r2 · Second"]){asked=($0,$1,$2)}
        guard let sheet=window.attachedSheet,let content=sheet.contentView else{throw WorkError("Mapping variant verification: the sheet did not open")}
        let menus=descendants(content,NSPopUpButton.self),name=descendants(content,LiveTextField.self).first
        guard let source=menus.first(where:{$0.itemTitles.contains("sRGB")}),let name,
              source.itemTitles==["sRGB","ProPhoto (ROMM RGB)","Other RGB source ICC…","Gamut of tagged TIFF or JPEG…"] else{
            window.endSheet(sheet,returnCode:.alertSecondButtonReturn)
            throw WorkError("Mapping variant verification: the sheet offers the source spaces, another ICC and the gamut of a tagged image as the mapping reference: \(menus.map(\.itemTitles))")
        }
        source.selectItem(withTitle:"Gamut of tagged TIFF or JPEG…");name.stringValue="Image variant"
        window.endSheet(sheet,returnCode:.alertFirstButtonReturn)
        let limit=Date().addingTimeInterval(5)
        while asked==nil,Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
        guard let asked,asked.baseline==1,asked.name=="Image variant",asked.source==MappingVariantDialog.sources.count-1,MappingVariantDialog.sources[asked.source]=="Gamut of tagged TIFF or JPEG…" else{
            throw WorkError("Mapping variant verification: choosing the image's gamut hands on that source with the baseline and the name: \(String(describing:asked))")
        }
        print("Verified the Mapping Variant sheet offers a tagged image's gamut as the mapping reference.")
    }
    /// A project duplicated with everything in it, shown in the Library, moved to the Trash and put back, and its
    /// revisions listed on the overview. `profile` is an ICC that stores its measurements, when the run has one.
    func verifyProjectCopies(profile stored:URL?)throws {
        func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Project verification: "+detail)}}
        let fm=FileManager.default
        guard let bytes=CGColorSpace(name:CGColorSpace.sRGB)?.copyICCData() as Data? else{throw WorkError("Project verification: no profile to keep as a revision")}
        var p=ProfileProject(id:UUID());p.name="Copy source";p.created=Date();p.goal = .improve
        let folder=directory(p.id),own=ProjectRevision(id:UUID(),name:"First.icc",added:Date(timeIntervalSince1970:1_700_000_000),profileDescription:"First")
        let ownFile=folder.appendingPathComponent("Revisions/"+own.id.uuidString+"/First.icc")
        try fm.createDirectory(at:ownFile.deletingLastPathComponent(),withIntermediateDirectories:true)
        if let stored {try fm.copyItem(at:stored,to:ownFile)} else {try bytes.write(to:ownFile)}
        let target=folder.appendingPathComponent(".restored-targets/"+UUID().uuidString+"/Chart"),outside=fm.temporaryDirectory.appendingPathComponent("Lightpress Printer Profiler shared target "+UUID().uuidString)
        for place in [target,outside] {try fm.createDirectory(at:place,withIntermediateDirectories:true);try Data("chart".utf8).write(to:place.appendingPathComponent("note.txt"))}
        defer{try? fm.removeItem(at:outside)}
        let packageID=UUID(),package=keptRoot.appendingPathComponent(packageID.uuidString+".lightpresswork")
        var member=WorkFile(id:UUID(),path:"Second.icc")
        try fm.createDirectory(at:OpenWork.member(member,package).deletingLastPathComponent(),withIntermediateDirectories:true)
        try bytes.write(to:OpenWork.member(member,package));member.digest=try OpenWork.stream(OpenWork.member(member,package)).digest
        var record=WorkRecord(name:"Linked import",files:[member]);record.project=p.id;record.projectName="Copy source"
        try JSONEncoder().encode(record).write(to:package.appendingPathComponent("work.json"))
        let linked=ProjectRevision(id:UUID(),name:"Second.icc",added:Date(timeIntervalSince1970:1_700_100_000),keptWork:packageID,occurrence:member.id,profileDescription:"Second")
        p.targets=[target,outside];p.revisions=[own,linked]
        try writeProject(p)
        var made=[UUID](),trash=[URL]()
        defer{
            for id in [p.id]+made {try? fm.removeItem(at:directory(id))}
            for (url,kept) in keptEntries() where ([p.id]+made).contains(where:{$0==kept.project}) {try? fm.removeItem(at:url)}
            for url in trash {try? fm.removeItem(at:url)}
            currentProjectID=nil;trashedProject?.expiry.cancel();trashedProject=nil;navigate(to:stages.count,refresh:true)
        }
        func kept(_ id:UUID)->[(URL,WorkRecord)] {keptEntries().filter{$0.1.project==id}}

        // The overview: its commands, and each revision's own figures.
        openProject(p.id,at:overviewStage)
        let titles=stageCommands.map(\.title)
        try check(activeStage==overviewStage && titles.contains("Duplicate Project") && titles.contains("Show in Library") && titles.contains("Compare Revisions") && stageCommands.filter(\.primary).isEmpty,"the overview offers to duplicate the project and to show it in the Library: \(titles)")
        guard let table=descendants(detailController.view,WorkGrid.self).first(where:{$0.table.accessibilityLabel()=="Profile revisions"}) else{throw WorkError("Project verification: the overview lists the project's revisions")}
        let measured=stored.flatMap{url in (try? WorkICC(url)).flatMap{ProfileMeasurements($0,training:$0.training)}}
        let first=measured.map{[$0.patches.formatted(.number.grouping(.automatic)),$0.fit.map{String(format:"%.2f",$0.median)} ?? "–",$0.fit.map{String(format:"%.2f",$0.worst)} ?? "–"]} ?? ["Not stored","–","–"]
        try check(table.rows.count==2 && table.rows[0]==["r1 · First · D50 · 2°",own.added.formatted(date:.abbreviated,time:.shortened)]+first && table.rows[1]==["r2 · Second · D50 · 2°",linked.added.formatted(date:.abbreviated,time:.shortened),"Not stored","–","–"]
                  && !table.isHiddenOrHasHiddenAncestor && (stored==nil || (measured?.fit != nil && (measured?.patches ?? 0)>0)),"each revision is listed with its date, the patches its fit used and the fit's median and worst ΔE00, where the profile stores them: \(table.rows)")
        // The Steps caption names the project's goal (“toward an improved profile”), which compares no revisions.
        try check(!descendants(detailController.view,NSTextField.self).contains{field in !field.stringValue.hasPrefix("Steps · ") && ["better","worse","improved","recommend"].contains{field.stringValue.lowercased().contains($0)}},"the revisions are given as figures, with no sentence comparing them")
        detailController.view.layoutSubtreeIfNeeded()
        let overviewGrids=descendants(detailController.view,WorkGrid.self).filter{!$0.isHiddenOrHasHiddenAncestor}
        try check(overviewGrids.allSatisfy{$0.showsEveryColumn && $0.table.effectiveStyle == .fullWidth},"the overview's tables show every column, the worst ΔE00 included, with plain full-width rows: \(overviewGrids.map{($0.table.accessibilityLabel() ?? "",$0.table.rect(ofColumn:$0.table.numberOfColumns-1).maxX,$0.contentView.bounds.width)})")

        // Duplicate: a full copy with its own identity. The original is as it was.
        duplicateCurrentProject()
        guard let copy=knownProjects.first(where:{$0.id != p.id && $0.title=="Copy source copy"}) else{
            let said=window.attachedSheet?.contentView.map{descendants($0,NSTextField.self).map(\.stringValue)} ?? []
            throw WorkError("Project verification: Duplicate Project makes “Copy source copy”: \(knownProjects.map(\.title)) \(said)")
        }
        made.append(copy.id)
        try check(window.attachedSheet==nil,"a copy made with every import readable puts up no notice")
        openProject(p.id,at:overviewStage);duplicateCurrentProject()
        guard let second=knownProjects.first(where:{$0.title=="Copy source copy 2"}) else{throw WorkError("Project verification: a second copy is numbered: \(knownProjects.map(\.title))")}
        made.append(second.id)
        for (url,record) in keptEntries() where record.project==second.id {try? fm.removeItem(at:url)}
        try? fm.removeItem(at:directory(second.id));navigate(to:stages.count,refresh:true);projectList.select(copy.id)
        let copied=kept(copy.id),from=directory(copy.id)
        try check(activeStage==stages.count && projectList.rows.indices.contains(projectList.table.selectedSourceRow) && projectList.rows[projectList.table.selectedSourceRow].id==copy.id,"the copy is shown selected in the Library")
        try check(copy.goal == .improve && copy.targets.count==2 && copy.targets[0].path.hasPrefix(from.path+"/") && (try? String(contentsOf:copy.targets[0].appendingPathComponent("note.txt"),encoding:.utf8))=="chart"
                  && copy.targets[1].standardizedFileURL.path==outside.standardizedFileURL.path && fm.fileExists(atPath:target.appendingPathComponent("note.txt").path),"the copy has its own copy of a target kept in the project, and shares one kept elsewhere: \(copy.targets.map(\.path))")
        try check(copy.revisions.map(\.id)==[own.id,linked.id] && fm.contentsEqual(atPath:revisionURL(copy.revisions[0],in:copy.id).path,andPath:ownFile.path) && revisionURL(copy.revisions[0],in:copy.id).path.hasPrefix(from.path+"/")
                  && copied.count==1 && copy.revisions[1].keptWork != packageID && copied[0].0.lastPathComponent==copy.revisions[1].keptWork!.uuidString+".lightpresswork" && copied[0].1.files==[member] && copied[0].1.projectName=="Copy source copy"
                  && fm.contentsEqual(atPath:revisionURL(copy.revisions[1],in:copy.id).path,andPath:OpenWork.member(member,package).path),"the copy has its own revisions and its own copy of each import kept with the project: \(copied.map{$0.0.lastPathComponent})")
        try check(try loadProject(p.id)==p && kept(p.id).map{$0.0.lastPathComponent}==[package.lastPathComponent] && fm.contentsEqual(atPath:ownFile.path,andPath:revisionURL(own,in:p.id).path)
                  && !((try? fm.contentsOfDirectory(atPath:projectRoot.path)) ?? []).contains{$0.hasPrefix(".duplicate-")},"the original and its import are untouched, and nothing is left of the copying")
        // A revision in an import whose record cannot be read refuses the copy, naming it; a copy left without it could not be imported.
        let workJSON=package.appendingPathComponent("work.json"),aside=package.appendingPathComponent("work.json.aside")
        func folders()->[String] {((try? fm.contentsOfDirectory(atPath:projectRoot.path)) ?? []).sorted()}
        let before=folders()
        try fm.moveItem(at:workJSON,to:aside)
        let refusals=[Result{try duplicateProject(p.id)}.map{_ in ()},Result{_=try folderExport(loadProject(p.id))}].map{result->String in if case .failure(let error)=result {return error.localizedDescription};return ""}
        try check(refusals.allSatisfy{$0.contains("Second.icc") && $0.contains(packageID.uuidString+".lightpresswork")} && folders()==before,"Duplicate and Export refuse a project whose revision is in an unreadable import, naming the revision and its package, and leave nothing behind: \(refusals) \(folders())")
        try fm.moveItem(at:aside,to:workJSON)
        // An unreadable import that may belong to any project is named once the copy is made.
        let junk=keptRoot.appendingPathComponent(UUID().uuidString+".lightpresswork")
        try fm.createDirectory(at:junk,withIntermediateDirectories:true)
        try check(unreadableImports().map(\.lastPathComponent)==[junk.lastPathComponent],"the unreadable import is found: \(unreadableImports().map(\.lastPathComponent))")
        let projectsBefore=Set(knownProjects.map(\.id))
        duplicate(p.id)
        made += knownProjects.map(\.id).filter{!projectsBefore.contains($0)}
        let notice=window.attachedSheet?.contentView.map{descendants($0,NSTextField.self).map(\.stringValue)} ?? []
        if let sheet=window.attachedSheet {window.endSheet(sheet)}
        try? fm.removeItem(at:junk)
        try check(made.count==3 && notice.contains("Some kept imports could not be read") && notice.contains{$0.contains(junk.lastPathComponent)},"a copy made while an import cannot be read says so and names it: \(notice)")
        for (url,record) in keptEntries() where record.project==made[2] {try? fm.removeItem(at:url)}
        try? fm.removeItem(at:directory(made[2]));navigate(to:stages.count,refresh:true);projectList.select(copy.id)
        try check(projectList.table.menu?.items.map(\.title)==["Open","Duplicate","","Move to Trash…"] && projectList.duplicate != nil,"the Projects list's menu offers Duplicate: \(projectList.table.menu?.items.map(\.title) ?? [])")
        projectList.duplicate?(copy)
        let third=knownProjects.filter{$0.title=="Copy source copy copy"}
        made += third.map(\.id)
        try check(third.count==1 && knownProjects.count>=3,"Duplicate from the list copies the project chosen there: \(knownProjects.map(\.title))")

        // A revision held by two projects is listed under each, and the copy asked for is the one used.
        let copyFiles=copy.revisions.map{revisionURL($0,in:copy.id).standardizedFileURL}
        openProject(copy.id,at:overviewStage);showInProfiles([copyFiles[0]],view:2)
        let proofed=try profileBrowser.keeper()
        try check(profileBrowser.selected.map{$0.url.standardizedFileURL}==[copyFiles[0]] && proofed.work.record.project==copy.id,"Show in Profiles selects the open copy's own revision and proofs it on that copy's record: selected \(profileBrowser.selected.map(\.url.path)), record of \(String(describing:proofed.work.record.project)), expected \(copyFiles[0].path) in \(copy.id)")
        openProject(copy.id,at:8)
        try check(profileBrowser.selected.map{$0.url.standardizedFileURL}==copyFiles,"the copy's Compare profiles stage selects exactly the copy's two revisions: \(profileBrowser.selected.map(\.url.path)), expected \(copyFiles.map(\.path))")

        // Loose files belong to the project open when they were chosen, and to no project if another opened meanwhile.
        func loose(switching:Bool)throws->UUID? {
            openProject(p.id,at:overviewStage);let count=inspectors.count
            openWork([ownFile]);if switching {openProject(copy.id,at:overviewStage)}
            let limit=Date().addingTimeInterval(10)
            while inspectors.count==count,Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.025))}
            guard inspectors.count>count,let w=inspectors.last else{throw WorkError("Project verification: \(ownFile.lastPathComponent) did not open as an inspection")}
            let project=w.work.record.project;w.close();return project
        }
        let switched=try loose(switching:true)
        try check(switched==nil,"a file opened in Copy source and listed after the copy was opened belongs to no project: expected nil, got \(String(describing:switched))")
        let stayed=try loose(switching:false)
        try check(stayed==p.id,"a file opened in Copy source with no project change belongs to Copy source: expected \(p.id), got \(String(describing:stayed))")

        // Show in Library, from the overview, whatever the list was filtered to.
        openProject(p.id,at:overviewStage)
        projectFilter.selectedSegment=2;projectSearch.stringValue="nothing matches this"
        showCurrentProjectInLibrary()
        try check(activeStage==stages.count && projectFilter.selectedSegment==0 && projectSearch.stringValue.isEmpty && projectList.rows.indices.contains(projectList.table.selectedSourceRow)
                  && projectList.rows[projectList.table.selectedSourceRow].id==p.id && currentProjectID==p.id,
                  "Show in Library opens Projects with the project selected, and leaves the project the one being worked in: stage \(activeStage) filter \(projectFilter.selectedSegment) search “\(projectSearch.stringValue)” selected \(projectList.table.selectedSourceRow) of \(projectList.rows.map(\.title)) current \(String(describing:currentProjectID))")

        // Delete, then Undo within its time; delete again and let the time run out.
        undoDeleteInterval=0.6
        if let at=try trashProject(copy.id) as URL? {trash.append(at)}
        try check(!fm.fileExists(atPath:directory(copy.id).path) && stageCommands.contains{$0.title=="Undo Delete"} && !knownProjects.contains{$0.id==copy.id} && trash.count==1 && fm.fileExists(atPath:trash[0].path),"a deleted project is in the macOS Trash, and the Projects toolbar offers Undo Delete")
        undoDeleteProject()
        try check(fm.fileExists(atPath:directory(copy.id).appendingPathComponent("project.json").path) && knownProjects.contains{$0.id==copy.id} && !stageCommands.contains{$0.title=="Undo Delete"} && !fm.fileExists(atPath:trash[0].path)
                  && projectList.rows[projectList.table.selectedSourceRow].id==copy.id && (try loadProject(copy.id).revisions.map(\.id))==[own.id,linked.id] && kept(copy.id).count==1,"Undo Delete puts the folder back as it was, with its imports still linked")
        if let at=try trashProject(copy.id) as URL? {trash.append(at)}
        try check(stageCommands.contains{$0.title=="Undo Delete"},"a second delete offers its own undo")
        let limit=Date().addingTimeInterval(3)
        while stageCommands.contains(where:{$0.title=="Undo Delete"}),Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.05))}
        undoDeleteProject()
        try check(!stageCommands.contains{$0.title=="Undo Delete"} && !fm.fileExists(atPath:directory(copy.id).path) && trash.last.map{fm.fileExists(atPath:$0.path)}==true,"when its time is up the offer goes, and the project stays in the Trash")
        undoDeleteInterval=10

        // The chosen curve belongs to the project and survives duplication and portable restores.
        let curve=outside.appendingPathComponent("Curve.cal")
        let curveText="CAL\nDESCRIPTOR \"Identity printer calibration\"\nDEVICE_CLASS \"OUTPUT\"\nCOLOR_REP \"iRGB\"\nNUMBER_OF_FIELDS 4\nBEGIN_DATA_FORMAT\nRGB_I RGB_R RGB_G RGB_B\nEND_DATA_FORMAT\nNUMBER_OF_SETS 3\nBEGIN_DATA\n0 0 0 0\n0.5 0.5 0.5 0.5\n1 1 1 1\nEND_DATA\n"
        try Data(curveText.utf8).write(to:curve)
        func curved(_ path:String)->TargetPreset {TargetPreset(fields:[:],menus:["cal":1],rulerSpan:0,manualSpan:0,calibration:path,plannerTotal:48,validation:0,repeats:0,boundary:12)}
        func cals(_ folder:URL)->[String] {((fm.enumerator(atPath:folder.path)?.allObjects as? [String]) ?? []).filter{$0.hasSuffix(".cal")}}
        // Every absolute path the exported record names, a file: URL read as its path, that lies outside the export.
        func outsidePaths(_ value:Any,_ root:URL)->[String] {
            if let object=value as? [String:Any] {return object.values.flatMap{outsidePaths($0,root)}}
            if let array=value as? [Any] {return array.flatMap{outsidePaths($0,root)}}
            guard let text=value as? String,let path=text.hasPrefix("file:") ? URL(string:text)?.path:text,path.hasPrefix("/") else{return []}
            return path.hasPrefix(root.path+"/") ? []:[path]
        }
        let scratch=fm.temporaryDirectory.appendingPathComponent("Lightpress Printer Profiler curve export "+UUID().uuidString)
        let exports=scratch.appendingPathComponent("Exports"),libraries=(1...2).map{scratch.appendingPathComponent("Library \($0)")}
        for folder in [exports]+libraries {try fm.createDirectory(at:folder,withIntermediateDirectories:true)}
        defer{try? fm.removeItem(at:scratch)}
        var q=ProfileProject(id:UUID());q.name="Curve source";q.created=Date();let chosen=try ProjectFolderExport.keepCurve(curve,in:directory(q.id));q.layout=curved(chosen.path)
        try writeProject(q);made.append(q.id)
        let qCopy=try duplicateProject(q.id);made.append(qCopy)
        let sharedCurve=try loadProject(qCopy).layout?.calibration
        try check(sharedCurve != chosen.path && sharedCurve.map{fm.contentsEqual(atPath:$0,andPath:curve.path)}==true,"Duplicate owns its curve")
        let exported=try folderExport(loadProject(q.id)).write(in:exports)
        let exportedData=try Data(contentsOf:exported.appendingPathComponent("project.json"))
        let exportedCurve=try JSONDecoder().decode(ProfileProject.self,from:exportedData).layout?.calibration ?? ""
        let strays=try outsidePaths(JSONSerialization.jsonObject(with:exportedData),exported)
        try check(!exportedCurve.isEmpty && !exportedCurve.hasPrefix("/") && fm.contentsEqual(atPath:exported.appendingPathComponent(exportedCurve).path,andPath:curve.path) && strays.isEmpty,
                  "Export copies the curve into the folder and names it by a relative path, and the record names no path outside the folder: expected a relative path to a copy of Curve.cal, got “\(exportedCurve)”, outside paths \(strays)")
        let restoredID=try ProjectFolderExport.restore(exported,in:libraries[0])
        let restoredRecord=try JSONDecoder().decode(ProfileProject.self,from:Data(contentsOf:libraries[0].appendingPathComponent(restoredID.uuidString+"/project.json")))
        let restoredCurve=restoredRecord.layout?.calibration ?? "",wantedCurve=libraries[0].appendingPathComponent(q.id.uuidString+"/"+exportedCurve).path
        try check(restoredID==q.id && restoredCurve==wantedCurve && fm.contentsEqual(atPath:restoredCurve,andPath:curve.path),"Restore points the layout at the copied curve in the restored folder: expected \(wantedCurve), got \(restoredCurve)")
        for relative in [".restored-targets/"+UUID().uuidString+"/Curve.cal","Custom curves/Curve.cal"] {
            var fixture=ProfileProject(id:UUID());fixture.name="Curve round trip";made.append(fixture.id)
            let member=directory(fixture.id).appendingPathComponent(relative)
            try ProjectFolderExport.copyTree(curve,to:member);fixture.layout=curved(member.path);try writeProject(fixture)
            let first=try folderExport(fixture).write(in:exports)
            try fm.moveItem(at:member,to:member.deletingLastPathComponent().appendingPathComponent("Original moved.cal"))
            let firstID=try ProjectFolderExport.restore(first,in:libraries[0]),root=libraries[0].appendingPathComponent(firstID.uuidString)
            var record=try JSONDecoder().decode(ProfileProject.self,from:Data(contentsOf:root.appendingPathComponent("project.json")))
            let owned=URL(fileURLWithPath:record.layout?.calibration ?? "")
            try check(ProjectFolderExport.regularMember(owned,in:root) && fm.contentsEqual(atPath:owned.path,andPath:curve.path),"restored curve from "+relative)
            let portable=ProjectFolderExport(source:root,name:"Restored curve",imports:[],targets:[],revisions:[],referenced:[owned]){_,refs in
                record.layout?.calibration=refs.first;return try JSONEncoder().encode(record)
            }
            let second=try ProjectFolderExport.restore(portable.write(in:exports),in:libraries[1])
            let secondRoot=libraries[1].appendingPathComponent(second.uuidString)
            let again=try JSONDecoder().decode(ProfileProject.self,from:Data(contentsOf:secondRoot.appendingPathComponent("project.json")))
            guard let preset=again.layout,let cal=preset.calibration else{throw WorkError("Second restore lost the curve")}
            try check(fm.contentsEqual(atPath:cal,andPath:curve.path),"second restore of "+relative)
            let generated=scratch.appendingPathComponent("Chart-"+second.uuidString)
            try TargetExport(printCondition:[:],preset:preset,total:48,capacity:48,pages:1,width:210,fullLength:297,finalLength:297,scanSpan:297,across:false,argyll:false,flags:["-i3p","-T45","-M6","-K",cal]).write(to:generated)
            try check(fm.contentsEqual(atPath:generated.appendingPathComponent("calibration.cal").path,andPath:curve.path) && (try WorkTable.read(generated.appendingPathComponent("target.ti2")).first?.rows.count)==48,"generated a 48-patch target with the restored curve")
        }
        // A curve missing at Export is named, and the export still goes ahead with a relative name only.
        try fm.removeItem(at:chosen)
        let lostExport=try folderExport(loadProject(q.id)),lostNames=lostExport.missingReferences.map(\.lastPathComponent)
        let lostFolder=try lostExport.write(in:exports),lostData=try Data(contentsOf:lostFolder.appendingPathComponent("project.json"))
        let lostCurve=try JSONDecoder().decode(ProfileProject.self,from:lostData).layout?.calibration ?? "",lostStrays=try outsidePaths(JSONSerialization.jsonObject(with:lostData),lostFolder)
        try check(lostNames==["Curve.cal"] && !lostCurve.isEmpty && !lostCurve.hasPrefix("/") && !fm.fileExists(atPath:lostFolder.appendingPathComponent(lostCurve).path) && lostStrays.isEmpty,
                  "a curve missing at Export is reported as missing and the record still names only a relative path: expected [Curve.cal] missing, got \(lostNames), curve “\(lostCurve)”, outside paths \(lostStrays)")
        // A curve a Restore brought into the project's folder is the duplicate's own copy.
        var q2=ProfileProject(id:UUID());q2.name="Curve inside";q2.created=Date()
        let inner=directory(q2.id).appendingPathComponent("Referenced files/x/Curve.cal")
        q2.layout=curved(inner.path);try writeProject(q2);made.append(q2.id)
        try fm.createDirectory(at:inner.deletingLastPathComponent(),withIntermediateDirectories:true);try Data("CAL\n".utf8).write(to:inner)
        let q2Copy=try duplicateProject(q2.id);made.append(q2Copy)
        let ownCurve=try loadProject(q2Copy).layout?.calibration ?? "",wantedOwn=directory(q2Copy).appendingPathComponent("Referenced files/x/Curve.cal").path
        try check(ownCurve==wantedOwn && fm.fileExists(atPath:ownCurve),"a duplicate's curve kept in the project's folder points at its own copy: expected \(wantedOwn), got \(ownCurve)")
        // A legacy absolute path can identify the missing curve by name without authorizing a read.
        var older=try JSONDecoder().decode(ProfileProject.self,from:exportedData);older.layout?.calibration=curve.path
        try JSONEncoder().encode(older).write(to:exported.appendingPathComponent("project.json"))
        let olderID=try ProjectFolderExport.restore(exported,in:libraries[1])
        let olderCurve=try JSONDecoder().decode(ProfileProject.self,from:Data(contentsOf:libraries[1].appendingPathComponent(olderID.uuidString+"/project.json"))).layout?.calibration
        try check(olderCurve?.hasPrefix(libraries[1].appendingPathComponent(olderID.uuidString+"/Referenced files/").path)==true && olderCurve.map{!fm.fileExists(atPath:$0)}==true,"An external curve needs relinking even when the named file exists")
        var incomplete=older
        incomplete.spotChecks=[SpotCheck(id:UUID(),date:Date(),file:"Missing spot.csv",condition:"M1",patches:1,mean:1,largest:1,largestPatch:"A1",reference:"Fixture",referenceSHA256:nil)]
        try JSONEncoder().encode(incomplete).write(to:exported.appendingPathComponent("project.json"))
        let recovery=scratch.appendingPathComponent("Recovered")
        do {_=try ProjectFolderExport.restore(exported,in:recovery);throw WorkError("Missing spot CSV was offered as complete")}
        catch let error as ProjectFolderExport.IncompleteChecks {try check(error.files==["Missing spot.csv"] && !fm.fileExists(atPath:recovery.appendingPathComponent(incomplete.id.uuidString).path),"canceling incomplete restore publishes no project")}
        let recovered=try ProjectFolderExport.restore(exported,in:recovery,recoverIncompleteChecks:true)
        let recoveredRoot=recovery.appendingPathComponent(recovered.uuidString)
        try check(!ProjectFolderExport.regularMember(recoveredRoot.appendingPathComponent("Spot checks/Missing spot.csv"),in:recoveredRoot),"explicit recovery retains the missing check as unavailable")
        print("Verified a project duplicated with its targets, revisions and kept imports, shown in the Library, deleted and put back, and its revisions listed on the overview.")
        print("Verified a layout's calibration curve is copied by Duplicate and Export, recovered by Restore, and identified for relinking in legacy projects.")
    }
    /// A verification run keeps its preferences in its own folder, and writes none into the person's Preferences.
    func verifyPreferencesPlace()throws {
        guard let file=verificationPreferences,let folder=verificationDirectory else{throw WorkError("Preferences verification: the run has a folder of its own")}
        appPreferences.set("kept",forKey:"verification.place");CFPreferencesAppSynchronize(file.path as CFString)
        let home=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
        let stray=((try? FileManager.default.contentsOfDirectory(atPath:home.path)) ?? []).filter{$0.hasPrefix("LightpressPrinterProfiler.Verification."+folder.lastPathComponent) || $0.hasPrefix(file.lastPathComponent+".plist")}
        guard file.path.hasPrefix(folder.path),(NSDictionary(contentsOf:URL(fileURLWithPath:file.path+".plist")) as? [String:Any])?["verification.place"] as? String=="kept",stray.isEmpty else{
            throw WorkError("Preferences verification: the run's preferences are kept in its own folder and nowhere else: \(file.path) \(stray)")
        }
        print("Verified a verification run keeps its preferences in its own folder.")
    }
    /// Work done with no project added to an existing project: what arrives and where, what the project keeps of its
    /// own, a failure partway, Undo, and the sheets that lead to it.
    func verifyWorkMerge()throws {
        func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Work merge verification: "+detail)}}
        let fm=FileManager.default
        guard let bytes=CGColorSpace(name:CGColorSpace.sRGB)?.copyICCData() as Data? else{throw WorkError("Work merge verification: no profile to keep as a revision")}
        func put(_ data:Data,_ path:String,in folder:URL)throws->WorkFile {
            var file=WorkFile(id:UUID(),path:path);let url=OpenWork.member(file,folder)
            try fm.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true);try data.write(to:url)
            file.digest=try OpenWork.stream(url).digest;return file
        }
        let rows=["1 \"A1\" 0 0 0","2 \"A2\" 50 50 50","3 \"A3\" 100 100 100"]
        func target(_ shade:Int)->Data {
            Data(("CTI2\nNUMBER_OF_FIELDS 8\nBEGIN_DATA_FORMAT\nSAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B XYZ_X XYZ_Y XYZ_Z\nEND_DATA_FORMAT\nNUMBER_OF_SETS 3\nBEGIN_DATA\n"+rows.map{$0+" \(shade) 20 20"}.joined(separator:"\n")+"\nEND_DATA\n").utf8)
        }
        func readings(_ count:Int,_ light:Int)->Data {
            Data(("CTI3\nDEVICE_CLASS \"OUTPUT\"\nNUMBER_OF_FIELDS 8\nBEGIN_DATA_FORMAT\nSAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B LAB_L LAB_A LAB_B\nEND_DATA_FORMAT\nNUMBER_OF_SETS \(count)\nBEGIN_DATA\n"+rows.prefix(count).map{$0+" \(light) 1 2"}.joined(separator:"\n")+"\nEND_DATA\n").utf8)
        }
        func charted(_ shade:Int,in folder:URL,sessions counts:[Int])throws->ProjectChart {
            let file=try put(target(shade),"Chart \(shade).ti2",in:folder)
            var chart=try ProjectChart(file:file,chart:try WorkTable.read(OpenWork.member(file,folder)).first!)
            for (index,count) in counts.enumerated() {chart.sessions.append(.init(file:try put(readings(count,40+index),"Session \(index+1).ti3",in:folder),count:count))}
            return chart
        }
        // The work: a target, a revision of its own and one in a kept import, an imported chart read in part and
        // then in full, extra readings, a print job's worth of condition, and a spot check.
        var w=ProfileProject(id:UUID());w.unfiled=true;w.created=Date();w.condition=["printerModel":"Canon PRO-6600","paperName":"Matte"];w.total=96
        let from=directory(w.id),own=ProjectRevision(id:UUID(),name:"Loose.icc",added:Date(timeIntervalSince1970:1_700_000_000),profileDescription:"Loose")
        let ownFile=from.appendingPathComponent("Revisions/"+own.id.uuidString+"/Loose.icc")
        try fm.createDirectory(at:ownFile.deletingLastPathComponent(),withIntermediateDirectories:true);try bytes.write(to:ownFile)
        let chartFolder=from.appendingPathComponent(".restored-targets/"+UUID().uuidString+"/Made chart")
        try fm.createDirectory(at:chartFolder,withIntermediateDirectories:true);try Data("made".utf8).write(to:chartFolder.appendingPathComponent("note.txt"))
        let packageID=UUID(),package=keptRoot.appendingPathComponent(packageID.uuidString+".lightpresswork"),member=try put(bytes,"Built.icc",in:package)
        var kept=WorkRecord(name:"Loose build",files:[member]);kept.project=w.id;kept.projectName=w.title
        kept.checks=[SavedCheck(profile:member.id,readings:UUID(),table:0,relationship:PatchPopulation.fresh.rawValue,mapping:ColumnMap(device:[2,3,4],measured:[5,6,7],xyz:false,maximum:100),count:3,
                                median:0.5,percentile95:0.9,worstRow:2,maximum:1,transform:"Apple ColorSync · absolute colorimetric",populations:[PatchGroupStats(population:.fresh,count:3,median:0.5,percentile95:0.9,maximum:1,worstRow:2)])]
        // A scan made in the app, listed twice as a resumed scan's package repeats it. With no raw hash it is no unfinished scan.
        let scan=AcquisitionAttempt(id:UUID(),date:Date(timeIntervalSince1970:1_700_050_000),targetSHA256:"",printJobID:nil,mode:"M1",priorReadingsSHA256:nil,rawSHA256:nil,
                                    outcome:.partial,observations:2,expected:3,spectralBands:0,exitStatus:0,message:"")
        kept.acquisitionAttempts=[scan,scan]
        try JSONEncoder().encode(kept).write(to:package.appendingPathComponent("work.json"))
        let linked=ProjectRevision(id:UUID(),name:"Built.icc",added:Date(timeIntervalSince1970:1_700_100_000),keptWork:packageID,occurrence:member.id,profileDescription:"Built")
        let chart=try charted(10,in:from,sessions:[2,3]),extra=try put(readings(3,60),"Extra.ti3",in:from)
        let spot=SpotCheck(id:UUID(),date:Date(timeIntervalSince1970:1_700_200_000),file:"Spot check.csv",condition:"M1",patches:2,mean:1.5,largest:2.5,largestPatch:"A2",reference:"Earlier chart",referenceSHA256:"0123456789abcdef")
        try fm.createDirectory(at:from.appendingPathComponent("Spot checks"),withIntermediateDirectories:true)
        try Data("work".utf8).write(to:from.appendingPathComponent("Spot checks/Spot check.csv"))
        w.targets=[chartFolder];w.revisions=[own,linked];w.chart=chart;w.extraReadings=[extra];w.spotChecks=[spot]
        // A layout whose curve is kept outside the work's folder: the merge leaves the project's own layout as it is and copies no curve.
        let workCurve=fm.temporaryDirectory.appendingPathComponent("Lightpress Printer Profiler merge curve "+UUID().uuidString+".cal");try Data("CAL\n".utf8).write(to:workCurve)
        defer{try? fm.removeItem(at:workCurve)}
        w.layout=TargetPreset(fields:[:],menus:["cal":1],rulerSpan:0,manualSpan:0,calibration:workCurve.path,plannerTotal:96,validation:0,repeats:0,boundary:12)
        try writeProject(w)
        // Two projects to add it to: one with nothing of its own, one with a chart, a spot check of the same name and another paper.
        var plain=ProfileProject(id:UUID());plain.name="Plain project";plain.condition=w.condition;plain.total=120;plain.stage=3
        plain.layout=TargetPreset(fields:[:],menus:["cal":1],rulerSpan:0,manualSpan:0,calibration:"/Elsewhere/Plain.cal",plannerTotal:120,validation:0,repeats:0,boundary:12)
        try writeProject(plain)
        var full=ProfileProject(id:UUID());full.name="Full project";full.condition=["printerModel":"Canon PRO-6600","paperName":"Gloss","qualitySetting":"High"];full.total=240
        full.chart=try charted(30,in:directory(full.id),sessions:[3])
        let theirs=SpotCheck(id:UUID(),date:Date(timeIntervalSince1970:1_600_000_000),file:"Spot check.csv",condition:"M0",patches:1,mean:0.5,largest:0.5,largestPatch:"A1")
        try fm.createDirectory(at:directory(full.id).appendingPathComponent("Spot checks"),withIntermediateDirectories:true)
        try Data("project".utf8).write(to:directory(full.id).appendingPathComponent("Spot checks/Spot check.csv"))
        full.spotChecks=[theirs];try writeProject(full)
        let imported=overviewFacts(full).events.filter{$0.what=="Target imported"}
        try check(imported.count==1,"a project's imported target is one history row, got \(imported.count)")
        try check(imported.first?.detail=="Chart 30.ti2","the imported target's row names its file, got \(imported.first?.detail ?? "none")")
        try check(imported.first?.date != nil,"the imported target's row is dated when its copy was written")
        var trash=[URL]()
        defer{
            for id in [w.id,plain.id,full.id] {try? fm.removeItem(at:directory(id))}
            try? fm.removeItem(at:package);for url in trash {try? fm.removeItem(at:url)}
            // The form is cleared too: it holds the last project's print condition, which the next work would start from.
            addedWork?.expiry.cancel();addedWork=nil;undoDeleteInterval=10;pendingProjectSave?.cancel();currentProjectID=nil;project=nil
            printerSetup.startSetup(named:nil);navigate(to:stages.count,refresh:true)
        }
        func listing(_ folder:URL)->[String] {(fm.enumerator(at:folder,includingPropertiesForKeys:nil)?.compactMap{($0 as? URL)?.path.replacingOccurrences(of:folder.path,with:"")} ?? []).sorted()}
        func record(_ id:UUID)throws->Data {try Data(contentsOf:directory(id).appendingPathComponent("project.json"))}
        func snapshot()throws->[Data] {try [record(w.id),record(plain.id),record(full.id),Data(contentsOf:package.appendingPathComponent("work.json"))]}
        func lists()->[[String]] {[listing(from),listing(directory(plain.id)),listing(directory(full.id))]}
        func staged()->Bool {((try? fm.contentsOfDirectory(atPath:projectRoot.path)) ?? []).contains{$0.hasPrefix(".merge-")}}
        // What Measure & review would offer for a chart: the sets, the one chosen, and whether each is complete.
        func measured(_ p:ProfileProject,_ digest:String?)throws->[String] {
            var asked=p;asked.activeTarget=digest
            guard let found=try projectMeasurements(asked) else{return ["none"]}
            return found.sets.map{($0.file.digest ?? "")+(found.isComplete($0) ? " complete":" partial")}+["chosen "+(found.selection?.file.digest ?? "none")]+found.issues
        }
        // The import holds a check of the linked revision: the overview lists it only once Save Check to Library has dated it.
        func latest(_ facts:ProjectOverviewFacts)->String {facts.standing.first{$0.0=="Latest check"}?.1 ?? "none"}
        var facts=overviewFacts(w)
        try check(!facts.events.contains{$0.what=="Readings check"},"a kept import's undated check is not in the history: \(facts.events.map(\.what))")
        try check(latest(facts).hasPrefix("Spot check"),"with no saved readings check, Latest check names the spot check, got \(latest(facts))")
        let scans=facts.events.filter{$0.what=="Chart read" && $0.detail=="2 of 3 patches · M1"}
        try check(scans.count==1,"a scan listed twice in a kept package is one Chart read row “2 of 3 patches · M1”, got \(scans.count)")
        try check(scans.first?.date==scan.date,"the scan's row is dated when it was read, got \(String(describing:scans.first?.date))")
        let importName=kept.name
        if let evidence=kept.files.first(where:{$0.id==kept.evidence}) {
            kept.name="Check · "+evidence.name;try JSONEncoder().encode(kept).write(to:package.appendingPathComponent("work.json"))
            let history=overviewFacts(w).events.filter{$0.what=="Readings check"}
            try check(history.count==1 && history[0].date==nil,"legacy explicit check has an unknown date")
            kept.name=importName
        }
        kept.checked=Date(timeIntervalSince1970:1_700_300_000)
        try JSONEncoder().encode(kept).write(to:package.appendingPathComponent("work.json"))
        facts=overviewFacts(w)
        let saved=facts.events.filter{$0.what=="Readings check"}
        try check(saved.count==1,"a saved readings check of one profile is one history row, got \(saved.count)")
        try check(saved.first?.date==kept.checked,"the history row is dated when the check was saved, got \(String(describing:saved.first?.date))")
        try check(saved.first?.detail=="r2 · Independent check · unseen recipe · 3 patches · median 0.50 · worst 1.00 ΔE00","the history row names revision r2 and each patch group's figures, got \(saved.first?.detail ?? "none")")
        try check(latest(facts).hasPrefix("Readings check, "),"Latest check names the readings check saved after the spot check, got \(latest(facts))")
        // A profile built with no print recorded, no patches designed and no refinement: every step it needed is done and none reads Not done.
        try check(facts.stages.map(\.word)==["Done","Optional","Done","Done · Chart read; no print recorded","Done","Done","Optional · done","Optional"],"the work's steps, expected its path done and its checks counted, got \(facts.stages.map(\.word))")
        try check(facts.caption=="Steps · profile built","the work's caption, expected “Steps · profile built”, got \(facts.caption)")
        let readingsValue=facts.standing.first{$0.0=="Readings"}?.1
        try check(readingsValue=="3 measurement sets · 2 complete","the work's Readings, expected “3 measurement sets · 2 complete”, got \(readingsValue ?? "none")")
        // The Profiles list reads a kept import's profile alone: a damaged chart beside it does not hide it, and the
        // profile itself is listed only while its bytes match the record.
        let lone=keptRoot.appendingPathComponent(UUID().uuidString+".lightpresswork");trash.append(lone)
        let loneICC=try put(bytes,"Lone.icc",in:lone);var loneChart=try put(Data("chart".utf8),"Chart.tif",in:lone);loneChart.digest=String(repeating:"0",count:64)
        try JSONEncoder().encode(WorkRecord(name:"Lone import",files:[loneICC,loneChart])).write(to:lone.appendingPathComponent("work.json"))
        let loneListed=catalogProfiles().filter{$0.origin=="Lone import"}
        try check(loneListed.count==1,"a kept import with a damaged chart lists its intact profile once, got \(loneListed.count) entries")
        try check(loneListed.first?.digest==loneICC.digest,"the kept import's profile is listed with its recorded digest \(loneICC.digest ?? ""), got \(loneListed.first?.digest ?? "none")")
        guard let p3=CGColorSpace(name:CGColorSpace.displayP3)?.copyICCData() as Data? else{throw WorkError("Work merge verification: no Display P3 profile")}
        try p3.write(to:OpenWork.member(loneICC,lone))
        try check(!catalogProfiles().contains{$0.origin=="Lone import"},"a kept import's profile whose bytes no longer match its record is not listed")
        try fm.removeItem(at:lone)
        let start=try snapshot(),startLists=lists(),wanted=try measured(w,chart.target.digest)
        try check(wanted.count==4 && wanted[0].hasSuffix(" partial") && wanted[1].hasSuffix(" complete") && wanted[2].hasSuffix(" complete") && wanted[3]=="chosen "+(chart.sessions[1].file.digest ?? ""),"the work's chart is read in part, then in full, with other readings beside it: \(wanted)")

        // Spot Read's Compare with: a project with no readings says so and names no other page.
        reloadLibrary()
        guard let plainSource=spotSources().first(where:{$0.name=="Plain project"}) else{throw WorkError("Work merge verification: Spot Read offers the plain project under Compare with")}
        do{_=try plainSource.load();throw WorkError("Work merge verification: comparing with a project with no readings is refused")}
        catch let refused as WorkError where refused.message.hasPrefix("“Plain project”") {
            try check(refused.message.contains("no chart readings yet"),"comparing with a project with no readings says it has none yet, got \(refused.message)")
            try check(!refused.message.contains("Measure & review"),"comparing with a project with no readings names no other page, got \(refused.message)")
        }
        // Into a project with no chart: everything arrives, the chart whole, and the project keeps what is its own.
        var merge=try addUnfiledWork(w,to:plain.id);trash.append(merge.trashed)
        var p=try loadProject(plain.id)
        let into=directory(plain.id)
        try check(p.targets.count==1 && p.targets[0].path.hasPrefix(into.path+"/.restored-targets/") && (try? String(contentsOf:p.targets[0].appendingPathComponent("note.txt"),encoding:.utf8))=="made"
                  && p.revisions==[own,linked] && fm.contentsEqual(atPath:revisionURL(own,in:plain.id).path,andPath:merge.trashed.appendingPathComponent("Revisions/"+own.id.uuidString+"/Loose.icc").path)
                  && fm.isReadableFile(atPath:revisionURL(linked,in:plain.id).path),"the work's target and both its revisions are in the project, with the target's place rewritten: \(p.targets.map(\.path))")
        try check(p.chart==chart && p.extraReadings==[extra] && ([chart.target,extra]+chart.sessions.map(\.file)).allSatisfy{(try? OpenWork.stream(OpenWork.member($0,into)).digest)==$0.digest}
                  && (try measured(p,chart.target.digest))==wanted,"a project with no chart takes the work's chart whole, sessions and counts included: \((try? measured(p,chart.target.digest)) ?? [])")
        try check(p.spotChecks==[spot] && (try? String(contentsOf:into.appendingPathComponent("Spot checks/Spot check.csv"),encoding:.utf8))=="work","the work's spot check is in the project under its own name")
        let moved=keptEntries().first{$0.0.lastPathComponent==package.lastPathComponent}?.1
        try check(moved?.project==plain.id && moved?.projectName=="Plain project" && moved?.files==[member] && keptEntries().filter{$0.1.project==w.id}.isEmpty,"the import kept with the work is kept with the project")
        try check(p.condition==plain.condition && p.total==120 && p.stage==3 && p.name=="Plain project" && p.unfiled==nil && p.layout==plain.layout && !listing(into).contains{$0.hasSuffix(".cal")},
                  "the project keeps its own print condition, patch plan, stage and layout with its curve reference, and no curve is copied in: layout curve \(p.layout?.calibration ?? "none"), expected /Elsewhere/Plain.cal")
        try check(!fm.fileExists(atPath:from.path) && fm.fileExists(atPath:merge.trashed.appendingPathComponent("project.json").path) && !staged(),"the work's folder is in the Trash once the project holds everything, and nothing is left of the copying")
        try undo(merge)
        try check(try snapshot()==start && lists()==startLists && !fm.fileExists(atPath:merge.trashed.path),"Undo puts the work, the project and the kept import back exactly as they were: \(zip(lists(),startLists).map{$0==$1})")

        // Into a project that has a chart: the work's chart becomes a target with its readings tied to it.
        let own30=try loadProject(full.id).chart!,theirReadings=try measured(full,own30.target.digest)
        merge=try addUnfiledWork(w,to:full.id);trash.append(merge.trashed)
        p=try loadProject(full.id)
        try check(p.chart==own30 && p.targets.count==2 && p.targets[1].lastPathComponent=="Chart 10" && fm.contentsEqual(atPath:p.targets[1].appendingPathComponent("Chart 10.ti2").path,andPath:merge.trashed.appendingPathComponent("Files/"+chart.target.id.uuidString+"/Chart 10.ti2").path)
                  && p.extraReadings==[extra]+chart.sessions.map(\.file) && chart.sessions.allSatisfy{p.readingTargets?[$0.file.id.uuidString]==chart.target.digest} && p.measurementSelection?[chart.target.digest ?? ""]==chart.sessions[1].file.digest,
                  "a project with a chart of its own keeps it, and takes the work's as a target with each session's readings tied to it: \(p.targets.map(\.lastPathComponent))")
        let after=try measured(p,chart.target.digest)
        try check(Set(after)==Set(wanted) && after.last==wanted.last && after.filter{$0.hasSuffix(" partial")}.count==1 && (try measured(p,own30.target.digest))==theirReadings,
                  "the work's readings are offered for its chart as before, each as complete or partial as it was, and the project's own chart is read as before: \(after) against \(wanted)")
        let names=(p.spotChecks ?? []).map(\.file)
        try check(names==["Spot check.csv","Spot check 2.csv"] && p.spotChecks?[0]==theirs && p.spotChecks?[1].id==spot.id && p.spotChecks?[1].mean==spot.mean
                  && (try? String(contentsOf:directory(full.id).appendingPathComponent("Spot checks/Spot check.csv"),encoding:.utf8))=="project" && (try? String(contentsOf:directory(full.id).appendingPathComponent("Spot checks/Spot check 2.csv"),encoding:.utf8))=="work",
                  "two spot checks of one file name are both kept, each record opening its own file: \(names)")
        try check(p.condition==full.condition && p.total==240,"the project keeps its own print condition and patch plan")
        try undo(merge)
        try check(try snapshot()==start && lists()==startLists,"Undo restores a project that had a chart of its own")

        merge=try addUnfiledWork(w,to:plain.id);trash.append(merge.trashed)
        let addedTarget=try loadProject(plain.id).targets[0],edited=addedTarget.appendingPathComponent("note.txt"),later=addedTarget.appendingPathComponent("Later notes.txt")
        try Data("Edited".utf8).write(to:edited);try Data("Later".utf8).write(to:later)
        try undo(merge)
        try check((try String(contentsOf:edited,encoding:.utf8))=="Edited" && (try String(contentsOf:later,encoding:.utf8))=="Later" && fm.fileExists(atPath:from.path),"Undo restores the unfiled work and preserves edited and later files")
        try fm.removeItem(at:addedTarget)
        var parent=addedTarget.deletingLastPathComponent()
        while parent.path != into.path,(try? fm.contentsOfDirectory(atPath:parent.path).isEmpty)==true {
            try fm.removeItem(at:parent);parent=parent.deletingLastPathComponent()
        }
        // A failure partway: a file the work names is missing. Nothing is changed anywhere.
        let lost=from.appendingPathComponent("Spot checks/Spot check.csv"),aside=from.appendingPathComponent("aside.csv")
        try fm.moveItem(at:lost,to:aside)
        try check((try? addUnfiledWork(w,to:full.id))==nil,"a work whose file cannot be copied is not added")
        try fm.moveItem(at:aside,to:lost)
        try check(try snapshot()==start && lists()==startLists && !staged(),"after a failure partway the work, the projects and the kept import are as they were, with nothing left of the copying")

        // A failure later, once files have reached the project: a kept import that no longer matches its record.
        // The project is put back as it was, and the work is not moved to the Trash.
        let built=OpenWork.member(member,package)
        try Data("changed".utf8).write(to:built)
        try check((try? addUnfiledWork(w,to:full.id))==nil,"a work whose kept import cannot be read is not added")
        try bytes.write(to:built)
        try check(try snapshot()==start && lists()==startLists && !staged() && fm.fileExists(atPath:from.appendingPathComponent("project.json").path),"after a failure while installing, what had reached the project is taken out again and every record is as it was: \(zip(lists(),startLists).map{$0==$1})")

        // The sheets. Fields the work leaves blank are no difference; a paper that differs is shown with both values.
        try check(Self.differingCondition(w.condition,plain.condition).isEmpty && Self.differingCondition(["paperName":" "],full.condition).isEmpty
                  && Self.differingCondition(w.condition,full.condition).map{[$0.0,$0.1,$0.2]}==[["Paper","Matte","Gloss"]]
                  && Self.differingCondition(["firmware":"1.2"],[:]).map{$0.2}==["Not recorded"],"only fields the work records with another value count as a difference: \(Self.differingCondition(w.condition,full.condition))")
        func sheet(_ what:String)throws->(window:NSWindow,words:[String]) {
            let limit=Date().addingTimeInterval(5)
            while window.attachedSheet==nil,Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
            guard let found=window.attachedSheet,let content=found.contentView else{throw WorkError("Work merge verification: no sheet for "+what)}
            return (found,descendants(content,NSTextField.self).map(\.stringValue))
        }
        func closed()throws {
            let limit=Date().addingTimeInterval(5)
            while window.attachedSheet != nil,Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
            try check(window.attachedSheet==nil,"the sheet closes")
        }
        navigate(to:stages.count,refresh:true)
        try check(unfiledWork?.id==w.id && knownProjects.map(\.id).contains(full.id),"the work is the one kept for work that is not in a project")
        keepWorkAsProject()
        var asked=try sheet("where to keep the work")
        guard let picker=descendants(asked.window.contentView!,NSPopUpButton.self).first(where:{$0.accessibilityLabel()=="Where to keep the work"}) else{throw WorkError("Work merge verification: the sheet offers where to keep the work")}
        try check(picker.itemTitles.first=="As a New Project" && picker.itemTitles.contains("Add to “Full project”") && picker.itemTitles.contains("Add to “Plain project”") && asked.words.contains("Keep the work that is not in a project"),"Keep Work as a Project offers a new project and each existing one: \(picker.itemTitles)")
        picker.selectItem(withTitle:"Add to “Full project”")
        window.endSheet(asked.window,returnCode:.alertFirstButtonReturn);try closed()
        asked=try sheet("the differing print condition")
        let buttons=descendants(asked.window.contentView!,NSButton.self).map(\.title)
        try check(asked.words.contains("The work and “Full project” record different print conditions") && asked.words.contains("Paper") && asked.words.contains("Matte") && asked.words.contains("Gloss") && !asked.words.contains("Printer model")
                  && buttons.contains("Keep as a New Project") && buttons.contains("Add to Project Anyway") && buttons.contains("Cancel") && fm.fileExists(atPath:from.path),"a differing print condition is shown field by field before anything is moved: \(asked.words) \(buttons)")
        window.endSheet(asked.window,returnCode:.alertSecondButtonReturn);try closed()
        var limit=Date().addingTimeInterval(5)
        while addedWork==nil,Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
        if let at=addedWork?.merge.trashed {trash.append(at)}
        try check(addedWork?.merge.destination==full.id && activeStage==overviewStage && projectID==full.id && stageCommands.contains{$0.title=="Undo Add to Project"} && unfiledWork==nil && !fm.fileExists(atPath:from.path)
                  && (try loadProject(full.id).revisions)==[own,linked],"Add to Project Anyway adds the work, opens the project's overview and offers Undo Add to Project there: \(stageCommands.map(\.title))")
        // Restoring the project and saving it again is no change, so moving between its pages keeps the offer.
        navigate(to:5)
        try check(activeStage==5 && addedWork?.merge.destination==full.id && stageCommands.contains{$0.title=="Undo Add to Project"},"another page of the project keeps Undo Add to Project: \(stageCommands.map(\.title))")
        undoAddWork()
        try check(addedWork==nil,"Undo Add to Project ends the offer")
        // Opening the overview saves the record again, which stamps its modified date; every other field must be the one before the merge.
        func fields(_ data:Data)throws->[String:Any] {var d=(try JSONSerialization.jsonObject(with:data) as? [String:Any]) ?? [:];d["modified"]=nil;return d}
        let restored=try fields(record(full.id)),before=try fields(start[2])
        let differing=Set(restored.keys).union(before.keys).filter{!NSDictionary(dictionary:[$0:restored[$0] ?? NSNull()]).isEqual(to:[$0:before[$0] ?? NSNull()])}.sorted()
        try check(differing.isEmpty,"Undo Add to Project leaves the project's record on disk as it was before the work was added; differing: \(differing)")
        try check(fm.fileExists(atPath:from.appendingPathComponent("project.json").path),"Undo Add to Project puts the work back in its folder")
        try check(projectID==full.id && activeStage==overviewStage,"Undo Add to Project opens the project's overview: project \(String(describing:projectID)), stage \(activeStage)")
        // A change to the project ends the offer, since Undo would drop it.
        var second=ProfileProject(id:UUID());second.unfiled=true;second.created=Date()
        defer{try? fm.removeItem(at:directory(second.id))}
        let loose=try put(readings(3,70),"Second.ti3",in:directory(second.id))
        second.extraReadings=[loose];try writeProject(second)
        openProject(plain.id,at:overviewStage)
        addWork(second,to:plain.id)
        if let at=addedWork?.merge.trashed {trash.append(at)}
        try check(projectID==plain.id && (try loadProject(plain.id).extraReadings)==[loose] && addedWork?.merge.destination==plain.id && stageCommands.contains{$0.title=="Undo Add to Project"},
                  "work added to the open project is in its record, and the offer stands: \(stageCommands.map(\.title))")
        changeCompletion()
        try check(addedWork==nil && !stageCommands.contains{$0.title=="Undo Add to Project"} && (try loadProject(plain.id).extraReadings)==[loose],"changing the project ends Undo Add to Project and keeps the change: \(stageCommands.map(\.title))")
        undoDeleteInterval=0.6
        addWork(w,to:full.id)
        if let at=addedWork?.merge.trashed {trash.append(at)}
        limit=Date().addingTimeInterval(3)
        while stageCommands.contains(where:{$0.title=="Undo Add to Project"}),Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.05))}
        undoAddWork()
        try check(addedWork==nil && !stageCommands.contains{$0.title=="Undo Add to Project"} && !fm.fileExists(atPath:from.path) && (try loadProject(full.id).revisions)==[own,linked],"when its time is up the offer goes and the work stays in the project")
        // With its own chart and Chart 10, Design patches and Target layout open on the saved charts, and offer the draft.
        try check(projectID==full.id,"Full project is open for the draft checks, got \(String(describing:projectID))")
        defer{draftingTarget=nil}
        navigate(to:1)
        try check(descendants(detailController.view,ImportedTargetView.self).count==1,"Design patches in work with a chart of its own shows the saved chart")
        guard let newDraft=stageCommands.first(where:{$0.title=="New Target Draft"}) else{throw WorkError("Work merge verification: Design patches by a saved chart offers New Target Draft, got \(stageCommands.map(\.title))")}
        _=newDraft.button.sendAction(newDraft.button.action,to:newDraft.button.target)
        try check(draftingTarget==true,"New Target Draft sets the draft flag, got \(String(describing:draftingTarget))")
        try check(plannerContent.isDescendant(of:detailController.view),"New Target Draft on Design patches shows the planner")
        try check(descendants(detailController.view,ImportedTargetView.self).isEmpty,"New Target Draft on Design patches takes the saved chart off the page")
        try check(stageCommands.map(\.title).contains("Saved Charts"),"the planner in work with charts offers Saved Charts, got \(stageCommands.map(\.title))")
        navigate(to:2)
        try check(layoutDraft.map{$0.shell.isDescendant(of:detailController.view)}==true,"Target layout keeps the draft and shows the layout")
        let draftActions=NSApp.mainMenu!.item(withTitle:"Actions")!.submenu!;menuNeedsUpdate(draftActions)
        try check(draftActions.items.map(\.title)==["Generate Targets…","Choose Curve…","Saved Charts"],"Target layout's Actions menu in work with charts, expected Generate Targets…, Choose Curve…, and Saved Charts, got \(draftActions.items.map(\.title))")
        guard let back=menuOnlyCommands.first(where:{$0.title=="Saved Charts"}) else{throw WorkError("Work merge verification: Target layout lists Saved Charts among its menu commands")}
        _=back.button.sendAction(back.button.action,to:back.button.target)
        try check(draftingTarget==false,"Saved Charts clears the draft flag, got \(String(describing:draftingTarget))")
        try check(activeStage==2,"Saved Charts stays on Target layout, got stage \(activeStage)")
        try check(descendants(detailController.view,ImportedTargetView.self).count==1,"Saved Charts on Target layout brings the saved chart back")
        try check(stageCommands.map(\.title).contains("New Target Draft"),"the saved chart on Target layout offers New Target Draft again, got \(stageCommands.map(\.title))")
        // A chart generated from the draft becomes the chosen chart, and Target layout shows it with the Chart menu.
        showDraft(true)
        navigate(to:2)
        try check(layoutDraft.map{$0.shell.isDescendant(of:detailController.view)}==true,"New Target Draft on Target layout shows the layout before generating")
        let earlier=activeDesign(project!)?.file.digest
        let generated=fm.temporaryDirectory.appendingPathComponent("Lightpress Printer Profiler generated chart "+UUID().uuidString);trash.append(generated)
        try fm.createDirectory(at:generated,withIntermediateDirectories:true);try target(40).write(to:generated.appendingPathComponent("chart.ti2"))
        let generatedDigest=try OpenWork.stream(generated.appendingPathComponent("chart.ti2")).digest
        recordTarget(generated,for:full.id)
        try check(project?.activeTarget==generatedDigest,"a chart generated from the draft becomes the chosen chart \(generatedDigest), got \(project?.activeTarget ?? "none")")
        try check(draftingTarget==nil,"recording a generated chart clears the draft flag, got \(String(describing:draftingTarget))")
        try check(activeStage==2,"recording a generated chart stays on Target layout, got stage \(activeStage)")
        let shown=descendants(detailController.view,ImportedTargetView.self)
        try check(shown.count==1,"Target layout after Generate shows one saved chart, got \(shown.count)")
        try check(shown.first?.source.file.digest==generatedDigest,"Target layout after Generate shows the new chart \(generatedDigest), got \(shown.first?.source.file.digest ?? "none")")
        guard let chosen=descendants(detailController.view,NSPopUpButton.self).first(where:{$0.accessibilityLabel()=="Chart"}) else{throw WorkError("Work merge verification: Target layout after Generate shows the Chart pop-up")}
        try check(chosen.selectedItem?.representedObject as? String==generatedDigest,"the Chart pop-up selects the new chart \(generatedDigest), got \(String(describing:chosen.selectedItem?.representedObject))")
        let listed=chosen.itemArray.compactMap{$0.representedObject as? String}
        try check(listed.contains(generatedDigest),"the Chart pop-up lists the new chart, got \(listed)")
        try check(earlier.map(listed.contains)==true,"the Chart pop-up still lists the earlier chart \(earlier ?? "none"), got \(listed)")
        print("Verified work that is not in a project added to an existing one: targets, revisions, chart, readings, spot checks and kept imports, a failure partway, Undo, and the sheets that lead to it.")
    }
    /// Add files to library with two projects of one title: the sheet lists both, told apart, and files to the one chosen.
    func verifyKeepSheet()throws {
        func check(_ ok:Bool,_ detail:String)throws{if !ok{throw WorkError("Add files sheet verification: "+detail)}}
        let fm=FileManager.default,folder=fm.temporaryDirectory.appendingPathComponent("Lightpress Printer Profiler keep sheet "+UUID().uuidString)
        var made=[ProfileProject]()
        for (title,since) in [("Twin",1_767_268_800.0),("Twin",1_769_947_200.0),("Third",1_770_000_000.0)] {
            var p=ProfileProject(id:UUID());p.name=title;p.modified=Date(timeIntervalSince1970:since);try writeProject(p);made.append(p)
        }
        let january=made[0],february=made[1],third=made[2]
        var opened:WorkInspector?,keptAt:URL?
        defer{
            opened?.window.close();for p in made {try? fm.removeItem(at:directory(p.id))}
            if let keptAt {try? fm.removeItem(at:keptAt)};try? fm.removeItem(at:folder)
            currentProjectID=nil;project=nil;navigate(to:stages.count,refresh:true)
        }
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        let rows=["1 \"A1\" 0 0 0","2 \"A2\" 50 50 50","3 \"A3\" 100 100 100"]
        for name in ["First","Second"] {
            try Data(("CTI2\nNUMBER_OF_FIELDS 8\nBEGIN_DATA_FORMAT\nSAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B XYZ_X XYZ_Y XYZ_Z\nEND_DATA_FORMAT\nNUMBER_OF_SETS 3\nBEGIN_DATA\n"+rows.map{$0+" 20 20 20"}.joined(separator:"\n")+"\nEND_DATA\n").utf8).write(to:folder.appendingPathComponent(name+".ti2"))
        }
        try Data(("CTI3\nDEVICE_CLASS \"OUTPUT\"\nNUMBER_OF_FIELDS 8\nBEGIN_DATA_FORMAT\nSAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B LAB_L LAB_A LAB_B\nEND_DATA_FORMAT\nNUMBER_OF_SETS 3\nBEGIN_DATA\n"+rows.map{$0+" 50 1 2"}.joined(separator:"\n")+"\nEND_DATA\n").utf8).write(to:folder.appendingPathComponent("Readings.ti3"))
        navigate(to:stages.count,refresh:true);openProject(third.id)
        try check(projectID==third.id,"Third is the open project")
        let before=Set(keptEntries().map(\.0)),count=inspectors.count
        openWork([folder])
        var limit=Date().addingTimeInterval(10)
        while inspectors.count==count,Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.025))}
        guard inspectors.count>count,let w=inspectors.last else{throw WorkError("Add files sheet verification: the folder did not open")}
        opened=w
        try check(w.work.record.files.count==3 && w.work.record.project==third.id,"the folder opens as three files in the open project: \(w.work.record.files.map(\.path))")
        w.keepDialog()
        limit=Date().addingTimeInterval(5)
        while w.window.attachedSheet==nil,Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
        guard let sheet=w.window.attachedSheet,let picker=descendants(sheet.contentView!,NSPopUpButton.self).first(where:{$0.itemTitles.first=="Unassigned"})
        else{throw WorkError("Add files sheet verification: no Project pop-up in the Add files sheet")}
        let twins=picker.itemArray.filter{[january.id,february.id].contains($0.representedObject as? UUID)}.map(\.title)
        try check(picker.numberOfItems==2+knownProjects.count,"the pop-up lists Unassigned, New project and each of the \(knownProjects.count) projects: \(picker.itemTitles)")
        try check(picker.selectedItem?.representedObject as? UUID==third.id,"the open project, Third, is preselected, not \(picker.titleOfSelectedItem ?? "nothing")")
        try check(twins.count==2 && Set(twins).count==2 && twins.allSatisfy{$0.hasPrefix("Twin · ")},"both projects titled Twin are listed, each with a different label: \(twins)")
        guard let adds=descendants(sheet.contentView!,NSTextField.self).first(where:{$0.accessibilityLabel()=="Files that will be added"}),
              let table=descendants(sheet.contentView!,SortableDataTable.self).first,
              let confirm=descendants(sheet.contentView!,NSButton.self).first(where:{$0.title=="Add files"})
        else{throw WorkError("Add files sheet verification: no Files that will be added line, file list or Add files button in the sheet")}
        let shown=w.work.record.files,readings=(0..<table.numberOfRows).filter{shown[table.sourceRow($0)].ext=="ti3"}
        table.selectRowIndexes(IndexSet(readings),byExtendingSelection:false)
        try check(adds.stringValue=="Adds 3 files: 1 selected and 2 more that come with them (First.ti2, Second.ti2). Readings with no chart recorded bring every chart.","with only Readings.ti3 selected, the line names both charts it brings and why: \(adds.stringValue)")
        try check(adds.toolTip?.split(separator:"\n").count==3,"the line's tooltip lists the 3 added paths: \(adds.toolTip ?? "none")")
        table.selectRowIndexes(IndexSet(),byExtendingSelection:false)
        try check(!confirm.isEnabled,"Add files is off with no file selected")
        table.selectRowIndexes(IndexSet(integersIn:0..<table.numberOfRows),byExtendingSelection:false)
        try check(adds.stringValue=="Adds 3 files.","with every file selected the line reads only the count: \(adds.stringValue)")
        try check(confirm.isEnabled,"Add files is on again with every file selected")
        picker.selectItem(at:picker.indexOfItem(withRepresentedObject:january.id))
        w.window.endSheet(sheet,returnCode:.alertFirstButtonReturn)
        limit=Date().addingTimeInterval(10)
        while !w.kept,Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.025))}
        let added=keptEntries().filter{!before.contains($0.0)}
        keptAt=added.first?.0
        try check(w.kept && added.count==1,"Add files keeps one import: \(added.map(\.0.lastPathComponent))")
        try check(added[0].1.project==january.id && added[0].1.projectName=="Twin","the kept import names the Twin chosen (\(january.id)) and its title: \(String(describing:added[0].1.project)), \(added[0].1.projectName ?? "no name")")
        try check(added[0].1.files.count==3,"Add files copies the 3 files the line counted: \(added[0].1.files.map(\.path))")
        print("Verified Add files to library lists two projects of one title apart, counts and names the files it adds, and files to the one chosen.")
    }
    func verifyProfiling(){
        guard let root=verificationDirectory else{exit(2)}
        do{
            try verifyPatchHandling(at:root)
            try verifySupplementalTargets(in:root.appendingPathComponent("Supplemental targets"))
            try verifyAcquisitionWorkflow(in:root.appendingPathComponent("Instrument verification"))
            try verifySpotRead()
            try verifyWantedChart(in:root.appendingPathComponent("Wanted chart"))
            try verifyWantedChartDialog(in:root.appendingPathComponent("Wanted chart dialog"))
            try verifyMappingVariantSources()
            try verifySimulatedInstruments(in:root.appendingPathComponent("Simulated instruments"))
            let cuts=root.appendingPathComponent("Joined cuts")
            try verifyJoinedCuts(in:cuts)
            try verifyJoinedCutRoute(in:cuts)
            print("Verified profiling workflows and native multi-cut build routing.");NSApp.terminate(nil)
        }catch{fputs(error.localizedDescription+"\n",stderr);exit(1)}
    }
    func verify(){
        func checkImport(_ expected:String){
            let file=NSApp.mainMenu!.item(withTitle:"File")!.submenu!
            let command=file.items.first{$0.keyEquivalent=="o"}!
            window.makeKeyAndOrderFront(nil);file.update()
            precondition(validateMenuItem(command) && command.title==expected,"Unexpected import command for stage \(activeStage): \(command.title)")
        }
        func checkHomeAlignment(){
            window.layoutIfNeeded()
            let page=detailController.view.subviews[0],group=page.subviews[0] as! NSStackView
            for row in group.arrangedSubviews {
                precondition(abs(row.convert(row.bounds,to:page).midX-page.bounds.midX)<1)
            }
        }
        precondition(activeStage==stages.count);checkHomeAlignment();checkImport("Import Project or Files…")
        if let verificationDirectory,let host=window.contentView?.superview,
           let bitmap=host.bitmapImageRepForCachingDisplay(in:host.bounds) {
            host.cacheDisplay(in:host.bounds,to:bitmap)
            try! bitmap.representation(using:.png,properties:[:])!.write(to:verificationDirectory.appendingPathComponent("welcome.png"))
        }
        let goMenu=NSApp.mainMenu!.item(withTitle:"Go")!.submenu!,menuItem=goMenu.items.first{$0.action == #selector(goToStage) && $0.tag==2}!
        precondition(goMenu.item(withTitle:"Target Layout…")==nil && menuItem.title==stages[2].0 && menuItem.keyEquivalent=="3","Target layout has one Go command, the one with ⌘3")
        precondition(NSApp.helpMenu?.items.map(\.title)==["Lightpress Printer Profiler Concepts",WorkflowHelp.guideTitle,"Set Up ArgyllCMS…","ArgyllCMS Documentation"] && Bundle.main.url(forResource:"printed-sheet",withExtension:"html",subdirectory:"Help") != nil && Bundle.main.url(forResource:"LICENSE",withExtension:"txt",subdirectory:"Help") != nil,"Help must include ArgyllCMS setup and the app must bundle the guide and license.")
        showConcepts()
        let listed=concepts.flatMap{$0.window.contentView}.map{descendants($0,NSTextField.self).map(\.stringValue)} ?? []
        precondition(SettingHelp.allCases.allSatisfy{listed.contains($0.guidance) && listed.contains($0.listing.heading)} && helpConcepts().map(\.topics.count).reduce(0,+)==SettingHelp.allCases.count+WorkflowHelp.tasks.values.map(\.count).reduce(0,+)
                     && ["Printer setup","Design patches","Target layout","Print & inspect","Validate","Profiles"].allSatisfy(listed.contains),"Lightpress Printer Profiler Concepts lists every help text once, under its page")
        if let concepts,let content=concepts.window.contentView {
            let labels=descendants(content,NSTextField.self).filter{$0 !== concepts.noMatch},headings=labels.filter{$0.accessibilityRole()==NSAccessibility.Role(rawValue:"AXHeading")}
            let expected=helpConcepts().flatMap{[$0.page]+$0.topics.map(\.heading)}
            precondition(headings.map(\.stringValue)==expected,"Concepts' page titles and topic headings are accessibility headings, and nothing else is: \(headings.map(\.stringValue))")
            func search(_ text:String){concepts.filter.stringValue=text;concepts.applyFilter()}
            let lastHeading=SettingHelp.allCases.last!.listing.heading,words=lastHeading.split(whereSeparator:\.isWhitespace)
            search(words.joined(separator:" "))
            var index=0
            for page in helpConcepts() {
                let title=headings[index];index+=1;var kept=false
                for topic in page.topics {
                    let heading=headings[index],body=labels.first{$0.stringValue==topic.text}!;index+=1
                    let matches=words.allSatisfy{[page.page,topic.heading,topic.text,topic.keywords].joined(separator:" ").localizedStandardContains(String($0))};kept = kept || matches
                    precondition(heading.isHidden != matches,"Searching Concepts for \(words) \(matches ? "shows":"hides") the heading \(topic.heading)")
                    precondition(body.isHidden != matches,"Searching Concepts for \(words) \(matches ? "shows":"hides") the text under \(topic.heading)")
                }
                precondition(title.isHidden != kept,"Searching Concepts for \(words) \(kept ? "shows":"hides") the page title \(page.page)")
            }
            precondition(headings.contains{$0.stringValue==lastHeading && !$0.isHidden} && concepts.noMatch.isHidden,"Searching Concepts for the last topic's heading shows that topic and no no-match line")
            search("target layout")
            precondition(headings.contains{$0.stringValue=="Pass span" && !$0.isHidden},"Page names find the settings on that page.")
            search("How do I resume a scan?")
            precondition(headings.contains{$0.stringValue=="Start or resume a scan" && !$0.isHidden},"Task words find scan recovery.")
            helpMenuSearch.searchForItems(withSearch:"resume a scan",resultLimit:2){items in
                precondition(items.count<=2 && items.contains{self.helpMenuSearch.localizedTitles(forItem:$0)==["Measure & review","Start or resume a scan"]},"The macOS Help menu finds the same task.")
            }
            search("verify screenshots")
            let guide=descendants(content,NSButton.self).first{$0.title=="Open illustrated guide"}
            precondition(guide?.isHidden==false,"Task keywords find the guide and its link.")
            search("zzqxjv")
            precondition(guide?.isHidden==true,"The guide link hides with its topic.")
            precondition(headings.allSatisfy(\.isHidden),"A search nothing matches hides every title in Concepts")
            precondition(!concepts.noMatch.isHidden,"A search nothing matches shows \"No help text matches this search.\"")
            search("")
            precondition(!headings.contains(where:\.isHidden) && !labels.contains(where:\.isHidden),"Clearing the Concepts search shows every title and text")
            precondition(concepts.noMatch.isHidden,"Clearing the Concepts search hides the no-match line")
            precondition(descendants(content,NSTextField.self).filter{$0 !== concepts.noMatch}.map(\.stringValue)==labels.map(\.stringValue),"Clearing the Concepts search restores the full list")
            concepts.window.makeKeyAndOrderFront(nil)
            let find=NSApp.mainMenu!.item(withTitle:"Edit")!.submenu!.items.first{$0.action == #selector(findProject)}!
            precondition(validateMenuItem(find) && find.title=="Find in Concepts","With Concepts in front, Edit's ⌘F item reads Find in Concepts and is on: \(find.title)")
            precondition(NSApp.sendAction(find.action!,to:find.target,from:find) && concepts.filter.currentEditor() != nil,"Find in Concepts puts the cursor in the Concepts search field")
            concepts.window.close();window.makeKeyAndOrderFront(nil)
            // No project is saved yet, so Home is the welcome page without the project search: Find Project reads again but stays off.
            precondition(!validateMenuItem(find) && projectSearch.window==nil,"With the main window in front on the welcome page, expected Edit's ⌘F item off, as there is no project search to find in")
            precondition(find.title=="Find Project","With the main window in front, expected Edit's ⌘F item to read Find Project again, got \(find.title)")
        }
        concepts?.window.close()
        let additional=descendants(printerSetup.view,NSButton.self).first{$0.title=="Additional settings"}
        precondition((additional?.cell as? NSButtonCell)?.showsStateBy.contains(.contentsCellMask)==true,"The Additional settings chevron turns when the section opens")
        let railItem=NSApp.mainMenu!.item(withTitle:"View")!.submenu!.items[0]
        precondition(validateMenuItem(railItem) && railItem.title=="Hide Sidebar","The View menu names the sidebar's current state")
        let everyPage=["Projects","Profiles","Printers","Papers","No Project"]+stages.prefix(toolCount).map(\.0)+["Spot Read"]
        precondition(sidebar.pageTitles==everyPage && goMenu.items.filter{$0.action == #selector(goToStage)}.allSatisfy(validateMenuItem),"With no project open the sidebar lists every page and no Go command is off: \(sidebar.pageTitles)")
        // Design patches reports what the chosen source will generate.
        let sourceBefore=patchSource.selectedSegment
        func source(_ index:Int) {patchSource.selectedSegment=index;_=patchSource.sendAction(patchSource.action,to:patchSource.target)}
        source(0)
        precondition(!phaseText.stringValue.contains("RGB cells"),"With Argyll full spread the phase line counts no RGB cells from placeholder recipes: \(phaseText.stringValue)")
        precondition(!phaseText.stringValue.contains("distinct RGB"),"With Argyll full spread the phase line counts no distinct RGB from placeholder recipes: \(phaseText.stringValue)")
        precondition(coverage.stringValue.contains("Placeholders"),"With Argyll full spread the mix line says the colors shown are placeholders: \(coverage.stringValue)")
        let spreadEnds=ArgyllSpread.ends(build:buildCount)
        precondition(grayInput.integerValue==0 && liveAllocation.buttons.map(\.title)==["Full spread  \(buildCount-spreadEnds.white-spreadEnds.black)","Gray axis  0","White, black  \(spreadEnds.white+spreadEnds.black)","Validation  \(reservedValidation)","Repeats  \(reservedRepeats)"]
                     && liveAllocation.buttons.prefix(3).allSatisfy{!$0.isEnabled},"With Argyll full spread the ledger lists what targen is asked for, and its groups cannot be picked out on the sheet: \(liveAllocation.buttons.map(\.title))")
        precondition(ArgyllSpread.arguments(build:48,graySteps:0)==["-v","-d2","-e1","-B1","-f48"] && ArgyllSpread.arguments(build:48,graySteps:5)==["-v","-d2","-e1","-B1","-g5","-f48"] && ArgyllSpread.graysBetween(5)==3 && ArgyllSpread.graysBetween(2)==0
                     && ArgyllSpread.arguments(build:3,graySteps:9)==["-v","-d2","-e1","-B1","-g3","-f3"] && ArgyllSpread.arguments(build:1,graySteps:9)==["-v","-d2","-e1","-B0","-f1"],
                     "A full spread with no gray steps is asked for as before, and gray steps are passed to targen as its gray-axis count")
        let bothNumbers=ChartLabels.clash(rows:ChartLabels.rows,columns:"0-9,@-9;1-99"),bothLetters=ChartLabels.clash(rows:"A-Z, A-Z",columns:ChartLabels.columns)
        precondition(ChartLabels.clash(rows:ChartLabels.rows,columns:ChartLabels.columns)==nil,"The default Row and Column labels pass the label check")
        let refusal=argyllDiagnostic("printtarg\n  Diagnostic: Border margin 51.000000 is outside expected range\n")
        precondition(refusal=="Border margin 51.000000 is outside expected range","printtarg's Diagnostic line is passed through: expected “Border margin 51.000000 is outside expected range”, got \(refusal ?? "nil")")
        precondition(ChartLabels.clash(rows:"A-Z, 2-9;A-X,2A-9Z",columns:ChartLabels.columns)==nil,"A row pattern that mixes letters and digits is left to printtarg")
        precondition(bothNumbers=="Row labels and Column labels both count in numbers. chartread reads a location only when one counts in letters and the other in numbers.","Numeric rows and columns are refused with the numbers sentence: \(bothNumbers ?? "nil")")
        precondition(bothLetters=="Row labels and Column labels both count in letters. chartread reads a location only when one counts in letters and the other in numbers.","Lettered rows and columns are refused with the letters sentence: \(bothLetters ?? "nil")")
        grayInput.stringValue="5";applyBudget()
        precondition(grayCounts==[5,4] && liveAllocation.buttons[1].title=="Gray axis  3" && liveAllocation.buttons[0].title=="Full spread  \(buildCount-spreadEnds.white-spreadEnds.black-3)" && ledger.reduce(0,+)==totalBudget,"Five gray steps add the three between white and black, within the same total: \(liveAllocation.buttons.map(\.title))")
        grayInput.stringValue="1";applyBudget()
        precondition(grayCounts==[5,4] && grayInput.stringValue=="5","A full spread takes no gray steps or at least two")
        source(1)
        precondition(phaseText.stringValue.contains("/216 RGB cells"),"With Planner RGB colors the phase line counts RGB cells: \(phaseText.stringValue)")
        precondition(coverage.stringValue.contains(" boundary"),"With Planner RGB colors the mix line counts boundary patches: \(coverage.stringValue)")
        precondition(grayInput.integerValue==4 && liveAllocation.buttons.map(\.title).first?.hasPrefix("Boundary  ")==true && liveAllocation.buttons[2].title=="Neutral  4","With Planner RGB colors the ledger lists the planner's groups, and the count is its own: \(liveAllocation.buttons.map(\.title))")
        // colprof stops on a chart with no white patch, so the planner prints targen's own four white and four black.
        precondition(liveAllocation.buttons.map(\.title)==["Boundary  \(count)","Interior  \(maxBoundary-count)","Neutral  4","White, black  8","Validation  \(reservedValidation)","Repeats  \(reservedRepeats)"],
                     "With Planner RGB colors the ledger has six groups, White, black with eight: \(liveAllocation.buttons.map(\.title))")
        let ends=patches.prefix(buildCount).filter{$0.kind=="White, black"}.map(\.rgb)
        precondition(ends.filter{$0==[255,255,255]}.count==4,"The planner prints four white patches: \(ends)")
        precondition(ends.filter{$0==[0,0,0]}.count==4,"The planner prints four black patches: \(ends)")
        precondition(ends.count==8,"White, black holds only the white and black patches: \(ends)")
        precondition(maxBoundary==buildCount-12,"The boundary can take every build patch but the four grays and eight ends: \(maxBoundary) of \(buildCount)")
        precondition(ledger.reduce(0,+)==totalBudget,"The planner's six groups add up to the total: \(ledger) of \(totalBudget)")
        precondition(plannerEnds(build:48)==(4,4),"A 48-patch build has four white and four black")
        precondition(plannerEnds(build:5)==(4,1),"A five-patch build has four white and one black")
        precondition(plannerEnds(build:1)==(1,0),"A one-patch build has only white")
        liveAllocation.buttons[3].performClick(nil)
        let endSlots=(0..<buildCount).filter{patchRank($0,buildCount)>=buildCount-8}
        precondition(activeRole==3,"White, black can be picked out on the sheet: \(String(describing:activeRole))")
        precondition(patches.filter(roleMatches).map(\.slot)==endSlots,"Picking White, black outlines its eight slots \(endSlots): \(patches.filter(roleMatches).map(\.slot))")
        select(endSlots[0])
        precondition(summary.stringValue.contains("White, black"),"A white or black patch is described as one: \(summary.stringValue)")
        source(0)
        precondition(activeRole==nil,"A group picked under one source is cleared when the source changes")
        precondition(liveAllocation.buttons.count==5,"Argyll full spread shows five groups: \(liveAllocation.buttons.map(\.title))")
        source(1)
        var oldPlan=ProfileProject(id:UUID());oldPlan.baseline=[12,32,4,0,0]
        precondition(oldPlan.groupBaseline==[12,32,4,0,0,0],"A five-count saved baseline gains an empty White, black group: \(oldPlan.groupBaseline)")
        precondition(SettingHelp.gray.guidance.contains("four white and four black"),"Gray steps help names the planner's white and black patches")
        let fourGrays=patches.filter{$0.kind=="Neutral check"}.map(\.rgb)
        grayInput.stringValue="6";applyBudget()
        precondition(grayCounts==[5,6] && liveAllocation.buttons[2].title=="Neutral  6" && patches.filter{$0.kind=="Neutral check"}.count==6 && maxBoundary==buildCount-14 && ledger.reduce(0,+)==totalBudget
                     && Set(fourGrays.map{$0[0]})==[25,90,160,230],"The planner makes as many gray patches as the count, in place of a fixed four: \(liveAllocation.buttons.map(\.title))")
        grayInput.stringValue="4";applyBudget();source(0);grayInput.stringValue="0";applyBudget()
        precondition(grayCounts==[0,4],"Each source keeps its own count")
        source(sourceBefore)
        precondition(recipe(47,12,96).id=="F8" && recipe(48,12,96).id=="G1" && recipe(95,12,96).id=="L8" && recipe(26*8,12,400).id=="AA1","Patch labels keep their row letter and column number past the first 48")
        verifyNavigation()
        navigate(to:spotIndex)
        func spotActions()->[String] {let menu=NSApp.mainMenu!.item(withTitle:"Actions")!.submenu!;menuNeedsUpdate(menu);return menu.items.map(\.title)}
        precondition(activeStage==spotIndex && project==nil && window.title=="Spot Read" && spotRead.view.window===window && window.subtitle=="No instrument connected" && sidebar.pageTitles==everyPage
                     && stageCommands.map(\.title)==["Calibrate","New Sample","Export…","Save to Project","Disconnect","Connect"] && stageCommands.filter(\.primary).map(\.title)==["Connect"]
                     && stageCommands.allSatisfy{$0.button.isEnabled==($0.title=="Connect")} && spotActions()==["Calibrate","New Sample","Export…","Save to Project","Disconnect","Connect","","Add Wanted Color…","Edit Wanted Color…","New Chart from Wanted Colors…"]
                     && spotRead.addWanted.isEnabled && validateMenuItem(NSApp.mainMenu!.item(withTitle:"Actions")!.submenu!.item(withTitle:"Add Wanted Color…")!)
                     && !validateMenuItem(NSApp.mainMenu!.item(withTitle:"Actions")!.submenu!.item(withTitle:"Edit Wanted Color…")!),
                     "Spot Read opens with no project, its commands in the toolbar and Connect the one to use: \(stageCommands.map{"\($0.title) \($0.button.isEnabled)"})")
        precondition(spotRead.wanted.all.isEmpty,"A verification run keeps its wanted colors in its own preferences, apart from the person's")
        spotRead.simulated=SimulatedInstrument.all.first{$0.id=="i1pro3plus"}
        precondition(window.subtitle=="Simulated instrument, not connected" && spotRead.notice.text?.hasPrefix("Simulated instrument: X-Rite i1 Pro 3 Plus.")==true && !spotRead.notice.isHidden,"A chosen stand-in is named on the page before it is connected")
        func spin(_ done:()->Bool) {let limit=Date().addingTimeInterval(15);while !done() && Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}}
        let roomy=window.frame
        window.setFrame(NSRect(origin:roomy.origin,size:window.minSize),display:true)
        RunLoop.current.run(until:Date().addingTimeInterval(0.3))
        precondition(window.toolbar?.visibleItems?.contains{$0.label=="Connect"}==true,"At the page's narrowest the toolbar still shows the command to use: \(window.toolbar?.visibleItems?.map(\.label) ?? [])")
        window.setFrame(roomy,display:true)
        spotRead.runPrimary()
        spin{if case .calibrate=spotRead.state.waiting {return true};return false}
        if let verificationDirectory {try? captureWindow(window,to:verificationDirectory.appendingPathComponent("Spot Read.png"))}
        precondition(window.subtitle.hasPrefix("Simulated · X-Rite i1 Pro 3 Plus · S/N 0000000"),"A connected stand-in is called simulated in the window's subtitle: \(window.subtitle)")
        precondition(spotRead.isConnected && stageCommands.last?.title=="Continue" && stageCommands.last?.primary==true && window.title=="Spot Read","Connecting renames the toolbar's primary command without leaving the page: \(stageCommands.map(\.title))")
        navigate(to:stages.count)
        precondition(activeStage==stages.count && spotRead.isConnected,"Leaving Spot Read asks spotread to end; it has not ended yet")
        spin{!spotRead.isConnected}
        precondition(!spotRead.isConnected && window.attachedSheet==nil && spotRead.primary.title=="Connect","Leaving Spot Read releases the instrument, with no alert for an ending the app asked for")
        spotRead.simulated=nil
        let catalogFolder=FileManager.default.temporaryDirectory.appendingPathComponent("LightpressPrinterProfiler-catalog-"+UUID().uuidString)
        try! FileManager.default.createDirectory(at:catalogFolder,withIntermediateDirectories:true)
        try! FileManager.default.copyItem(at:URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/sRGB Profile.icc"),to:catalogFolder.appendingPathComponent("Reference.icc"))
        try! Data("not a profile".utf8).write(to:catalogFolder.appendingPathComponent("Broken.icc"))
        let scanned=ProfileCatalog.scan([("Test",catalogFolder)])
        precondition(scanned.count==1 && scanned[0].source == .colorSync && scanned[0].origin=="Test" && scanned[0].space=="RGB ","A folder scan lists readable ICC files and skips unreadable ones")
        precondition(ProfileBrowser.summary(scanned)==scanned[0].facts+" · ColorSync · Test" && ProfileBrowser.summary([])=="","One selected profile is summarised by its facts and source")
        let ownProfile=CatalogProfile(url:catalogFolder,name:"Zebra",source:.project,origin:"Project",purpose:"",space:"",version:"")
        precondition(ProfileCatalog.ordered(scanned+[ownProfile]).first==ownProfile,"Project profiles list before installed ones")
        try! FileManager.default.copyItem(at:URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/Generic RGB Profile.icc"),to:catalogFolder.appendingPathComponent("Second.icc"))
        let pair=ProfileCatalog.scan([("Test",catalogFolder)]),browser=ProfileBrowser()
        browser.show(pair,folders:[]);browser.table.selectAll(nil)
        precondition(pair.count==2 && browser.selected.count==2 && descendants(browser.view,WorkPlot.self).first?.samples.count==2,"Selecting two profiles draws both gamuts together")
        let gamutLabel=descendants(browser.view,WorkPlot.self).first?.accessibilityLabel() ?? ""
        precondition(gamutLabel.contains(pair[0].name+": a* "),"The Gamut plot's label names the first profile and gives its a* range, got \(gamutLabel)")
        precondition(gamutLabel.contains(", b* "),"The Gamut plot's label gives a b* range, got \(gamutLabel)")
        precondition(gamutLabel.contains(pair[1].name+": "),"The Gamut plot's label names the second profile, got \(gamutLabel)")
        let srgbSamples=try! GamutSamples(try! WorkICC(URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/sRGB Profile.icc")))
        let threeLabel=WorkPlot([srgbSamples,srgbSamples,srgbSamples],names:["One","Two","Three"],l:50).accessibilityLabel() ?? ""
        precondition(threeLabel.contains("Three: a* "),"A plot of three profiles names the third with its a* range, got \(threeLabel)")
        let emptyLabel=WorkPlot([srgbSamples],names:["One"],l:101).accessibilityLabel() ?? ""
        precondition(emptyLabel=="Gamut at L* 101. One: no colors at this lightness","A slice with no colors says so, got \(emptyLabel)")
        browser.table.deselectAll(nil)
        precondition(descendants(browser.view,WorkPlot.self).isEmpty,"With nothing selected the Inspect pane shows no plot")
        // The folders are read again on every show, so a profile installed, replaced or removed outside the app is followed.
        let rescanned=ProfileBrowser(),thirdURL=catalogFolder.appendingPathComponent("Third.icc")
        func third()->CatalogProfile? {rescanned.everything.first{$0.url.lastPathComponent=="Third.icc"}}
        func thirdVolume()->String? {rescanned.inspect([thirdURL],view:3);return descendants(rescanned.view,WorkGrid.self).first.flatMap{$0.rows.count>2 ? $0.rows[2][1]:nil}}
        rescanned.show([],folders:[("Test",catalogFolder)]);spin{rescanned.everything.count==2}
        precondition(rescanned.everything.count==2,"The first show lists the folder's two readable profiles; listed \(rescanned.everything.count)")
        try! FileManager.default.copyItem(at:URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/Display P3.icc"),to:thirdURL)
        rescanned.show([],folders:[("Test",catalogFolder)]);spin{rescanned.everything.count==3}
        precondition(rescanned.everything.count==3,"A profile copied into a scanned folder is listed on the next show; listed \(rescanned.everything.count), expected 3")
        let firstThird=third()?.digest,firstVolume=thirdVolume()
        precondition(firstThird != nil,"The added profile has a row")
        precondition(firstVolume != nil,"The added profile shows a Gamut volume in Numbers")
        try! FileManager.default.removeItem(at:thirdURL)
        try! FileManager.default.copyItem(at:URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/AdobeRGB1998.icc"),to:thirdURL)
        rescanned.show([],folders:[("Test",catalogFolder)]);spin{third().map{$0.digest != firstThird} ?? false}
        precondition(third()?.digest != firstThird,"A profile replaced under the same name is read again on the next show")
        let secondVolume=thirdVolume()
        precondition(secondVolume != nil && secondVolume != firstVolume,"A replaced profile's figures are its new file's: Gamut volume \(String(describing:secondVolume)), was \(String(describing:firstVolume))")
        try! FileManager.default.removeItem(at:thirdURL)
        rescanned.show([],folders:[("Test",catalogFolder)]);spin{rescanned.everything.count==2}
        precondition(rescanned.everything.count==2 && third()==nil,"A profile removed from a scanned folder is dropped on the next show; listed \(rescanned.everything.count), expected 2")
        try! FileManager.default.copyItem(at:catalogFolder.appendingPathComponent("Second.icc"),to:catalogFolder.appendingPathComponent("Second again.icc"))
        let twice=ProfileCatalog.scan([("Test",catalogFolder)])
        precondition(twice.count==3 && ProfileCatalog.distinct(twice).count==2 && ProfileCatalog.distinct(twice+[ownProfile,ownProfile]).count==4,"The same profile found twice is listed once; entries with no known contents are all kept")
        try! FileManager.default.removeItem(at:catalogFolder.appendingPathComponent("Second again.icc"))
        let revisions=[0,1].map{CatalogProfile(url:catalogFolder.appendingPathComponent("Project \($0).icc"),name:pair[0].name,source:.project,origin:"Project \($0)",purpose:pair[0].purpose,space:pair[0].space,version:pair[0].version,digest:pair[0].digest)}
        let revisionRows=ProfileCatalog.distinct(revisions+[CatalogProfile(url:pair[0].url,name:pair[0].name,source:.imported,origin:"Opened from a file",purpose:pair[0].purpose,space:pair[0].space,version:pair[0].version,digest:pair[0].digest)])
        precondition(revisionRows==revisions,"Each project's revision keeps its own row and an import of the same file is folded under the first; listed \(revisionRows.map(\.origin)), expected both projects' rows only")
        precondition(ProfileCatalog.matching(pair,"generic").map(\.name)==[pair[0].name] && ProfileCatalog.matching(pair,"test rgb").count==2 && ProfileCatalog.matching(pair,"zzz").isEmpty && ProfileCatalog.matching(pair,"  ").count==2,"Search keeps the profiles whose name, source or facts hold every word")
        browser.search.stringValue="srgb";_=browser.search.sendAction(browser.search.action,to:browser.search.target)
        browser.table.selectAll(nil)
        browser.search.stringValue="srgb";_=browser.search.sendAction(browser.search.action,to:browser.search.target)
        precondition(browser.selected.map(\.name)==[pair[1].name] && descendants(browser.view,WorkPlot.self).first?.samples.count==1,"A search that hides a selected profile takes it out of the view")
        browser.table.deselectAll(nil)
        precondition(browser.profiles.count==1 && browser.everything.count==2 && browser.table.numberOfRows==1,"Typing in the search field narrows the list and leaves the catalogue whole")
        browser.search.stringValue="";_=browser.search.sendAction(browser.search.action,to:browser.search.target)
        precondition(browser.profiles.count==2,"Clearing the search restores the list")
        browser.search.stringValue="srgb";_=browser.search.sendAction(browser.search.action,to:browser.search.target)
        precondition(browser.inspect([pair[0].url],view:3) && browser.search.stringValue.isEmpty && browser.selected==[pair[0]] && descendants(browser.view,WorkGrid.self).count==1,"A profile sent to the page is selected and shown in the asked view, even if a search was hiding it")
        precondition(!browser.inspect([catalogFolder.appendingPathComponent("Missing.icc")],view:0) && browser.selected.isEmpty,"A profile that is not in the list is reported, not silently ignored")
        browser.table.deselectAll(nil)
        let inspectView=descendants(browser.view,NSSegmentedControl.self).first{$0.accessibilityLabel()=="Inspect view"}!
        precondition(browser.chooseImage.superview==nil && browser.swapSides.superview==nil,"Proof commands are not shown outside the Proof view")
        browser.table.selectAll(nil);inspectView.selectedSegment=2;_=inspectView.sendAction(inspectView.action,to:inspectView.target)
        var proofs=descendants(browser.view,ProofImageView.self)
        precondition(proofs.count==2 && proofs.allSatisfy{$0.image != nil} && descendants(browser.view,WorkPlot.self).isEmpty && browser.chooseImage.isDescendant(of:browser.view) && browser.swapSides.isDescendant(of:browser.view),"The Proof view shows the image through both selected profiles, with its own commands on the canvas")
        precondition(Set(descendants(browser.view,WorkButton.self).map(\.title))==["Choose Image…","Swap A and B"],"The Proof view holds only the two commands that apply to it alone; commands for every view are in the toolbar")
        func paneIntent(_ letter:String)->NSSegmentedControl {descendants(browser.view,NSSegmentedControl.self).first{$0.accessibilityLabel()=="Rendering intent for "+letter}!}
        func paneChoice(_ label:String)->NSPopUpButton {descendants(browser.view,NSPopUpButton.self).first{$0.accessibilityLabel()==label}!}
        precondition(paneChoice("Profile for A").indexOfSelectedItem==0 && paneChoice("Profile for B").indexOfSelectedItem==1 && paneChoice("Profile for A").numberOfItems==2,"Each pane names its profile, starting from the list's selection")
        precondition(paneIntent("A").selectedSegment==0 && paneIntent("B").selectedSegment==1,"The panes start on different rendering intents")
        func zooms()->[NSSlider] {descendants(browser.view,NSSlider.self).filter{$0.accessibilityLabel()?.hasPrefix("Zoom")==true}}
        precondition(zooms().map{$0.accessibilityLabel() ?? ""}==["Zoom for A","Zoom for B"],"A pair has a zoom control under each pane")
        zooms()[1].doubleValue=200;_=zooms()[1].sendAction(zooms()[1].action,to:zooms()[1].target)
        precondition(abs(zooms()[0].doubleValue-200)<0.5,"Locked panes zoom together, so each pane's control follows the other")
        zooms()[1].doubleValue=100;_=zooms()[1].sendAction(zooms()[1].action,to:zooms()[1].target)
        let lock=descendants(browser.view,NSButton.self).first{$0.accessibilityLabel()=="Lock zoom and pan together"}!
        precondition(lock.state == .on,"The panes start locked together")
        lock.performClick(nil)
        zooms()[1].doubleValue=200;_=zooms()[1].sendAction(zooms()[1].action,to:zooms()[1].target)
        precondition(abs(zooms()[0].doubleValue-100)<0.5 && abs(zooms()[1].doubleValue-200)<0.5,"Unlocked, each pane keeps its own zoom")
        lock.performClick(nil)
        precondition(abs(zooms()[0].doubleValue-200)<0.5,"Locking again brings the other pane to the one last used")
        zooms()[1].doubleValue=100;_=zooms()[1].sendAction(zooms()[1].action,to:zooms()[1].target)
        browser.swapSides.performClick(nil)
        precondition(paneChoice("Profile for A").indexOfSelectedItem==1 && paneIntent("A").selectedSegment==1 && paneChoice("Profile for B").indexOfSelectedItem==0,"Swap A and B exchanges the panes with their settings")
        browser.table.selectRowIndexes([0],byExtendingSelection:false);proofs=descendants(browser.view,ProofImageView.self)
        precondition(proofs.count==2 && paneChoice("Profile for A").indexOfSelectedItem==0 && paneChoice("Profile for B").indexOfSelectedItem==0,"One selected profile fills both panes, ready to compare intents")
        let other=paneChoice("Profile for B");other.selectItem(at:1);_=other.sendAction(other.action,to:other.target)
        precondition(paneChoice("Profile for B").indexOfSelectedItem==1 && paneChoice("Profile for A").indexOfSelectedItem==0 && browser.selected.count==1,"A pane's own menu changes its profile without touching the list or the other pane")
        let intent=paneIntent("B");intent.selectedSegment=1;_=intent.sendAction(intent.action,to:intent.target)
        precondition(paneIntent("A").selectedSegment==1 && paneIntent("B").selectedSegment==1,"A pane's rendering intent changes on its own")
        precondition(descendants(browser.view,NSTextField.self).contains{$0.stringValue=="Reference ramps"},"The subject bar names the image being proofed")
        let arrangement=descendants(browser.view,NSSegmentedControl.self).first{$0.accessibilityLabel()=="Proof layout"}!
        arrangement.selectedSegment=ProofLayout.split.rawValue;_=arrangement.sendAction(arrangement.action,to:arrangement.target)
        precondition(descendants(browser.view,NSSegmentedControl.self).first{$0.accessibilityLabel()=="Proof layout"}?.selectedSegment==ProofLayout.split.rawValue && descendants(browser.view,ProofImageView.self)[0].overlayImage != nil,"The layout is chosen beside the view switch")
        precondition(zooms().map{$0.accessibilityLabel() ?? ""}==["Zoom"],"A layout that draws one picture has one zoom control")
        precondition((try? browser.setProofImage(catalogFolder.appendingPathComponent("Broken.icc")))==nil && descendants(browser.view,ProofImageView.self).count==2,"An unreadable image is refused and the proof stays")
        let ramps=catalogFolder.appendingPathComponent("Chosen ramps.tif");try! ProofPixels.reference(at:ramps)
        try! browser.setProofImage(ramps)
        let rampPixels=try! ProofPixels(ramps),system=URL(fileURLWithPath:"/System/Library/ColorSync/Profiles")
        // A named-color profile has no transform to print through; an abstract one such as Black & White renders.
        let named=URL(fileURLWithPath:"/Library/ColorSync/Profiles/WebSafeColors.icc")
        precondition((try? rampPixels.render(WorkICC(named),perceptual:false,bpc:false,paper:false))==nil,"Web Safe Colors has no print transform, so a proof cannot render through it")
        func pureRed(_ image:CGImage)->[UInt8] {let at=(40*rampPixels.width+511)*4;return image.dataProvider!.data.map{Array(($0 as Data)[at..<at+3])}!}
        let p3=try! WorkICC(system.appendingPathComponent("Display P3.icc"))
        let onP3Screen=try! rampPixels.render(p3,perceptual:false,bpc:false,paper:false,in:.displayP3),onDefault=try! rampPixels.render(p3,perceptual:false,bpc:false,paper:false)
        precondition(onP3Screen.colorSpace?.name==CGColorSpace.displayP3,"A pane drawn for a Display P3 screen is tagged Display P3 · \(onP3Screen.colorSpace?.name.map{$0 as String} ?? "none")")
        precondition((225...242).contains(pureRed(onP3Screen)[0]),"The ramps' pure red drawn for a Display P3 screen has R 225–242 · \(pureRed(onP3Screen))")
        precondition((40...62).contains(pureRed(onP3Screen)[1]),"The ramps' pure red drawn for a Display P3 screen has G 40–62 · \(pureRed(onP3Screen))")
        precondition(onDefault.colorSpace?.name==CGColorSpace.sRGB,"A pane drawn with no screen given is tagged sRGB · \(onDefault.colorSpace?.name.map{$0 as String} ?? "none")")
        precondition(pureRed(onDefault)[0]>250 && pureRed(onDefault)[1]<5 && pureRed(onDefault)[2]<5,"The ramps' pure red drawn with no screen given is 255,0,0 · \(pureRed(onDefault))")
        browser.show(pair+[ProfileCatalog.entry(named,source:.colorSync,origin:"Test")!],folders:[])
        let earlierB=paneChoice("Profile for B").titleOfSelectedItem,unprintable=paneChoice("Profile for B")
        precondition(unprintable.itemTitles.contains("Web Safe Colors"),"A pane's menu lists every catalog profile, Web Safe Colors included")
        unprintable.selectItem(withTitle:"Web Safe Colors");_=unprintable.sendAction(unprintable.action,to:unprintable.target)
        precondition(paneChoice("Profile for B").titleOfSelectedItem==earlierB,"A pane's menu goes back to its profile when the chosen one cannot render · \(paneChoice("Profile for B").titleOfSelectedItem ?? "none")")
        precondition(descendants(browser.view,ProofImageView.self).count==2,"Both proof panes remain after choosing a profile that cannot render")
        precondition(descendants(browser.view,WorkButton.self).contains{$0.title=="Choose Image…"},"Choose Image… remains after choosing a profile that cannot render")
        browser.show(pair,folders:[])
        func outside(_ file:String)->Double {
            let far=ProofPixels.difference(try! rampPixels.lab(),try! rampPixels.lab(printedBy:try! WorkICC(system.appendingPathComponent(file))))
            return Double(far.filter{$0>browser.gamutTolerance}.count)/Double(far.count)
        }
        precondition(outside("sRGB Profile.icc")==0 && outside("Generic CMYK Profile.icc")>0.05,"An sRGB image is wholly inside sRGB and partly outside a CMYK print gamut")
        let warned=try! rampPixels.render(try! WorkICC(system.appendingPathComponent("sRGB Profile.icc")),perceptual:false,bpc:false,paper:false,warning:([Float](repeating:9,count:rampPixels.width*rampPixels.height),3,false,NSColor(srgbRed:0,green:1,blue:0,alpha:1)))
        precondition(warned.dataProvider?.data.map{Array(($0 as Data).prefix(3))}==[0,255,0],"The gamut warning paints marked pixels in the chosen color")
        precondition(ProofPixels.warningStrength(3,threshold:3,graded:false)==0 && ProofPixels.warningStrength(3.1,threshold:3,graded:false)==1 && abs(ProofPixels.warningStrength(3.1,threshold:3,graded:true)-0.2575)<0.001 && ProofPixels.warningStrength(8,threshold:3,graded:true)==0.625 && ProofPixels.warningStrength(40,threshold:3,graded:true)==1,"A graded warning paints a near miss faintly and a far miss fully; a flat one paints both alike")
        let whiteEnd=(rampPixels.width-1)*4
        func tinted(graded:Bool)->[UInt8] {
            let image=try! rampPixels.render(try! WorkICC(system.appendingPathComponent("sRGB Profile.icc")),perceptual:false,bpc:false,paper:false,warning:([Float](repeating:3.1,count:rampPixels.width*rampPixels.height),3,graded,NSColor(srgbRed:0,green:1,blue:0,alpha:1)))
            return image.dataProvider!.data.map{Array(($0 as Data)[whiteEnd..<whiteEnd+3])}!
        }
        precondition(tinted(graded:false)==[0,255,0] && tinted(graded:true)[0]>150 && tinted(graded:true)[1]==255,"Graded leaves a pixel just past the threshold close to its own color · \(tinted(graded:true))")
        let measuredProof=browser.proofFigures()!
        precondition(measuredProof.distances.count==2 && measuredProof.distances[0].count==rampPixels.width*rampPixels.height && measuredProof.largest>=measuredProof.most && measuredProof.mean>=0,"The proof is measured through both panes' profiles")
        precondition(measuredProof.outside(1).indices.allSatisfy{measuredProof.outside(1)[$0]>=measuredProof.outside(10)[$0]} && measuredProof.outside(1000)==[0,0],"A higher threshold never counts more of the image as out of gamut")
        let readout=descendants(browser.view,NSTextField.self).first{$0.accessibilityLabel()=="Color under the pointer"}!
        precondition(readout.stringValue==ProfileBrowser.readoutHint(nil) && readout.stringValue.hasSuffix("Option-click pins a color") && ProfileBrowser.readoutHint(.line).hasSuffix("Option-drag marks a line"),"With the pointer off the picture the readout says what it is for")
        browser.point(at:NSPoint(x:0.9999,y:0.01))
        precondition(readout.stringValue.hasPrefix("Image  100.0  0.0  0.0   ·   A  ") && readout.stringValue.contains("   ·   B  ") && readout.stringValue.hasSuffix(" ΔE*ab"),"The readout gives the pixel's color in the image and through each pane · \(readout.stringValue)")
        browser.point(at:nil)
        precondition(readout.stringValue==ProfileBrowser.readoutHint(nil) && ProfileBrowser.readoutLine(image:Lab(l:50,a:0,b:0),a:Lab(l:50,a:3,b:4),b:Lab(l:50,a:0,b:0)).hasSuffix("A–B  5.0 ΔE*ab"),"Leaving the picture clears the readout, and the difference is the distance between the two prints")
        let hovered=descendants(browser.view,ProofImageView.self)[0];hovered.updateTrackingAreas()
        precondition(hovered.trackingAreas.contains{$0.options.contains(.mouseMoved)} && hovered.onHover != nil,"The picture follows the pointer")
        let gamutSettings=ContextInspector();_=gamutSettings.view;browser.inspect(gamutSettings,files:false)
        func explains(_ topic:ProfilesHelp,in host:NSView)->Bool {descendants(host,NSButton.self).contains{$0.accessibilityLabel()==topic.label && !$0.isHiddenOrHasHiddenAncestor}}
        precondition(explains(.panes,in:browser.view) && explains(.navigation,in:browser.view) && explains(.gamutWarning,in:gamutSettings.view) && explains(.figures,in:gamutSettings.view) && explains(.against,in:gamutSettings.view) && explains(.neutralAxis,in:gamutSettings.view),"Each group of proof controls and figures has one button that explains it")
        precondition(descendants(gamutSettings.view,NSButton.self).filter{$0.accessibilityLabel()==ProfilesHelp.figures.label}.count==1 && ProfilesHelp.gamutWarning.guidance.contains("Flat paints") && ProfilesHelp.gamutWarning.guidance.contains("Graded paints") && ProfilesHelp.panes.guidance.contains("Simulate Paper shows") && ProfilesHelp.allCases.allSatisfy{$0.guidance.count>80},"The figures are explained once, not per profile, and the warning's two styles and paper simulation are spelled out")
        func onScreenNote()->String? {descendants(gamutSettings.view,NSTextField.self).map(\.stringValue).first{$0.hasPrefix("The pointer readout and whole-image estimates use the preview: ")}}
        precondition(onScreenNote()?.contains("512 × 256 pixels at 8 bits a channel")==true,"The inspector names the size of the picture its figures are read from · \(onScreenNote() ?? "no note")")
        precondition(onScreenNote()?.contains("reduced from")==false,"A picture shown at its own size is not called reduced · \(onScreenNote() ?? "no note")")
        let wide=catalogFolder.appendingPathComponent("Wide.tif")
        let wideContext=CGContext(data:nil,width:3200,height:2,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
        wideContext.setFillColor(CGColor(srgbRed:0.8,green:0.2,blue:0.1,alpha:1));wideContext.fill(CGRect(x:0,y:0,width:3200,height:2))
        let wideFile=CGImageDestinationCreateWithURL(wide as CFURL,"public.tiff" as CFString,1,nil)!
        CGImageDestinationAddImage(wideFile,wideContext.makeImage()!,nil);precondition(CGImageDestinationFinalize(wideFile),"The wide test image is written")
        try! browser.setProofImage(wide);gamutSettings.refresh();browser.inspect(gamutSettings,files:false)
        precondition(onScreenNote()?.contains(", reduced from 3200 × 2.")==true,"An image over 1,600 pixels is named at its own size beside the picture's · \(onScreenNote() ?? "no note")")
        try! browser.setProofImage(ramps);gamutSettings.refresh();browser.inspect(gamutSettings,files:false)
        precondition(!ProfilesHelp.gamutWarning.guidance.contains("cannot print"),"The gamut warning's help does not say it marks what a profile cannot print")
        precondition(ProfilesHelp.gamutWarning.guidance.contains("not always the closest printable color"),"The gamut warning's help says the round trip is not always the closest printable color")
        precondition(ProfilesHelp.against.guidance.contains("picture on screen"),"Image ΔE*ab's help says it reads the picture on screen")
        precondition(ProfilesHelp.against.guidance.contains("own paper white"),"Image ΔE*ab's help says each print is measured relative to its own paper white")
        precondition(!ProfilesHelp.against.guidance.contains("will look alike"),"Image ΔE*ab's help does not promise the prints will look alike")
        precondition(ProfilesHelp.neutralAxis.guidance.contains("corrects for it"),"The neutral axis help says printing through the profile corrects a ramp's drift")
        precondition(!ProfilesHelp.neutralAxis.guidance.contains("visible cast"),"The neutral axis help does not promise a visible cast")
        precondition(ProfilesHelp.figures.guidance.contains("convex outline"),"The figures' help says gamut volume is measured by convex outlines")
        precondition(ProfilesHelp.figures.guidance.contains("every ink combination"),"The figures' help says a CMYK gamut counts every ink combination")
        precondition(ProfilesHelp.look.guidance.contains("convex outlines"),"The Difference paint's help says the reference is measured by convex outlines")
        precondition(descendants(browser.view,NSButton.self).filter{$0.title=="Simulate Paper"}.count==2 && !descendants(browser.view,NSButton.self).contains{$0.title=="Paper"},"Each pane's paper switch says what it does")
        let threshold=descendants(gamutSettings.view,NSSlider.self).first{$0.accessibilityLabel()=="Transform error threshold"}!
        threshold.doubleValue=7;_=threshold.sendAction(threshold.action,to:threshold.target)
        precondition(browser.gamutTolerance==7 && descendants(gamutSettings.view,NSSegmentedControl.self).contains{$0.accessibilityLabel()=="Warning style"},"The inspector sets how far out a color must be to be marked, and how it is marked")
        threshold.doubleValue=3;_=threshold.sendAction(threshold.action,to:threshold.target)
        let subject=descendants(browser.view,NSTextField.self).first{$0.stringValue=="Chosen ramps.tif"}
        precondition(subject != nil && descendants(browser.view,ProofImageView.self).first?.image != nil,"A chosen image replaces the reference ramps and is named in the subject bar")
        let inspectionsBefore=inspectors.count
        browser.proofSession={[unowned self] files in try self.inspector(try OpenWork.open(files),shown:false)}
        precondition(browser.proofMenu.itemTitles.filter{!$0.isEmpty}==["Proof"]+ProfileBrowser.proofCommands && browser.proofMenu.isDescendant(of:browser.view) && browser.canRun(proofCommand:0) && !browser.canRun(proofCommand:1),"The proof's commands sit beside its image, and each is offered only when it can run")
        browser.pin(at:NSPoint(x:0.5,y:0.5));browser.pin(at:NSPoint(x:0.5,y:0.5))
        precondition(browser.pins==[ProofPoint(x:256,y:128)] && descendants(browser.view,ProofImageView.self).allSatisfy{$0.pins.count==1} && descendants(browser.view,ProofImageView.self)[0].onSample != nil && browser.canRun(proofCommand:1),"Option-clicking pins a color once, at its pixel in the original, and marks it in both panes")
        do{try verifyProofMarks();try verifyProofMarks(on:browser,inspector:gamutSettings)}catch{fputs(error.localizedDescription+"\n",stderr);exit(1)}
        browser.pin(at:NSPoint(x:0.5,y:0.5))
        gamutSettings.refresh();browser.inspect(gamutSettings,files:false)
        func proofNotes()->[String] {descendants(gamutSettings.view,NSTextField.self).map(\.stringValue)}
        precondition(proofNotes().contains("Pins") && proofNotes().contains{$0.hasPrefix("Original  ") && $0.contains("\nPreview A  ") && $0.contains("\nPreview B  ")},"A pin's colors are listed in the inspector")
        let keeper=try! browser.keeper()
        var kept=keeper.work.record.proofPair!
        let shownIntents=["A","B"].map{letter in descendants(browser.view,NSSegmentedControl.self).first{$0.accessibilityLabel()=="Rendering intent for "+letter}!.selectedSegment==1}
        precondition(kept.points==browser.pins && kept.crop==ProofCrop(x:0,y:0,width:512,height:256) && [kept.a.intent.perceptual,kept.b.intent.perceptual]==shownIntents,"The record takes the page's pins, whole image and each pane's intent · \(kept.a.intent) \(kept.b.intent) shown \(shownIntents)")
        kept.crop=ProofCrop(x:0,y:0,width:256,height:128);kept.points=[];kept.a.printID="P1";kept.b.printID="P2";kept.observation="B holds the shadows";kept.viewingLight="D50 booth"
        keeper.work.record.proofPair=kept;keeper.changed?()
        precondition(browser.crop==ProofCrop(x:0,y:0,width:256,height:128) && browser.pins.isEmpty && browser.proofFigures()!.distances[0].count==256*128 && browser.recorded?.observation=="B holds the shadows","The page follows a crop and a print record made through the record")
        // After Save Pair to Library… the record reads its profiles from the package, so it must follow the panes by contents.
        let loose=keeper.work,paneA=browser.selected[0].digest,package=keeper.scratch.appendingPathComponent("Saved pair.lightpresswork")
        try! keeper.work.selection([],includeComparison:true).keep(to:package,staging:keeper.scratch.appendingPathComponent(".pair-copy"),progress:Progress())
        keeper.work=try! OpenWork.package(package)
        let savedPair=(try! browser.keeper()).work.record.proofPair!,savedA=try! keeper.work.url(keeper.file(savedPair.a.file)!)
        precondition(kept.a.digest != kept.b.digest && savedA.path.hasPrefix(package.path) && (try! OpenWork.stream(savedA).digest)==paneA,"A saved pair keeps pane A's profile as A · expected \(paneA.prefix(8)), A reads \(savedPair.a.digest.prefix(8)) from \(savedA.path)")
        precondition(savedPair.a.printID=="P1" && savedPair.b.printID=="P2" && savedPair.observation=="B holds the shadows","A saved pair keeps each print ID on its own side and the observation · expected P1/P2, got \(savedPair.a.printID)/\(savedPair.b.printID) \"\(savedPair.observation)\"")
        keeper.work=loose
        gamutSettings.refresh();browser.inspect(gamutSettings,files:false)
        precondition(proofNotes().contains("Crop") && proofNotes().contains("256 × 128 pixels") && proofNotes().contains("Print record") && proofNotes().contains("D50 booth") && !proofNotes().contains("Pins"),"The inspector shows the crop and what was seen on paper")
        precondition((try! browser.keeper()).work.record.proofPair?.observation=="B holds the shadows","Running another command keeps a print record that still describes the panes")
        let intentOfA=descendants(browser.view,NSSegmentedControl.self).first{$0.segmentCount==2 && $0.label(forSegment:0)=="Relative"}!
        let intentBefore=intentOfA.selectedSegment
        intentOfA.selectedSegment=1-intentBefore;_=intentOfA.sendAction(intentOfA.action,to:intentOfA.target)
        precondition(browser.recorded==nil && (try! browser.keeper()).work.record.proofPair?.observation=="" && browser.crop != nil,"Changing a pane's intent starts a new experiment: its prints are cleared and no longer shown")
        let sameAgain=descendants(browser.view,NSSegmentedControl.self).first{$0.segmentCount==2 && $0.label(forSegment:0)=="Relative"}!
        sameAgain.selectedSegment=intentBefore;_=sameAgain.sendAction(sameAgain.action,to:sameAgain.target)
        browser.runProofCommand(browser.proofMenu.menu!.items.first{$0.title=="Use Reference Ramps"}!)
        precondition(browser.crop==nil && !browser.canRun(proofCommand:0) && browser.proofFigures()!.distances[0].count==512*256,"Returning to the reference ramps drops the chosen image and its crop")
        let sharedPane=paneChoice("Profile for B");sharedPane.selectItem(at:paneChoice("Profile for A").indexOfSelectedItem);_=sharedPane.sendAction(sharedPane.action,to:sharedPane.target)
        let oneICC=try! browser.keeper()
        precondition(oneICC.work.record.files.filter(\.isProfile).count==1,"A proof of one profile in both panes records that one profile file · \(oneICC.work.record.files.filter(\.isProfile).count) profile files")
        precondition(oneICC.work.record.mode=="Proof","A proof of one profile in both panes is recorded in the Proof view · mode \(oneICC.work.record.mode)")
        precondition(oneICC.work.selection([],includeComparison:true).record.mode=="Proof","Save Pair to Library… keeps a one-profile proof in the Proof view · mode \(oneICC.work.selection([],includeComparison:true).record.mode)")
        try! browser.setProofImage(ramps)
        browser.table.deselectAll(nil)
        precondition(descendants(browser.view,ProofImageView.self).isEmpty && browser.chooseImage.superview==nil,"With nothing selected there is no proof")
        func showInspectView(_ index:Int){inspectView.selectedSegment=index;_=inspectView.sendAction(inspectView.action,to:inspectView.target)}
        browser.table.selectAll(nil);showInspectView(0)
        let sixFaces=GamutMesh(try! GamutSamples(try! WorkICC(pair[0].url)))!
        precondition(sixFaces.sheets.count==6 && sixFaces.points.count==6*17*17 && sixFaces.triangles.count==6*16*16*6 && sixFaces.triangles.allSatisfy{Int($0)<sixFaces.points.count} && sixFaces.points.allSatisfy{(-1...101).contains($0.l)},"An RGB gamut solid is the six faces of the device cube")
        let lightest=sixFaces.points.indices.max{sixFaces.points[$0].l<sixFaces.points[$1].l}!,darkest=sixFaces.points.indices.min{sixFaces.points[$0].l<sixFaces.points[$1].l}!
        let ownColours=GamutMesh.paint(sixFaces.points,in:.sRGB)
        precondition(ownColours.count==sixFaces.points.count*4 && ownColours[lightest*4..<lightest*4+3].allSatisfy{$0>240} && ownColours[darkest*4..<darkest*4+3].allSatisfy{$0<25},"Each point of a solid carries its own color: white at the top, black at the bottom")
        let sRGBRed=[Lab(l:54.29,a:80.81,b:69.89)]
        let onSRGB=GamutMesh.paint(sRGBRed,in:.sRGB),onP3=GamutMesh.paint(sRGBRed,in:.displayP3)
        precondition(onSRGB[0]>250 && onSRGB[1]<12 && onSRGB[2]<12 && (225...242).contains(onP3[0]) && (40...62).contains(onP3[1]),"A color is painted in the screen's own space: sRGB red is full red on an sRGB screen and a milder red on a Display P3 one")
        let pixels=GamutSolid.pictureCoordinates(sixFaces)
        precondition(pixels.count==sixFaces.points.count && Set(pixels.map{[$0.x,$0.y]}).count==pixels.count && pixels.allSatisfy{$0.x>0 && $0.x<1 && $0.y>0 && $0.y<1},"Every point has its own pixel in the color picture")
        let stacked=GamutMesh(try! GamutSamples(try! WorkICC(URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/Generic CMYK Profile.icc"))))!
        precondition(stacked.sheets.count==1 && stacked.sheets[0].columns==49 && stacked.points.count%49==0 && stacked.triangles.allSatisfy{Int($0)<stacked.points.count},"A CMYK gamut solid is one closed sheet of lightness outlines")
        precondition(GamutMesh(try! GamutSamples(try! WorkICC(URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/Generic Gray Profile.icc"))))==nil,"A grayscale profile has no solid")
        showInspectView(1)
        let upright:[SIMD3<Float>]=[[0,0,0],[1,0,0],[0,1,0],[0,0,1]]
        precondition(GamutSolid.normals(upright,[0,1,2,0,2,1,1,2,3])[3].z>0 && GamutSolid.normals(upright,[0,1,2])[0].z<0,"Solid normals point away from the middle whichever way a triangle winds")
        precondition(browser.solid.count==2 && browser.solid.view.superview != nil && descendants(browser.view,WorkPlot.self).isEmpty,"The 3D view shows one solid per selected profile")
        browser.table.selectRowIndexes([0],byExtendingSelection:false)
        precondition(browser.solid.count==1,"The 3D view follows the selection")
        let settings=ContextInspector();_=settings.view;browser.inspect(settings,files:false)
        let against=descendants(settings.view,NSPopUpButton.self).first{$0.accessibilityLabel()=="Reference color space"}!
        precondition(browser.solid.count==1 && against.itemTitles==["Nothing","This display","sRGB","Adobe RGB (1998)","Display P3","ProPhoto RGB"],"A solid starts with no reference space")
        against.selectItem(at:1);_=against.sendAction(against.action,to:against.target)
        precondition(browser.solid.count==2,"This display's own color space can be the reference")
        against.selectItem(at:2);_=against.sendAction(against.action,to:against.target)
        precondition(browser.solid.count==2,"Choosing a reference space adds it as one more solid")
        settings.refresh();browser.inspect(settings,files:false)
        precondition(descendants(settings.view,NSSegmentedControl.self).filter{$0.accessibilityLabel()?.hasPrefix("Drawing style for ")==true}.map{$0.accessibilityLabel()!}.first=="Drawing style for sRGB","The reference space has its own drawing settings")
        against.selectItem(at:0);_=against.sendAction(against.action,to:against.target)
        precondition(browser.solid.count==1,"Choosing Nothing removes the reference")
        let grey=NSColor.gray,red=NSColor.red
        precondition(!GamutSolid.seeThrough(1) && GamutSolid.seeThrough(0.99),"A fully opaque solid is drawn opaque, so its near side always hides its far side")
        var wanted=GamutSolid.parts(SolidLook(style:.wireframe,opacity:0.4,paint:.own),color:grey)
        precondition(wanted.fill == .own && wanted.wire == .own && wanted.wireOpacity==0.4,"A wireframe alone can be drawn in its own colors and faded")
        wanted=GamutSolid.parts(SolidLook(style:.both,opacity:0.4,paint:.own),color:grey)
        precondition(wanted.wire == .flat(grey) && wanted.wireOpacity==1,"Over a true-color surface the wireframe takes the list color and stays opaque")
        wanted=GamutSolid.parts(SolidLook(style:.wireframe,opacity:1,paint:.single(red)),color:grey)
        precondition(wanted.fill == .flat(red) && wanted.wire == .flat(red),"A picked color draws both the surface and the wireframe")
        wanted=GamutSolid.parts(SolidLook(style:.both,opacity:1,paint:.difference),color:grey)
        precondition(wanted.fill == .difference && wanted.wire == .flat(grey),"Difference paints the surface and leaves the wireframe in the list color")
        func square(_ low:Double,_ high:Double)->[NSPoint] {[NSPoint(x:low,y:low),NSPoint(x:high,y:low),NSPoint(x:high,y:high),NSPoint(x:low,y:high)]}
        precondition(GamutCoverage.area(square(0,2))==4 && GamutCoverage.area(GamutCoverage.clip(square(0,2),to:square(1,3)))==1 && GamutCoverage.clip(square(0,1),to:square(2,3)).isEmpty && GamutCoverage.area(GamutCoverage.clip(square(0,2),to:square(1,3).reversed()))==1,"Two outlines share exactly their overlap, whichever way the frame winds")
        func profileOutlines(_ file:String)->[[NSPoint]] {GamutCoverage.outlines(try! GamutSamples(try! WorkICC(URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/"+file))))}
        let small=profileOutlines("sRGB Profile.icc"),large=profileOutlines("AdobeRGB1998.icc")
        let smallVolume=GamutCoverage.volume(small),largeVolume=GamutCoverage.volume(large),both=GamutCoverage.shared(small,large)
        precondition(smallVolume>500_000 && smallVolume<1_200_000 && both/smallVolume>0.97 && (0.55...0.9).contains(both/largeVolume),"sRGB sits almost wholly inside Adobe RGB and covers well under all of it")
        precondition(GamutCoverage.excess(Lab(l:50,a:0,b:0),over:small) < -20 && GamutCoverage.excess(Lab(l:50,a:150,b:0),over:small)>40 && GamutCoverage.excess(Lab(l:99.9,a:0,b:0),over:small)<0,"A color's distance beyond a gamut is negative inside it and positive outside")
        let samples=GamutMesh(try! GamutSamples(try! WorkICC(URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/sRGB Profile.icc"))))!.points
        precondition(GamutCoverage.difference(samples,of:small,against:small).allSatisfy{abs($0)<1e-9},"a space compared with itself is neutral at every sampled surface point")
        let different=GamutCoverage.difference(samples,of:small,against:large)
        precondition(different.min()! < -1 && GamutCoverage.difference(samples,of:large,against:small).max()! > 1,"different outlines show signed differences")
        precondition(GamutCoverage.heat(0)==[209,209,209,255] && GamutCoverage.heat(-20)==[237,92,25,255] && GamutCoverage.heat(-40)==[237,92,25,255] && GamutCoverage.heat(20)==[38,115,242,255],"Shortfall is orange, excess blue, a match gray, at full strength from 20 units")
        precondition(ProfileBrowser.sharedLine(shared:50,a:100,b:200)=="50% of A\n25% of B" && ProfileBrowser.sharedLine(shared:0,a:0,b:10)=="– of A\n0% of B" && ProfileBrowser.compact(Lab(l:99.96,a:-0.04,b:-2.34))=="100.0  0.0  -2.3","Shared gamut reads as a share of each profile, with a dash for a profile that has no volume")
        let tinted=(0...32).map{Lab(l:Double($0)*100/32,a:$0==8 ? -2:0,b:4)}
        let strayed=NeutralAxisView.drift(tinted,\.a),warm=NeutralAxisView.drift(tinted,\.b)
        precondition(strayed.value == -2 && strayed.lightness==25 && warm.value==4 && NeutralAxisView.tintRange([("A",tinted)])==5 && NeutralAxisView.tintRange([("A",tinted.map{Lab(l:$0.l,a:7.2,b:0)})])==8,"The neutral axis reports the furthest each channel strays and where, on a scale no tighter than ±5")
        precondition(NeutralAxisView.describe([("A",tinted)])=="Neutral axis. A: a* reaches -2.0 at L* 25, b* reaches 4.0 at L* 0","The neutral charts describe themselves in words")
        let srgbICC=try! WorkICC(URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/sRGB Profile.icc"))
        precondition(ProfileMeasurements(srgbICC,training:srgbICC.training)==nil && srgbICC.tags.contains{$0.signature=="desc" && $0.size>0},"A profile with no stored measurements says so, and its tags are listed")
        let paper=ProfileBrowser.ends(try! WorkICC(URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/Generic CMYK Profile.icc")))!
        precondition((80..<99.5).contains(paper.white.l) && paper.black.l>1 && paper.black.l<paper.white.l-50,"Paper white and black are the paper's and ink's own colors, not 100 and 0 relative to the paper · \(paper)")
        let rampWhite=ProfileBrowser.ProofFigures.lab(try! rampPixels.lab(printedBy:try! WorkICC(URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/Generic CMYK Profile.icc"))),rampPixels.width-1)
        precondition(abs(rampWhite.l-100)<=0.5,"The reference ramps' white end reads L* 100 relative to its own paper white, expected 100 ± 0.5 · \(rampWhite)")
        precondition(paper.white.l<99.5,"Generic CMYK's paper white is below L* 99.5 absolute, so the relative figures leave out the paper's difference · \(paper.white)")
        let recipes:[[Float]]=[[0,0,0],[1,1,1],[0.5,0.5,0.5],[1,0,0],[0,1,0],[0,0,1],[0.2,0.6,0.9],[0.9,0.4,0.1]]
        let exact=try! srgbICC.predict(recipes.flatMap{$0},absolute:true)
        func stored(_ labs:[Lab])->Data {
            let body=zip(recipes,labs).enumerated().map{i,row in String(format:"%d %.4f %.4f %.4f %.4f %.4f %.4f",i+1,row.0[0]*100,row.0[1]*100,row.0[2]*100,row.1.l,row.1.a,row.1.b)}.joined(separator:"\n")
            return Data("CTI3\n\nDESCRIPTOR \"Check\"\nTARGET_INSTRUMENT \"Test instrument\"\nNUMBER_OF_FIELDS 7\nBEGIN_DATA_FORMAT\nSAMPLE_ID RGB_R RGB_G RGB_B LAB_L LAB_A LAB_B\nEND_DATA_FORMAT\nNUMBER_OF_SETS \(labs.count)\nBEGIN_DATA\n\(body)\nEND_DATA\n".utf8)
        }
        let faithful=ProfileMeasurements(srgbICC,training:stored(exact))!
        var off=exact;off[7]=Lab(l:off[7].l+6,a:off[7].a,b:off[7].b)
        let strained=ProfileMeasurements(srgbICC,training:stored(off))!
        precondition(faithful.patches==8 && faithful.instrument?.contains("Test instrument")==true && faithful.patchLine.hasPrefix("8 patches\n") && (faithful.fit?.worst ?? 9)<0.05,"Stored measurements give a patch count, the instrument and a fit near zero when the profile predicts them exactly · \(faithful.patchLine) \(faithful.fitLine)")
        precondition(faithful.fitLine.hasSuffix("\nD50 · 2°"),"A stored fit names the light and observer it was taken under on its last line, expected “D50 · 2°” · \(faithful.fitLine)")
        precondition((strained.fit?.worst ?? 0)>3 && (strained.fit?.median ?? 9)<0.05 && strained.fitLine.hasPrefix("median 0.0\n95% "),"One patch the profile misses raises the worst fit and leaves the median alone · \(strained.fitLine)")
        browser.table.selectAll(nil);showInspectView(0);settings.refresh();browser.inspect(settings,files:false)
        func inspectorText()->[String] {descendants(settings.view,NSTextField.self).map(\.stringValue)}
        let blockRows=["Paper white","Device black","Gamut volume","Measurements","Fit ΔE00"]
        precondition(inspectorText().filter(blockRows.contains)==blockRows+blockRows && inspectorText().contains("A against B") && inspectorText().contains("Shared gamut") && inspectorText().contains("None stored") && inspectorText().contains(ProfileBrowser.endsNote) && inspectorText().contains{$0.hasSuffix("cubic L*a*b* units")} && descendants(settings.view,NeutralAxisView.self).first?.series.map(\.name)==["A","B"],"Compare gives each profile the same rows in the same order, then how the two differ and their neutral axes")
        precondition(!inspectorText().contains{$0.hasPrefix("Fit compares")} && descendants(browser.view,WorkPlot.self).count==1,"The fit caveat appears only when a profile has a fit to caveat")
        settings.refresh();browser.inspect(settings,files:true)
        precondition(inspectorText().filter{$0=="File"}.count==2 && inspectorText().contains("Tags") && inspectorText().contains("SHA-256") && !inspectorText().contains("Paper white"),"Details lists each profile's file, identity and tags")
        browser.table.selectRowIndexes([0],byExtendingSelection:false);settings.refresh();browser.inspect(settings,files:false)
        precondition(!inspectorText().contains("A against B") && descendants(settings.view,NeutralAxisView.self).first?.series.count==1,"One profile has no comparison, and still shows its neutral axis")
        browser.table.deselectAll(nil);settings.refresh();browser.inspect(settings,files:false)
        precondition(inspectorText()==["Choose a profile in the list."],"With nothing chosen the inspector says what to do")
        browser.table.selectAll(nil);showInspectView(3)
        let tables=descendants(browser.view,WorkGrid.self)
        precondition(tables.count==1 && tables[0].rows.filter{$0[0].hasPrefix("R=G=B ")}.count==33 && tables[0].rows.allSatisfy{$0.count==3} && tables[0].rows.prefix(3).map{$0[0]}==["Paper white","Device black","Gamut volume (cubic L*a*b* units)"] && tables[0].rows.contains{$0[0]=="R=G=B 0.0%"} && tables[0].rows.last?[0].hasSuffix(" 100.0%")==true
                     && tables[0].rows[0][1] != "100.0 0.0 0.0" && descendants(browser.view,NSTextField.self).contains{$0.stringValue.hasPrefix(ProfileBrowser.endsNote)} && descendants(browser.view,WorkPlot.self).isEmpty,"Numbers gives each profile a column: its figures, then its neutral ramp")
        let cmykBrowser=ProfileBrowser();cmykBrowser.show([ProfileCatalog.entry(URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/Generic CMYK Profile.icc"),source:.colorSync,origin:"Test")!],folders:[]);cmykBrowser.table.selectAll(nil)
        descendants(cmykBrowser.view,NSSegmentedControl.self).first{$0.accessibilityLabel()=="Inspect view"}.map{$0.selectedSegment=3;_=$0.sendAction($0.action,to:$0.target)}
        let cmykRows=descendants(cmykBrowser.view,WorkGrid.self).first?.rows ?? []
        precondition(cmykRows.count==3+33 && cmykRows[3][0]=="Black to white 0.0%","A CMYK profile's Numbers rows are named Black to white, expected “Black to white 0.0%” · \(cmykRows.count>3 ? cmykRows[3][0]:"no rows")")
        precondition(cmykRows.last?[1].hasPrefix("100.0")==true,"The CMYK Black to white ramp ends at paper white, expected L* 100.0 at 100% · \(cmykRows.last?[1] ?? "none")")
        precondition(!cmykRows[3][1].hasPrefix("100.0"),"The CMYK Black to white ramp starts at full black ink, not white, at 0% · \(cmykRows[3][1])")
        precondition(descendants(cmykBrowser.view,NSTextField.self).contains{$0.stringValue.contains("Black to white rows")},"The Numbers footnote explains the Black to white rows for a CMYK profile")
        precondition(ProfilesHelp.neutralAxis.guidance.contains("for CMYK along black ink alone"),"The neutral axis help says a CMYK ramp is black ink alone")
        against.selectItem(at:2);_=against.sendAction(against.action,to:against.target)
        let measured=descendants(browser.view,WorkGrid.self)[0].rows
        precondition(measured.filter{$0[0].hasPrefix("R=G=B ")}.count==33 && measured[3][0]=="Covers sRGB" && measured[4][0]=="Outside sRGB" && (measured[3]+measured[4]).filter{$0.hasSuffix("%")}.count==4,"With a reference space chosen, Numbers adds how much of it each profile covers")
        showInspectView(1);settings.refresh();browser.inspect(settings,files:false)
        let painter=descendants(settings.view,NSSegmentedControl.self).first{$0.accessibilityLabel()=="Color for "+pair[0].name}!
        precondition(painter.selectedSegment==0 && painter.isEnabled(forSegment:2),"A profile can be painted by its difference once a reference space is chosen")
        painter.selectedSegment=2;_=painter.sendAction(painter.action,to:painter.target)
        precondition(descendants(browser.view,NSTextField.self).contains{$0.stringValue.contains("Reference: sRGB · Orange falls short of it, blue exceeds it")},"The result line explains the difference colors while they are in use")
        painter.selectedSegment=0;_=painter.sendAction(painter.action,to:painter.target)
        descendants(settings.view,NSPopUpButton.self).first{$0.accessibilityLabel()=="Reference color space"}.map{$0.selectItem(at:0);_=$0.sendAction($0.action,to:$0.target)}
        var checkers=[WorkInspector]()
        browser.readingsSession={[unowned self] chosen in
            let made=try self.inspector(try OpenWork.open(chosen.map(\.url)),shown:false)
            made.work.record.a=made.work.record.files.first?.id;made.work.record.mode="Check";checkers.append(made);return made
        }
        let srgbRow=browser.profiles.firstIndex{$0.digest==srgbICC.digest}!
        browser.table.selectRowIndexes([srgbRow],byExtendingSelection:false);showInspectView(4)
        func canvasText()->[String] {descendants(browser.view,NSTextField.self).map(\.stringValue)}
        precondition(inspectView.segmentCount==5 && inspectView.label(forSegment:4)=="Readings" && checkers.count==1 && canvasText().contains("Choose the readings to check this profile against.") && descendants(browser.view,WorkButton.self).contains{$0.title=="Choose Readings…"} && descendants(browser.view,WorkGrid.self).isEmpty,"Readings is a view of the Profiles page, and with none chosen it says what to do")
        precondition(browser.readingsMenu.isDescendant(of:browser.view) && browser.readingsMenu.itemArray.dropFirst().map(\.title)==ProfileBrowser.readingsCommands && browser.readingsMenu.itemArray.dropFirst().filter(\.isEnabled).map(\.tag)==[0],"The view's commands sit in its subject bar, and only choosing is offered before there are readings")
        let readingsFile=catalogFolder.appendingPathComponent("Check readings.ti3");try! stored(off).write(to:readingsFile)
        checkers[0].work.record.evidence=checkers[0].include(readingsFile).id;checkers[0].work.record.evidenceTable=0;checkers[0].changed?()
        let patchTable=descendants(browser.view,WorkGrid.self)
        precondition(patchTable.count==1 && patchTable[0].rows.count==8 && canvasText().contains{$0.contains("8 patches · Median 0.0") && $0.contains("Worst ")} && browser.readingsShown?.check?.rows.first?[3].hasPrefix("0.0")==false && checkers.count==1,"Chosen readings give the profile's median and worst error and every patch, worst first · \(canvasText().filter{$0.contains("patches")})")
        precondition(Set(browser.readingsMenu.itemArray.dropFirst().filter(\.isEnabled).map(\.tag))==[0,2,4],"With one profile checked, its source can be recorded and the check saved")
        let positions=Data("CTI3\n\nDESCRIPTOR \"Positions\"\nNUMBER_OF_FIELDS 2\nBEGIN_DATA_FORMAT\nSAMPLE_ID SPOT_X\nEND_DATA_FORMAT\nNUMBER_OF_SETS 1\nBEGIN_DATA\n1 0.5\nEND_DATA\n".utf8)
        let secondFile=catalogFolder.appendingPathComponent("Second table readings.ti3");try! (positions+stored(off)).write(to:secondFile)
        checkers[0].useReadings(checkers[0].include(secondFile)){checkers[0].changed?()}
        precondition(checkers[0].window.attachedSheet==nil,"A file whose only standard table is its second is used without asking which table, expected no sheet")
        precondition(browser.readingsShown?.check?.index==1,"A file whose only standard table is its second is checked on that table, expected index 1 · \(String(describing:browser.readingsShown?.check?.index))")
        let twoFile=catalogFolder.appendingPathComponent("Two table readings.ti3");try! (stored(exact)+stored(off)).write(to:twoFile)
        checkers[0].useReadings(checkers[0].include(twoFile)){checkers[0].changed?()}
        spin{checkers[0].window.attachedSheet != nil}
        guard let tableSheet=checkers[0].window.attachedSheet,let tableMenu=tableSheet.contentView.flatMap({descendants($0,NSPopUpButton.self).first}) else{preconditionFailure("A file with two standard tables asks which to check, expected a sheet with a table menu")}
        precondition(tableMenu.itemTitles==["1 · CTI3 · 8 rows","2 · CTI3 · 8 rows"],"The table menu lists each table by number, kind and rows · \(tableMenu.itemTitles)")
        tableMenu.selectItem(at:1);checkers[0].window.endSheet(tableSheet,returnCode:.alertFirstButtonReturn)
        spin{browser.readingsShown?.check?.index==1 && checkers[0].window.attachedSheet==nil}
        // The sheet brought the checker's hidden scratch window forward; left open it would take the app's commands.
        if checkers[0].window !== window {checkers[0].window.orderOut(nil)}
        precondition(browser.readingsShown?.check?.index==1,"The table chosen from the menu is the one checked, expected index 1 · \(String(describing:browser.readingsShown?.check?.index))")
        checkers[0].useReadings(checkers[0].include(readingsFile)){checkers[0].changed?()}
        precondition(checkers[0].window.attachedSheet==nil,"A file of one table is used without asking, expected no sheet")
        precondition(browser.readingsShown?.check?.index==0,"A file of one table is checked on it, expected index 0 · \(String(describing:browser.readingsShown?.check?.index))")
        func keptChecks()->[SavedCheck]? {
            let folder=FileManager.default.temporaryDirectory.appendingPathComponent("Lightpress Printer Profiler kept check "+UUID().uuidString)
            defer{try? FileManager.default.removeItem(at:folder)}
            let package=folder.appendingPathComponent("Check.lightpresswork"),stage=folder.appendingPathComponent(".stage")
            try! checkers[0].work.keep(to:package,staging:stage,progress:Progress())
            return try! OpenWork.package(package).record.checks
        }
        precondition(keptChecks()?.count==1,"A record checked against measured readings keeps one check, expected 1 · \(String(describing:keptChecks()?.count))")
        let measuredEvidence=checkers[0].work.record.evidence
        let standInFile=catalogFolder.appendingPathComponent("Stand-in check readings.ti3")
        let checkLines=String(decoding:stored(off),as:UTF8.self).components(separatedBy:"\n")
        try! Data(([checkLines[0],"ORIGINATOR \""+SimulatedInstrument.originator+"\""]+checkLines.dropFirst()).joined(separator:"\n").utf8).write(to:standInFile)
        checkers[0].work.record.evidence=checkers[0].include(standInFile).id;checkers[0].changed?()
        let standInLine=SimulatedInstrument.unmeasured+" A check against them is not kept."
        precondition(browser.readingsShown?.check?.lines.first?.first?.text==standInLine && canvasText().contains(standInLine),"A check against a stand-in's readings opens with \"\(standInLine)\" · \(String(describing:browser.readingsShown?.check?.lines.first?.first?.text))")
        precondition(Set(browser.readingsMenu.itemArray.dropFirst().filter(\.isEnabled).map(\.tag))==[0,2],"Against a stand-in's readings Save Check to Library… is not offered, expected tags [0,2] · \(browser.readingsMenu.itemArray.dropFirst().filter(\.isEnabled).map(\.tag))")
        precondition(keptChecks()==nil,"A record whose evidence is a stand-in's readings saves with no checks, expected nil · \(String(describing:keptChecks()?.count))")
        checkers[0].work.record.evidence=measuredEvidence;checkers[0].changed?()
        settings.refresh();browser.inspect(settings,files:false)
        precondition(inspectors.count==inspectionsBefore && checkers.count==1,"The records behind the Proof and Readings views are not open inspections")
        precondition(inspectorText().contains("Readings") && inspectorText().contains("Check readings.ti3") && !inspectorText().contains("Reference color space"),"The inspector names the readings a check uses")
        let handedCheck=try! inspector(try! OpenWork.open([browser.profiles[1].url,browser.profiles[0].url]),shown:false)
        for id in [handedCheck.work.record.a,handedCheck.work.record.b].compactMap({$0}) {
            let copy=handedCheck.scratch.appendingPathComponent(id.uuidString+".icc");try! FileManager.default.copyItem(at:handedCheck.work.urls[id]!,to:copy);handedCheck.work.urls[id]=copy
        }
        handedCheck.work.record.evidence=handedCheck.include(readingsFile).id;handedCheck.work.record.evidenceTable=0
        browser.check(pair.map(\.url),with:handedCheck)
        let checkedDigests=browser.readingsShown.map{shown in shown.files.map{(try? shown.keeper.profile($0).digest) ?? ""}}
        precondition(browser.readingsShown?.keeper===handedCheck && browser.readingsShown?.check != nil && checkedDigests==browser.selected.map(\.digest) && browser.selected.count==2,"A handed-over check whose record holds the list's second profile as A computes each column from the ICC with that row's SHA-256, expected \(browser.selected.map{$0.digest.prefix(8)}) · \(String(describing:checkedDigests?.map{$0.prefix(8)}))")
        // An ICC overwritten outside the app is shown, described and proofed as the new file once the list is read again.
        let secondURL=catalogFolder.appendingPathComponent("Second.icc"),secondBytes=try! Data(contentsOf:secondURL)
        browser.table.selectAll(nil);showInspectView(3)
        try! FileManager.default.removeItem(at:secondURL);try! FileManager.default.copyItem(at:URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/AdobeRGB1998.icc"),to:secondURL)
        let rewritten=ProfileCatalog.scan([("Test",catalogFolder)]),rewrittenICC=try! WorkICC(secondURL)
        browser.show(rewritten,folders:[])
        let freshBrowser=ProfileBrowser();freshBrowser.show(rewritten,folders:[]);freshBrowser.table.selectAll(nil)
        descendants(freshBrowser.view,NSSegmentedControl.self).first{$0.accessibilityLabel()=="Inspect view"}.map{$0.selectedSegment=3;_=$0.sendAction($0.action,to:$0.target)}
        let rewrittenNumbers=descendants(browser.view,WorkGrid.self).first?.rows,freshNumbers=descendants(freshBrowser.view,WorkGrid.self).first?.rows
        precondition(browser.selected.count==2 && browser.selected.contains{$0.digest==rewrittenICC.digest} && rewrittenNumbers != nil && rewrittenNumbers==freshNumbers,"After an ICC is overwritten in place, Numbers shows the new file's figures, expected a fresh page's \(String(describing:freshNumbers?.prefix(3))) · \(String(describing:rewrittenNumbers?.prefix(3)))")
        let rewrittenTags=rewrittenICC.tags.map{$0.signature+"  "+$0.size.formatted(.number.grouping(.automatic))+" bytes"}.joined(separator:"\n")
        settings.refresh();browser.inspect(settings,files:true)
        precondition(inspectorText().contains(rewrittenTags) && inspectorText().contains(rewrittenICC.digest),"After an ICC is overwritten in place, Details lists the new file's SHA-256 \(rewrittenICC.digest.prefix(8)) and its \(rewrittenICC.tags.count) tags")
        showInspectView(2)
        let rewrittenPair=(try? browser.keeper())?.work.record.proofPair
        precondition(paneChoice("Profile for A").indexOfSelectedItem>=0 && paneChoice("Profile for B").indexOfSelectedItem>=0 && rewrittenPair.map{[$0.a.digest,$0.b.digest].contains(rewrittenICC.digest)}==true,"After an ICC is overwritten in place, both pane menus select a profile and the proof record holds the new contents \(rewrittenICC.digest.prefix(8)) · menus \(paneChoice("Profile for A").indexOfSelectedItem)/\(paneChoice("Profile for B").indexOfSelectedItem), record \(String(describing:rewrittenPair.map{[$0.a.digest.prefix(8),$0.b.digest.prefix(8)]}))")
        try! FileManager.default.removeItem(at:secondURL);try! secondBytes.write(to:secondURL)
        browser.show(ProfileCatalog.scan([("Test",catalogFolder)]),folders:[])
        precondition(Set(browser.everything.map(\.digest))==Set(pair.map(\.digest)),"Restoring the overwritten ICC lists the original two profiles again")
        showInspectView(0);browser.table.deselectAll(nil)
        navigate(to:profilesIndex)
        precondition(stageCommands.map(\.title)==["Import…"] && revision(for:pair[0])==nil,"The Profiles page's toolbar holds no command that opens another page")
        scaffoldInspections=false
        let windowsBefore=NSApp.windows.filter(\.isVisible).count,cameFrom=activeStage
        let inspection=try! inspector(try! OpenWork.open([pair[1].url]));inspection.start()
        precondition(activeStage==inspectionIndex && hosted===inspection && inspection.window===window && inspection.outer.window===window && inspection.hostObject==nil && NSApp.windows.filter(\.isVisible).count==windowsBefore,"An inspection opens as a page of the workspace window, not in a window of its own")
        precondition(stageCommands.map(\.title)==["Back","Done"] && !inspectionBack.isEnabled && window.title==pair[1].url.lastPathComponent,"A hosted inspection puts Back and Done in the toolbar and its name in the title")
        func footerTitles()->[String] {inspectionFooter.arrangedSubviews.compactMap{$0===inspectionMore ? nil:($0 as? NSButton)?.title}}
        precondition(descendants(inspection.body,WorkButton.self).isEmpty && footerTitles()==["Soft proof","Check against readings…"] && inspectionFooter.window===window && inspectionFooter.enclosingScrollView==nil && inspectionFooter.superview?.isHidden==false,"A hosted page's commands sit in a bar fixed under its scrolling content")
        let inspectionActions=NSApp.mainMenu!.item(withTitle:"Actions")!.submenu!;menuNeedsUpdate(inspectionActions)
        precondition(inspectionActions.items.map(\.title)==["Back","Done","","Soft proof","Check against readings…"],"A hosted page's Actions menu lists Back, Done, then every command of its bar, expected [Back, Done, , Soft proof, Check against readings…] · \(inspectionActions.items.map(\.title))")
        precondition(validateMenuItem(inspectionActions.item(withTitle:"Soft proof")!),"Soft proof in the Actions menu is enabled while the hosted page's button is")
        let inspectionFrame=window.frame
        func moreTitles()->[String] {menuNeedsUpdate(inspectionMore.menu!);return inspectionMore.menu!.items.map(\.title)}
        // More shows while the first pass detaches, so a second pass places it.
        func settle(){window.layoutIfNeeded();window.layoutIfNeeded()}
        func reachable(_ commands:[NSButton])->[String] {
            let listed=moreTitles()
            return commands.filter{($0.isHidden || !inspectionFooter.bounds.contains($0.frame)) == !listed.contains($0.title)}.map(\.title)
        }
        window.setFrame(NSRect(origin:inspectionFrame.origin,size:window.minSize),display:false);settle()
        let profileCommands=inspection.commands.compactMap{$0 as? NSButton}
        precondition(reachable(profileCommands).isEmpty,"At the minimum width each of the profile's commands is either whole in the bar or under More, never both or neither; wrong for \(reachable(profileCommands))")
        precondition(inspectionMore.isHidden,"At the minimum width the profile's two commands fit, so the bar shows no More")
        precondition(moreTitles().isEmpty,"With every command in the bar, More lists nothing, found \(moreTitles())")
        var ran=false
        let many=(1...12).map{i in WorkButton("Command \(i)"){if i==12 {ran=true}}}
        showInspectionCommands(many);settle()
        precondition(reachable(many).isEmpty,"With twelve commands at the minimum width each is either whole in the bar or under More, never both or neither; wrong for \(reachable(many))")
        precondition(!inspectionMore.isHidden,"With more commands than fit, the bar shows More")
        precondition(inspectionFooter.bounds.contains(inspectionMore.frame),"More sits whole inside the bar, frame \(inspectionMore.frame) in \(inspectionFooter.bounds)")
        precondition(moreTitles().last=="Command 12","More lists the bar's last command last, found \(moreTitles())")
        inspectionMore.menu!.performActionForItem(at:inspectionMore.menu!.numberOfItems-1)
        precondition(ran,"Choosing Command 12 under More runs it")
        window.setFrame(inspectionFrame,display:false);settle()
        precondition(reachable(many).isEmpty,"After the window widens each command is either whole in the bar or under More, never both or neither; wrong for \(reachable(many))")
        showInspectionCommands([many[11],many[10]]);settle()
        precondition(footerTitles()==["Command 12","Command 11"],"Commands detached earlier are added to a rebuilt bar, expected [Command 12, Command 11] · \(footerTitles())")
        precondition(reachable([many[11],many[10]]).isEmpty,"Commands detached earlier are whole in a rebuilt bar or under More; wrong for \(reachable([many[11],many[10]]))")
        precondition(inspectionMore.isHidden,"A rebuilt bar whose commands fit shows no More")
        showInspectionCommands(inspection.commands)
        let goBackItem=NSApp.mainMenu!.item(withTitle:"Go")!.submenu!.item(withTitle:"Back")!
        precondition(goBackItem.target===self,"Go > Back is sent to the workspace, found target \(String(describing:goBackItem.target))")
        precondition(!validateMenuItem(goBackItem),"Go > Back is off on a newly opened inspection")
        inspection.go("Details")
        precondition(validateMenuItem(goBackItem),"Go > Back is on once the inspection has moved to Details")
        precondition(NSApp.sendAction(goBackItem.action!,to:goBackItem.target,from:goBackItem),"Go > Back is answered")
        precondition(inspection.work.record.mode=="File","Go > Back returns the inspection to File, found \(inspection.work.record.mode)")
        precondition(!validateMenuItem(goBackItem),"Go > Back is off again once there is nothing to go back to")
        precondition(!projectInspector.item.isCollapsed || workspace.splitViewItems.contains(projectInspector.item),"A hosted inspection uses the workspace's inspector")
        let handed=inspection.go("Proof")
        window.layoutIfNeeded()
        let shownView=descendants(profileBrowser.view,NSSegmentedControl.self).first{$0.accessibilityLabel()=="Inspect view"}
        precondition(handed !== inspection && !inspectors.contains{$0===handed} && activeStage==profilesIndex && inspection.work.record.mode=="File" && shownView?.selectedSegment==2 && profileBrowser.selected.map(\.url.standardizedFileURL)==[pair[1].url.standardizedFileURL] && descendants(profileBrowser.view,ProofImageView.self).count==2 && descendants(inspection.page,ProofImageView.self).isEmpty,"Soft proof takes the profile to the Profiles page's Proof view; the inspection keeps its file page and draws no proof of its own")
        precondition(profileBrowser.selected.first?.origin=="Opened from a file" || profileBrowser.selected.first?.source != .imported,"A profile handed over from a file is listed without being added to the Library")
        inspection.start()
        precondition(activeStage==inspectionIndex && hosted===inspection,"The inspection can be shown again after its profile was handed over")
        let widthBefore=window.frame.width
        inspectionDone.performClick(nil)
        precondition(activeStage==cameFrom && hosted==nil && !inspectors.contains{$0===inspection},"Done returns to the page the inspection was opened from and ends it")
        window.layoutIfNeeded()
        precondition(window.frame.width==widthBefore && inspectionFooter.arrangedSubviews.isEmpty,"Leaving an inspection clears its command bar and leaves the window's width alone")
        precondition(menuOnlyCommands.isEmpty,"Leaving an inspection takes its commands out of the Actions menu, found \(menuOnlyCommands.map(\.title))")
        scaffoldInspections=true
        if let verificationDirectory,let host=window.contentView?.superview {
            // Installed profiles arrive from a background scan; these pictures are for review, so nothing is asserted about them.
            let arrival=Date().addingTimeInterval(5)
            while profileBrowser.profiles.count<2 && Date()<arrival {RunLoop.current.run(until:Date().addingTimeInterval(0.05))}
            let list=profileBrowser.profiles,printers=list.indices.filter{list[$0].purpose=="Printer output"}
            let rows=Array((printers+list.indices.filter{!printers.contains($0)}).prefix(2))
            let views=descendants(profileBrowser.view,NSSegmentedControl.self).first{$0.accessibilityLabel()=="Inspect view"}!
            func capture(_ name:String){
                window.layoutIfNeeded();window.toolbar?.validateVisibleItems()
                guard let bitmap=host.bitmapImageRepForCachingDisplay(in:host.bounds) else{return}
                host.cacheDisplay(in:host.bounds,to:bitmap)
                try? bitmap.representation(using:.png,properties:[:])?.write(to:verificationDirectory.appendingPathComponent(name+".png"))
            }
            func layout(_ index:Int){
                guard let picker=descendants(profileBrowser.view,NSSegmentedControl.self).first(where:{$0.accessibilityLabel()=="Proof layout"}) else{return}
                picker.selectedSegment=index;_=picker.sendAction(picker.action,to:picker.target)
            }
            profileBrowser.table.selectRowIndexes(IndexSet(rows),byExtendingSelection:false)
            views.selectedSegment=2;_=views.sendAction(views.action,to:views.target)
            capture("profiles-proof-pair")
            projectInspector.show(files:false)
            if let warning=descendants(host,NSButton.self).first(where:{$0.title=="Show transform error"}) {warning.performClick(nil);capture("profiles-proof-gamut");warning.performClick(nil)}
            layout(1);capture("profiles-proof-split");layout(2);capture("profiles-proof-overlay");layout(0)
            profileBrowser.table.selectRowIndexes(IndexSet(rows.prefix(1)),byExtendingSelection:false);capture("profiles-proof-single")
            views.selectedSegment=0;_=views.sendAction(views.action,to:views.target);profileBrowser.table.deselectAll(nil)
        }
        navigate(to:stages.count)
        try? FileManager.default.removeItem(at:catalogFolder)
        precondition(WorkGrid.displayTitles(["SAMPLE_ID","RGB_R","XYZ_Y","CMYK_Y","SPEC_380","LAB_L","DE_00"])==["ID","R","XYZ_Y","CMYK_Y","380 nm","L*","DE_00"],"Headers use plain names unless two fields would share one")
        precondition(validateMenuItem(menuItem) && project==nil,"Target Layout is offered with no project open")
        let frame=window.frame
        var moved=frame;moved.origin.x+=8;moved.size.width-=35
        window.setFrame(moved,display:false);storeWorkspaceFrame()
        let savedFrame=setupDefaults.string(forKey:"workspace.frame")!
        window.setFrame(frame,display:false);setupDefaults.set(savedFrame,forKey:"workspace.frame");restoreWorkspaceFrame()
        precondition(window.frame.equalTo(NSRectFromString(savedFrame)))
        setupDefaults.set(NSStringFromRect(NSRect(x:-100000,y:-100000,width:900,height:660)),forKey:"workspace.frame")
        restoreWorkspaceFrame();precondition(NSScreen.screens.contains{$0.visibleFrame.intersects(window.frame)})
        window.setFrame(frame,display:false)
        newSetup();precondition(activeStage==0 && printCondition.isEmpty)
        printerSetup.verifyDraft()
        precondition(activeStage==1 && printCondition["printerModel"]=="Test printer")
        let savedDraft=printCondition,firstProject=projectID!
        let file=directory(firstProject).appendingPathComponent("project.json")
        let backup=file.deletingLastPathComponent().appendingPathComponent("checkpoint.json")
        try! FileManager.default.moveItem(at:file,to:backup)
        try! FileManager.default.createDirectory(at:file,withIntermediateDirectories:false)
        select(7)
        precondition(applicationShouldTerminate(NSApp) == .terminateCancel && selected==7)
        if let alert=window.attachedSheet {window.endSheet(alert)}
        try! FileManager.default.removeItem(at:file);try! FileManager.default.moveItem(at:backup,to:file)
        precondition(applicationShouldTerminate(NSApp) == .terminateNow && (try! loadProject(firstProject)).selected==7)
        select(32)
        navigate(to:stages.count);precondition(printCondition==savedDraft && printerSetup.setupNames.contains("Matte proof") && projectList.rows.map(\.id)==[firstProject],"Returning to Projects keeps the draft, the saved setup and the one project · draft \(printCondition==savedDraft), setups \(printerSetup.setupNames), projects \(knownProjects.map(\.title))")
        window.layoutIfNeeded()
        let library=projectList.table,trashColumn=library.column(withIdentifier:.init("delete"))
        let trashCell=library.view(atColumn:trashColumn,row:0,makeIfNecessary:true)!
        let trashButton=trashCell.subviews.first as! NSButton
        let target=library.rect(ofColumn:trashColumn).intersection(library.rect(ofRow:0))
        let host=window.contentView!
        for x in [target.minX+1,target.midX,target.maxX-1] {
            let point=library.convert(NSPoint(x:x,y:target.midY),to:host.superview)
            precondition(host.hitTest(point)===trashButton,"The whole trash icon must receive clicks on an unselected row")
        }
        precondition(library.validateProposedFirstResponder(trashButton,for:nil))
        trashButton.performClick(nil)
        let confirmation=window.attachedSheet!
        window.endSheet(confirmation,returnCode:.alertFirstButtonReturn)
        precondition(FileManager.default.fileExists(atPath:file.path))
        print("Verified single-project trash hit testing, confirmation and cancellation.")
        precondition(projectList.table.column(withIdentifier:.init("stage")) == -1 && !projectList.table.tableColumns.map(\.title).contains("Open at"),"The Projects list has no Open at column")
        projectList.overview?(firstProject);precondition(activeStage==overviewStage,"A project opens at its overview")
        navigate(to:1);precondition(printCondition==savedDraft)
        navigate(to:2);checkImport("Import Target…");let savedLayout=layoutDraft!.capturePreset()
        navigate(to:stages.count);projectList.overview?(firstProject)
        precondition(activeStage==overviewStage,"Reopened after work in a tool, the project is at its overview again")
        navigate(to:2);precondition(layoutDraft!.capturePreset()==savedLayout)
        let layoutActions=NSApp.mainMenu!.item(withTitle:"Actions")!.submenu!
        func checkLayoutActions(_ when:String){
            menuNeedsUpdate(layoutActions)
            precondition(layoutActions.items.map(\.title)==["Generate Targets…","Choose Curve…"],"Target layout's Actions menu \(when), expected Generate Targets… and Choose Curve…, got \(layoutActions.items.map(\.title))")
            precondition(menuGenerate.isEnabled==layoutDraft!.canGenerate,"Target layout's Actions menu \(when), expected Generate Targets… enabled \(layoutDraft!.canGenerate) as the toolbar's, got \(menuGenerate.isEnabled)")
        }
        checkLayoutActions("as opened")
        precondition(window.toolbar!.items.contains{$0.label=="Generate Targets…"},"Target layout's toolbar, expected an item labeled Generate Targets…, got \(window.toolbar!.items.map(\.label))")
        var lostMenus=savedLayout.menus;lostMenus["cal"]=1
        layoutDraft!.restoreLayout(TargetPreset(fields:savedLayout.fields,menus:lostMenus,rulerSpan:savedLayout.rulerSpan,manualSpan:savedLayout.manualSpan,calibration:"/missing/Curve.cal",
            plannerTotal:savedLayout.plannerTotal,validation:savedLayout.validation,repeats:savedLayout.repeats,boundary:savedLayout.boundary,gray:savedLayout.gray),name:nil,restorePlanner:false)
        layoutDraft!.present()
        let layoutWords=descendants(layoutDraft!.shell,NSTextField.self).map(\.stringValue)
        precondition(!layoutDraft!.canGenerate && layoutWords.contains{$0.contains("Curve.cal was not found")},"A layout whose calibration curve is gone names it as not found, with Generate Targets… off: expected “Curve.cal was not found”, got \(layoutWords.filter{$0.contains("Curve") || $0.contains("layout")}), canGenerate \(layoutDraft!.canGenerate)")
        checkLayoutActions("with the calibration curve gone")
        let opened=layoutDraft!.capturePreset();var wideMargin=opened.fields;wideMargin["margin"]="51"
        layoutDraft!.restoreLayout(TargetPreset(fields:wideMargin,menus:opened.menus,rulerSpan:opened.rulerSpan,manualSpan:opened.manualSpan,calibration:opened.calibration,
            plannerTotal:opened.plannerTotal,validation:opened.validation,repeats:opened.repeats,boundary:opened.boundary,gray:opened.gray),name:nil,restorePlanner:false);layoutDraft!.present()
        let marginWords=descendants(layoutDraft!.shell,NSTextField.self).map(\.stringValue)
        precondition(marginWords.contains{$0.hasSuffix("0–50")},"A 51 mm margin, which printtarg refuses, is refused with its range: expected a line ending “0–50”, got \(marginWords.filter{$0.contains("·") || $0.contains("argin")})")
        layoutDraft!.restoreLayout(savedLayout,name:nil,restorePlanner:false);layoutDraft!.present()
        let curveReady=Date().addingTimeInterval(20)
        while !layoutDraft!.canGenerate,Date()<curveReady {RunLoop.current.run(until:Date().addingTimeInterval(0.05))}
        precondition(layoutDraft!.canGenerate,"With the layout as it was saved, Generate Targets… is on again")
        checkLayoutActions("with the layout as it was saved")
        navigate(to:4);checkImport("Import Measurements…")
        let actions=NSApp.mainMenu!.item(withTitle:"Actions")!.submenu!;menuNeedsUpdate(actions)
        precondition(actions.items.map(\.title)==stageCommands.map(\.title),"The Actions menu names each command as the toolbar does: \(actions.items.map(\.title)) \(stageCommands.map(\.title))")
        measurement.simulate();measurement.reread()
        let originalReadings=measurement.readings.map(\.rgb)
        navigate(to:8);checkImport("Import ICC Profiles…")
        navigate(to:6);checkImport("Import Measurements…")
        navigate(to:5);checkImport("Import ICC Revision…")
        if let arg=CommandLine.arguments.firstIndex(of:"--verify-icc"){
            let source=URL(fileURLWithPath:CommandLine.arguments[arg+1])
            try! addRevision(from:source);try! addRevision(from:source)
            let files=project!.revisions.map{revisionURL($0,in:firstProject)}
            precondition(files.count==2 && files[0] != files[1])
            for file in files {precondition((try! Data(contentsOf:file))==(try! Data(contentsOf:source)))}
        }
        changeCompletion();navigate(to:4);navigate(to:stages.count)
        projectFilter.selectedSegment=2;filterProjects();precondition(projectList.rows.map(\.id)==[firstProject])
        let beforeInspection=try! loadProject(firstProject)
        projectList.revisions?(firstProject)
        precondition(project==nil && inspectedProject?.id==firstProject && window.attachedSheet != nil)
        closeRevisionSheet()
        precondition((try! loadProject(firstProject))==beforeInspection && activeStage==stages.count)
        projectList.overview?(firstProject);navigate(to:4);precondition(measurement.readings.map(\.rgb)==originalReadings && !measurement.repeats.isEmpty)
        projectFilter.selectedSegment=0
        navigate(to:stages.count);newSetup();precondition(printCondition.isEmpty)
        navigate(to:stages.count)
        precondition(projectList.rows.count==2 && projectList.rows.filter(\.completed).count==1)
        if let i=CommandLine.arguments.firstIndex(of:"--preview"),let host=window.contentView?.superview {
            window.layoutIfNeeded();window.displayIfNeeded()
            if let image=host.bitmapImageRepForCachingDisplay(in:host.bounds) {
                host.cacheDisplay(in:host.bounds,to:image)
                let url=URL(fileURLWithPath:CommandLine.arguments[i+1]).deletingLastPathComponent().appendingPathComponent("home.png")
                try! image.representation(using:.png,properties:[:])!.write(to:url)
            }
        }
        beginSetup(named:"Matte proof")
        precondition(activeStage==0 && printCondition==savedDraft && printerSetup.view.window === window)
        print("Verified the Projects page, resume, new and saved setup entry points, plus update, copy, rename and delete in each library.")
        if let i=CommandLine.arguments.firstIndex(of:"--preview"),let host=window.contentView?.superview {
            window.layoutIfNeeded();window.displayIfNeeded()
            if let image=host.bitmapImageRepForCachingDisplay(in:host.bounds) {
                host.cacheDisplay(in:host.bounds,to:image)
                let url=URL(fileURLWithPath:CommandLine.arguments[i+1]).deletingLastPathComponent().appendingPathComponent("printer-setup.png")
                try! image.representation(using:.png,properties:[:])!.write(to:url)
            }
        }
        precondition(PrinterSetup(defaults:setupDefaults,proceed:{}).record==printCondition)
        navigate(to:1)
        precondition(liveAllocation.window === window && liveAllocation.values==ledger && buildCount==48 && reservedValidation==0 && reservedRepeats==0)
        precondition(automaticReserves.title.contains("Validation"),"reserve checkbox names Validation")
        precondition(automaticReserves.title.contains("Repeats"),"reserve checkbox names Repeats")
        precondition(Explorer.allocationPurpose.contains("4/35"),"allocation text states Validation's 4/35")
        precondition(Explorer.allocationPurpose.contains("1/35"),"allocation text states Repeats' 1/35")
        precondition(suggestedReserves(350)==(40,10),"350 patches reserve 40 validation and 10 repeats")
        automaticReserves.performClick(nil)
        precondition(buildCount==42 && reservedValidation==5 && reservedRepeats==1)
        print("Verified all 48 characterization slots fit by default and opt-in reserves allocate 42 fit, five holdouts and one control.")
        precondition(patches.count==48 && table.numberOfRows==48)
        let startingBoundary=count
        window.makeKeyAndOrderFront(nil)
        // A selection away from the first patch, so keeping it through a change of budget shows.
        select(32)
        window.makeFirstResponder(budgetInput)
        let editor=budgetInput.currentEditor() as! NSTextView
        precondition(window.makeFirstResponder(editor))
        // A verification launch can share a desktop whose foreground app retains the key window.
        let menuTarget:NSTextView? = NSApp.isActive && window.isKeyWindow ? nil:editor
        let edit=NSApp.mainMenu!.item(withTitle:"Edit")!.submenu!
        for name in ["Select All","Copy","Paste"] {
            let item=edit.item(withTitle:name)!
            precondition(NSApp.target(forAction:item.action!,to:menuTarget,from:item) != nil)
        }
        let selectAll=edit.item(withTitle:"Select All")!
        precondition(NSApp.sendAction(selectAll.action!,to:menuTarget,from:selectAll))
        precondition(editor.selectedRange()==NSRange(location:0,length:2))

        editor.insertText("49",replacementRange:editor.selectedRange())
        editor.breakUndoCoalescing()
        let undo=edit.item(withTitle:"Undo")!
        if menuTarget != nil && !editor.responds(to:undo.action!) {
            precondition(editor.undoManager?.canUndo==true);editor.undoManager?.undo()
            // A direct undo on a background editor can omit the control's change notification.
            if Int(editor.string) != totalBudget {editor.didChangeText()}
        }else{precondition(NSApp.sendAction(undo.action!,to:menuTarget,from:undo))}
        precondition(editor.string=="48" && totalBudget==48,"Undo left editor '\(editor.string)' and patch budget \(totalBudget).")

        editor.selectAll(nil);editor.deleteBackward(nil)
        precondition(editor.string.isEmpty && totalBudget==48,"Clearing the patch budget left editor '\(editor.string)', field '\(budgetInput.stringValue)', and model \(totalBudget).")
        editor.insertText("3",replacementRange:editor.selectedRange())
        precondition(totalBudget==3 && table.numberOfRows==3,"Typing the first digit left field '\(budgetInput.stringValue)', model \(totalBudget), and \(table.numberOfRows) rows.")
        editor.insertText("50",replacementRange:editor.selectedRange())
        precondition(totalBudget==350 && table.numberOfRows==350 && liveAllocation.values==ledger && count>0 && selected==32)
        editor.selectAll(nil);editor.insertText("48",replacementRange:editor.selectedRange())
        precondition(totalBudget==48 && count==startingBoundary && window.firstResponder === editor)
        verifyClick(in:plannerContent,at:NSPoint(x:plannerContent.bounds.maxX-8,y:plannerContent.bounds.maxY-6))
        precondition(budgetInput.currentEditor()==nil && totalBudget==48)
        print("Verified setup library recall and click-away editing for text and numeric fields.")
        print("Verified live budget typing, empty input, selection and boundary mix retention.")
        liveAllocation.buttons[3].performClick(nil)
        precondition(activeRole==3 && patches.filter(roleMatches).map(\.slot)==Array(42..<47))
        liveAllocation.buttons[4].performClick(nil)
        precondition(selected==47 && patches[47].originalSlot==0 && patches[47].rgb==patches[0].rgb && patches.filter(roleMatches).map(\.slot)==[0,47])
        pairButton.performClick(nil);precondition(selected==0);pairButton.performClick(nil);precondition(selected==47)
        if let i=CommandLine.arguments.firstIndex(of:"--preview"),let frame=window.contentView?.superview {
            window.layoutIfNeeded();window.displayIfNeeded()
            if let image=frame.bitmapImageRepForCachingDisplay(in:frame.bounds) {
                frame.cacheDisplay(in:frame.bounds,to:image)
                let url=URL(fileURLWithPath:CommandLine.arguments[i+1]).deletingLastPathComponent().appendingPathComponent("repeat-pair.png")
                try! image.representation(using:.png,properties:[:])!.write(to:url)
            }
        }
        liveAllocation.buttons[4].performClick(nil);precondition(activeRole==nil);select(32)
        precondition(suggestedReserves(3500)==(400,100) && suggestedReserves(1)==(0,0))
        automaticReserves.state = .off;validationInput.integerValue=0;repeatInput.integerValue=0;reserveModeChanged()
        slider.integerValue=12;adjust();savePlan();patchSource.selectedSegment=0
        precondition(table.numberOfRows==48 && count==12 && measurement.readings.isEmpty)


        showAllocation()
        precondition(allocationPanel.isShown && validationInput.window != nil && reset.window != nil)
        allocationPanel.close()
        let height=split.frame.height
        plannerPanes.setPosition(height+35,ofDividerAt:0);window.layoutIfNeeded()
        precondition(abs(split.frame.height-height)>10 && table.enclosingScrollView!.frame.height>=85)
        plannerPanes.setPosition(height,ofDividerAt:0)
        let originalWidth=split.subviews[0].frame.width
        split.setPosition(300,ofDividerAt:0)
        window.contentView?.layoutSubtreeIfNeeded()
        let narrow=sheet.columns(sheet.bounds.width); let tile=sheet.cell(0).size
        split.setPosition(600,ofDividerAt:0)
        window.contentView?.layoutSubtreeIfNeeded()
        precondition(sheet.cell(0).size != tile && sheet.columns(sheet.bounds.width)>narrow && sheet.cell(47).maxX<=sheet.bounds.width,"narrow \(narrow) before \(tile) after \(sheet.bounds) cell \(sheet.cell(47)) split \(split.subviews.map{$0.frame})")

        split.setPosition(originalWidth,ofDividerAt:0)
        select(32)
        precondition(patchSource.selectedSegment==0)
        slider.integerValue=13;adjust()
        precondition(patchSource.selectedSegment==1)
        precondition(selected==32 && patches[32].kind=="Boundary")
        let oldPosition=cube.position(patches[32].rgb)
        func mouse(_ type:NSEvent.EventType,_ x:CGFloat,_ y:CGFloat)->NSEvent {
            NSEvent.mouseEvent(with:type,location:cube.convert(NSPoint(x:x,y:y),to:nil),modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
        }
        cube.mouseDown(with:mouse(.leftMouseDown,100,80))
        cube.mouseDragged(with:mouse(.leftMouseDragged,145,94))
        cube.mouseUp(with:mouse(.leftMouseUp,145,94))
        precondition(cube.position(patches[32].rgb) != oldPosition && selected==32)
        slider.integerValue=12;adjust();precondition(patches[32].kind=="Interior" && selected==32)
        slider.integerValue=24;adjust();precondition(patches.filter{$0.kind=="Boundary"}.count==24 && (0..<48).filter(changed).count==12)
        navigate(to:4);measurement.simulate()
        precondition(measurement.table.selectedRow==selected && measurement.readings.count==patches.count)
        measurement.table.sortDescriptors=[measurement.table.tableColumns[0].sortDescriptorPrototype!.reversedSortDescriptor as! NSSortDescriptor]
        precondition(measurement.table.selectedSourceRow==selected)
        measurement.reread()
        precondition(measurement.repeats[selected] != nil)
        measurement.table.sortDescriptors=[]
        window.layoutIfNeeded()
        let scanCells=[1,3,5].map{measurement.table.view(atColumn:$0,row:selected,makeIfNecessary:true) as! SwatchCell}
        precondition(scanCells.allSatisfy{!$0.chip.isHidden && $0.chip.layer?.backgroundColor != nil})
        navigate(to:1)
        precondition(slider.isEnabled && table.tableColumns.map{$0.identifier.rawValue}==["id","kind","swatch-rgb","rgb","change"])
        let recipeCell=table.view(atColumn:2,row:selected,makeIfNecessary:true) as! SwatchCell
        precondition(!recipeCell.chip.isHidden && recipeCell.textField?.stringValue=="" && (table.view(atColumn:3,row:selected,makeIfNecessary:true) as? SwatchCell)?.textField?.stringValue==patches[selected].rgb.map(String.init).joined(separator:"  "))
        let demo=ValidationDemo(training:patches)
        for index in 0..<3 {
            demo.chooser.selectedSegment=index;demo.refresh()
            precondition(demo.checks.allSatisfy{!patches.map(\.rgb).contains($0.rgb)})
            precondition(demo.checks.count==5 && descendants(demo.scroll,NSScrollView.self).count==1)
            precondition(descendants(demo.scroll,NSGridView.self).contains{$0.numberOfRows==6 && $0.numberOfColumns==5})
        }
        if let i=CommandLine.arguments.firstIndex(of:"--preview"),i+1<CommandLine.arguments.count {
            demo.window.makeKeyAndOrderFront(nil)
            if let view=demo.window.contentView?.superview,let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds){
                view.layoutSubtreeIfNeeded();view.displayIfNeeded();view.cacheDisplay(in:view.bounds,to:bitmap)
                let destination=URL(fileURLWithPath:CommandLine.arguments[i+1]).deletingLastPathComponent().appendingPathComponent("validation.png")
                try! bitmap.representation(using:.png,properties:[:])!.write(to:destination)
            }
            demo.window.orderOut(nil)
        }
        let front=Lab(l:55,a:0,b:45)
        let gamut=demo.plot,map=demo.slice
        for canvas in [gamut,map] {canvas.frame.size=NSSize(width:430,height:220)}
        let initial=gamut.coordinates(front).point
        gamut.rotate(dx:4,dy:0)
        precondition(gamut.coordinates(front).point.x>initial.x)
        let horizontal=gamut.coordinates(front).point
        gamut.rotate(dx:0,dy:4)
        precondition(gamut.coordinates(front).point.y>horizontal.y)
        for canvas in [sheet,cube,gamut,map] as [NavigationCanvas] {
            canvas.fitView()
            let anchor=NSPoint(x:canvas.bounds.midX,y:canvas.bounds.midY)
            let origin=canvas.displayed(.zero)
            let point=NSPoint(x:(anchor.x-origin.x)/canvas.zoom,y:(anchor.y-origin.y)/canvas.zoom)
            canvas.zoomBy(5,around:anchor)
            precondition(hypot(canvas.displayed(point).x-anchor.x,canvas.displayed(point).y-anchor.y)<0.001)
            canvas.pan(dx:18,dy:9)
            precondition(hypot(canvas.displayed(point).x-anchor.x-18,canvas.displayed(point).y-anchor.y-9)<0.001)
            for sign:CGFloat in [-1,1] {
                canvas.pan(dx:sign*1e7,dy:sign*1e7)
                let edge=canvas.offset
                canvas.pan(dx:sign*1e7,dy:sign*1e7)
                precondition(canvas.offset==edge && canvas.clipsToBounds)
                let extent=canvas.navigationExtent!
                let corner=sign>0 ? extent.origin:NSPoint(x:extent.maxX,y:extent.maxY)
                precondition(canvas.bounds.insetBy(dx:-1,dy:-1).contains(canvas.displayed(corner)))
            }
            canvas.fitView()
            let fitted=canvas.offset
            canvas.pan(dx:1e6,dy:-1e6)
            precondition(canvas.zoom==canvas.fitScale && canvas.offset==fitted)
        }
        map.level=demo.checks[0].prediction.l
        precondition(map.inBand(demo.checks[0].prediction))
        restore()
        precondition(count==12 && (0..<48).filter(changed).isEmpty)
        navigate(to:4)
        precondition(measurement.repeats[selected] != nil && measurement.readings.map(\.rgb) != patches.map(\.rgb))
        navigate(to:6)
        precondition(validation!.training.map(\.rgb)==measurement.readings.map(\.rgb))
        verifyValidationGamutRotation(validation!.plot)
        navigate(to:4);measurement.simulate()
        precondition(measurement.repeats.isEmpty && measurement.readings.map(\.rgb)==patches.map(\.rgb))
        navigate(to:1)
        grayInput.integerValue=6;applyBudget()
        precondition(plannerGrays==6,"expected 6 planner grays, got \(plannerGrays)")
        slider.integerValue=10;adjust();savePlan()
        slider.integerValue=12;adjust()
        precondition((0..<48).filter(changed)==[32,37],"expected slots 32 and 37 changed at 6 grays, got \((0..<48).filter(changed))")
        select(32)
        precondition(summary.stringValue.contains("at \(patchRank(32,48)-5) boundary patches"),"expected the face threshold at 6 grays, got \(summary.stringValue)")
        grayInput.integerValue=4;applyBudget();slider.integerValue=12;adjust();savePlan()
        grayInput.integerValue=6;applyBudget()
        let grayChecks=patches.filter{$0.kind=="Neutral check"}.map(\.slot)
        precondition(grayChecks.count==6,"expected 6 Neutral check slots, got \(grayChecks.count)")
        precondition(grayChecks.allSatisfy(changed),"expected every gray slot changed after the gray count moved from 4 to 6, got \((0..<48).filter(changed))")
        grayInput.integerValue=4;applyBudget();slider.integerValue=12;adjust();savePlan()
        precondition(count==12,"expected boundary 12 restored at 4 grays, got \(count)")
        precondition((0..<48).filter(changed).isEmpty,"expected no changed slots after the baseline is set again at 4 grays, got \((0..<48).filter(changed))")
        automaticReserves.state = .on;reserveModeChanged()
        if let i=CommandLine.arguments.firstIndex(of:"--preview"),let view=window.contentView?.superview {
            view.layoutSubtreeIfNeeded();window.displayIfNeeded()
            if let image=view.bitmapImageRepForCachingDisplay(in:view.bounds){
                view.cacheDisplay(in:view.bounds,to:image)
                try! image.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:CommandLine.arguments[i+1]))
            }
        }
        automaticReserves.state = .off;reserveModeChanged()
        for budget in [3500,8000,1,48] {
            budgetInput.stringValue=String(budget);validationInput.stringValue=budget>48 ? "400":"0";repeatInput.stringValue=budget>48 ? "100":"0"
            applyBudget()
            precondition(ledger.reduce(0,+)==budget && table.numberOfRows==totalBudget && patches.indices.contains(selected))
            if budget==8000 {
                select(buildCount-1)
                precondition(sheet.bounds.contains(sheet.cell(buildCount-1)))
                select(0)
                precondition(sheet.bounds.contains(sheet.cell(0)))
            }
        }
        budgetInput.stringValue="3500";validationInput.stringValue="400";repeatInput.stringValue="100";applyBudget()
        slider.integerValue=750;adjust();savePlan();slider.integerValue=900;adjust()
        if let i=CommandLine.arguments.firstIndex(of:"--preview"), let view=window.contentView?.superview {
            let url=URL(fileURLWithPath:CommandLine.arguments[i+1]).deletingLastPathComponent().appendingPathComponent("budget.png")
            view.layoutSubtreeIfNeeded();view.displayIfNeeded()
            if let b=view.bitmapImageRepForCachingDisplay(in:view.bounds){view.cacheDisplay(in:view.bounds,to:b);try! b.representation(using:.png,properties:[:])!.write(to:url)}
        }
        window.layoutIfNeeded()
        let headerHeight=window.frame.height-window.contentLayoutRect.height
        func checkHeader(){
            window.layoutIfNeeded()
            let height=window.frame.height-window.contentLayoutRect.height
            precondition(abs(height-headerHeight)<0.5,"Stage \(activeStage) header \(height) pt, expected \(headerHeight) pt")
        }
        let savedSelection=selected
        sidebar.select(2)
        precondition(layoutDraft?.shell.window === window && activeStage==2)
        checkHeader()
        let layoutSplit=layoutDraft!.shell,oldWidth=layoutSplit.subviews[0].frame.width
        layoutSplit.setPosition(oldWidth+28,ofDividerAt:0);window.layoutIfNeeded()
        precondition(layoutSplit.subviews[0].frame.width>oldWidth+10,"Inspector before \(oldWidth), after \(layoutSplit.subviews[0].frame), container \(layoutSplit.bounds), limits \(layoutSplit.minPossiblePositionOfDivider(at:0))...\(layoutSplit.maxPossiblePositionOfDivider(at:0))")
        let desktopFrame=window.frame
        layoutSplit.setPosition(layoutSplit.maxPossiblePositionOfDivider(at:0),ofDividerAt:0)
        window.setFrame(NSRect(origin:desktopFrame.origin,size:window.minSize),display:false);window.layoutIfNeeded()
        precondition(layoutSplit.subviews[0].frame.width>=354 && layoutSplit.subviews[1].frame.width>=329)
        window.setFrame(desktopFrame,display:false);window.layoutIfNeeded()
        layoutSplit.setPosition(oldWidth,ofDividerAt:0)
        let draft=layoutDraft
        for stage in [0,3,4,5,6,7,8,9,1] {
            // A project's revisions are compared on the Profiles page, which the sidebar lists once, under Library.
            if stage==8 {navigate(to:8)} else {sidebar.select(stage)}
            checkHeader()
            precondition(activeStage==stage && detailController.view.window === window)
        }
        precondition(selected==savedSelection && plannerContent.window === window)
        navigate(to:2)
        precondition(layoutDraft === draft && sidebar.table.selectedRow>=0)
        print("Verified \(headerHeight) pt header across all ten workflow stages.")
        print("Verified finite pan limits and Fit on four canvases, sheet reflow and access to the first and last patch.")
        print("Verified all workflow stages, shared window and retained editors.")
        var frameAtQuit=window.frame;frameAtQuit.size.width-=42;frameAtQuit.origin.x+=12
        window.setFrame(frameAtQuit,display:false);storeWorkspaceFrame()
        setupDefaults.set(NSStringFromRect(window.frame),forKey:"expectedFrame")
        print("Verified 48 slots, 12 replacements, selection, simulated readings and reset.");NSApp.terminate(nil)
    }
    private func saveBeforeLeaving(retry:@escaping ()->Void)->Bool {
        window.makeFirstResponder(nil)
        return saveProject { error in
            guard self.window.attachedSheet==nil else{return}
            let alert=NSAlert();alert.messageText="Couldn’t save this project";alert.informativeText=error.localizedDescription
            alert.addButton(withTitle:"Keep Editing");alert.addButton(withTitle:"Retry")
            alert.beginSheetModal(for:self.window){if $0 == .alertSecondButtonReturn {retry()}}
        }
    }
    /// Closing or quitting would end a scan in progress without saving it, so it asks first.
    private var scanHoldsWindow:Bool {
        // Readings still being copied into the library would be lost with the window.
        if savingScan?.job != nil {NSSound.beep();return true}
        guard let scan,scan.page.isRunning else{return false}
        window.makeKeyAndOrderFront(nil);scan.page.askStop();return true
    }
    func windowShouldClose(_ sender:NSWindow)->Bool {!scanHoldsWindow && saveBeforeLeaving{sender.performClose(nil)}}
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
        if scanHoldsWindow {return .terminateCancel}
        return saveBeforeLeaving{sender.terminate(nil)} ? .terminateNow:.terminateCancel
    }

    /// spotread is not ended by this app's exit, and would go on holding the instrument.
    func applicationWillTerminate(_ notification:Notification) {if spotRead.isConnected {spotRead.close()}}

    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool {
        if !window.isVisible {window.makeKeyAndOrderFront(nil)}
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool{true}
}
if testRun {setbuf(stdout,nil)}
let app=NSApplication.shared
app.setActivationPolicy(.regular)
let delegate=Explorer();app.delegate=delegate;app.run()

private struct LayoutFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
/// printtarg refuses an out-of-range value with a 'Diagnostic:' line, never an 'Error' one.
private func argyllDiagnostic(_ log:String)->String? {
    log.components(separatedBy:.newlines).lazy.compactMap{line in line.range(of:"Diagnostic:").map{line[$0.upperBound...].trimmingCharacters(in:.whitespaces)}}.first
}

private enum ChartLabels {
    static let rows="0-9,@-9,@-9,@-9,@-9,@-9;1-999999",columns="A-Z, A-Z, A-Z"
    /// printtarg accepts two alike axes and exits 0; chartread then stops on 'Bad location field value' after the chart is printed.
    static func clash(rows:String,columns:String)->String? {
        func kinds(_ pattern:String)->String {String(pattern.prefix{$0 != ";"}.filter{$0.isASCII && ($0.isLetter || $0.isNumber)})}
        let r=kinds(rows),c=kinds(columns)
        guard !r.isEmpty,!c.isEmpty else {return nil}
        let kind=(r+c).allSatisfy(\.isNumber) ? "numbers":(r+c).allSatisfy(\.isLetter) ? "letters":nil
        return kind.map{"Row labels and Column labels both count in \($0). chartread reads a location only when one counts in letters and the other in numbers."}
    }
}

private struct ChartProof {
    let total:Int
    let image: NSImage
    // Normalized TIFF bounds, measured from the top-left in scan orientation.
    let marks: CGRect
    let sample: (box:CGRect,color:NSColor)?
    let perRow: Int
    let perPage: Int
    let pages: Int
    let page: Int
    let lastLength, displayedLength, chartWidth, chartHeight: Double
    let lastRow, lastCapacity: Int
    let passBoxes:[CGRect]
    let guidedCount, manualCount:Int?
}

private func measureProof(_ bitmap:CGImage, patchPixels:CGSize?)throws->(CGRect,(CGRect,NSColor)?) {
    let w=bitmap.width,h=bitmap.height
    var bytes=[UInt8](repeating:255,count:w*h*4)
    return try bytes.withUnsafeMutableBytes { buffer in
        guard let context=CGContext(data:buffer.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
                                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else {throw LayoutFailure("Unable to measure the chart proof.")}
        context.draw(bitmap,in:CGRect(x:0,y:0,width:w,height:h))
        var left=w,top=h,right = -1,bottom = -1
        for y in 0..<h {
            for x in 0..<w {
                let p=(y*w+x)*4
                if buffer[p]<255 || buffer[p+1]<255 || buffer[p+2]<255 {
                    left=min(left,x);right=max(right,x);top=min(top,y);bottom=max(bottom,y)
                }
            }
        }
        guard right>=left else {return (.zero,nil)}
        let marks=CGRect(x:Double(left)/Double(w),y:Double(top)/Double(h),width:Double(right-left+1)/Double(w),height:Double(bottom-top+1)/Double(h))
        if let expected=patchPixels {
            let step=max(1,Int(expected.height/3))
            for y in stride(from:top,through:bottom,by:step) {
                var x=left
                while x<=right {
                    let start=x,p=(y*w+x)*4
                    func same(_ xx:Int,_ yy:Int)->Bool {
                        let q=(yy*w+xx)*4
                        return buffer[p]==buffer[q] && buffer[p+1]==buffer[q+1] && buffer[p+2]==buffer[q+2]
                    }
                    repeat {x+=1} while x<=right && same(x,y)
                    guard abs(Double(x-start)-expected.width)<=2, min(buffer[p],buffer[p+1],buffer[p+2])<250 else {continue}
                    let cx=(x+start)/2
                    var first=y,last=y
                    while first>0 && same(cx,first-1){first-=1}
                    while last+1<h && same(cx,last+1){last+=1}
                    guard abs(Double(last-first+1)-expected.height)<=2 else {continue}
                    let box=CGRect(x:Double(start)/Double(w),y:Double(first)/Double(h),width:Double(x-start)/Double(w),height:Double(last-first+1)/Double(h))
                    let color=NSColor(srgbRed:Double(buffer[p])/255,green:Double(buffer[p+1])/255,blue:Double(buffer[p+2])/255,alpha:1)
                    return (marks,(box,color))
                }
            }
        }
        return (marks,nil)
    }
}

struct TargetPreset:Codable,Equatable {
    let fields:[String:String], menus:[String:Int]
    let rulerSpan:Double, manualSpan:Double
    var calibration:String?
    let plannerTotal:Int, validation:Int, repeats:Int, boundary:Int
    /// Gray-axis patches for the chosen patch source. A preset saved before the count existed has none recorded,
    /// and generates what it did then.
    var gray:Int?=nil
}

struct TargetExport {
    let printCondition:[String:String]
    let preset:TargetPreset
    let total:Int, capacity:Int, pages:Int
    let width:Double, fullLength:Double, finalLength:Double, scanSpan:Double
    let across:Bool, argyll:Bool
    let flags:[String]
    var supplemental:SupplementalTarget?=nil
    var validation:Int {preset.menus["autoReserve"]==1 ? suggestedReserves(total).validation:preset.validation}
    var repeats:Int {preset.menus["autoReserve"]==1 ? suggestedReserves(total).repeats:preset.repeats}

    func write(to destination:URL)throws {
        let fm=FileManager.default
        let folder=destination.deletingLastPathComponent().appendingPathComponent(".target-"+UUID().uuidString)
        guard !fm.fileExists(atPath:destination.path) else {throw LayoutFailure("That target folder already exists.")}
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {if fm.fileExists(atPath:folder.path){try? fm.removeItem(at:folder)}}
        func file(_ name:String)->URL {folder.appendingPathComponent(name)}
        func save(_ text:String,_ name:String)throws {try text.write(to:file(name),atomically:true,encoding:.utf8)}
        var commands=[[String]](),log=""
        func run(_ name:String,_ args:[String])throws {
            let tool=try argyllTool(name)
            let task=Process(),pipe=Pipe()
            task.executableURL=tool;task.arguments=args;task.currentDirectoryURL=folder
            task.standardOutput=pipe;task.standardError=pipe;commands.append([tool.path]+args)
            try task.run()
            let output=String(decoding:pipe.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self)
            task.waitUntilExit();log += name+"\n"+output+"\n"
            guard task.terminationStatus==0 else {throw LayoutFailure(name+": "+(output.components(separatedBy:.newlines).first(where:{$0.contains("Error")}) ?? argyllDiagnostic(output) ?? "Generation failed (\(task.terminationStatus))."))}
        }
        let build=total-validation-repeats
        guard build>0,build<=100000 else {throw LayoutFailure("Leave at least one patch for building the profile.")}
        guard let reference=Bundle.main.url(forResource:"preview-reference",withExtension:"cgats") else {throw LayoutFailure("Missing chart reference.")}
        var tail=try String(contentsOf:reference,encoding:.utf8)
        var rows=[String](),roles=[String](),occupied=Set<Int>()
        let encoding=TargetEncoding(flags:flags)
        func appendRGB(_ v:[Double],role:String) {
            let lin=v.map{$0<=0.04045 ? $0/12.92:pow(($0+0.055)/1.055,2.4)}
            let r=lin[0],g=lin[1],b=lin[2]
            let xyz=[41.24*r+35.76*g+18.05*b,21.26*r+71.52*g+7.22*b,1.93*r+11.92*g+95.05*b]
            rows.append((v.map{$0*100}+xyz).map{String(format:"%.7f",$0)}.joined(separator:" "))
            roles.append(role);occupied.insert(encoding.key(v))
        }
        if let supplemental {
            guard supplemental.patches.count==total else{throw LayoutFailure("Chart size differs from the planned impressions.")}
            for patch in supplemental.patches {appendRGB(patch.rgb,role:patch.role)}
        }else if argyll {
            try run("targen",ArgyllSpread.arguments(build:build,graySteps:preset.gray ?? 0)+["build-recipes"])
            let source=try String(contentsOf:file("build-recipes.ti1"),encoding:.utf8)
            guard let begin=source.range(of:"\nBEGIN_DATA\n"),let end=source.range(of:"\nEND_DATA",range:begin.upperBound..<source.endIndex)
            else {throw LayoutFailure("Argyll returned an unreadable patch list.")}
            tail=String(source[end.upperBound...]).trimmingCharacters(in:.whitespacesAndNewlines)+"\n"
            for line in source[begin.upperBound..<end.lowerBound].split(separator:"\n") {
                let values=line.split(whereSeparator:{$0.isWhitespace}).dropFirst()
                let rgb=values.prefix(3).compactMap{Double($0)}
                guard values.count==6,rgb.count==3 else {throw LayoutFailure("Invalid RGB patch in Argyll output.")}
                rows.append(values.joined(separator:" "));roles.append("build");occupied.insert(encoding.key(rgb.map{$0/100}))
            }
            guard rows.count==build else {throw LayoutFailure("Argyll returned \(rows.count) build patches for a request of \(build).")}
        } else {
            let ends=plannerEnds(build:build),fixed=ends.white+ends.black
            let grays=min(preset.gray ?? 4,build-fixed)
            let base=max(0,preset.plannerTotal-preset.validation-preset.repeats-grays-fixed)
            let boundary=base==0 ? 0:Int((Double(preset.boundary)*Double(max(0,build-grays-fixed))/Double(base)).rounded())
            for i in 0..<build {appendRGB(recipe(i,boundary,build,grays:grays).rgb.map{Double($0)/255},role:"build")}
        }
        let levels=encoding.distinctLevels
        guard occupied.count+validation <= levels*levels*levels else {throw LayoutFailure("Increase patch precision or request fewer distinct validation colors.")}
        var candidate=0
        while rows.count<build+validation {
            let rgb=validationCandidate(candidate);candidate+=1
            let v=rgb.map{Double($0)/255}
            if !occupied.contains(encoding.key(v)) {appendRGB(v,role:"validation")}
        }
        for i in 0..<repeats {
            let original=repeatOriginal(i,build:build,repeats:repeats)
            rows.append(rows[original]);roles.append("repeat of "+String(original+1))
        }
        var outputFlags=flags
        if let cal=preset.calibration,let index=outputFlags.firstIndex(where:{$0=="-K" || $0=="-I"}) {
            try fm.copyItem(at:URL(fileURLWithPath:cal),to:file("calibration.cal"));outputFlags[index+1]="calibration.cal"
        }
        var manifest="sample_id,role,chart\n"
        func chart(_ name:String,_ range:Range<Int>,_ length:Double)throws {
            var text="CTI1\nCOLOR_REP \"iRGB\"\nAPPROX_WHITE_POINT \"95.106486 100 108.844025\"\nNUMBER_OF_FIELDS 7\nBEGIN_DATA_FORMAT\nSAMPLE_ID RGB_R RGB_G RGB_B XYZ_X XYZ_Y XYZ_Z\nEND_DATA_FORMAT\nNUMBER_OF_SETS \(range.count)\nBEGIN_DATA\n"
            for i in range {text+="\(i+1) "+rows[i]+"\n";manifest+="\(i+1),\(roles[i]),\(name)\n"}
            try save(text+"END_DATA\n"+tail,name+".ti1")
            let w=across ? length:width,h=across ? scanSpan:min(scanSpan,length)
            try run("printtarg",outputFlags+["-p\(w)x\(h)",name])
            guard fm.fileExists(atPath:file(name+".ti2").path) else {throw LayoutFailure("Missing measurement reference for "+name+".")}
        }
        if pages>1 && finalLength<fullLength {
            let split=(pages-1)*capacity
            try chart("target-full",0..<split,fullLength);try chart("target-final",split..<total,finalLength)
        } else {try chart("target",0..<total,finalLength)}
        try save(manifest,"patch-roles.csv");try save(log,"generation.log")
        let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
        if let supplemental {try encoder.encode(supplemental).write(to:file("target-purpose.json"))}
        if !printCondition.isEmpty {try encoder.encode(printCondition).write(to:file("print-condition.json"))}
        try encoder.encode(commands).write(to:file("commands.json"))
        try encoder.encode(preset).write(to:file("preset.json"))
        try save("RGB printer target\n\(total) patches: \(build) build, \(validation) held out for validation, \(repeats) repeats.\nPrint at actual size with color correction disabled. Paper width \(width) mm; full length \(fullLength) mm; last length \(finalLength) mm. Scan direction: \(across ? "across feed (rotate the chart a quarter turn for placement)":"along feed").\nKeep each chart with its matching .ti2 for measurement. Join readings to patch-roles.csv by chart and sample_id; withhold validation patches from fitting.\n","Target.txt")
        if let supplemental {
            let groups=Dictionary(grouping:supplemental.patches,by:{$0.role})
            let counts=groups.keys.sorted().map{"\(groups[$0]!.count) \($0)"}.joined(separator:", ")
            try save(supplemental.description+"\n"+counts+"\nPrint the TIFF at actual size with the same condition and characterization bypass. Keep its TI2, role manifest, print record and original TI3 together.\n","Target.txt")
        }
        var hashes=[String]()
        for url in try fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil).sorted(by:{$0.lastPathComponent<$1.lastPathComponent}) {
            let handle=try FileHandle(forReadingFrom:url)
            defer {try? handle.close()}
            var hash=SHA256()
            while let chunk=try handle.read(upToCount:1_048_576),!chunk.isEmpty {hash.update(data:chunk)}
            let digest=hash.finalize().map{String(format:"%02x",$0)}.joined()
            hashes.append(digest+"  "+url.lastPathComponent)
        }
        try save(hashes.joined(separator:"\n")+"\n","SHA256SUMS")
        try fm.moveItem(at:folder,to:destination)
    }
}

private struct ChartRequest {
    let width, height, activeHeight: Double
    let total, requestedPage, previewDPI: Int
    let sheets:Int?,rollMM:Double?
    let shorten, across: Bool
    let patchMM:CGSize?
    let handScan:Bool,manualSpan:Double,guidedSpan:Double,physicalWidth:Double
    let flags: [String]
    let samples: [[Int]]

    func render() throws -> ChartProof {
        let fm = FileManager.default
        let binary=try argyllTool("printtarg")
        guard let reference = Bundle.main.url(forResource:"preview-reference",withExtension:"cgats") else {
            throw LayoutFailure("The app’s bundled chart preview reference is missing.")
        }
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:dir,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:dir) }
        let tail = try String(contentsOf:reference,encoding:.utf8)
        func geometry(_ cut:Double)->(Double,Double) {
            across ? (cut,activeHeight):(width,min(activeHeight,cut))
        }
        func chart(_ count:Int, offset:Int, cut:Double, scanHeight:Double?=nil, options:[String]?=nil,dpi:Int=45) throws -> String {
            var input = "CTI1\nCOLOR_REP \"iRGB\"\nAPPROX_WHITE_POINT \"95.05 100 108.88\"\nNUMBER_OF_FIELDS 7\nBEGIN_DATA_FORMAT\nSAMPLE_ID RGB_R RGB_G RGB_B XYZ_X XYZ_Y XYZ_Z\nEND_DATA_FORMAT\nNUMBER_OF_SETS \(count)\nBEGIN_DATA\n"
            for i in 0..<count {
                let index = offset+i
                let rgb = index < samples.count ? samples[index] : [index*73%256,index*97%256,index*131%256]
                let v = rgb.map { Double($0)/255 }
                let lin = v.map { $0 <= 0.04045 ? $0/12.92 : pow(($0+0.055)/1.055,2.4) }
                let r=lin[0], g=lin[1], b=lin[2]
                let xyz=[41.24*r+35.76*g+18.05*b,21.26*r+71.52*g+7.22*b,1.93*r+11.92*g+95.05*b]
                input += "\(i+1) " + (v.map{$0*100}+xyz).map{String(format:"%.5f",$0)}.joined(separator:" ") + "\n"
            }
            try (input+"END_DATA\n"+tail).write(to:dir.appendingPathComponent("proof.ti1"),atomically:true,encoding:.utf8)
            let task=Process(), pipe=Pipe()
            task.executableURL=binary; task.currentDirectoryURL=dir
            let (w,h)=geometry(cut)
            task.arguments=["-v","-t\(dpi)","-p\(w)x\(scanHeight ?? h)"]+(options ?? flags)+["proof"]
            task.standardOutput=pipe; task.standardError=pipe
            try task.run()
            let log=String(decoding:pipe.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self)
            task.waitUntilExit()
            guard task.terminationStatus==0 else {
                throw LayoutFailure(log.components(separatedBy:.newlines).first(where:{$0.localizedCaseInsensitiveContains("Error -")}) ?? argyllDiagnostic(log) ?? "This combination cannot produce a chart.")
            }
            return log
        }
        func number(_ log:String,after key:String) throws -> Int {
            guard let start=log.range(of:key)?.upperBound,let n=Int(log[start...].prefix(while:{$0.isNumber})),n>0 else {
                throw LayoutFailure("No measurable row fits this geometry.")
            }
            return n
        }
        func capacityAt(_ cut:Double)throws->(row:Int,capacity:Int) {
            let log=try chart(1,offset:0,cut:cut)
            return (try number(log,after:"Test patches per row = "),try number(log,after:"patches per page = "))
        }
        let (row,capacity)=try capacityAt(height)
        var total=self.total
        var lastLimit=height
        if let sheets {total=min(100_000,sheets*capacity)}
        if let rollMM {
            let full=Int(floor(rollMM/height))
            let tail=floor(rollMM-Double(full)*height)
            let extra=shorten && tail>=30 ? (try? capacityAt(tail).capacity) ?? 0:0
            total=min(100_000,full*capacity+extra)
            if total>full*capacity {lastLimit=tail}
            guard total>0 else {throw LayoutFailure("No cut fits this allowance. Adjust the cut length or roll budget.")}
        }
        let pages=(total+capacity-1)/capacity, page=min(max(1,requestedPage),pages)
        let lastCount=total-(pages-1)*capacity
        var lastLength=height,lastRow=row,lastCapacity=capacity
        if lastLimit<height {(lastRow,lastCapacity)=try capacityAt(lastLimit);lastLength=lastLimit}
        if shorten && lastCount<capacity {
            var low=30,high=Int(ceil(lastLength))-1
            while low<=high {
                let mm=(low+high)/2
                if let fit=try? capacityAt(Double(mm)),fit.capacity>=lastCount {
                    lastLength=Double(mm);lastRow=fit.row;lastCapacity=fit.capacity;high=mm-1
                } else {low=mm+1}
            }
        }
        let displayedLength=page==pages ? lastLength:height
        let first=(page-1)*capacity
        let (w,h)=geometry(displayedLength)
        let dpi=min(previewDPI,Int(25.4*sqrt(8_000_000/(w*h))))
        let proofLog = try chart(min(capacity,total-first),offset:first,cut:displayedLength,dpi:dpi)
        guard try number(proofLog,after:"Total pages needed = ")==1 else {throw LayoutFailure("This cut needs more than one chart.")}
        guard let image=NSImage(contentsOf:dir.appendingPathComponent("proof.tif")), let data=image.tiffRepresentation,let copy=NSImage(data:data),let bitmap=NSBitmapImageRep(data:data)?.cgImage else {
            throw LayoutFailure("Chart preview unavailable.")
        }
        let (marks,sample)=try measureProof(bitmap,patchPixels:patchMM.map{CGSize(width:$0.width*Double(bitmap.width)/w,height:$0.height*Double(bitmap.height)/h)})
        let cht=dir.appendingPathComponent("proof.cht")
        if !fm.fileExists(atPath:cht.path) {
            _ = try? chart(min(page==pages ? lastRow:row,total-first),offset:first,cut:displayedLength,options:flags+["-S"])
        }
        // Argyll's individual X boxes are top-origin millimeters in the chart coordinate system.
        let lines=(try? String(contentsOf:cht,encoding:.utf8)) ?? ""
        let boxes=lines.split(separator:"\n").compactMap { line -> CGRect? in
            let c=line.split(whereSeparator:{$0.isWhitespace})
            guard c.count==11,c[0]=="X",c[1]==c[2],let w=Double(c[5]),let h=Double(c[6]),let x=Double(c[7]),let y=Double(c[8]) else{return nil}
            return CGRect(x:x,y:y,width:w,height:h)
        }
        let left=boxes.map(\.minX).min()
        let pass=boxes.filter{$0.minX==left}.sorted{$0.minY<$1.minY}.prefix(min(total-first,page==pages ? lastRow:row))
        func compare(_ span:Double,holder:Bool)->Int? {
            let length=across ? physicalWidth:displayedLength
            let options=flags.filter{$0 != "-P"}+(holder ? []:["-P"])
            guard let log=try? chart(1,offset:0,cut:displayedLength,scanHeight:min(span,length),options:options) else{return nil}
            return try? number(log,after:"Test patches per row = ")
        }
        return ChartProof(total:total,image:copy,marks:marks,sample:sample,perRow:row,perPage:capacity,pages:pages,page:page,lastLength:lastLength,displayedLength:displayedLength,chartWidth:w,chartHeight:h,lastRow:lastRow,lastCapacity:lastCapacity,passBoxes:Array(pass),guidedCount:handScan ? compare(guidedSpan,holder:patchMM==nil):nil,manualCount:handScan ? compare(manualSpan,holder:false):nil)
    }
}

private final class LayoutPaper: NavigationCanvas {
    var proof:NSImage?
    var media=NSSize(width:297,height:420)
    var showsDimensions=false,rollCut=false
    var activeHeight=420.0
    var acrossFeed=false
    var marks=CGRect.zero
    var sample:(box:CGRect,color:NSColor)?
    var patchMM:CGSize?
    var focusAxis:String? {didSet {if focusAxis != oldValue {needsDisplay=true}}}
    var passBoxes=[CGRect](), passChart=CGSize.zero
    var runIn:CGFloat=0
    override func draw(_ dirtyRect:NSRect) {
        NSColor.underPageBackgroundColor.setFill(); bounds.fill()
        guard let proof else {return}
        let scale=min((bounds.width-(showsDimensions ? 88:64))/media.width,(bounds.height-(showsDimensions ? 78:50))/media.height)
        guard scale>0 else {return}
        let w=media.width*scale,h=media.height*scale
        let origin=displayed(NSPoint(x:(bounds.width-w)/2,y:(bounds.height-h)/2))
        let rect=NSRect(origin:origin,size:NSSize(width:w*zoom,height:h*zoom))
        NSGraphicsContext.saveGraphicsState()
        let shadow=NSShadow();shadow.shadowBlurRadius=6;shadow.shadowOffset=NSSize(width:0,height:-2);shadow.shadowColor=NSColor.black.withAlphaComponent(0.24);shadow.set()
        NSColor.white.setFill();rect.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState()
        var area=rect
        if acrossFeed {
            let transform=NSAffineTransform(); transform.translateX(by:rect.minX,yBy:rect.maxY);transform.rotate(byDegrees:-90);transform.concat()
            area=NSRect(x:0,y:0,width:rect.height,height:rect.width*activeHeight/media.width)
        } else {area.size.height *= activeHeight/media.height}
        proof.draw(in:area,from:.zero,operation:.sourceOver,fraction:1,respectFlipped:true,hints:nil)
        if !marks.isEmpty {
            let box=NSRect(x:area.minX+marks.minX*area.width,y:area.minY+marks.minY*area.height,width:marks.width*area.width,height:marks.height*area.height).insetBy(dx:-2,dy:-2)
            let outline=NSBezierPath(rect:box);outline.lineWidth=1;outline.setLineDash([4,3],count:2,phase:0)
            NSColor.systemBlue.setStroke();outline.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor.separatorColor.setStroke();NSBezierPath(rect:rect).stroke()
        if showsDimensions {
            func dimension(_ name:String,_ mm:Double,_ length:CGFloat,at origin:NSPoint,angle:CGFloat=0) {
                NSGraphicsContext.saveGraphicsState()
                let transform=NSAffineTransform()
                transform.translateX(by:origin.x,yBy:origin.y);transform.rotate(byDegrees:angle);transform.concat()
                let color=NSColor.secondaryLabelColor
                line(.zero,.init(x:length,y:0),color)
                for x in [CGFloat.zero,length] {line(.init(x:x,y:-3),.init(x:x,y:4),color)}
                let caption="\(name)   \(dimensionValue(mm/25.4)) in  ·  \(dimensionValue(mm)) mm" as NSString
                let attributes:[NSAttributedString.Key:Any]=[.font:NSFont.monospacedDigitSystemFont(ofSize:11,weight:.medium),.foregroundColor:NSColor.labelColor]
                let size=caption.size(withAttributes:attributes)
                caption.draw(at:NSPoint(x:(length-size.width)/2,y:-size.height-3),withAttributes:attributes)
                NSGraphicsContext.restoreGraphicsState()
            }
            dimension("Width",media.width,rect.width,at:.init(x:rect.minX,y:rect.minY-8))
            dimension("Length",media.height,rect.height,at:.init(x:rect.minX-8,y:rect.maxY),angle:-90)
            if rollCut {
                let edge=NSBezierPath()
                let teeth=max(1,Int((rect.width/12).rounded()))
                let pitch=rect.width/CGFloat(teeth)
                edge.move(to:.init(x:rect.minX,y:rect.minY))
                for i in 0..<teeth {
                    let x=rect.minX+CGFloat(i)*pitch
                    edge.line(to:.init(x:x+pitch/2,y:rect.minY-3))
                    edge.line(to:.init(x:x+pitch,y:rect.minY))
                }
                NSColor.white.setFill();edge.fill()
                NSColor.secondaryLabelColor.setStroke();edge.stroke()
                write("↓  Feed",.init(x:rect.maxX+5,y:rect.midY-6),10)
            }
        }
        if let first=passBoxes.first,let last=passBoxes.last {
            func position(_ x:CGFloat,_ y:CGFloat)->NSPoint {
                let dx=x/passChart.width*area.width,dy=y/passChart.height*area.height
                return acrossFeed ? NSPoint(x:rect.minX+dy,y:rect.maxY-dx):NSPoint(x:area.minX+dx,y:area.minY+dy)
            }
            let a=position(first.minX,first.minY),b=position(last.maxX,last.maxY)
            let frame=NSRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(a.x-b.x),height:abs(a.y-b.y))
            let outline=NSBezierPath(rect:frame);NSColor.white.setStroke();outline.lineWidth=4;outline.stroke()
            NSColor.systemBlue.setStroke();outline.lineWidth=2;outline.stroke()
            let start=position(first.midX,max(0,first.minY-runIn)),stop=position(last.midX,min(passChart.height,last.maxY+runIn))
            line(start,stop,.systemBlue,2)
            for (point,title) in [(start,runIn>0 ? "Start":"First"),(stop,runIn>0 ? "Stop":"Last")] {
                dot(point,4,.systemBlue,true)
                let x=min(bounds.width-41,max(1,point.x+6)),y=min(bounds.height-18,max(1,point.y-8))
                let badge=NSBezierPath(roundedRect:NSRect(x:x,y:y,width:36,height:17),xRadius:3,yRadius:3)
                NSColor.windowBackgroundColor.setFill();badge.fill();write(title,.init(x:x+4,y:y+1),11,.labelColor)
            }
        }
        if let axis=focusAxis,let mm=patchMM {
            var anchor:NSRect?
            if let b=sample?.box {
                if acrossFeed {
                    anchor=NSRect(x:rect.minX+b.minY*area.height,y:rect.maxY-b.maxX*area.width,width:b.height*area.height,height:b.width*area.width)
                } else {
                    anchor=NSRect(x:area.minX+b.minX*area.width,y:area.minY+b.minY*area.height,width:b.width*area.width,height:b.height*area.height)
                }
            }
            drawPatchDetail(anchor:anchor,mm:mm,axis:axis)
        }
    }
    private func drawPatchDetail(anchor:NSRect?,mm:CGSize,axis:String) {
        let card=NSRect(x:(anchor?.midX ?? 0)>bounds.midX ? 10:bounds.width-220,y:10,width:210,height:112)
        if let anchor {
            line(NSPoint(x:anchor.midX,y:anchor.midY),NSPoint(x:card.midX,y:card.midY),.systemBlue,1.5)
            let border=NSBezierPath(rect:anchor.insetBy(dx:-1,dy:-1))
            NSColor.white.setStroke();border.lineWidth=4;border.stroke();NSColor.systemBlue.setStroke();border.lineWidth=2;border.stroke()
        }
        let panel=NSBezierPath(roundedRect:card,xRadius:8,yRadius:8)
        NSColor.windowBackgroundColor.setFill();panel.fill();NSColor.separatorColor.setStroke();panel.stroke()
        let horizontal=acrossFeed ? mm.height:mm.width, vertical=acrossFeed ? mm.width:mm.height
        let s=53/max(horizontal,vertical)
        let patch=NSRect(x:card.minX+16,y:card.minY+40,width:horizontal*s,height:vertical*s)
        (sample?.color ?? .systemGray).setFill();patch.fill()
        let hColor:NSColor=(axis=="length")==acrossFeed ? .systemBlue:.secondaryLabelColor
        let vColor:NSColor=(axis=="length") != acrossFeed ? .systemBlue:.secondaryLabelColor
        let y=patch.minY-5,x=patch.maxX+6
        line(.init(x:patch.minX,y:y),.init(x:patch.maxX,y:y),hColor,2)
        for edge in [patch.minX,patch.maxX]{line(.init(x:edge,y:y-3),.init(x:edge,y:y+3),hColor,1)}
        line(.init(x:x,y:patch.minY),.init(x:x,y:patch.maxY),vColor,2)
        for edge in [patch.minY,patch.maxY]{line(.init(x:x-3,y:edge),.init(x:x+3,y:edge),vColor,1)}
        write(String(format:"%@ · %g mm",acrossFeed ? "Along scan":"Across scan",horizontal),.init(x:patch.minX,y:card.minY+11),12,hColor)
        write(String(format:"%@ · %g mm",acrossFeed ? "Across scan":"Along scan",vertical),.init(x:x+8,y:patch.midY-8),12,vColor)
        write(acrossFeed ? "Scan travel  →":"Scan travel  ↓",.init(x:patch.minX,y:card.maxY-18),11)
    }
}

private func dimensionValue(_ value:Double)->String {
    value.formatted(.number.grouping(.never).precision(.fractionLength(0...3)))
}

private final class RollStrip:NSView {
    var cuts=1,selected=1
    var standard=1.0,last=1.0
    override var intrinsicContentSize:NSSize {NSSize(width:NSView.noIntrinsicMetric,height:32)}
    override func draw(_ dirtyRect:NSRect) {
        let track=NSRect(x:1,y:3,width:bounds.width-2,height:10)
        let pitch=track.width/CGFloat(cuts),end=track.maxX-pitch*(1-last/standard)
        let shape=NSBezierPath(roundedRect:track,xRadius:3,yRadius:3)
        NSGraphicsContext.saveGraphicsState();shape.addClip()
        NSColor.quaternaryLabelColor.setFill();track.fill()
        if end<track.maxX {
            let hatch=NSBezierPath()
            NSGraphicsContext.saveGraphicsState();NSBezierPath(rect:NSRect(x:end,y:track.minY,width:track.maxX-end,height:track.height)).addClip()
            for x in stride(from:end-track.height,to:track.maxX,by:5) {hatch.move(to:NSPoint(x:x,y:track.minY));hatch.line(to:NSPoint(x:x+track.height,y:track.maxY))}
            NSColor.tertiaryLabelColor.setStroke();hatch.stroke();NSGraphicsContext.restoreGraphicsState()
        }
        let x=track.minX+CGFloat(selected-1)*pitch
        NSColor.controlAccentColor.setFill();NSRect(x:x,y:track.minY,width:max(1,min(pitch,end-x)),height:track.height).fill()
        if pitch>=3 {for cut in 1..<cuts {
            let x=track.minX+CGFloat(cut)*pitch
            line(NSPoint(x:x,y:track.minY),NSPoint(x:x,y:track.maxY),.windowBackgroundColor,1)
        }}
        NSGraphicsContext.restoreGraphicsState()
        func caption(_ text:String,from start:CGFloat,to finish:CGFloat) {
            let attributes:[NSAttributedString.Key:Any]=[.font:NSFont.monospacedDigitSystemFont(ofSize:10,weight:.medium),.foregroundColor:NSColor.secondaryLabelColor]
            let s=text as NSString, width=s.size(withAttributes:attributes).width
            guard width+6<=finish-start else{return}
            s.draw(at:NSPoint(x:(start+finish-width)/2,y:15),withAttributes:attributes)
        }
        let markerX=max(track.minX+3,min(track.maxX-3,(x+min(x+pitch,end))/2))
        let pointer=NSBezierPath();pointer.move(to:NSPoint(x:markerX-3,y:0))
        pointer.line(to:NSPoint(x:markerX+3,y:0));pointer.line(to:NSPoint(x:markerX,y:4));pointer.close()
        NSColor.labelColor.setFill();pointer.fill()
        if cuts>1 {caption(cuts==2 ? "Cut 1":"Cuts 1–\(cuts-1)",from:track.minX,to:track.maxX-pitch)}
        caption("Cut \(cuts)",from:track.maxX-pitch,to:end)
        if last<standard {caption("Paper saved",from:end,to:track.maxX)}
    }
}

private final class PairedDimensionField:NSView {
    let inputs:[NSTextField]
    init(mm:NSTextField,inches:NSTextField) {
        inputs=[inches,mm]
        super.init(frame:.zero)
        heightAnchor.constraint(equalToConstant:24).isActive=true
        for (i,input) in inputs.enumerated() {
            input.isBordered=false;input.drawsBackground=false;input.focusRingType = .none
            input.font = .monospacedDigitSystemFont(ofSize:12,weight:.regular)
            let suffix=label(input === inches ? "in":"mm",11)
            suffix.textColor = .secondaryLabelColor
            suffix.setAccessibilityElement(false)
            suffix.setContentCompressionResistancePriority(.required,for:.horizontal)
            for view in [input,suffix] {addSubview(view);view.translatesAutoresizingMaskIntoConstraints=false}
            let left=i==0 ? leadingAnchor:centerXAnchor
            let right=i==0 ? centerXAnchor:trailingAnchor
            NSLayoutConstraint.activate([input.leadingAnchor.constraint(equalTo:left,constant:i==0 ? 5:9),
                input.trailingAnchor.constraint(equalTo:suffix.leadingAnchor,constant:-2),
                suffix.trailingAnchor.constraint(equalTo:right,constant:i==0 ? -9:-5),
                suffix.centerYAnchor.constraint(equalTo:centerYAnchor),input.centerYAnchor.constraint(equalTo:centerYAnchor)])
        }
    }
    required init?(coder:NSCoder){fatalError("Programmatic view")}
    override func draw(_ dirtyRect:NSRect) {
        let bezel=NSBezierPath(roundedRect:bounds.insetBy(dx:0.5,dy:0.5),xRadius:5,yRadius:5)
        NSColor.textBackgroundColor.setFill();bezel.fill()
        NSColor.separatorColor.setStroke();bezel.stroke()
        line(NSPoint(x:bounds.midX,y:4),NSPoint(x:bounds.midX,y:bounds.height-4),.separatorColor,1)
        if let i=inputs.firstIndex(where:{$0.currentEditor() != nil}) {
            let half=NSRect(x:CGFloat(i)*bounds.midX,y:0,width:bounds.midX,height:bounds.height)
            let ring=NSBezierPath(roundedRect:half.insetBy(dx:1,dy:1),xRadius:4,yRadius:4)
            NSColor.keyboardFocusIndicatorColor.setStroke();ring.lineWidth=2;ring.stroke()
        }
    }
    override func hitTest(_ point:NSPoint)->NSView? {
        guard let hit=super.hitTest(point) else{return nil}
        if inputs.contains(where:{$0 === hit}) {return hit}
        return inputs[convert(point,from:superview).x<bounds.midX ? 0:1]
    }
}

private final class InspectorForm:NSStackView {
    private var labels=[NSTextField]()
    static func alignLabels(in forms:[InspectorForm]) {
        let labels=forms.flatMap { $0.labels }
        let width=ceil(labels.map { $0.intrinsicContentSize.width }.max() ?? 0)
        for label in labels {label.widthAnchor.constraint(equalToConstant:width).isActive=true}
    }

    func addSection(_ name:String,help:NSButton?=nil) {
        if !arrangedSubviews.isEmpty {
            let divider=NSBox();divider.boxType = .separator
            let boundary=NSStackView(views:[divider])
            boundary.orientation = .vertical
            boundary.edgeInsets = .init(top:spacing,left:0,bottom:0,right:0)
            addArrangedSubview(boundary)
            boundary.widthAnchor.constraint(equalTo:widthAnchor).isActive=true
            divider.widthAnchor.constraint(equalTo:boundary.widthAnchor).isActive=true
        }
        let heading=inspectorHeading(name)
        let header=NSStackView(views:[heading])
        if let help {header.addArrangedSubview(help)}
        header.alignment = .centerY
        addArrangedSubview(header)
    }
    func addSetting(_ name:String,control:NSView,help:NSButton) {
        let title=NSTextField(labelWithString:name)
        title.font=NSFont.labelFont(ofSize:NSFont.systemFontSize)
        labels.append(title)
        let row=NSView()
        addArrangedSubview(row)
        for view in [title,control,help] {
            row.addSubview(view);view.translatesAutoresizingMaskIntoConstraints=false
            view.centerYAnchor.constraint(equalTo:row.centerYAnchor).isActive=true
            row.heightAnchor.constraint(greaterThanOrEqualTo:view.heightAnchor).isActive=true
        }
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalTo:widthAnchor,constant:-22),
            title.leadingAnchor.constraint(equalTo:row.leadingAnchor),
            control.leadingAnchor.constraint(equalToSystemSpacingAfter:title.trailingAnchor,multiplier:1),
            help.leadingAnchor.constraint(equalToSystemSpacingAfter:control.trailingAnchor,multiplier:1),
            help.widthAnchor.constraint(equalToConstant:16),
            help.trailingAnchor.constraint(equalTo:row.trailingAnchor)
        ])
        if let input=control as? NSControl {input.setAccessibilityLabel(name)}
    }
}

private final class InspectorDocument:NSView {
    override var isFlipped:Bool {true}
}

final class LayoutDraft:NSObject,NSTextFieldDelegate,NSToolbarDelegate,NSSplitViewDelegate {
    unowned let owner:Explorer
    var window:NSWindow {owner.window}
    let shell=NSSplitView(frame:NSRect(x:0,y:0,width:1000,height:650))
    func splitView(_ view:NSSplitView,constrainMinCoordinate position:CGFloat,ofSubviewAt divider:Int)->CGFloat {max(position,354)}
    func splitView(_ view:NSSplitView,constrainMaxCoordinate position:CGFloat,ofSubviewAt divider:Int)->CGFloat {min(position,570,view.bounds.width-330)}
    func splitView(_ view:NSSplitView,resizeSubviewsWithOldSize oldSize:NSSize){
        guard view.subviews.count==2 else{return}
        let available=max(0,view.bounds.width-view.dividerThickness)
        let width=min(available,max(354,min(view.subviews[0].frame.width,570,available-330)))
        view.subviews[0].frame=NSRect(x:0,y:0,width:width,height:view.bounds.height)
        view.subviews[1].frame=NSRect(x:width+view.dividerThickness,y:0,width:available-width,height:view.bounds.height)
    }
    private var placedInspector=false
    let toolbar=NSToolbar(identifier:"layout-actions")
    private let paper=LayoutPaper(), tabs=NSTabView()
    private let infoPanel=NSPopover()
    private var infoButtons=[String:NSButton]()
    private var infoTopic="span",manualTravel=800.0,xlTravel=515.0
    private var plusMinimumScale:Double {pick("condition")==1 && pick("guide") != 0 ? 1.1:1}
    private var handScan:Bool {[0,1,2].contains(pick("instrument"))}
    private let markedSize=label(""),mediaSize=label("")
    private let proposedSize=label("",13,.medium)
    private lazy var minimumButton=NSButton(title:"Apply minimum",target:self,action:#selector(applyMinimum))
    private var rulerCapacity:Int?, completedGuide:Int?, demoSwitch=false
    private let patchMinimum=label("",11)
    private let mediaName=label("Sheet",12,.medium),markedInches=label("",11),mediaInches=label("",11)
    private let rollStrip=RollStrip()
    private let stats=inspectorHeading(""), counts=label("",12), pageLabel=label("",12)
    private let command=NSTextField(wrappingLabelWithString:"")
    private let recipeTitle=label("CLI recipe",12,.semibold)
    private let rollLengths=NSGridView()
    private let cutValues=(0..<3).map { _ in [label("",13,.medium),label("",13,.medium)] }
    private var recipeWords=[String](), recipeFocus:String?
    private lazy var copy=NSButton(title:"Copy",target:self,action:#selector(copyRecipe))
    private var draftRecipe=false {didSet {copy.isEnabled = !draftRecipe}}
    private var fields=[String:NSTextField](), menus=[String:NSPopUpButton]()
    private var inchFields=[String:NSTextField]()
    private let sections=NSSegmentedControl(labels:["Setup","Output"],trackingMode:.selectOne,target:nil,action:nil)
    private let previewProgress=NSProgressIndicator(),progressPanel=NSVisualEffectView()
    private func setPreviewLoading(_ loading:Bool) {
        guard progressPanel.isHidden==loading else{return}
        progressPanel.isHidden = !loading
        if loading {previewProgress.startAnimation(nil)} else {previewProgress.stopAnimation(nil)}
    }
    private let presetMenu=NSPopUpButton(frame:.zero,pullsDown:true)
    private var presetReference:TargetPreset?,presetName:String?
    private let generateButton=NSToolbarItem(itemIdentifier:.init("generateTargets"))
    func toolbarAllowedItemIdentifiers(_ toolbar:NSToolbar)->[NSToolbarItem.Identifier]{[Explorer.sidebarItemID,.sidebarTrackingSeparator,.flexibleSpace,generateButton.itemIdentifier]}
    func toolbarDefaultItemIdentifiers(_ toolbar:NSToolbar)->[NSToolbarItem.Identifier]{toolbarAllowedItemIdentifiers(toolbar)}
    func toolbar(_ toolbar:NSToolbar,itemForItemIdentifier id:NSToolbarItem.Identifier,willBeInsertedIntoToolbar flag:Bool)->NSToolbarItem? {
        if id==Explorer.sidebarItemID{return owner.sidebarToolbarItem()}
        return id==generateButton.itemIdentifier ? generateButton:nil
    }
    private let presetDefaults=appPreferences
    private var exportFlags=[String](),exportSpan=0.0,exporting=false
    fileprivate private(set) var lastPlannerTotal:Int?
    fileprivate var selectedTab:Int {sections.selectedSegment}
    fileprivate var visiblePage:Int {proof?.page ?? nextPage}
    fileprivate var appliedPresetName:String? {presetReference==capturePreset() ? presetName:nil}
    fileprivate func resumeLayout(_ p:TargetPreset,project:ProfileProject){
        restoreLayout(p,name:project.layoutPresetName,restorePlanner:false)
        lastPlannerTotal=project.layoutLastTotal ?? p.plannerTotal
        sections.selectedSegment=project.layoutTab ?? 0;switchSection(sections)
        nextPage=project.layoutPage ?? Int.max
    }
    private var presets:[String:Data] {presetDefaults.dictionary(forKey:"targetPresets.v1") as? [String:Data] ?? [:]}
    fileprivate func capturePreset()->TargetPreset {
        var choices=menus.mapValues{$0.indexOfSelectedItem}
        choices["autoReserve"]=owner.automaticReserves.state == .on ? 1:0
        choices["source"]=owner.patchSource.selectedSegment
        return TargetPreset(fields:fields.mapValues{$0.stringValue},menus:choices,
            rulerSpan:xlTravel,manualSpan:manualTravel,calibration:calURL?.path,plannerTotal:owner.totalBudget,
            validation:owner.reservedValidation,repeats:owner.reservedRepeats,boundary:owner.count,gray:owner.grayCount)
    }
    func updatePresetLabel(){
        guard generation>0 else{return}
        let current=capturePreset()
        if presetReference==nil {presetReference=current}
        let matches=presetReference==current
        let title=matches ? (presetName ?? "Presets"):"Save new preset…"
        if let header=presetMenu.menu?.items.first,header.title != title {
            header.title=title;presetMenu.synchronizeTitleAndSelectedItem()
        }
        presetMenu.toolTip=matches ? presetName:presetName.map{"Changes to "+$0}
        for item in presetMenu.itemArray where item.action == #selector(loadPreset(_:)) {
            item.state=matches && item.title==presetName ? .on:.off
        }
    }
    private func rebuildPresetMenu(){
        presetMenu.removeAllItems();presetMenu.addItem(withTitle:"Presets")
        let menu=presetMenu.menu!
        let save=menu.addItem(withTitle:"Save new preset…",action:#selector(savePreset),keyEquivalent:"");save.target=self
        for name in presets.keys.sorted(by:{$0.localizedStandardCompare($1) == .orderedAscending}) {
            let item=menu.addItem(withTitle:name,action:#selector(loadPreset(_:)),keyEquivalent:"");item.target=self
        }
    }
    private func message(_ title:String,_ detail:String){
        let a=NSAlert();a.messageText=title;a.informativeText=detail;a.beginSheetModal(for:window)
    }
    @objc private func savePreset(){
        let a=NSAlert();a.messageText="Save target preset";a.informativeText="Save the patch allocation, paper, reader, layout and output settings."
        let input=LiveTextField(string:"");input.placeholderString="Preset name"
        let confirm=a.addButton(withTitle:"Save");a.addButton(withTitle:"Cancel")
        let name={input.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)}
        let gated=formGate(input,confirm:confirm,watching:[input]){[weak self] in
            name().isEmpty ? "":self?.presets[name()] != nil ? "Another preset is already named “\(name())”.":nil
        }
        a.fitAccessory(gated.view,relativeTo:window,preferredWidth:280);a.window.initialFirstResponder=input
        a.beginSheetModal(for:window){response in
            guard response == .alertFirstButtonReturn else{return}
            do {try self.storePreset(name())} catch {self.message("Couldn’t save preset",error.localizedDescription)}
        }
    }
    private func storePreset(_ name:String)throws {
        let current=capturePreset()
        var saved=presets;saved[name]=try JSONEncoder().encode(current);presetDefaults.set(saved,forKey:"targetPresets.v1")
        presetName=name;presetReference=current;rebuildPresetMenu();updatePresetLabel()
    }
    @objc private func loadPreset(_ item:NSMenuItem){
        guard let data=presets[item.title],let p=try? JSONDecoder().decode(TargetPreset.self,from:data) else {message("Couldn’t read preset",item.title);return}
        restoreLayout(p,name:item.title)
        refresh()
    }
    fileprivate func restoreLayout(_ p:TargetPreset,name:String?,restorePlanner:Bool=true){
        window.makeFirstResponder(nil)
        for (key,n) in p.menus {if let menu=menus[key],(0..<menu.numberOfItems).contains(n){menu.selectItem(at:n)}}
        for (key,text) in p.fields {fields[key]?.stringValue=text}
        xlTravel=p.rulerSpan;manualTravel=p.manualSpan;calURL=p.calibration.map{URL(fileURLWithPath:$0)}
        curveName.stringValue=calURL?.lastPathComponent ?? "None chosen"
        if restorePlanner {
            let source=p.menus["source"]==1 ? 1:0
            owner.patchSource.selectedSegment=source
            let gray=p.gray ?? (source==0 ? 0:4);owner.grayCounts[source]=gray;owner.grayInput.integerValue=gray
            owner.budgetInput.stringValue=String(p.plannerTotal);owner.validationInput.stringValue=String(p.validation)
            owner.repeatInput.stringValue=String(p.repeats);owner.automaticReserves.state=p.menus["autoReserve"]==1 ? .on:.off;owner.reserveModeChanged()
            owner.slider.integerValue=p.boundary;owner.adjust()
            owner.patchSource.selectedSegment=source;owner.refresh()
        }
        presetName=name;presetReference=capturePreset()
        lastPlannerTotal=owner.totalBudget;nextPage=Int.max;rulerCapacity=nil;updatePresetLabel()
    }
    private func exportJob(_ proof:ChartProof)->TargetExport {
        TargetExport(printCondition:owner.printCondition,preset:capturePreset(),total:proof.total,capacity:proof.perPage,pages:proof.pages,
                     width:fields["width"]!.doubleValue,fullLength:fields["height"]!.doubleValue,finalLength:proof.lastLength,
                     scanSpan:exportSpan,across:pick("direction")==1,argyll:owner.patchSource.selectedSegment==0,flags:exportFlags)
    }
    /// For a page that offers generation itself: whether a chart can be made now, what it would hold, and a
    /// call when either changes.
    var canGenerate:Bool {generateButton.isEnabled && proof != nil && !draftRecipe && !exporting}
    var generationChanged:(()->Void)?
    var generationFacts:String {
        let reader=menus["instrument"]?.titleOfSelectedItem ?? "",size=dimensionValue(fields["width"]!.doubleValue)+" × "+dimensionValue(fields["height"]!.doubleValue)+" mm"
        guard let proof else{return [reader,size,"patch count being worked out"].joined(separator:", ")}
        let medium=isRoll ? "cut":"sheet"
        return [reader,size,"\(proof.total) patches on \(proof.pages) "+medium+(proof.pages==1 ? "":"s")].joined(separator:", ")
    }
    func generate(){generateTargets()}
    @objc private func generateTargets(){
        guard let proof,!draftRecipe,!exporting else{return}
        let job=exportJob(proof),projectID=owner.projectID
        guard job.total>job.validation+job.repeats else {message("More patches needed","Leave at least one patch for building the profile after validation and repeats.");return}
        let panel=NSOpenPanel();panel.canChooseDirectories=true;panel.canChooseFiles=false;panel.canCreateDirectories=true
        let medium=isRoll ? "cut":"sheet"
        let quantity="\(proof.pages) "+medium+(proof.pages==1 ? "":"s")
        panel.prompt="Generate";panel.message="Save \(job.total) patches on \(quantity) in a new folder. Build: \(job.total-job.validation-job.repeats)   ·   Validation: \(job.validation)   ·   Repeats: \(job.repeats)"
        panel.beginSheetModal(for:window){response in
            guard response == .OK,let parent=panel.url else{return}
            let destination=parent.appendingPathComponent("RGB Target "+String(UUID().uuidString.prefix(8)))
            self.exporting=true;self.generateButton.isEnabled=false;self.generateButton.toolTip="Generating targets…";self.generateButton.title="Generating…"
            DispatchQueue.global(qos:.userInitiated).async {
                let result=Result {try job.write(to:destination)}
                DispatchQueue.main.async {
                    self.exporting=false;self.generateButton.toolTip="Generate Targets…";self.generateButton.title="Generate Targets…";self.generateButton.isEnabled=self.proof != nil && !self.draftRecipe;self.generationChanged?()
                    switch result {
                    case .success:self.owner.recordTarget(destination,for:projectID);NSWorkspace.shared.activateFileViewerSelecting([destination])
                    case .failure(let error):self.message("Couldn’t generate targets",error.localizedDescription)
                    }
                }
            }
        }
    }
    private let optimize=NSPopUpButton(frame:.zero,pullsDown:true)
    private var grids=[InspectorForm]()
    private var nextPage=1, generation=0, proof:ChartProof?
    private var pending:DispatchWorkItem?
    private let worker=DispatchQueue(label:"target.layout.proof")
    private let instruments=["3p","i1","CM","SS","20","22","41","51"]
    private let sizes=[(297.0,420.0),(210,297),(297,210),(420,594),(215.9,279.4),(279.4,215.9),(215.9,355.6),(101.6,152.4),(279.4,431.8)]
    private var isRoll:Bool { pick("feed")==1 }
    private var budget:Int {Int(value("total")) ?? 0}
    private func pick(_ key:String)->Int {menus[key]!.indexOfSelectedItem}
    private func value(_ key:String)->String {fields[key]!.stringValue}
    init(owner:Explorer) {
        self.owner=owner;super.init()
        generateButton.label="Generate Targets…";generateButton.toolTip="Generate Targets…";generateButton.title="Generate Targets…";generateButton.target=self;generateButton.action=#selector(generateTargets)
        generateButton.autovalidates=false;generateButton.isBordered=true
        if #available(macOS 26.0,*) {generateButton.style = .prominent}
        toolbar.delegate=self
        shell.isVertical=true;shell.dividerStyle = .thin;shell.delegate=self
        let inspector=NSStackView();inspector.orientation = .vertical;inspector.alignment = .leading
        inspector.edgeInsets = .init(top:18,left:16,bottom:12,right:16)
        func addPane(_ content:NSView,width:CGFloat){
            let host=NSView(frame:NSRect(x:0,y:0,width:width,height:shell.bounds.height))
            host.clipsToBounds=true
            content.frame=host.bounds;content.autoresizingMask=[.width,.height]
            host.addSubview(content);shell.addSubview(host)
        }
        addPane(inspector,width:389)
        sections.selectedSegment=0;sections.target=self;sections.action=#selector(switchSection(_:));sections.setAccessibilityLabel("Layout tabs")
        presetMenu.widthAnchor.constraint(lessThanOrEqualToConstant:205).isActive=true
        rebuildPresetMenu();inspector.addArrangedSubview(owner.stack([sections,presetMenu],horizontal:true));tabs.tabViewType = .noTabsNoBorder;inspector.addArrangedSubview(tabs)
        tabs.widthAnchor.constraint(equalTo:inspector.widthAnchor,constant:-32).isActive=true
        for title in ["Setup","Output"] {
            let item=NSTabViewItem(identifier:title);item.label=title
            let grid=InspectorForm();grid.orientation = .vertical;grid.alignment = .leading
            grid.edgeInsets = .init(top:12,left:0,bottom:10,right:0)
            let scroll=NSScrollView();scroll.hasVerticalScroller=true;scroll.scrollerStyle = .overlay
            scroll.drawsBackground=false;scroll.automaticallyAdjustsContentInsets=false
            let host=InspectorDocument();host.translatesAutoresizingMaskIntoConstraints=false
            scroll.documentView=host;host.addSubview(grid);grid.translatesAutoresizingMaskIntoConstraints=false
            NSLayoutConstraint.activate([host.widthAnchor.constraint(equalTo:scroll.contentView.widthAnchor),host.leadingAnchor.constraint(equalTo:scroll.contentView.leadingAnchor),host.topAnchor.constraint(equalTo:scroll.contentView.topAnchor),
                grid.widthAnchor.constraint(equalTo:host.widthAnchor),grid.leadingAnchor.constraint(equalTo:host.leadingAnchor),grid.topAnchor.constraint(equalTo:host.topAnchor),grid.bottomAnchor.constraint(equalTo:host.bottomAnchor)])
            item.view=scroll;tabs.addTabViewItem(item);grids.append(grid)
        }
        func group(_ tab:Int,_ name:String) {
            grids[tab].addSection(name,help:name=="Patch size" ? infoButton("patch"):nil)
        }
        func row(_ tab:Int,_ topic:SettingHelp,_ name:String,_ control:NSView) {
            let visualTopics:[SettingHelp]=[.span,.length,.across,.direction]
            let button=visualTopics.contains(topic) ? infoButton(topic.rawValue):SettingInfoButton(topic,name)
            grids[tab].addSetting(name,control:control,help:button)
        }
        func menu(_ tab:Int,_ topic:SettingHelp,_ name:String,_ items:[String]) {
            let p=NSPopUpButton();p.addItems(withTitles:items);p.target=self;p.action=#selector(choice(_:));menus[topic.rawValue]=p;row(tab,topic,name,p)
        }
        func field(_ tab:Int,_ topic:SettingHelp,_ name:String,_ initial:String) {
            let f=NSTextField(string:initial);fields[topic.rawValue]=f;f.delegate=self;row(tab,topic,name,f)
        }
        func dimension(_ topic:SettingHelp,_ name:String,_ initial:String) {
            let key=topic.rawValue
            let mm=NSTextField(string:initial), inches=NSTextField(string:"")
            fields[key]=mm;inchFields[key]=inches
            for (input,unit) in [(mm,"millimeters"),(inches,"inches")] {
                input.delegate=self;input.setAccessibilityLabel(name+" in "+unit)
            }
            row(0,topic,name,PairedDimensionField(mm:mm,inches:inches))
        }
        group(0,"Target size")
        menu(0,.basis,"Start with",["Patch count","Sheet allowance","Roll allowance"])
        field(0,.total,"Patch count",String(owner.totalBudget))
        field(0,.sheetLimit,"Sheets available","2")
        field(0,.rollLimit,"Available · ft","6")
        group(0,"Measurement setup")
        menu(0,.instrument,"Instrument",["i1Pro 3 Plus","i1Pro family","ColorMunki","SpectroScan","DTP20","DTP22","DTP41","DTP51"])
        menu(0,.condition,"Measurement",["M0 / M1 / M2","M3 polarized"])
        menu(0,.guide,"Ruler / holder",["XL sensor ruler","Freehand (no sensor ruler)","Argyll holder"])
        dimension(.span,"Pass span","515")
        menu(0,.clip,"Holder clip",["Reserve border","Suppress border"])
        group(0,"Paper")
        menu(0,.feed,"Media feed",["Sheets","Roll · cut sections"])
        menu(0,.stock,"Paper size",["A3","A4","A4 landscape","A2","US Letter","Letter landscape","US Legal","4 × 6 in","11 × 17 in","Custom"])
        dimension(.width,"Width","297");dimension(.height,"Sheet / cut","420");dimension(.margin,"Margin","6")
        menu(0,.cuts,"Last cut",["Shorten to fit","Equal cuts"])
        group(0,"Patch size")
        patchMinimum.textColor = .secondaryLabelColor
        grids[0].addArrangedSubview(patchMinimum)
        menu(0,.packing,"Packing",["Standard","Hex / double density"])
        dimension(.length,"Along scan","20");dimension(.across,"Across scan","16");field(0,.scale,"Scale ×","1")
        menu(0,.gap,"Spacers",["Instrument default","Color","Black and white","None"])
        field(0,.gapScale,"Spacer scale ×","1")
        group(0,"Placement")
        menu(0,.direction,"Scan direction",["Along feed","Across feed"])
        menu(0,.recognition,"Scan template",["None","Orientation strip","Compact"])
        group(0,"Order and labels")
        menu(0,.order,"Patch order",["Randomized","Fixed seed","Input order"]);field(0,.seed,"Seed","1")
        field(0,.x,"Row labels","");field(0,.y,"Column labels","")
        fields["x"]!.placeholderString="1, 2, 3…";fields["y"]!.placeholderString="A, B, C…"
        group(1,"File settings")
        menu(1,.format,"Format",["16-bit TIFF","8-bit TIFF","PostScript","EPS"]);field(1,.dpi,"TIFF resolution","300")
        menu(1,.marginMode,"TIFF margins",["Include","Crop"])
        menu(1,.compression,"Compression",["Lossless","None"])
        group(1,"Color values")
        menu(1,.cal,"Calibration",["None","Apply & embed","Embed only"])
        row(1,.curve,"Curve file",curveName)
        field(1,.bits,"Patch precision","");fields["bits"]!.placeholderString="Automatic"
        menu(1,.dither,"8-bit dithering",["Off","On"])
        group(1,"Compatibility")
        menu(1,.alpha,"Extra channels",["Standard","Alpha > 4"])
        menu(1,.fallback,"DeviceN fallback",["Default","Color"])
        menu(1,.white,"White encoding",["DeviceGray","DeviceRGB","Separation","DeviceN"])
        menu(1,.black,"Black encoding",["DeviceGray","DeviceCMYK","Separation","DeviceN"])
        menu(1,.cmy,"CMY encoding",["DeviceCMYK","Inverted RGB","DeviceN"])
        menu(1,.cups,"CUPS CMM ticket",["Include","Suppress"]);menu(1,.log,"Verbose log",["On","Off"])
        InspectorForm.alignLabels(in:grids)
        tabs.setContentHuggingPriority(.defaultLow,for:.vertical)
        let recipePanel=NSBox()
        recipePanel.boxType = .custom;recipePanel.titlePosition = .noTitle
        recipePanel.cornerRadius=7;recipePanel.borderWidth=1
        recipePanel.isTransparent=false;recipePanel.borderColor = .separatorColor
        recipePanel.fillColor = NSColor.labelColor.withAlphaComponent(0.065)
        recipePanel.contentViewMargins = .zero
        inspector.addArrangedSubview(recipePanel)
        recipePanel.widthAnchor.constraint(equalTo:tabs.widthAnchor).isActive=true
        let recipeHeader=owner.stack([recipeTitle,NSView(),copy],horizontal:true)
        let recipeBody=owner.stack([recipeHeader,command],spacing:5)
        command.font = .monospacedSystemFont(ofSize:11,weight:.regular);command.isSelectable=true
        let backing=recipePanel.contentView!
        backing.addSubview(recipeBody);recipeBody.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([recipeBody.leadingAnchor.constraint(equalTo:backing.leadingAnchor,constant:12),
            recipeBody.trailingAnchor.constraint(equalTo:backing.trailingAnchor,constant:-12),
            recipeBody.topAnchor.constraint(equalTo:backing.topAnchor,constant:8),
            recipeBody.bottomAnchor.constraint(equalTo:backing.bottomAnchor,constant:-10),
            command.widthAnchor.constraint(equalTo:recipeBody.widthAnchor),
            recipeHeader.widthAnchor.constraint(equalTo:recipeBody.widthAnchor)])
        command.preferredMaxLayoutWidth=331

        let stage=NSStackView();stage.orientation = .vertical;stage.alignment = .leading;stage.spacing=10
        stage.edgeInsets = .init(top:17,left:16,bottom:16,right:16)
        addPane(stage,width:610)
        let previous=NSButton(title:"‹",target:self,action:#selector(pageTurn(_:))),next=NSButton(title:"›",target:self,action:#selector(pageTurn(_:)))
        previous.tag = -1;next.tag=1;previous.setAccessibilityLabel("Previous sheet");next.setAccessibilityLabel("Next sheet")
        let fit=NSButton(title:"Fit",target:paper,action:#selector(NavigationCanvas.fitView))
        stage.addArrangedSubview(owner.stack([pageLabel,previous,next,fit],horizontal:true))
        paper.clipsToBounds=true;paper.showsDimensions=true
        stage.addArrangedSubview(paper);paper.widthAnchor.constraint(equalTo:stage.widthAnchor,constant:-32).isActive=true
        previewProgress.style = .spinning;previewProgress.controlSize = .small
        previewProgress.isIndeterminate=true;previewProgress.setAccessibilityLabel("Updating preview")
        let loading=owner.stack([previewProgress,label("Updating preview…",13,.medium)],horizontal:true)
        progressPanel.material = .popover;progressPanel.blendingMode = .withinWindow
        progressPanel.wantsLayer=true;progressPanel.layer?.cornerRadius=8;progressPanel.isHidden=true
        paper.addSubview(progressPanel);progressPanel.addSubview(loading)
        for view in [progressPanel,loading] {view.translatesAutoresizingMaskIntoConstraints=false}
        NSLayoutConstraint.activate([progressPanel.centerXAnchor.constraint(equalTo:paper.centerXAnchor),
            progressPanel.centerYAnchor.constraint(equalTo:paper.centerYAnchor),
            loading.leadingAnchor.constraint(equalTo:progressPanel.leadingAnchor,constant:12),
            loading.trailingAnchor.constraint(equalTo:progressPanel.trailingAnchor,constant:-12),
            loading.topAnchor.constraint(equalTo:progressPanel.topAnchor,constant:8),
            loading.bottomAnchor.constraint(equalTo:progressPanel.bottomAnchor,constant:-8)])
        func dimensionLabel(_ symbol:String,_ name:NSTextField)->NSStackView {
            let icon=NSImageView(image:NSImage(systemSymbolName:symbol,accessibilityDescription:nil) ?? NSImage())
            icon.contentTintColor = symbol=="viewfinder" ? .systemBlue:.secondaryLabelColor
            return owner.stack([icon,name],horizontal:true,spacing:5)
        }
        let footprint=dimensionLabel("viewfinder",label("Printed target",12,.semibold))
        footprint.toolTip="Extent of the visible patches, spacers, labels and marks in the preview."
        let dimensions=NSGridView(views:[
            [NSView(),label("Inches",12,.medium),label("Millimeters",12,.medium)],
            [footprint,markedInches,markedSize],
            [dimensionLabel("rectangle",mediaName),mediaInches,mediaSize]
        ])
        dimensions.rowSpacing=4;dimensions.columnSpacing=16;dimensions.xPlacement = .leading
        dimensions.yPlacement = .center
        dimensions.column(at:0).width=138;dimensions.column(at:1).width=174
        for field in [markedInches,markedSize,mediaInches,mediaSize] {
            field.font = .monospacedDigitSystemFont(ofSize:NSFont.preferredFont(forTextStyle:.body).pointSize,weight:.medium)
            field.textColor = .labelColor
        }
        stage.addArrangedSubview(dimensions)
        stage.addArrangedSubview(rollStrip);rollStrip.widthAnchor.constraint(equalTo:paper.widthAnchor).isActive=true
        for (index,title) in ["Full cut","Final cut","Paper saved"].enumerated() {
            rollLengths.addRow(with:[label(title,12,.medium)]+cutValues[index])
        }
        rollLengths.rowSpacing=3;rollLengths.columnSpacing=16;rollLengths.xPlacement = .leading
        rollLengths.column(at:0).width=138;rollLengths.column(at:1).width=174
        stage.addArrangedSubview(rollLengths)
        let capacityRule=NSBox();capacityRule.boxType = .separator
        stage.addArrangedSubview(capacityRule);capacityRule.widthAnchor.constraint(equalTo:paper.widthAnchor).isActive=true
        stage.addArrangedSubview(owner.stack([proposedSize,minimumButton],horizontal:true,spacing:12))
        counts.textColor = .secondaryLabelColor
        stage.addArrangedSubview(owner.stack([stats,counts],spacing:3))
        optimize.addItem(withTitle:"Optimize paper use")
        optimize.toolTip="Preview a patch count that fills a row or makes use of the remaining paper."
        apply=NSButton(title:"Set target patch count",target:self,action:#selector(applyBudget))
        stage.addArrangedSubview(owner.stack([optimize,apply],horizontal:true))
    }
    @objc private func switchSection(_ sender:NSSegmentedControl){tabs.selectTabViewItem(at:sender.selectedSegment);owner.queueProjectSave()}
    private func scanHelpTitle(_ key:String)->String {
        switch key {
        case "length":return "Along scan"
        case "across":return "Across scan"
        case "direction":return "Scan direction"
        case "span":return "Pass span"
        default:return "Patch size"
        }
    }
    private func infoButton(_ key:String)->NSButton {
        let title=scanHelpTitle(key)+" details"
        let b=NSButton(image:NSImage(systemSymbolName:"info.circle",accessibilityDescription:title)!,target:self,action:#selector(showInfo(_:)))
        b.isBordered=false;b.toolTip=title;b.setAccessibilityLabel(title)
        infoButtons[key]=b;return b
    }
    @objc private func showInfo(_ sender:NSButton){
        guard let topic=infoButtons.first(where:{$0.value === sender})?.key else{return}
        if infoPanel.isShown {infoPanel.close();if topic==infoTopic{return}}
        infoTopic=topic;updateInfo()
        infoPanel.behavior = .transient
        infoPanel.show(relativeTo:sender.bounds,of:sender,preferredEdge:.maxX)
    }
    private func updateInfo(){
        let pass=infoTopic=="span" || infoTopic=="direction"
        let stack=owner.stack([],spacing:8)
        stack.addArrangedSubview(inspectorHeading(scanHelpTitle(infoTopic)))
        stack.addArrangedSubview(SettingHelp(rawValue:infoTopic)!.paragraph(width:380))
        let example=NSGridView()
        let rows=[["","A","B","C","D"],["Row 1","●","●","●","●"],["Row 2","●","●","●","●"]]
        for (i,row) in rows.enumerated() {
            let cells=row.enumerated().map { j,text -> NSTextField in
                let cell=label(text,i>0 && j>0 ? 18:12,i==1 ? .semibold:.regular)
                cell.alignment=j==0 ? .left:.center
                cell.textColor=i==1 ? .labelColor:.secondaryLabelColor
                if j>0 && i>0 {
                    cell.stringValue="";cell.drawsBackground=true
                    cell.backgroundColor=([NSColor.systemIndigo,.systemOrange,.systemTeal,.systemPink] as [NSColor])[(j+i)%4].withAlphaComponent(i==1 ? 1:0.32)
                    cell.heightAnchor.constraint(equalToConstant:18).isActive=true
                }
                return cell
            }
            example.addRow(with:cells)
        }
        example.columnSpacing=3;example.rowSpacing=3;example.xPlacement = .fill
        example.column(at:0).width=50
        for i in 1...4 {example.column(at:i).width=77}
        example.setAccessibilityLabel("Example: scan row one across columns A, B, C and D, then move to row two.")
        stack.addArrangedSubview(label("Example row   ·   Scan A → D",12,.semibold))
        stack.addArrangedSubview(example)
        if let p=proof {
            let mini=LayoutPaper();mini.media=paper.media;mini.activeHeight=p.chartHeight;mini.acrossFeed=paper.acrossFeed
            mini.proof=p.image;mini.patchMM=paper.patchMM;mini.sample=p.sample
            if pass {
                mini.passBoxes=p.passBoxes;mini.passChart=CGSize(width:p.chartWidth,height:p.chartHeight)
                mini.runIn=pick("instrument")==0 ? 20:0
            } else {
                if mini.patchMM==nil,let b=p.passBoxes.first {
                    mini.patchMM=b.size;mini.sample=(CGRect(x:b.minX/p.chartWidth,y:b.minY/p.chartHeight,width:b.width/p.chartWidth,height:b.height/p.chartHeight),.systemGray)
                }
                mini.focusAxis=infoTopic=="across" ? "across":"length"
            }
            stack.addArrangedSubview(mini)
            mini.widthAnchor.constraint(equalToConstant:380).isActive=true;mini.heightAnchor.constraint(equalToConstant:238).isActive=true
            if pass {
                let count=p.page==p.pages ? p.lastRow:p.perRow
                stack.addArrangedSubview(label("Current layout   ·   \(count) patches per row",13,.medium))
                if !p.passBoxes.isEmpty && p.passBoxes.count<count {stack.addArrangedSubview(label("\(p.passBoxes.count) patches on this partial row",12))}
                if infoTopic=="span",handScan,let guided=p.guidedCount,let manual=p.manualCount {
                    let guidedName=pick("instrument")==0 ? String(format:"XL ruler · %g mm",xlTravel):"Argyll holder"
                    stack.addArrangedSubview(label("\(guidedName)     \(guided) / pass",12))
                    if pick("instrument")==0 && pick("condition")==1 && (paper.patchMM?.height ?? 0)<22 {
                        stack.addArrangedSubview(label("M3 freehand · requires 22 mm along scan",12))
                    } else {
                        stack.addArrangedSubview(label(String(format:"Freehand · %g mm     %d / pass  (%+d)",manualTravel,manual,manual-guided),12))
                    }
                    if mini.runIn>0 {stack.addArrangedSubview(label("Planned travel · 20 mm before and after the patches",11))}
                }
                if p.passBoxes.isEmpty {stack.addArrangedSubview(label("Individual row coordinates unavailable",11))}
            }
        } else {stack.addArrangedSubview(label(stats.stringValue,12))}
        infoPanel.setPaddedContent(stack,width:380,on:owner.window.screen)
    }
    private let curveName=NSTextField(labelWithString:"None chosen")
    private var apply:NSButton!,calURL:URL?
    @objc fileprivate func selectCalibration(){
        let panel=NSOpenPanel();panel.title="Import calibration curve";panel.prompt="Import"
        panel.allowedContentTypes=[UTType(filenameExtension:"cal")!]
        panel.beginSheetModal(for:window){[weak self] response in
            guard response == .OK,let self,let url=panel.url else{return}
            do {
                guard let folder=self.owner.curveFolder() else{throw WorkError("Open a target draft to choose its curve.")}
                self.calURL=try ProjectFolderExport.keepCurve(url,in:folder)
                self.curveName.stringValue=url.lastPathComponent;self.refresh()
            }catch{self.message("Couldn’t choose curve",error.localizedDescription)}
        }
    }
    func previewQualityChanged(){if shell.window != nil {refresh()}}
    func present(){
        if !placedInspector {window.layoutIfNeeded();shell.setPosition(389,ofDividerAt:0);placedInspector=true}
        if lastPlannerTotal != owner.totalBudget {fields["total"]!.stringValue=CommandLine.arguments.contains("--layout-proof") ? "221":String(owner.totalBudget)}
        if lastPlannerTotal == nil || lastPlannerTotal != owner.totalBudget {nextPage=Int.max}
        lastPlannerTotal=owner.totalBudget
        if CommandLine.arguments.contains("--freehand-demo") {
            menus["basis"]!.selectItem(at:1);menus["condition"]!.selectItem(at:1);demoSwitch=true
        }
        if CommandLine.arguments.contains("--roll-demo") {
            menus["feed"]!.selectItem(at:1);choice(menus["feed"]!);fields["total"]!.stringValue="850"
        }
        window.makeKeyAndOrderFront(nil);refresh()
    }
    @objc private func applyMinimum(){
        let scale=plusMinimumScale
        for (key,n) in [("scale",scale),("length",20*scale),("across",16*scale)] {fields[key]!.stringValue=String(format:"%g",n)}
        rulerCapacity=nil;refresh()
    }
    @objc private func choice(_ sender:NSPopUpButton){
        rulerCapacity=nil
        if sender === menus["guide"],completedGuide==0,pick("guide")==1,let proof,!draftRecipe {
            rulerCapacity=pick("basis")==0 ? proof.perPage:proof.total
        }
        if sender === menus["basis"],pick("basis")==0,let proof {fields["total"]!.stringValue=String(proof.total)}
        if sender === menus["instrument"] {
            for (key,base) in [("length",20.0),("across",16.0)] {fields[key]!.stringValue=pick("instrument")==0 ? String(format:"%.3g",(Double(value("scale")) ?? 1)*base):"—"}
        }
        let newFeed=sender === menus["basis"] && pick("basis")>0 && pick("feed") != pick("basis")-1
        if newFeed {menus["feed"]!.selectItem(at:pick("basis")-1)}
        if sender === menus["feed"] || newFeed {
            if isRoll {menus["stock"]!.selectItem(at:9);fields["width"]!.stringValue="609.6";fields["height"]!.stringValue="515"}
            else {menus["stock"]!.selectItem(at:0);setStock()}
        }
        if sender === menus["stock"] {setStock()}
        if sender === menus["guide"] { fields["span"]!.stringValue=[String(xlTravel),String(manualTravel),"260"][pick("guide")] }
        nextPage=Int.max;refresh()
    }
    @objc private func copyRecipe(){guard !draftRecipe,command.stringValue.hasPrefix("printtarg ") else{return};NSPasteboard.general.clearContents();NSPasteboard.general.setString(command.stringValue,forType:.string)}
    func windowDidUpdate(_ notification:Notification) {
        let responder=window.firstResponder
        let control=(responder as? NSTextView)?.delegate as? NSControl ?? responder as? NSControl
        let key=fields.first{$0.value === control}?.key ?? inchFields.first{$0.value === control}?.key ?? menus.first{$0.value === control}?.key
        if key != recipeFocus {
            recipeFocus=key;displayRecipe()
        }
    }
    private func displayRecipe(){
        guard !recipeWords.isEmpty else{return}
        let mapping=["instrument":"i","scale":"a","length":"a","across":"a","gapScale":"A","margin":"mM","marginMode":"mM","dpi":"tT","format":"tTe","guide":"P","span":"p","stock":"p","direction":"p","clip":"L","packing":"h","gap":"cbn","recognition":"sS","order":"rR","seed":"R","x":"x","y":"y","bits":"Q","compression":"C","dither":"D","fallback":"f","cups":"U","log":"v","cal":"KI"]
        let styled=NSMutableAttributedString(string:"")
        var previous="",related=""
        for word in recipeWords {
            if styled.length>0 {styled.append(NSAttributedString(string:" "))}
            let quoted=word.range(of:"^[A-Za-z0-9_./+=-]+$",options:.regularExpression) != nil ? word:"'"+word.replacingOccurrences(of:"'",with:"'\\''")+"'"
            let part=NSMutableAttributedString(string:quoted)
            let takesValue=["-x","-y","-K","-I"].contains(previous)
            let flag=takesValue ? previous:String(word.prefix(2))
            var range=NSRange(location:0,length:0)
            if let key=recipeFocus,flag.hasPrefix("-"),let code=flag.last {
                if mapping[key]?.contains(code)==true {range=NSRange(location:0,length:part.length)}
                if flag=="-p",["width","height"].contains(key),let x=quoted.firstIndex(of:"x") {
                    let split=quoted.distance(from:quoted.startIndex,to:x)
                    range=(key=="width") == (pick("direction")==0) ? NSRange(location:2,length:split-2):NSRange(location:split+1,length:part.length-split-1)
                }
                if range.length>0 {
                    part.addAttributes([.backgroundColor:NSColor.controlAccentColor.withAlphaComponent(0.28),.underlineStyle:NSUnderlineStyle.single.rawValue],range:range)
                    related=flag
                }
            }
            styled.append(part);previous=takesValue ? "":word
        }
        styled.addAttributes([.font:NSFont.monospacedSystemFont(ofSize:11,weight:.regular),.foregroundColor:NSColor.labelColor],range:NSRange(location:0,length:styled.length))
        command.attributedStringValue=styled
        command.setAccessibilityHelp(related.isEmpty ? "Output recipe":"Related command option "+related)
    }
    private func setStock(){let i=pick("stock");if i<sizes.count {fields["width"]!.stringValue=String(sizes[i].0);fields["height"]!.stringValue=String(sizes[i].1)}}
    func controlTextDidBeginEditing(_ notification:Notification){(notification.object as? NSTextField)?.superview?.needsDisplay=true}
    func controlTextDidEndEditing(_ notification:Notification){(notification.object as? NSTextField)?.superview?.needsDisplay=true}
    func controlTextDidChange(_ notification:Notification){
        rulerCapacity=nil
        var field=notification.object as? NSTextField
        let editedInches=inchFields.first(where:{$0.value === field})
        if let (key,input)=editedInches {
            field=fields[key]
            let raw=input.stringValue
            if let number=Double(raw),number.isFinite,let inches=Decimal(string:raw,locale:Locale(identifier:"en_US_POSIX")) {
                field?.stringValue=NSDecimalNumber(decimal:inches*Decimal(254)/10).stringValue
            } else {field?.stringValue=""}
        }
        if field === fields["width"] || field === fields["height"] {menus["stock"]!.selectItem(at:9)}
        if field === fields["length"] || field === fields["across"] {
            let base=field === fields["length"] ? 20.0:16.0
            fields["scale"]!.stringValue=field.flatMap{Double($0.stringValue)}.map{String($0/base)} ?? ""
        }
        let scale=Double(value("scale")) ?? 0
        if pick("instrument")==0 && [fields["scale"],fields["length"],fields["across"]].contains(where:{$0 === field}) {
            if field !== fields["length"] {fields["length"]!.stringValue=String(format:"%.10g",scale*20)}
            if field !== fields["across"] {fields["across"]!.stringValue=String(format:"%.10g",scale*16)}
        }
        nextPage=Int.max;refresh(keeping:editedInches?.key)
    }
    @objc private func suggest(_ item:NSMenuItem){
        fields["total"]!.stringValue=String(item.tag);nextPage=Int.max;refresh()
    }
    @objc private func applyBudget(){
        guard let budget=proof?.total,budget != owner.totalBudget,(owner.automaticReserves.state == .on || budget>owner.reservedRepeats+owner.reservedValidation) else{return}
        owner.budgetInput.stringValue=String(budget);owner.applyBudget();refresh()
    }
    @objc private func pageTurn(_ button:NSButton){
        if let proof {nextPage=min(proof.pages,max(1,proof.page+button.tag));refresh()}
    }
    private func refresh(keeping editedInches:String?=nil){
        generation += 1;let revision=generation;pending?.cancel();generateButton.isEnabled=false
        defer {updatePresetLabel();owner.queueProjectSave()}
        let plus=pick("instrument")==0, guide=pick("guide"), tif=pick("format")<2
        let dense=[2,3].contains(pick("instrument"))
        let basis=pick("basis")
        for (i,key) in ["total","sheetLimit","rollLimit"].enumerated(){fields[key]!.superview?.isHidden = basis != i}
        menus["feed"]!.superview?.isHidden = basis != 0
        menus["stock"]!.superview?.isHidden = isRoll
        optimize.isHidden=true;apply.isHidden=true;counts.stringValue=""
        menus["cuts"]!.superview?.isHidden = !isRoll
        rollLengths.isHidden=true
        apply.title="Set target patch count";apply.toolTip=nil
        minimumButton.superview?.isHidden=true
        rollStrip.isHidden=true
        for field in [markedSize,mediaSize,markedInches,mediaInches] {field.stringValue="—"}
        recipeTitle.stringValue="CLI recipe";command.stringValue="—";recipeWords=[];draftRecipe=true
        menus["packing"]!.isEnabled=dense;menus["stock"]!.isEnabled = !isRoll
        if (!plus && guide==0) || (!handScan && guide==1) {menus["guide"]!.selectItem(at:2);fields["span"]!.stringValue="260"}
        menus["guide"]!.menu?.autoenablesItems=false
        menus["guide"]!.item(at:1)?.title=plus ? "Freehand (no sensor ruler)":"Manual pass"
        menus["guide"]!.item(at:0)?.isEnabled=plus
        patchMinimum.isHidden = !plus
        patchMinimum.stringValue=String(format:"Minimum linked size  ·  %g × %g mm",20*plusMinimumScale,16*plusMinimumScale)
        patchMinimum.toolTip="Smallest size that satisfies this measurement setup using Argyll’s linked patch dimensions."
        menus["guide"]!.item(at:1)?.isEnabled=handScan
        if pick("guide")==2 {fields["span"]!.stringValue=plus ? "260":"Auto"}
        fields["span"]!.isEnabled=pick("guide") != 2
        for key in ["length","across"] {fields[key]!.isEnabled=plus}
        for (key,input) in inchFields {
            input.isEnabled=fields[key]!.isEnabled
            guard key != editedInches else {continue}
            input.stringValue=Double(value(key)).flatMap{$0.isFinite ? String(format:"%.5g",$0/25.4):nil} ?? ""
        }
        fields["seed"]!.isEnabled=pick("order")==1;curveName.isEnabled=pick("cal") != 0
        fields["dpi"]!.isEnabled=tif;menus["marginMode"]!.isEnabled=tif
        menus["compression"]!.isEnabled=tif;menus["dither"]!.isEnabled=pick("format")==1
        menus["alpha"]!.isEnabled=false;menus["alpha"]!.toolTip="RGB has three channels."
        for key in ["white","black","cmy"] {menus[key]!.isEnabled=false;menus[key]!.toolTip="Applies to non-RGB chart data."}
        menus["fallback"]!.isEnabled = !tif;menus["cups"]!.isEnabled = !tif
        func decimal(_ key:String, _ range:ClosedRange<Double>)throws->Double {
            guard let n=Double(value(key)),n.isFinite,range.contains(n) else {throw LayoutFailure("\(fields[key]?.accessibilityLabel() ?? key) · \(range.lowerBound.formatted())–\(range.upperBound.formatted())")};return n
        }
        func invalid(_ message:String){setPreviewLoading(false);if CommandLine.arguments.contains("--layout-proof"){FileHandle.standardError.write(Data(("Stage \(testStage) patch count [\(value("total"))]: "+message+"\n").utf8));exit(2)};proof=nil;paper.proof=nil;paper.needsDisplay=true;stats.stringValue=message;counts.stringValue="";pageLabel.stringValue="Layout preview";apply.isEnabled=false}
        do {
            let w=try decimal("width",30...2500),h=try decimal("height",30...3000),m=try decimal("margin",0...50)
            let enteredScale=try decimal("scale",0.25...4),gap=try decimal("gapScale",0.1...8)
            guard basis != 0 || (1...100000).contains(budget) else {throw LayoutFailure("Enter a patch count from 1 to 100,000.")}
            let sheets=Int(value("sheetLimit"))
            if basis==1 && !(1...100000).contains(sheets ?? 0) {throw LayoutFailure("Enter 1–100,000 whole sheets.")}
            let allowance=basis==2 ? try decimal("rollLimit",0.001...100000)*304.8:nil
            let needsMinimum=plus && enteredScale<plusMinimumScale
            let scale=needsMinimum ? plusMinimumScale:enteredScale
            let g=pick("guide"),span=g==2 ? h : try decimal("span",30...(g==0 ? 515:3000))
            if g==0 {xlTravel=span} else if g==1 {manualTravel=span}
            let across=pick("direction")==1, chartWidth=across ? h:w
            let height=min(across ? w:h,g==2 ? (across ? w:h):span)
            guard 2*m+10 < min(chartWidth,height) else {throw LayoutFailure("Margins leave no scan area.")}
            var flags=["-i"+instruments[pick("instrument")],"-a\(scale)","-A\(gap)"]
            if g != 2 {flags.append("-P")}
            if pick("clip")==1 {flags.append("-L")}
            if dense && pick("packing")==1 {flags.append("-h")}
            if pick("gap")>0 {flags.append(["","-c","-b","-n"][pick("gap")])}
            if pick("recognition")>0 {flags.append(pick("recognition")==1 ? "-s":"-S")}
            if pick("order")==2 { flags.append("-r") }
            if pick("order")==1 {
                guard let seed=Int(value("seed")),seed>=0,seed<=Int(Int32.max) else {throw LayoutFailure("Enter a nonnegative seed.")};flags.append("-R\(seed)")
            }
            let rowLabels=value("x").isEmpty ? ChartLabels.rows:value("x"),columnLabels=value("y").isEmpty ? ChartLabels.columns:value("y")
            if let clash=ChartLabels.clash(rows:rowLabels,columns:columnLabels) {throw LayoutFailure(clash)}
            flags += ["-x",rowLabels,"-y",columnLabels]
            var output=flags
            output += [(tif && pick("marginMode")==0 ? "-M":"-m")+String(m)]
            if pick("log")==0 {output.append("-v")}
            if tif {
                guard let dpi=Int(value("dpi")),(2...9600).contains(dpi) else {throw LayoutFailure("Resolution · 2–9,600 dpi")}
                output.append((pick("format")==0 ? "-T":"-t")+String(dpi))
                if pick("compression")==1 {output.append("-C")}
                if pick("format")==1 && pick("dither")==1 {output.append("-D")}
            } else {
                if pick("format")==3 {output.append("-e")}
                if pick("fallback")==1 {output.append("-f")}
                if pick("cups")==1 {output.append("-U")}
            }
            if !value("bits").isEmpty {
                guard let bits=Int(value("bits")),(1...16).contains(bits) else {throw LayoutFailure("Quantization · 1–16 bits")};output.append("-Q\(bits)")
            }
            if pick("cal") != 0 {
                guard let calURL else {throw LayoutFailure("Choose a calibration curve.")}
                // The curve goes only to the output command, so a file moved, deleted or left behind by an export would otherwise preview and fail at Generate.
                guard let folder=owner.curveFolder(),ProjectFolderExport.regularMember(calURL,in:folder) else {throw LayoutFailure("Calibration curve \(calURL.lastPathComponent) was not found in \(calURL.deletingLastPathComponent().path). Choose Curve… to relink it.")}
                output += [pick("cal")==1 ? "-K":"-I",calURL.path]
            }
            let arguments=output
            recipeTitle.stringValue="CLI recipe · calculating"
            recipeWords=["printtarg"]+arguments+["-p\(chartWidth)x\(height)","target"];displayRecipe()
            flags.append("-M\(m)")
            let request=ChartRequest(width:chartWidth,height:h,activeHeight:height,total:budget,requestedPage:nextPage,previewDPI:owner.previewDPI,sheets:basis==1 ? sheets:nil,rollMM:allowance,shorten:isRoll && pick("cuts")==0,across:across,patchMM:plus ? CGSize(width:16*scale,height:20*scale):nil,handScan:handScan,manualSpan:manualTravel,guidedSpan:plus ? xlTravel:3000,physicalWidth:w,flags:flags,samples:owner.patches.map(\.rgb))
            setPreviewLoading(true);stats.stringValue="Updating layout…";proof=nil;apply.isEnabled=false
            let job=DispatchWorkItem { [weak self] in
                let result=Result {try request.render()}
                DispatchQueue.main.async { [weak self] in
                    guard let self,self.generation==revision else{return}
                    self.setPreviewLoading(false)
                    switch result {
                    case .failure(let error): self.recipeWords=[];self.command.stringValue="—";self.recipeTitle.stringValue="CLI recipe";invalid(error.localizedDescription)
                    case .success(let result):
                        self.proof=result;self.paper.rollCut=self.isRoll;self.paper.media=NSSize(width:w,height:result.displayedLength);self.paper.activeHeight=result.chartHeight;self.paper.acrossFeed=across
                        let separate=request.shorten && result.pages>1 && result.lastLength<h
                        let basename=separate ? (result.page==result.pages ? "target-final":"target-full"):"target"
                        self.recipeTitle.stringValue=separate ? "CLI recipe · "+(result.page==result.pages ? "final cut":"full cuts"):"CLI recipe"
                        self.command.toolTip=separate ? "Each cut size uses its own TI1 patch list.":"Output command for this chart."
                        self.recipeWords=["printtarg"]+arguments+["-p\(result.chartWidth)x\(result.chartHeight)",basename]
                        self.exportFlags=arguments;self.exportSpan=height;self.generateButton.isEnabled = !needsMinimum && !self.exporting
                        // Told once this result has been applied in full, recipe included.
                        DispatchQueue.main.async {[weak self] in self?.generationChanged?()}
                        self.completedGuide=g
                        if needsMinimum {self.recipeTitle.stringValue="CLI recipe · minimum-size preview"}
                        self.draftRecipe=needsMinimum;self.displayRecipe()
                        self.paper.sample=result.sample;self.paper.patchMM=request.patchMM
                        self.paper.marks=result.marks;self.paper.proof=result.image;self.paper.needsDisplay=true
                        let markW=result.marks.width*result.chartWidth,markH=result.marks.height*result.chartHeight
                        let mw=across ? markH:markW,mh=across ? markW:markH
                        func dimensions(_ width:Double,_ height:Double)->String {
                            dimensionValue(width)+" × "+dimensionValue(height)
                        }
                        self.markedSize.stringValue=dimensions(mw,mh)
                        self.markedInches.stringValue=dimensions(mw/25.4,mh/25.4)
                        self.mediaName.stringValue=self.isRoll ? "Viewing cut \(result.page) of \(result.pages)":"Paper size"
                        self.mediaSize.stringValue=dimensions(w,result.displayedLength)
                        self.mediaInches.stringValue=dimensions(w/25.4,result.displayedLength/25.4)
                        self.rollStrip.cuts=result.pages;self.rollStrip.selected=result.page
                        self.rollStrip.standard=h;self.rollStrip.last=result.lastLength
                        self.rollStrip.isHidden = !self.isRoll;self.rollStrip.needsDisplay=true
                        self.rollStrip.toolTip="Roll length to scale · selected cut in accent color · saved length hatched"
                        self.rollStrip.setAccessibilityElement(true);self.rollStrip.setAccessibilityRole(.image)
                        self.rollStrip.setAccessibilityLabel("Roll plan, cut \(result.page) of \(result.pages), \(h-result.lastLength) millimeters saved")
                        let remaining=result.pages*result.perPage-result.total
                        let lastCount=result.total-(result.pages-1)*result.perPage
                        let partial=lastCount%result.lastRow
                        let extra=(result.lastRow-partial)%result.lastRow
                        let noun=self.isRoll ? "cut":"sheet"
                        self.pageLabel.stringValue="\(noun.capitalized) \(result.page) of \(result.pages)"
                        self.stats.stringValue="\(remaining) more patches before another \(noun)"
                        if result.lastLength<h {
                            self.stats.stringValue="\(result.lastCapacity-lastCount) slots free on final cut"
                        }
                        if basis != 0 {self.stats.stringValue="\(result.total) patch slots" + (result.total==100000 ? " · planner limit":"")}
                        if needsMinimum {
                            self.minimumButton.superview?.isHidden=false
                            self.proposedSize.stringValue=String(format:"Patch size   %g × %g → %g × %g mm",enteredScale*20,enteredScale*16,scale*20,scale*16)
                            let slots=basis==0 ? result.perPage:result.total
                            let unit=basis==0 ? "slots per full "+noun:"slots within allowance"
                            let comparison=self.rulerCapacity.map{"\($0) → "} ?? ""
                            self.stats.stringValue="Minimum-size preview   ·   "+comparison+"\(slots) "+unit
                        }
                        let last=result.page==result.pages
                        let pageCount=last ? lastCount:result.perPage
                        self.counts.stringValue="\(pageCount) of \(last ? result.lastCapacity:result.perPage) patches on this \(noun)   ·   \(last ? result.lastRow:result.perRow) per row"
                        if self.isRoll {
                            self.counts.stringValue += String(format:"   ·   %.2f ft total",(h*Double(result.pages-1)+result.lastLength)/304.8)
                        }
                        if let allowance {
                            let used=h*Double(result.pages-1)+result.lastLength
                            self.counts.stringValue=String(format:"%.2f of %g ft used    ·    %d cuts    ·    %d patches / row",used/304.8,allowance/304.8,result.pages,last ? result.lastRow:result.perRow)
                        }
                        self.rollLengths.isHidden = !self.isRoll
                        for (index,mm) in [h,result.lastLength,h-result.lastLength].enumerated() {
                            self.cutValues[index][0].stringValue=dimensionValue(mm/25.4)+" in"
                            self.cutValues[index][1].stringValue=dimensionValue(mm)+" mm"
                        }
                        let menu=self.optimize.menu!
                        while menu.numberOfItems>1 {menu.removeItem(at:1)}
                        var options=[("Drop partial row",result.total-partial),("Complete final row",result.total+extra),
                                     ("Fill final "+noun,result.total+result.lastCapacity-lastCount)]
                        if result.lastLength<h {
                            options.append(("Extend final cut to "+dimensionValue(h/25.4)+" in / "+dimensionValue(h)+" mm",result.total+remaining))
                        }
                        var seen=Set<Int>()
                        for (title,n) in options where n != result.total && (1...100000).contains(n) && seen.insert(n).inserted {
                            let delta=String(format:"%+d",n-result.total)
                            let item=menu.addItem(withTitle:"\(title) — \(n.formatted()) patches (\(delta))",action:#selector(self.suggest(_:)),keyEquivalent:"")
                            item.target=self;item.tag=n
                        }
                        self.optimize.isHidden = basis != 0 || needsMinimum || menu.numberOfItems==1
                        self.apply.isHidden = result.total==self.owner.totalBudget || needsMinimum
                        self.apply.isEnabled = !needsMinimum && result.total != self.owner.totalBudget && (self.owner.automaticReserves.state == .on || result.total>self.owner.reservedRepeats+self.owner.reservedValidation)
                        let patchCount=result.total.formatted()+" "+(result.total==1 ? "patch":"patches")
                        self.apply.title="Set target to "+patchCount
                        if needsMinimum {self.apply.toolTip="Apply the minimum patch size first."}
                        else if result.total==self.owner.totalBudget {self.apply.toolTip="Your target already has this patch count."}
                        else if self.owner.automaticReserves.state != .on && result.total<=self.owner.reservedRepeats+self.owner.reservedValidation {self.apply.toolTip="Leave at least one patch for profiling after validation and repeats."}
                        else {self.apply.toolTip="Use this many patch slots in Design patches."}
                        if self.infoPanel.isShown {self.updateInfo()}
                        if self.demoSwitch {
                            self.demoSwitch=false;self.menus["guide"]!.selectItem(at:1);self.choice(self.menus["guide"]!)
                        } else {self.verifyIfRequested()}
                    }
                }
            }
            pending=job;worker.asyncAfter(deadline:.now()+0.18,execute:job)
        } catch {command.stringValue="";invalid(error.localizedDescription)}
    }
    private var testStage=0,testSlotsBeforeSpacing=0
    private func verifyIfRequested(){
        guard let i=CommandLine.arguments.firstIndex(of:"--layout-proof"),i+1<CommandLine.arguments.count,let proof else{return}
        let base=URL(fileURLWithPath:CommandLine.arguments[i+1])
        precondition(progressPanel.isHidden)
        precondition(proof.perPage>=proof.perRow && proof.pages==(proof.total+proof.perPage-1)/proof.perPage)
        if testStage==0 {
            let host=shell
            window.layoutIfNeeded();window.displayIfNeeded()
            func edgePixels()->[Data] {
                let frame=paper.convert(paper.bounds,to:host)
                let probes=[NSPoint(x:frame.minX-8,y:frame.midY),NSPoint(x:frame.maxX+4,y:frame.midY),
                            NSPoint(x:frame.midX,y:frame.minY-8),NSPoint(x:frame.midX,y:frame.maxY+4)]
                return probes.map { point in
                    let area=NSRect(origin:point,size:NSSize(width:3,height:3))
                    let bitmap=host.bitmapImageRepForCachingDisplay(in:area)!
                    host.cacheDisplay(in:area,to:bitmap)
                    return bitmap.representation(using:.png,properties:[:])!
                }
            }
            let outside=edgePixels()
            paper.zoomBy(8,around:NSPoint(x:paper.bounds.midX,y:paper.bounds.midY))
            paper.pan(dx:-90,dy:40)
            window.displayIfNeeded()
            guard outside==edgePixels() else {
                FileHandle.standardError.write(Data("Panned sheet changed pixels outside the canvas.\n".utf8));exit(2)
            }
            paper.fitView()
            print("Verified all four canvas edges during zoom and pan.")
            func descendants(_ v:NSView)->[SettingInfoButton] {
                (v as? SettingInfoButton).map{[$0]} ?? v.subviews.flatMap(descendants)
            }
            if let text=SettingHelp.instructing {
                FileHandle.standardError.write(Data("Help text tells the reader which value to take: \(text)\n".utf8));exit(2)
            }
            let bitsHelp=SettingHelp.bits.guidance,levels=TargetEncoding(flags:["-T"]).distinctLevels.formatted(.number.locale(Locale(identifier:"en_US")))
            precondition(!bitsHelp.contains("as they were generated"),"Patch precision help drops 'as they were generated'")
            precondition(bitsHelp.contains("one of \(TargetEncoding(flags:["-t"]).distinctLevels) levels a channel in an 8-bit"),"Patch precision help gives an 8-bit TIFF's 256 levels")
            precondition(bitsHelp.contains("one of \(levels) in a 16-bit"),"Patch precision help gives a 16-bit TIFF's \(levels) levels")
            var checked=Set<SettingHelp>()
            for (i,grid) in grids.enumerated() {
                sections.selectedSegment=i;switchSection(sections);window.contentView?.layoutSubtreeIfNeeded()
                if i==1,let v=window.contentView?.superview,let b=v.bitmapImageRepForCachingDisplay(in:v.bounds) {
                    window.displayIfNeeded();v.cacheDisplay(in:v.bounds,to:b)
                    try! b.representation(using:.png,properties:[:])!.write(to:base.appendingPathComponent("layout-output.png"))
                }
                for button in descendants(grid) {
                    checked.insert(button.topic)
                    if !button.isHiddenOrHasHiddenAncestor {
                        button.scrollToVisible(button.bounds)
                        precondition(grid.bounds.maxX-button.convert(button.bounds,to:grid).maxX >= 20)
                        button.openHelp();precondition(button.helpIsVisible);button.openHelp()
                    }
                }
            }
            let required=Set(fields.keys).union(menus.keys).subtracting(Set(infoButtons.keys))
            precondition(required.isSubset(of:Set(checked.map(\.rawValue))) && checked.contains(.curve))
            for key in ["patch","span","length","across","direction"] {
                let button=infoButtons[key]!
                sections.selectedSegment=0;switchSection(sections)
                button.scrollToVisible(button.bounds);showInfo(button)
                precondition(infoPanel.isShown && infoTopic==key);infoPanel.close()
            }
            print("Verified contextual text and all five scan diagrams.")
            sections.selectedSegment=0;switchSection(sections)
        }
        if testStage==0 || testStage==1 {
            let key=testStage==0 ? "across":"length"
            precondition(proof.sample != nil && window.makeFirstResponder(fields[key]!))
            windowDidUpdate(Notification(name:NSWindow.didUpdateNotification,object:window))
            precondition(paper.focusAxis==nil)
            grids[0].arrangedSubviews.first?.scrollToVisible(grids[0].arrangedSubviews.first!.bounds)
        }
        window.displayIfNeeded()
        if testStage<2,let v=window.contentView?.superview,let b=v.bitmapImageRepForCachingDisplay(in:v.bounds){
            v.cacheDisplay(in:v.bounds,to:b);try! b.representation(using:.png,properties:[:])!.write(to:base.appendingPathComponent(testStage==0 ? "layout-sheet.png":"layout-roll.png"))
        }
        for key in (testStage==0 ? ["patch","length","across"] : testStage==3 ? ["span","direction"] : []) {
            sections.selectedSegment=0;switchSection(sections)
            precondition(!proof.passBoxes.isEmpty && proof.manualCount != nil)
            showInfo(infoButtons[key]!)
            let view=infoPanel.contentViewController!.view
            view.layoutSubtreeIfNeeded();view.displayIfNeeded()
            if let b=view.bitmapImageRepForCachingDisplay(in:view.bounds){
                view.cacheDisplay(in:view.bounds,to:b)
                try! b.representation(using:.png,properties:[:])!.write(to:base.appendingPathComponent(key+"-popover.png"))
            }
            infoPanel.close()
        }
        if testStage==0 {
            if CommandLine.arguments.contains("--target-io-proof") {fields["dpi"]!.stringValue="72"}
            testStage=1;menus["feed"]!.selectItem(at:1);choice(menus["feed"]!)
            fields["total"]!.stringValue="850";refresh()
            precondition(!progressPanel.isHidden && progressPanel.superview === paper)
        }
        else if testStage==1 {
            precondition(command.stringValue.hasSuffix("target-final"))
            if CommandLine.arguments.contains("--target-io-proof") {
                let expected=capturePreset()
                do {
                    try storePreset("Roll test")
                    precondition(presetMenu.title=="Roll test")
                    fields["margin"]!.stringValue="19";updatePresetLabel();precondition(presetMenu.title=="Save new preset…")
                    fields["margin"]!.stringValue=expected.fields["margin"]!;updatePresetLabel();precondition(presetMenu.title=="Roll test")
                    menus["format"]!.selectItem(at:3);fields["margin"]!.stringValue="20";manualTravel=123
                    owner.grayInput.stringValue="5";owner.applyBudget()
                    loadPreset(presetMenu.itemArray.last(where:{$0.title=="Roll test"})!)
                    precondition(presetMenu.title=="Roll test","A loaded preset stays ticked: \(presetMenu.title)")
                    let restored=capturePreset()
                    precondition(restored.fields==expected.fields && restored.menus==expected.menus && restored.manualSpan==expected.manualSpan)
                    precondition(expected.gray==0,"Roll test is saved with no gray steps: \(String(describing:expected.gray))")
                    precondition(restored.gray==expected.gray,"A loaded preset restores its gray count, not the 5 on screen: \(String(describing:restored.gray))")
                    precondition(owner.grayInput.integerValue==0,"Gray steps shows the preset's 0 after loading: \(owner.grayInput.stringValue)")
                    // A preset saved before Gray steps existed generates what each source made then.
                    owner.grayCounts=[5,6]
                    restoreLayout(TargetPreset(fields:expected.fields,menus:expected.menus,rulerSpan:expected.rulerSpan,manualSpan:expected.manualSpan,calibration:expected.calibration,plannerTotal:expected.plannerTotal,validation:expected.validation,repeats:expected.repeats,boundary:expected.boundary),name:nil)
                    precondition(owner.grayCounts[0]==0,"A full-spread preset with no gray count restores 0: \(owner.grayCounts)")
                    var plannerMenus=expected.menus;plannerMenus["source"]=1
                    restoreLayout(TargetPreset(fields:expected.fields,menus:plannerMenus,rulerSpan:expected.rulerSpan,manualSpan:expected.manualSpan,calibration:expected.calibration,plannerTotal:expected.plannerTotal,validation:expected.validation,repeats:expected.repeats,boundary:expected.boundary),name:nil)
                    precondition(owner.grayCounts[1]==4,"A planner preset with no gray count restores 4: \(owner.grayCounts)")
                    loadPreset(presetMenu.itemArray.last(where:{$0.title=="Roll test"})!)
                    precondition(presetMenu.title=="Roll test","Roll test is loaded again before the export checks: \(presetMenu.title)")
                    let job=exportJob(proof)
                    let dest=base.appendingPathComponent("argyll-export")
                    try job.write(to:dest)
                    let snapshot=try JSONDecoder().decode([String:String].self,from:Data(contentsOf:dest.appendingPathComponent("print-condition.json")))
                    precondition(snapshot==["printerModel":"Test printer"])
                    do {try job.write(to:dest);preconditionFailure("Duplicate destination was overwritten")} catch {}
                    let rows=try String(contentsOf:dest.appendingPathComponent("patch-roles.csv"),encoding:.utf8).split(separator:"\n")
                    precondition(rows.count==job.total+1 && rows.last!.hasSuffix("target-final"))
                    owner.patchSource.selectedSegment=1
                    owner.automaticReserves.state = .off;owner.repeatInput.stringValue="3";owner.validationInput.stringValue="5";owner.reserveModeChanged()
                    try exportJob(proof).write(to:base.appendingPathComponent("planner-export"))
                    // The planner's four white and four black patches are printed as build rows of the chart they sit in.
                    let plannerFolder=base.appendingPathComponent("planner-export")
                    let manifest=Set(try String(contentsOf:plannerFolder.appendingPathComponent("patch-roles.csv"),encoding:.utf8).split(separator:"\n").map(String.init))
                    var whites=[String](),blacks=[String]()
                    for ti2 in try FileManager.default.contentsOfDirectory(at:plannerFolder,includingPropertiesForKeys:nil) where ti2.pathExtension=="ti2" {
                        guard let chart=try WorkTable.read(ti2).first,let device=chart.indices(rgbFields),let id=chart.fields.firstIndex(of:"SAMPLE_ID") else{preconditionFailure("A planner export's TI2 holds sample IDs and RGB recipes")}
                        let name=ti2.deletingPathExtension().lastPathComponent
                        for row in chart.rows {
                            guard let rgb=chart.values(row,device),manifest.contains("\(row[id]),build,\(name)") else{continue}
                            if rgb.allSatisfy({$0==100}) {whites.append(name+" "+row[id])} else if rgb.allSatisfy({$0==0}) {blacks.append(name+" "+row[id])}
                        }
                    }
                    precondition(whites.count==4,"A planner chart prints four white build patches: \(whites)")
                    precondition(blacks.count==4,"A planner chart prints four black build patches: \(blacks)")
                    owner.validationInput.stringValue="0";owner.repeatInput.stringValue="0";owner.applyBudget()
                    owner.patchSource.selectedSegment=0
                    // Gray steps reach targen: a full spread asked for five holds the three levels between white and black.
                    owner.refresh();owner.grayInput.stringValue="5";owner.applyBudget()
                    let grayFolder=base.appendingPathComponent("gray-export")
                    try exportJob(proof).write(to:grayFolder)
                    // A chart cut into pieces has a TI2 for each cut size; the gray patches may lie in any of them.
                    var levels=Set<Int>()
                    for ti2 in try FileManager.default.contentsOfDirectory(at:grayFolder,includingPropertiesForKeys:nil) where ti2.pathExtension=="ti2" {
                        guard let chart=try WorkTable.read(ti2).first,let device=chart.indices(rgbFields) else{preconditionFailure("A gray export's TI2 holds RGB recipes")}
                        levels.formUnion(chart.rows.compactMap{chart.values($0,device)}.filter{$0[0]==$0[1] && $0[1]==$0[2]}.map{Int($0[0].rounded())})
                    }
                    precondition(levels.isSuperset(of:[0,25,50,75,100]),"Five gray steps print 0, 25, 50, 75 and 100 %: \(levels.sorted())")
                    owner.grayInput.stringValue="0";owner.applyBudget()
                    print("Verified preset restoration, both RGB generators, shortened roll output and overwrite protection.")
                } catch {FileHandle.standardError.write(Data((error.localizedDescription+"\n").utf8));exit(2)}
            }
            precondition(isRoll && proof.pages>1 && proof.lastLength<515 && proof.lastCapacity>=850-proof.perPage)
            print("850 patches: \(proof.pages) cuts; final \(proof.lastLength) mm; saved \(515-proof.lastLength) mm")
            testStage=10;menus["cuts"]!.selectItem(at:1);choice(menus["cuts"]!)
        }
        else if testStage==10 {
            precondition(proof.lastLength==515 && proof.lastCapacity==proof.perPage)
            testStage=2;menus["cuts"]!.selectItem(at:0)
            let expected=proof.pages*proof.perPage
            let item=optimize.menu!.items.first { $0.tag==expected }!
            suggest(item);precondition(budget==expected)
        }
        else if testStage==2 {precondition(budget%proof.perPage==0);testStage=3;menus["guide"]!.selectItem(at:1);choice(menus["guide"]!);menus["direction"]!.selectItem(at:1);choice(menus["direction"]!)}
        else if testStage==3 {
            precondition(paper.acrossFeed && paper.activeHeight>515 && proof.manualCount!>proof.guidedCount!)
            print("Wide roll across feed: \(proof.guidedCount!) guided, \(proof.manualCount!) manual")
            testStage=4
            for i in [1,0] {
                sections.selectedSegment=i;switchSection(sections)
                precondition(tabs.selectedTabViewItem === tabs.tabViewItem(at:i))
            }
            for key in ["width","height","margin","span","length","across"] {
                sections.selectedSegment=0;switchSection(sections)
                let mm=fields[key]!,inch=inchFields[key]!
                guard let pair=mm.superview as? PairedDimensionField else {preconditionFailure("Missing paired bezel")}
                precondition(inch.superview === pair && inch.frame.maxX <= mm.frame.minX)
                for input in [mm,inch] {
                    precondition(window.makeFirstResponder(input) && input.currentEditor() != nil)
                    windowDidUpdate(Notification(name:NSWindow.didUpdateNotification,object:window))
                    precondition(recipeFocus==key)
                    precondition(paper.focusAxis==nil)
                    var highlighted=false
                    let text=command.attributedStringValue
                    text.enumerateAttribute(.backgroundColor,in:NSRange(location:0,length:text.length)){value,_,_ in if value != nil {highlighted=true}}
                    precondition(highlighted)
                }
            }
            func edit(_ field:NSTextField,_ text:String) {
                field.stringValue=text
                controlTextDidChange(Notification(name:NSControl.textDidChangeNotification,object:field))
            }
            edit(inchFields["width"]!,"36.00")
            precondition(value("width")=="914.4" && inchFields["width"]!.stringValue=="36.00")
            edit(fields["margin"]!,"6.35");precondition(inchFields["margin"]!.stringValue=="0.25")
            edit(inchFields["length"]!,"1");precondition(value("length")=="25.4" && abs(fields["across"]!.doubleValue-20.32)<0.000001)
        } else if testStage==4 {
            precondition(paper.media.width==914.4)
            testStage=5;menus["instrument"]!.selectItem(at:1);choice(menus["instrument"]!)
        } else if testStage==5 {
            precondition(proof.manualCount != nil && proof.guidedCount != nil && !proof.passBoxes.isEmpty)
            testStage=6;menus["instrument"]!.selectItem(at:6);choice(menus["instrument"]!)
        } else if testStage==6 {
            precondition(proof.manualCount==nil && !menus["guide"]!.item(at:1)!.isEnabled && pick("guide")==2)
            testStage=7;menus["basis"]!.selectItem(at:1);choice(menus["basis"]!)
        } else if testStage==7 {
            precondition(!isRoll && proof.pages==2 && proof.total==2*proof.perPage)
            testStage=8;fields["rollLimit"]!.stringValue="4";menus["basis"]!.selectItem(at:2);choice(menus["basis"]!)
        } else if testStage==8 {
            let used=Double(proof.pages-1)*515+proof.lastLength
            precondition(isRoll && used<=4*304.8 && proof.pages==3)
            if let v=window.contentView?.superview,let b=v.bitmapImageRepForCachingDisplay(in:v.bounds){
                v.cacheDisplay(in:v.bounds,to:b);try! b.representation(using:.png,properties:[:])!.write(to:base.appendingPathComponent("roll-allowance.png"))
            }
            testStage=9;menus["cuts"]!.selectItem(at:1);choice(menus["cuts"]!)
        } else if testStage==9 {
            precondition(proof.pages==2 && proof.lastLength==515)
            testStage=11
            menus["basis"]!.selectItem(at:1);choice(menus["basis"]!)
            menus["instrument"]!.selectItem(at:0);choice(menus["instrument"]!)
            menus["guide"]!.selectItem(at:0);choice(menus["guide"]!)
            menus["direction"]!.selectItem(at:0);choice(menus["direction"]!)
            menus["gap"]!.selectItem(at:1);choice(menus["gap"]!)
        } else if testStage==11 {
            testSlotsBeforeSpacing=proof.total;testStage=12
            fields["gapScale"]!.stringValue="4";refresh()
        } else if testStage==12 {
            precondition(proof.pages==2 && proof.total<testSlotsBeforeSpacing)
            let spacingField=fields["gapScale"]!
            window.makeKeyAndOrderFront(nil);window.makeFirstResponder(spacingField)
            spacingField.scrollToVisible(spacingField.bounds);window.displayIfNeeded()
            if let v=window.contentView?.superview,let b=v.bitmapImageRepForCachingDisplay(in:v.bounds) {
                v.cacheDisplay(in:v.bounds,to:b)
                try! b.representation(using:.png,properties:[:])!.write(to:base.appendingPathComponent("setup-spacing.png"))
            }
            print("Two-sheet allowance: spacer scale 1 → 4 changed capacity from \(testSlotsBeforeSpacing) to \(proof.total) slots.")
            menus["condition"]!.selectItem(at:1)
            fields["gapScale"]!.stringValue="1";testStage=13;applyMinimum()
        } else if testStage==13 {
            precondition(!draftRecipe && value("length")=="20")
            menus["guide"]!.selectItem(at:1);testStage=14;choice(menus["guide"]!)
        } else if testStage==14 {
            precondition(draftRecipe && !copy.isEnabled && value("length")=="20" && proof.pages==2 && proof.total<rulerCapacity!)
            print("M3 guided → freehand on two sheets: \(rulerCapacity!) → \(proof.total) slots.")
            window.displayIfNeeded()
            if let v=window.contentView?.superview,let b=v.bitmapImageRepForCachingDisplay(in:v.bounds) {
                v.cacheDisplay(in:v.bounds,to:b)
                try! b.representation(using:.png,properties:[:])!.write(to:base.appendingPathComponent("freehand-minimum.png"))
            }
            testStage=15;testSlotsBeforeSpacing=proof.total;applyMinimum()
        } else {
            precondition(!draftRecipe && copy.isEnabled && value("across")=="17.6" && value("length")=="22" && proof.total==testSlotsBeforeSpacing && proof.pages==2)
            let dpi=owner.previewDPI
            let pixels=proof.image.representations[0].pixelsWide
            precondition(abs(Double(pixels)-proof.chartWidth*Double(dpi)/25.4)<2)
            if testStage<17 {
                testStage+=1;owner.verifyQuality(testStage==16 ? 90:150);return
            }
            print("Verified 45, 90 and 150 dpi TIFFs with identical capacity.")
            NSApp.terminate(nil)
        }
    }
}

private enum SettingHelp:String,CaseIterable {
    case printerModel,paperName,paperSide,baseMedium,qualitySetting,printerUnit,inkSet,printerCalibration,firmware,driverVersion,inkUsage,inkBehavior,printApp,printDirection,colorBypass
    case source,basis,sheetLimit,rollLimit,instrument,feed,cuts,stock,width,height,margin,guide,span,direction,patch,length,across,scale,total
    case condition,gap,gapScale,packing,clip,order,seed,recognition,x,y,cal,curve
    case format,dpi,marginMode,compression,dither,bits,alpha,fallback,white,black,cmy,cups,log
    case validation,repeats,gray,boundary,baseline,printedAt,view,slice,percentile,validate
    case profilePanes,profileNavigation,profileWarning,profileFigures,profileAgainst,profileNeutral,profileSlice,profileReference,profileLook,profileReadings

    var guidance:String {
        switch self {
        case .printerModel:return "The printer’s model, as the printer driver shows it. A profile describes one printer and paper combination, and this names the printer."
        case .paperName:return "The paper’s manufacturer and exact product name. Papers that look alike take ink differently, so the name is what identifies the same stock later."
        case .paperSide:return "The side that receives the ink. Some papers carry a different coating on each side, and a profile describes only the side its chart was printed on."
        case .baseMedium:return "The media name selected in the driver or print application. It sets how much ink the printer lays down, so a profile holds only for the media setting its chart was printed with. A custom preset can be built on a different base medium; the two names together identify it."
        case .qualitySetting:return "The print quality used for the chart and for later prints. Quality can change how much color reaches the paper, so a profile holds for the quality its chart was printed at."
        case .printerUnit:return "A stable unit name or asset ID tells apart printers of the same model, which can print differently."
        case .inkSet:return "The inks installed when the chart is printed, with the ink brand where it is not the printer maker’s. A different ink set prints different colors from the same values."
        case .printerCalibration:return "The printer’s calibration state, or the date it was last verified. A profile describes the printer as it stood when the chart was printed. A blank field records that it was not checked."
        case .firmware:return "The firmware version from the printer’s information screen. Firmware can change how a printer lays down ink, and the version dates the profile."
        case .driverVersion:return "The driver and media database versions the printing application uses. An update to either can change what a media setting does."
        case .inkUsage:return "The Ink Usage setting of the selected media definition, where the printer has one. It limits how much ink goes down, which changes the printed color."
        case .inkBehavior:return "Which black inks are enabled, and the Chroma Optimizer or clear-coat setting, where the printer exposes them. Each changes the printed result, so a profile holds for the settings its chart was printed with."
        case .printApp:return "The application and version that sends the target to the printer. Applications differ in how they scale and color-manage a file."
        case .printDirection:return "The direction or pass setting, where the printing application offers one apart from quality. Passes in one direction and in both can lay ink down differently."
        case .colorBypass:return "How color correction is turned off when the chart is printed. A chart has to reach the printer unconverted, and the exact setting names from the application and driver let the same path be set again."
        case .source: return "Argyll full spread generates fresh RGB colors for a printer profile. Moving the boundary slider switches to Planner RGB colors, and the target is then generated from your mix. Argyll can be selected again here. Both reserve your validation patches and repeats. \(Explorer.placeholderColors)"
        case .basis: return "Patch count fixes how many colors are measured, and the preview shows how much paper they need. Sheet allowance and Roll allowance fix the amount of paper instead, and show how many patches fit on it."
        case .sheetLimit: return "The number of sheets available for this target. With it fixed, the preview shows how many readings those sheets hold at each patch size."
        case .rollLimit: return "The length of roll paper available, in feet. With Shorten to fit, the last piece can be shorter than the others. Equal cuts uses only full-length pieces."
        case .instrument: return "The reader you’ll use on the printed chart. Each model needs a particular patch size and may need gaps or printed marks to find each color. Changing the reader can change how many sheets you need."
        case .feed: return "Sheets prints separate pages. Roll prints one continuous length of paper, cut into pieces of a length you set."
        case .cuts: return "Shorten to fit stops the final cut after the last rows of patches, which saves paper. Equal cuts makes every piece the same length, which suits handling or trimming them together."
        case .stock: return "The size and orientation of the sheets you’ll print on. Custom takes the width and length of a sheet you’ve trimmed yourself."
        case .width: return "The full width of the sheet or roll, blank edges included. A 24-inch roll is 24 in the inch field. The preview shows how much of that width the chart uses."
        case .height: return "For a sheet, its full length. For a roll, the length of a normal cut. A longer cut holds more rows. A shorter one is easier to lay flat and reach across while measuring."
        case .margin: return "This is the strip of blank paper around the chart. A printer cannot print to the very edge of the paper, so a mark inside the printer’s own margin is lost. A smaller margin makes room for more patches. A larger one keeps every mark clear of the edge."
        case .guide: return "What guides the reader during each pass. XL sensor ruler is the ruler of the i1Pro 3 Plus, and it applies even when the ruler is moved between rows. Freehand is for a reader that travels with no guide. Argyll holder uses the usual row length for the selected instrument."
        case .span: return "How far the reader can travel in one smooth pass, with room to start and stop. A longer pass may fit more patches in a row. The diagram shows where the pass begins and ends."
        case .direction: return "One numbered row runs across its lettered columns. Along feed puts the row in the direction paper leaves the printer. Across feed turns the row sideways. The direction decides which way you reach while moving the reader."
        case .patch: return "A patch is one block of color that the reader measures. The size first shown is the reader’s suggested size. Larger patches are easier to follow by hand, and fewer fit on a sheet. On the i1Pro 3 Plus, changing one dimension also changes the other."
        case .length: return "The distance through one patch along the arrow, the way the reader travels. A longer patch gives the reader more travel over each color, and fewer patches fit in a row."
        case .across: return "Across scan measures the width of one patch from one side of the row to the other. A wider patch gives you more room to move the reader without drifting into the next row."
        case .scale: return "A multiplier on the reader’s usual patch size. At 1 the size is unchanged. At 1.1 the dimensions that your instrument scales are 10% larger, which gives the reader more room and fits fewer patches. The preview shows how this changes spacing and the number of patches that fit."
        case .total: return "The total number of patches printed and measured, with the colors used to check the finished profile and any repeat readings counted in. With 500 patches, 50 checks and 10 repeats leave 440 to build the profile. More patches describe the printer more finely and take more paper and reading time."
        case .condition: return "The layout uses the same patch geometry for M0, M1 and M2. M3 uses a polarizing filter and can need longer patches on an i1Pro 3 Plus used freehand. The instrument mode for a scan is chosen later in Measure & review."
        case .gap: return "The thin bands between patches help the reader tell where one color ends and the next begins. Instrument default prints the spacers ArgyllCMS lays out for the selected reader. Black and white prints every spacer in one of those two, for a reading setup that calls for it. With no spacers more patches fit, and the reader has only the change of color to find each boundary."
        case .gapScale: return "A multiplier on the usual spacer length. At 1 the length is unchanged. Wider spacers make each boundary easier for the reader to find, which matters when it merges or misses patches. They take up some of the room available for colors."
        case .packing: return "Standard lays rectangular patches in straight rows. SpectroScan can fit hexagonal patches together, and ColorMunki can stagger narrower rows. These layouts fit more patches on the paper and ask more of the reader’s ability to follow them."
        case .clip: return "Reserve border leaves blank paper under the holder’s clip, for a clip that grips the edge of the sheet. Suppress border prints there, which makes room for another row when that edge stays clear."
        case .order: return "Randomized mixes the colors so the reader can tell neighboring patches apart. Fixed seed gives the same shuffle again. Input order keeps the sequence, which matters for a row that runs from light to dark. With Input order, chartread does not recognize a row read in reverse and does not warn about a wrong row."
        case .seed: return "A shuffle number. The same number with the same colors and layout repeats their positions. A different number gives a different arrangement."
        case .recognition: return "None prints no recognition marks, which a handheld reader measuring rows does not need. The other choices print the map that identifies patches in a scanned image of the chart. The orientation strip also shows which way the page faces. Compact leaves it out, for a scan whose orientation is already known."
        case .x: return "Blank numbers the rows 1, 2, 3 and so on. Each number identifies one pass of the reader. A custom Argyll labeling pattern gives the rows other names, for another program that needs them."
        case .y: return "Blank letters the columns A, B, C and so on. For example, 2C is the third patch in row 2. A custom Argyll labeling pattern gives the columns other names, for another program that expects them."
        case .cal: return "None prints the patch colors as they are. A calibration file holds color adjustments for this printer and paper. Apply & embed adjusts the patch colors and saves the adjustment with the target. Embed only saves it without adjusting, for printing software that applies that same adjustment itself."
        case .curve: return "The .cal file that contains the color adjustments for this printer and paper. Calibration built into the printer is not a file and takes none here."
        case .format: return "The file type has to be one your printing app can print at actual size with color correction turned off. 16-bit TIFF holds finer steps of each color than 8-bit TIFF, and not every app opens it. PostScript and EPS are for printing systems that call for one of those formats."
        case .dpi: return "This is the number of pixels per inch in the TIFF you print. More pixels give small letters and marks finer edges and make the file larger. Settings → Preview quality sets how much detail you see on screen."
        case .marginMode: return "With Include, the blank borders are saved with the chart, which makes it easier to position on a full sheet. With Crop, they are removed from the file, for setting the chart’s position in your printing app."
        case .compression: return "Lossless makes a smaller TIFF with exactly the same patch colors. None writes it uncompressed, for a printing app that has trouble opening a compressed TIFF."
        case .dither: return "In an 8-bit TIFF, some requested shades fall between two available values. Off rounds each patch to one value, so the patch is solid and uniform. Dithering mixes tiny dots of those two values to approximate the shade, and how those dots print depends on the printing workflow."
        case .bits: return "Automatic records each value as the chosen file holds it: one of 256 levels a channel in an 8-bit TIFF without dithering, one of 65,536 in a 16-bit or dithered 8-bit TIFF, and the generated value in PostScript and EPS. Some printing software rounds color values to a particular number of steps. For example, an 8-bit system allows 256 levels each for red, green and blue. At 8, each patch is rounded to the nearest available level, and those values are recorded for comparison with your readings."
        case .alpha: return "An RGB target has three color channels, and this setting does not change it. For TIFF files with more than four channels, it tells other software how to interpret the extra channels."
        case .fallback: return "Some PostScript files name individual inks. Color adds a substitute color for software that cannot recognize those inks to display. An RGB printer target is unchanged by this setting."
        case .white: return "This applies to special charts that use only a white channel, and does not change an RGB target. DeviceGray describes that channel as gray levels. The other formats are for printing software that asks for them."
        case .black: return "This applies to a chart made entirely for a single black channel, and does not change an RGB target, even one that contains black patches. It sets how that ink is described to printing software."
        case .cmy: return "This applies to charts sent directly as cyan, magenta and yellow values, and does not change an RGB target. It sets how those three inks are described to printing software."
        case .cups: return "This asks the CUPS printing system to turn off color correction for a PostScript or EPS chart. The request works only where the system supports it, so the actual print settings still decide what is printed. Suppress leaves the request out, for printing software that requires that."
        case .log: return "On records details such as rows per page and the number of pages needed, which can help explain an unexpected layout. Off gives less text from the command."
        case .validation: return "A reserved patch is printed with the characterization chart and held out of the usual build. It checks how the profile predicts another color on that print. At zero, only printed repeats are reserved. With both reserves at zero, every patch goes into the fit. Validate can generate a chart for a separate print run."
        case .repeats: return "Each repeat buys one extra printed copy of a build color. Measuring both copies shows how closely they agree. One pair gives a quick check on a small chart. More pairs show variation across paper with a variable texture or coating, in different areas of a sheet or across roll cuts. Differences can also come from printing or reading. Rereading the same spot costs no extra patch."
        case .gray: return "Equal amounts of red, green and blue sample the printer’s gray axis. With Argyll full spread, the first two steps are the endpoints. Each further step adds a gray between them, up to the build budget. With Planner RGB colors, this count covers only intermediate grays. The planner also reserves up to four white and four black patches. On a build smaller than eight patches it fills the white slots first."
        case .boundary: return "A higher setting tests more colors with at least one RGB channel at its lowest or highest value. With a fixed patch count, that leaves fewer places for colors between those limits. A patch selected on the sheet shows its position in the cube as the slider moves."
        case .baseline: return "Saving the current patch counts fixes a point to compare another mix with. The numbers beside each group then show how many patches you’ve added or taken away since you saved it."
        case .printedAt: return "The time the sheet came off the printer. The field starts at the time the form opened. An inkjet print goes on changing for a while as the ink dries and settles, so a patch can measure differently soon after printing and later. How long that takes depends on the ink, the paper and the room."
        case .view: return "In the example plot, selecting a patch compares two calculated colors so you can practise reading the graph. Drag to rotate, pinch to zoom, and use two fingers or the right mouse button to pan. Fit recenters the plot. For a printed sheet, Compare with Readings opens measured and predicted values in Profiles."
        case .slice: return "The lightness the slice is taken at. Toward the dark end it shows shadow colors and toward the light end highlights, so patches of similar brightness are compared together."
        case .validate:return "For each measured patch, Validate sends its printer RGB through the profile’s absolute colorimetric transform in ColorSync. It compares the predicted Lab color with the reading and reports the difference as ΔE00. For spectral readings, it calculates Lab for the profile’s light and observer. These are named above the results.\n\nBuild fit describes observations used to build the revision. Characterization-chart holdout describes observations printed with that chart and left out of the fit. Independent check identifies qualifying patches from a separate print run under the same condition. A separate print with no known fitting data is labeled Separate print · fit ancestry unknown.\n\nThis check reads the profile from RGB to Lab. The reverse tables used when sending colors to the printer need a different test."
        case .profilePanes:return "Each pane predicts how its profile would render the image.\n\nRelative colorimetric relates colors to the paper white. For colors outside the printable range, the result depends on the profile’s mapping. Perceptual can shift in-range colors as well to preserve relationships across the image.\n\nBlack point compensation maps the source shadow range to the destination black point. It can preserve detail on papers with a lighter black.\n\nSimulate Paper shows the profile’s paper white and black in the preview. It changes only the display.\n\nSide by side shows both panes. Split has a movable divider. Overlay superimposes B on A. Swap A and B exchanges the two panes with their settings."
        case .profileNavigation:return "Drag a pane to pan it, and use its slider to zoom. While the lock between the sliders is closed, both panes zoom and pan together. Open it to look at different details; close it again to bring both to the pane you last moved.\n\nPoint at the image to read that color as L* a* b*: as the image holds it, as A prints it, as B prints it, and the difference between the two prints in ΔE*ab, the straight-line distance in L*a*b*. The pointer reads the preview, at most 1,600 pixels on its long side. In a pin, Original samples one source pixel. Preview A and Preview B sample the rendered previews. On a fine edge these can differ. Inspect Transition… computes predictions from the original pixels.\n\nOption-click to pin a color. Pins are numbered and listed in the inspector, and Inspect Transition… in the Proof menu compares how each profile handles the steps between them.\n\nWith Line or Area chosen beside the Proof menu, Option-drag marks a line or a rectangle. A line is sampled at the number of evenly spaced places beside the choice, both ends included; an area at the centers of a grid with that number of places on each side. Inspect Transition… reads these samples with the pins. The inspector lists each mark, and a Control-click on one removes it alone. Remove Pins and Marks clears them all."
        case .profileWarning:return "Marks the colors in the image that change on a round trip through a profile. Each color is sent through the profile colorimetrically, as a Relative print sends it, and back, and is marked when it returns further from where it started than the threshold, in ΔE*ab. The color the profile's table returns is not always the closest printable color, so a color near the gamut's edge can be marked.\n\nFlat paints every marked color the same solid color, so you see where the problem is.\n\nGraded paints faintly just past the threshold and more strongly the further out a color is, so you see how bad it is. A near miss that will print almost unchanged looks different from a color that will change a lot.\n\nA higher threshold leaves small misses unmarked. A difference of 1 ΔE*ab is barely visible side by side; 3 is small but visible. At 1 and 2 a profile's own table error marks some colors it can print. Click the color well to pick a marking color that stands out from your image."
        case .profileFigures:return "Paper white and Device black are the paper's bare white and the device’s black end, as L* a* b*: RGB at 100 % and at 0 % through the profile, or for CMYK no ink and black ink alone, absolute colorimetric, D50. A lower black L* means deeper blacks. The white's a* and b* show the paper's tint.\n\nGamut volume is the size of the range of colors the profile can print, in cubic L*a*b* units: the area the profile reaches at each whole step of L*, added up. Each step's area is its convex outline, so a dent in the surface counts as filled; Covers and Outside use the same outlines. For a CMYK profile every ink combination in the profile counts, each ink from none to full, including combinations a press's total-ink or black-ink limit would leave out. Other tools measure volume in other ways, so their figures are not comparable with this one. A larger number is not always a visible difference; the shape of the range matters more.\n\nMeasurements is what the profile was built from, when the profile stores it. Fit ΔE00 is how closely the profile reproduces those same measurements: the median, the value 95% of patches stay within, and the worst patch. A good fit shows the profile follows its data. It is not a test of print accuracy, which needs patches the profile has not seen; the Readings view checks those.\n\nTransform error gives the share of preview pixels exceeding the selected round-trip ΔE*ab threshold."
        case .profileAgainst:return "Shared gamut is how much of each profile's range the other can also print.\n\nImage ΔE*ab compares the two panes' prints of the proofed image, pixel by pixel of the picture on screen: the average difference, the value 95% of the image stays within, and the largest. These are differences between two predictions, each measured relative to its own paper white, so a difference between the papers themselves is not in them; the Paper white rows show that. A difference of 1 ΔE*ab is barely visible side by side; 3 is small but visible. The largest value tells you how different the most affected color is."
        case .profileNeutral:return "Each chart follows the profile from black to white, relative to paper white: for RGB and gray profiles along equal amounts of every channel, for CMYK along black ink alone from full to none.\n\nL* shows how lightness rises. A smooth curve with no flat stretch at either end means shadow and highlight steps stay separate. The thin straight line is only a guide.\n\na* and b* show tint along the way; a neutral gray stays on zero. Positive a* is red and negative green; positive b* is yellow and negative blue. Wiggles of a unit or two are normal. A steady drift of several units shows that this device ramp is not neutral on its paper. That is the device’s own response: printing through the profile corrects for it, and a print sent as device values without the profile shows it.\n\nA is drawn solid and B dashed."
        case .profileSlice:return "The plot shows the colors each profile can print at one lightness. The slider steps from shadows (low L*) to highlights (high L*). Many papers lose most of their range in the darks, which a single middle slice does not show."
        case .profileReference:return "The color space the profiles are measured against, such as sRGB or Adobe RGB (1998). The inspector then says how much of that space each profile covers and how much of the profile lies outside it, and the 3D view draws it as one more solid."
        case .profileLook:return "Style draws a gamut as a surface, a wireframe or both. Opacity lets one solid show through another.\n\nColor: True paints each part in its own color. Single uses one color you pick, which is easier to tell apart when comparing. Difference, available once a reference color space is chosen, paints orange where the profile falls short of the reference and blue where it exceeds it. Both spaces use the same convex outlines as Gamut volume. These outlines fill dents in the surfaces. Identical spaces appear neutral throughout."
        case .profileReadings:return "Readings compares a patch’s measured color with the color the profile predicts for the same device values. A larger ΔE00 means a larger difference.\n\nReadings → Choose Readings… selects the measurements. The Record Source for A… command identifies the print. Each group has its own statistics. Build fit describes agreement with the fitting data. A characterization-chart holdout checks another observation on that print. An independent check requires a separate print run under the same condition and a known relationship to the fit.\n\nThe table starts with the largest error. Selecting a row shows its chart position and measured and predicted values below the table."
        case .percentile:return "95% of the checked patches have an error at or below this value. The highest-error patches, selected, show whether they cluster in one strip or color region. Repeat variation is the largest ΔE00 to another reading of the same recipe."
        }
    }

    /// Where Help > Lightpress Printer Profiler Concepts lists a topic: the page it explains, and the name that page gives it.
    var listing:(page:String,heading:String) {
        let setup="Printer setup",design="Design patches",layout="Target layout",validate="Validate",profiles="Profiles"
        switch self {
        case .printerModel:return (setup,"Printer model")
        case .paperName:return (setup,"Paper")
        case .paperSide:return (setup,"Printable side")
        case .baseMedium:return (setup,"Media setting")
        case .qualitySetting:return (setup,"Print quality")
        case .printerUnit:return (setup,"Printer unit")
        case .inkSet:return (setup,"Ink set")
        case .printerCalibration:return (setup,"Calibration")
        case .firmware:return (setup,"Firmware")
        case .driverVersion:return (setup,"Driver / media database")
        case .inkUsage:return (setup,"Ink Usage")
        case .inkBehavior:return (setup,"Black ink / clear coat")
        case .printApp:return (setup,"Application / version")
        case .printDirection:return (setup,"Print direction")
        case .colorBypass:return (setup,"Color correction")
        case .total:return (design,"Patch budget")
        case .source:return (design,"Patch source")
        case .validation:return (design,"Validation reserve")
        case .repeats:return (design,"Repeat reserve")
        case .gray:return (design,"Gray steps")
        case .boundary:return (design,"Boundary mix")
        case .baseline:return (design,"Allocation baseline")
        case .printedAt:return ("Print & inspect","Printed at")
        case .basis:return (layout,"Start with")
        case .sheetLimit:return (layout,"Sheets available")
        case .rollLimit:return (layout,"Roll available")
        case .instrument:return (layout,"Instrument")
        case .condition:return (layout,"Measurement")
        case .guide:return (layout,"Ruler / holder")
        case .span:return (layout,"Pass span")
        case .clip:return (layout,"Holder clip")
        case .feed:return (layout,"Media feed")
        case .stock:return (layout,"Paper size")
        case .width:return (layout,"Width")
        case .height:return (layout,"Sheet / cut")
        case .margin:return (layout,"Margin")
        case .cuts:return (layout,"Last cut")
        case .packing:return (layout,"Packing")
        case .patch:return (layout,"Patch size")
        case .length:return (layout,"Along scan")
        case .across:return (layout,"Across scan")
        case .scale:return (layout,"Scale ×")
        case .gap:return (layout,"Spacers")
        case .gapScale:return (layout,"Spacer scale ×")
        case .direction:return (layout,"Scan direction")
        case .recognition:return (layout,"Scan template")
        case .order:return (layout,"Patch order")
        case .seed:return (layout,"Seed")
        case .x:return (layout,"Row labels")
        case .y:return (layout,"Column labels")
        case .format:return (layout,"Format")
        case .dpi:return (layout,"TIFF resolution")
        case .marginMode:return (layout,"TIFF margins")
        case .compression:return (layout,"Compression")
        case .cal:return (layout,"Calibration")
        case .curve:return (layout,"Curve file")
        case .bits:return (layout,"Patch precision")
        case .dither:return (layout,"8-bit dithering")
        case .alpha:return (layout,"Extra channels")
        case .fallback:return (layout,"DeviceN fallback")
        case .white:return (layout,"White encoding")
        case .black:return (layout,"Black encoding")
        case .cmy:return (layout,"CMY encoding")
        case .cups:return (layout,"CUPS CMM ticket")
        case .log:return (layout,"Verbose log")
        case .validate:return (validate,"How Validate checks a profile")
        case .view:return (validate,"Example validation plot")
        case .slice:return (validate,"Lightness slice")
        case .percentile:return (validate,"95th-percentile ΔE00")
        case .profilePanes:return (profiles,"Pane settings and layouts")
        case .profileNavigation:return (profiles,"Zoom, the color readout and pins")
        case .profileWarning:return (profiles,"Transform error")
        case .profileFigures:return (profiles,"The figures")
        case .profileAgainst:return (profiles,"A against B")
        case .profileNeutral:return (profiles,"The neutral axis")
        case .profileSlice:return (profiles,"The lightness slice")
        case .profileReference:return (profiles,"The reference color space")
        case .profileLook:return (profiles,"How a solid is drawn")
        case .profileReadings:return (profiles,"Checking against readings")
        }
    }

    /// The first help text with a sentence or clause that opens by telling the reader which value to take.
    static var instructing:String? {
        let banned=["leave ","start with ","keep ","stick with ","try ","you can skip","use ","choose ","pick ","change it only","set this","we recommend","for best results",
                    "enter ","copy ","record ","include ","select ","the usual choice"]
        // The explanations kept outside this table are held to the same rule.
        let elsewhere=[Explorer.allocationPurpose,SpotReadPage.unrecordedCondition]+["M0","M1","M2","M3"].map(SpotSurface.explain)
        return (allCases.map(\.guidance)+elsewhere).first{text in
            [". ","? ","! ",", ","; ",": "].reduce(text){$0.replacingOccurrences(of:$1,with:"\n")}.lowercased()
                .split(separator:"\n").contains{part in banned.contains{part.hasPrefix($0)}}
        }
    }

    func paragraph(width:CGFloat)->NSTextField {
        let body=NSTextField(wrappingLabelWithString:guidance)
        body.font = .preferredFont(forTextStyle:.body);body.preferredMaxLayoutWidth=width
        body.widthAnchor.constraint(equalToConstant:width).isActive=true
        return body
    }
}

private extension NSPopover {
    func setPaddedContent(_ stack:NSStackView,width:CGFloat,on screen:NSScreen?) {
        let inset:CGFloat=16
        stack.widthAnchor.constraint(equalToConstant:width).isActive=true
        let height=ceil(stack.fittingSize.height)
        let size=NSSize(width:width+2*inset,height:height+2*inset)
        let host=WorkFlippedView(frame:NSRect(origin:.zero,size:size))
        host.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo:host.leadingAnchor,constant:inset),
            stack.topAnchor.constraint(equalTo:host.topAnchor,constant:inset),
            stack.heightAnchor.constraint(equalToConstant:height)])
        let vc=NSViewController()
        let viewport=(screen ?? NSScreen.main).map{display in
            NSSize(width:min(size.width,max(1,display.visibleFrame.width-48)),height:min(size.height,max(1,display.visibleFrame.height-48)))
        } ?? size
        if viewport != size {
            let scroll=NSScrollView(frame:NSRect(origin:.zero,size:viewport))
            scroll.drawsBackground=false;scroll.autohidesScrollers=true
            scroll.hasHorizontalScroller=true;scroll.hasVerticalScroller=true;scroll.documentView=host
            vc.view=scroll
        }else{vc.view=host}
        vc.preferredContentSize=viewport;contentViewController=vc;contentSize=viewport
    }
}

private final class SettingInfoButton:NSButton {
    let topic:SettingHelp,heading:String
    private let panel=NSPopover()
    var helpIsVisible:Bool {panel.isShown}
    init(_ topic:SettingHelp,_ heading:String) {
        self.topic=topic;self.heading=heading;super.init(frame:.zero)
        title="";image=NSImage(systemSymbolName:"info.circle",accessibilityDescription:nil)
        isBordered=false;imagePosition = .imageOnly;contentTintColor = .secondaryLabelColor
        toolTip="About "+heading;setAccessibilityLabel("About "+heading)
        target=self;action=#selector(openHelp)
    }
    required init?(coder:NSCoder){fatalError("Programmatic control")}
    @objc func openHelp(){
        if panel.isShown {panel.close();return}
        let content=NSStackView(views:[inspectorHeading(heading),topic.paragraph(width:290)])
        content.orientation = .vertical;content.alignment = .leading;content.spacing=6
        panel.setPaddedContent(content,width:290,on:window?.screen)
        panel.behavior = .transient;panel.show(relativeTo:bounds,of:self,preferredEdge:.maxX)
    }
}

/// Every help text with the page it explains and its name there, in the order the pages come in the sidebar.
func helpConcepts()->[(page:String,topics:[HelpTopic])] {
    ["Projects","Profiles","Printers","Papers","Printer setup","Design patches","Target layout","Print & inspect","Measure & review","Build profile","Validate","Refine","Spot Read","Settings"].map{page in
        let settings=SettingHelp.allCases.filter{$0.listing.page==page}.map{HelpTopic(heading:$0.listing.heading,text:$0.guidance)}
        return (page,(WorkflowHelp.tasks[page] ?? [])+settings)
    }
}
func printedAtInfo()->NSButton {SettingInfoButton(.printedAt,"Printed at")}
/// Help for the Profiles page, for the file that draws it and cannot see the private help table. One button
/// explains a whole group of controls or figures.
enum ProfilesHelp:CaseIterable {
    case panes,navigation,gamutWarning,figures,against,neutralAxis,slice,reference,look,readings
    fileprivate var entry:(topic:SettingHelp,heading:String) {
        switch self {
        case .panes:return (.profilePanes,"pane settings and layouts")
        case .navigation:return (.profileNavigation,"zoom, the color readout and pins")
        case .gamutWarning:return (.profileWarning,"transform error")
        case .figures:return (.profileFigures,"these figures")
        case .against:return (.profileAgainst,"A against B")
        case .neutralAxis:return (.profileNeutral,"the neutral axis")
        case .slice:return (.profileSlice,"the lightness slice")
        case .reference:return (.profileReference,"the reference color space")
        case .look:return (.profileLook,"how a solid is drawn")
        case .readings:return (.profileReadings,"checking against readings")
        }
    }
    var guidance:String {entry.topic.guidance}
    var label:String {"About "+entry.heading}
}
func profilesInfo(_ topic:ProfilesHelp)->NSButton {SettingInfoButton(topic.entry.topic,topic.entry.heading)}

/// What a stage needs before its command can run: one row per requirement, saying whether it is met and
/// what meets it. Commands stay in the toolbar; a row names the one to use.
final class StageChecklist:NSStackView {
    private let outcome=NSTextField(wrappingLabelWithString:"")
    private(set) var rows=[(title:String,state:String)]()
    init(){
        super.init(frame:.zero)
        orientation = .vertical;alignment = .leading;spacing=14
        setAccessibilityRole(.list);setAccessibilityLabel("Stage checklist")
    }
    required init?(coder:NSCoder){fatalError("Programmatic view")}
    /// `met` is nil for a requirement that is optional.
    func add(_ title:String,met:Bool?,_ status:String?,control:NSView?=nil){
        let symbol=met==nil ? "circle.dashed":met! ? "checkmark.circle.fill":"circle"
        let state=met==nil ? "Optional":met! ? "Done":"Needed"
        let mark=NSImageView(image:NSImage(systemSymbolName:symbol,accessibilityDescription:state)!)
        mark.contentTintColor=met==true ? .systemGreen:.secondaryLabelColor
        mark.symbolConfiguration = .init(textStyle:.title3);mark.setContentHuggingPriority(.required,for:.horizontal)
        let detail=NSStackView(views:[label(title,13,.semibold)])
        detail.orientation = .vertical;detail.alignment = .leading;detail.spacing=4
        if let status {
            let text=NSTextField(wrappingLabelWithString:status)
            text.font = .preferredFont(forTextStyle:.callout);text.textColor = .secondaryLabelColor
            detail.addArrangedSubview(text);text.widthAnchor.constraint(lessThanOrEqualToConstant:520).isActive=true
        }
        if let control {detail.addArrangedSubview(control)}
        let row=NSStackView(views:[mark,detail]);row.orientation = .horizontal;row.alignment = .top;row.spacing=10
        row.setAccessibilityElement(true);row.setAccessibilityRole(.group);row.setAccessibilityLabel(title+", "+state)
        addArrangedSubview(row);rows.append((title,state))
    }
    /// The line under the rows: whether the stage's command can run yet.
    func conclude(_ text:String){
        outcome.stringValue=text;outcome.font = .preferredFont(forTextStyle:.body)
        addArrangedSubview(outcome);outcome.widthAnchor.constraint(lessThanOrEqualToConstant:520).isActive=true
    }
}
