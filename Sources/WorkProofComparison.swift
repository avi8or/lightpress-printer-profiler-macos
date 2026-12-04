import AppKit

enum ProofLayout:Int,CaseIterable,Codable {
    case pair,split,overlay
    var title:String {
        switch self {case .pair:return "Side by side";case .split:return "Split";case .overlay:return "Overlay"}
    }
}

struct ProofPresentation:Codable {
    var layout=ProofLayout.pair
    var swapped=false,layerVisible=true
    var opacity:CGFloat=0.5,split:CGFloat=0.5
    var framing:ProofFraming?
}

struct ProofViewport:Codable,Equatable {
    var zoom:CGFloat,centerX:CGFloat=0.5,centerY:CGFloat=0.5
    var fitForPair:Bool?
    init(zoom:CGFloat,centerX:CGFloat=0.5,centerY:CGFloat=0.5,fitForPair:Bool?=nil){
        self.zoom=zoom.isFinite ? min(4,max(0.25,zoom)):1
        self.centerX=centerX.isFinite ? min(1,max(0,centerX)):0.5;self.centerY=centerY.isFinite ? min(1,max(0,centerY)):0.5
        self.fitForPair=fitForPair
    }
    init(from decoder:Decoder)throws{
        let c=try decoder.container(keyedBy:CodingKeys.self)
        try self.init(zoom:c.decode(CGFloat.self,forKey:.zoom),centerX:c.decode(CGFloat.self,forKey:.centerX),
                      centerY:c.decode(CGFloat.self,forKey:.centerY),fitForPair:c.decodeIfPresent(Bool.self,forKey:.fitForPair))
    }
}

struct ProofFraming:Codable {
    var linked=true,lastB=false
    var a:ProofViewport,b:ProofViewport
    var composite:ProofViewport?
    subscript(_ side:Int)->ProofViewport{
        get{side==0 ? a:b}
        set{if side==0{a=newValue}else{b=newValue}}
    }
}

private final class ProofDivider:NSControl {
    var move:((CGFloat)->Void)?
    var position:CGFloat=0.5
    private var grabOffset:CGFloat=0
    override var acceptsFirstResponder:Bool{true}
    override func resetCursorRects(){addCursorRect(bounds,cursor:.resizeLeftRight)}
    override func mouseDown(with event:NSEvent){
        window?.makeFirstResponder(self)
        grabOffset=convert(event.locationInWindow,from:nil).x-bounds.midX
        if event.clickCount==2{move?(0.5)}
    }
    override func mouseDragged(with event:NSEvent){
        guard let canvas=superview as? ProofImageView else{return}
        let area=canvas.visibleImageRect
        guard area.width>0 else{return}
        move?((canvas.convert(event.locationInWindow,from:nil).x-grabOffset-area.minX)/area.width)
    }
    override func keyDown(with event:NSEvent){
        let step:CGFloat=event.modifierFlags.contains(.shift) ? 0.1:0.01
        switch event.keyCode{case 123:move?(position-step);case 124:move?(position+step);case 115:move?(0);case 119:move?(1);default:super.keyDown(with:event)}
    }
    override func accessibilityPerformIncrement()->Bool{move?(position+0.05);return true}
    override func accessibilityPerformDecrement()->Bool{move?(position-0.05);return true}
    override func draw(_ dirtyRect:NSRect){
        let x=bounds.midX
        NSColor.black.withAlphaComponent(0.65).setFill();NSRect(x:x-1.5,y:0,width:3,height:bounds.height).fill()
        NSColor.white.setFill();NSRect(x:x-0.5,y:0,width:1,height:bounds.height).fill()
        let grip=NSRect(x:x-11,y:bounds.midY-15,width:22,height:30)
        NSColor(white:0.16,alpha:0.95).setFill()
        let shape=NSBezierPath(roundedRect:grip,xRadius:8,yRadius:8);shape.fill()
        NSColor.white.setStroke();shape.stroke()
        let arrows=NSBezierPath()
        for sign:CGFloat in [-1,1]{
            arrows.move(to:.init(x:x+sign*3,y:grip.midY-3));arrows.line(to:.init(x:x+sign*6,y:grip.midY));arrows.line(to:.init(x:x+sign*3,y:grip.midY+3))
        }
        arrows.lineWidth=1.5;arrows.stroke()
    }
    override func drawFocusRingMask(){NSBezierPath(roundedRect:.init(x:bounds.midX-11,y:bounds.midY-15,width:22,height:30),xRadius:8,yRadius:8).fill()}
}

final class ProofImageView:NSImageView {
    private var anchor:(point:NSPoint,origin:NSPoint)?
    private let divider=ProofDivider()
    var overlayImage:NSImage?
    var presentation=ProofPresentation()
    var onSplit:((CGFloat)->Void)?
    var onSample:((NSPoint)->Void)?
    var onFocus:(()->Void)?
    var onZoom:((CGFloat)->Void)?
    /// The pointer's place over the picture, each axis from 0 to 1, or nil once it leaves.
    var onHover:((NSPoint?)->Void)?
    override func updateTrackingAreas(){
        super.updateTrackingAreas()
        for area in trackingAreas {removeTrackingArea(area)}
        addTrackingArea(NSTrackingArea(rect:.zero,options:[.mouseMoved,.mouseEnteredAndExited,.activeInKeyWindow,.inVisibleRect],owner:self))
    }
    override func mouseMoved(with event:NSEvent){
        guard bounds.width>0,bounds.height>0 else{return}
        let point=convert(event.locationInWindow,from:nil)
        onHover?(bounds.contains(point) ? NSPoint(x:point.x/bounds.width,y:point.y/bounds.height):nil)
    }
    override func mouseExited(with event:NSEvent){onHover?(nil)}
    override var acceptsFirstResponder:Bool{true}
    override var isFlipped:Bool {true}
    override init(frame:NSRect){
        super.init(frame:frame)
        divider.isHidden=true;divider.focusRingType = .exterior
        divider.setAccessibilityElement(true);divider.setAccessibilityRole(.slider)
        divider.setAccessibilityLabel("Proof split position")
        divider.setAccessibilityMinValue(0);divider.setAccessibilityMaxValue(100)
        divider.toolTip="Drag to reveal either proof. Double-click to center."
        divider.move={[weak self] in self?.onSplit?(min(1,max(0,$0)))}
        addSubview(divider)
    }
    required init?(coder:NSCoder){fatalError()}
    var visibleImageRect:NSRect{
        bounds.intersection(enclosingScrollView?.contentView.documentVisibleRect ?? bounds)
    }
    func updateDivider(){
        let split=overlayImage != nil && presentation.layout == .split
        let area=visibleImageRect
        divider.isHidden = !split || area.isEmpty
        guard !divider.isHidden else{return}
        let frame=NSRect(x:area.minX+area.width*presentation.split-13,y:area.minY,width:26,height:area.height)
        if divider.frame != frame{divider.frame=frame;needsDisplay=true}
        divider.position=presentation.split
        divider.setAccessibilityValue(Int((presentation.split*100).rounded()))
    }
    /// Pinned colors, each axis from 0 to 1 across the picture, numbered in the order they were pinned.
    var pins=[NSPoint](){didSet{needsDisplay=true}}
    /// Marked lines and areas: their two ends and the places they are sampled at, each axis from 0 to 1.
    var marks=[(kind:ProofMark.Kind,from:NSPoint,to:NSPoint,samples:[NSPoint])](){didSet{needsDisplay=true}}
    /// What an Option-drag marks. While nil, an Option-click pins one color.
    var marking:ProofMark.Kind?
    var onMark:((NSPoint,NSPoint)->Void)?
    private var draft:(from:NSPoint,to:NSPoint)?
    override func draw(_ dirtyRect:NSRect){
        paint()
        func outline(_ kind:ProofMark.Kind,_ a:NSPoint,_ b:NSPoint){
            let path=NSBezierPath()
            if kind == .area {path.appendRect(NSRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(a.x-b.x),height:abs(a.y-b.y)))} else {path.move(to:a);path.line(to:b)}
            for (color,width) in [(NSColor.white,3.0),(.black,1.0)] {color.setStroke();path.lineWidth=width;path.stroke()}
        }
        func place(_ point:NSPoint)->NSPoint {NSPoint(x:point.x*bounds.width,y:point.y*bounds.height)}
        for mark in marks {
            outline(mark.kind,place(mark.from),place(mark.to))
            for sample in mark.samples {dot(place(sample),3,.white,true);dot(place(sample),2,.black,true)}
        }
        if let draft,let marking {outline(marking,draft.from,draft.to)}
        for (index,pin) in pins.enumerated() {
            // A pin at the picture's edge is drawn just inside it, so its ring is never cut off.
            let center=NSPoint(x:min(max(pin.x*bounds.width,7),bounds.width-7),y:min(max(pin.y*bounds.height,7),bounds.height-7))
            // A dark ring inside a light one stays visible on any color.
            dot(center,6,.white,false);dot(center,5,.black,false)
            write(String(index+1),NSPoint(x:center.x+8,y:center.y-7),11,.white)
        }
    }
    private func paint(){
        image?.draw(in:bounds,from:.zero,operation:.copy,fraction:1,respectFlipped:true,hints:nil)
        guard let overlayImage else{return}
        let state=presentation
        NSGraphicsContext.saveGraphicsState()
        defer{NSGraphicsContext.restoreGraphicsState()}
        if state.layout == .split{
            let area=visibleImageRect
            guard !area.isEmpty else{return}
            let x=area.minX+state.split*area.width
            NSBezierPath(rect:NSRect(x:x,y:bounds.minY,width:max(0,bounds.maxX-x),height:bounds.height)).addClip()
        }else if !state.layerVisible{return}
        overlayImage.draw(in:bounds,from:.zero,operation:.sourceOver,fraction:state.layout == .split ? 1:state.opacity,respectFlipped:true,hints:nil)
    }
    override func resetCursorRects(){super.resetCursorRects();addCursorRect(visibleRect,cursor:.openHand)}
    override func mouseDown(with event:NSEvent){
        window?.makeFirstResponder(self);onFocus?()
        if event.modifierFlags.contains(.option),let onSample,bounds.width>0,bounds.height>0 {
            let point=convert(event.locationInWindow,from:nil)
            if marking != nil {draft=(point,point)} else {onSample(.init(x:point.x/bounds.width,y:point.y/bounds.height))}
            return
        }
        guard let scroll=enclosingScrollView else{return}
        anchor=(event.locationInWindow,scroll.contentView.bounds.origin);NSCursor.closedHand.push()
    }
    override func mouseDragged(with event:NSEvent){
        if draft != nil {draft?.to=convert(event.locationInWindow,from:nil);needsDisplay=true;return}
        guard let anchor,let scroll=enclosingScrollView as? LinkedProofScroll else{return}
        let point=event.locationInWindow,dy=point.y-anchor.point.y
        scroll.move(to:.init(x:anchor.origin.x+anchor.point.x-point.x,y:anchor.origin.y+(scroll.contentView.isFlipped ? dy : -dy)))
    }
    override func mouseUp(with event:NSEvent){
        if let ends=draft {
            draft=nil;needsDisplay=true
            onMark?(.init(x:ends.from.x/bounds.width,y:ends.from.y/bounds.height),.init(x:ends.to.x/bounds.width,y:ends.to.y/bounds.height))
        }
        if anchor != nil{anchor=nil;NSCursor.pop()}
    }
    override func magnify(with event:NSEvent){if let onZoom{onZoom(1+event.magnification)}else{super.magnify(with:event)}}
    override func keyDown(with event:NSEvent){
        switch event.charactersIgnoringModifiers{
        case "+","=":onZoom?(1.25);return
        case "-","−":onZoom?(0.8);return
        default:break
        }
        guard let scroll=enclosingScrollView as? LinkedProofScroll else{super.keyDown(with:event);return}
        var origin=scroll.contentView.bounds.origin
        let step:CGFloat=event.modifierFlags.contains(.shift) ? 100:24
        switch event.keyCode {
        case 123:origin.x-=step
        case 124:origin.x+=step
        case 125:origin.y+=step
        case 126:origin.y-=step
        default:super.keyDown(with:event);return
        }
        onFocus?();scroll.move(to:origin)
    }
}

private final class ProofClip:NSClipView {
    override func constrainBoundsRect(_ proposed:NSRect)->NSRect{
        var rect=super.constrainBoundsRect(proposed)
        if let size=documentView?.frame.size{
            if size.width<rect.width{rect.origin.x=(size.width-rect.width)/2}
            if size.height<rect.height{rect.origin.y=(size.height-rect.height)/2}
        }
        return rect
    }
}

final class ProofStage:NSView {
    let panes:[LinkedProofScroll],images:[ProofImageView]
    let aspect:CGFloat
    private(set) var paired:Bool,swapped=false,framing:ProofFraming
    private var arranging=false,previousSize=NSSize.zero
    var onFrameChange:(()->Void)?
    /// Where the pointer is over the picture, whichever pane it is in.
    var onHover:((NSPoint?)->Void)?
    init(count:Int,aspect:CGFloat,zoom:CGFloat,presentation:ProofPresentation){
        self.aspect=aspect;paired=count==2 && presentation.layout == .pair;swapped=presentation.swapped
        let initial=ProofViewport(zoom:zoom,fitForPair:count==2 && presentation.layout == .pair)
        framing=presentation.framing ?? ProofFraming(a:initial,b:initial)
        if framing.linked{framing.b=framing.a}
        panes=(0..<count).map{_ in LinkedProofScroll()};images=(0..<count).map{_ in ProofImageView(frame:.zero)}
        super.init(frame:.zero)
        for (i,pane) in panes.enumerated(){
            let image=images[i]
            pane.contentView=ProofClip();pane.hasHorizontalScroller=true;pane.hasVerticalScroller=true
            pane.scrollerStyle = .overlay;pane.autohidesScrollers=true
            pane.backgroundColor = .controlBackgroundColor;pane.documentView=image
            image.toolTip="Drag to pan";addSubview(pane)
            image.onFocus={[weak self] in self?.focus(i)}
            image.onHover={[weak self] in self?.onHover?($0)}
            image.onZoom={[weak self] factor in self?.zoom(by:factor,at:i)}
            pane.onZoom=image.onZoom;pane.onFocus=image.onFocus;pane.onPan={[weak self] in self?.panned(i)}
        }
    }
    required init?(coder:NSCoder){fatalError()}
    override func layout(){super.layout();if bounds.size != previousSize{arrange()}}
    func side(at place:Int)->Int{swapped && panes.count==2 ? 1-place:place}
    private func viewport(_ place:Int)->ProofViewport{
        if !paired,panes.count==2,!framing.linked{return framing.composite ?? framing[framing.lastB ? 1:0]}
        return framing[paired ? side(at:place):0]
    }
    var sharedZoom:CGFloat{viewport(0).zoom}
    func zoom(at place:Int)->CGFloat{viewport(place).zoom}
    private func store(_ value:ProofViewport,at place:Int){
        if !paired,panes.count==2,!framing.linked{framing.composite=value}
        else if framing.linked{framing.a=value;framing.b=value}
        else{framing[side(at:place)]=value;framing.composite=nil}
    }
    private func focus(_ place:Int){
        guard paired else{return}
        let b=side(at:place)==1
        if framing.lastB != b{framing.lastB=b;onFrameChange?()}
    }
    func zoom(by factor:CGFloat,at place:Int=0){
        guard factor.isFinite,factor>0 else{return}
        focus(place)
        var v=viewport(place)
        if v.zoom==1 || v.fitForPair==nil{v.fitForPair=paired}
        v.zoom=min(4,max(0.25,v.zoom*factor));store(v,at:place)
        arrange();onFrameChange?()
    }
    func setLinked(_ linked:Bool){
        guard paired,framing.linked != linked else{return}
        let source=framing[framing.lastB ? 1:0]
        framing.linked=linked;framing.a=source;framing.b=source;framing.composite=nil
        arrange();onFrameChange?()
    }
    func present(pair:Bool,swapped:Bool){
        guard paired != pair || self.swapped != swapped else{return}
        if paired && !pair && !framing.linked{framing.composite=framing[framing.lastB ? 1:0]}
        paired=pair;self.swapped=swapped
        arrange()
    }
    private func center(_ place:Int,_ v:ProofViewport){
        let pane=panes[place],size=images[place].frame.size,viewport=pane.contentView.bounds.size
        pane.move(to:.init(x:v.centerX*size.width-viewport.width/2,y:v.centerY*size.height-viewport.height/2))
    }
    private func panned(_ place:Int){
        let pane=panes[place],size=images[place].frame.size
        guard !arranging,!pane.isHidden,size.width>0,size.height>0 else{return}
        let clip=pane.contentView.bounds,old=viewport(place)
        let v=ProofViewport(zoom:old.zoom,centerX:clip.midX/size.width,centerY:clip.midY/size.height,fitForPair:old.fitForPair)
        guard abs(v.centerX-old.centerX)>0.000001 || abs(v.centerY-old.centerY)>0.000001 else{return}
        if paired{framing.lastB=side(at:place)==1}
        store(v,at:place)
        if paired,framing.linked{
            arranging=true
            let peer=panes[1-place]
            if peer.contentView.bounds.size==clip.size && images[1-place].frame.size==size{peer.move(to:clip.origin)}
            else{center(1-place,v)}
            arranging=false
        }
        onFrameChange?()
    }
    private func arrange(){
        guard bounds.width>0,bounds.height>0,!arranging else{return}
        arranging=true;defer{arranging=false};previousSize=bounds.size
        let gap:CGFloat=8,width=paired ? (bounds.width-gap)/2:bounds.width
        for (i,pane) in panes.enumerated(){pane.isHidden=i>0 && !paired}
        for (i,pane) in panes.enumerated() where !pane.isHidden{
            let v=viewport(i),fitPair=v.zoom==1 ? paired:(v.fitForPair ?? paired)
            let imageWidth=min(fitPair ? (bounds.width-gap)/2:bounds.width,bounds.height*aspect)*v.zoom
            pane.frame=NSRect(x:i==0 ? 0:width+gap,y:0,width:width,height:bounds.height)
            pane.tile();images[i].setFrameSize(.init(width:imageWidth,height:imageWidth/aspect))
            center(i,v);images[i].updateDivider()
        }
    }
}
