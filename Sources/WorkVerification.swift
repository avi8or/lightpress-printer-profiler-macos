import AppKit

private func requireWork(_ condition:Bool,_ message:String)throws {
    guard condition else {throw WorkError("Verification failed · "+message)}
}
func verifyValidationGamutRotation(_ plot:LabView) {
    let window=plot.window!
    window.layoutIfNeeded()
    let pivot=Lab(l:50,a:0,b:0),outsideAxis=Lab(l:56,a:42,b:-17)
    let surface=Set(demoSurface.flatMap(\.vertices))
    let center=NSPoint(x:plot.bounds.midX,y:plot.bounds.midY)
    func event(_ type:NSEvent.EventType,_ step:Int)->NSEvent {
        let t=CGFloat(step)/48
        let point=NSPoint(x:plot.bounds.width*(0.1+0.8*t),y:center.y+sin(t*2 * .pi)*plot.bounds.height/5)
        return NSEvent.mouseEvent(with:type,location:plot.convert(point,to:nil),modifierFlags:[],timestamp:0,
                                  windowNumber:window.windowNumber,context:nil,eventNumber:step,clickCount:1,pressure:1)!
    }
    for zoomed in [false,true] {
        plot.fitView()
        if zoomed {
            plot.zoomBy(4,around:center)
            plot.pan(dx:38,dy:16)
        }
        let anchor=plot.coordinates(pivot).point,zoom=plot.zoom
        let initial=plot.coordinates(outsideAxis).point
        var moved=false
        plot.mouseDown(with:event(.leftMouseDown,0))
        for step in 1...48 {
            plot.mouseDragged(with:event(.leftMouseDragged,step))
            let position=plot.coordinates(outsideAxis).point
            moved = moved || hypot(position.x-initial.x,position.y-initial.y)>1
            precondition(plot.coordinates(pivot).point==anchor && plot.zoom==zoom,"Validate rotation displaced the camera")
            if !zoomed {
                precondition(surface.allSatisfy{plot.bounds.contains(plot.coordinates($0).point)},"Fit clipped the rotating gamut")
            }
        }
        plot.mouseUp(with:event(.leftMouseUp,48))
        plot.pan(dx:0,dy:0)
        precondition(moved && plot.coordinates(pivot).point==anchor && plot.zoom==zoom,"The camera jumped after rotation")
    }
    plot.fitView()
    plot.zoomBy(1.25,around:center)
    plot.scrollToVisible(plot.bounds)
    window.layoutIfNeeded()
    let origin=plot.coordinates(pivot).point,angle=plot.coordinates(outsideAxis).depth,scale=plot.zoom
    plot.rightMouseDown(with:event(.rightMouseDown,22))
    plot.rightMouseDragged(with:event(.rightMouseDragged,23))
    plot.rightMouseUp(with:event(.rightMouseUp,23))
    let dragged=plot.coordinates(pivot).point
    precondition(dragged.x != origin.x && dragged.y != origin.y)
    let wheel=event(.mouseMoved,24).cgEvent!.copy()!
    wheel.type = .scrollWheel
    wheel.setIntegerValueField(.scrollWheelEventIsContinuous,value:1)
    wheel.setIntegerValueField(.scrollWheelEventPointDeltaAxis2,value:-3)
    wheel.setIntegerValueField(.scrollWheelEventPointDeltaAxis1,value:3)
    window.sendEvent(NSEvent(cgEvent:wheel)!)
    let scrolled=plot.coordinates(pivot).point
    precondition(scrolled.x<dragged.x && scrolled.y>dragged.y && plot.zoom==scale && plot.coordinates(outsideAxis).depth==angle,"Trackpad pan on Validate")
    plot.fitView()
    print("Verified two-axis trackpad and right-drag pan at 125% of Fit on Validate.")
    print("Verified a fixed Validate gamut pivot during native drags at Fit and after zoom and pan.")
}

func descendants<T:NSView>(_ v:NSView,_ type:T.Type)->[T] {
    (v as? T).map{[$0]} ?? v.subviews.flatMap{descendants($0,type)}
}
/// An inspection's views wherever it puts them: its page, and the settings it shows in the inspector.
struct MeasuredProofViewport {
    let width:CGFloat,center:NSPoint
    init(_ canvas:ProofImageView) {
        let clip=canvas.enclosingScrollView!.contentView.bounds,size=canvas.frame.size
        width=size.width
        center=NSPoint(x:clip.midX/size.width,y:clip.midY/size.height)
    }
    func matches(_ other:Self)->Bool {
        abs(width-other.width)<2 && abs(center.x-other.center.x)<0.004 && abs(center.y-other.center.y)<0.004
    }
}

private func dragProof(_ image:ProofImageView,dx:CGFloat,dy:CGFloat)throws {
    let area=image.visibleImageRect
    guard let window=image.window,let content=window.contentView,let host=content.superview,!area.isEmpty else{throw WorkError("Missing visible proof canvas for panning.")}
    let start=image.convert(NSPoint(x:area.midX,y:area.midY),to:nil),end=NSPoint(x:start.x+dx,y:start.y+dy)
    let hit=content.hitTest(host.convert(start,from:nil))
    try requireWork(hit===image,"the visible proof receives the pan gesture at \(area), hit \(String(describing:hit))")
    func event(_ type:NSEvent.EventType,_ point:NSPoint)->NSEvent {
        NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1)!
    }
    image.mouseDown(with:event(.leftMouseDown,start))
    image.mouseDragged(with:event(.leftMouseDragged,end))
    image.mouseUp(with:event(.leftMouseUp,end))
    window.layoutIfNeeded()
}

private func verifyIndependentProofWheel(_ a:ProofImageView,_ b:ProofImageView)throws {
    guard let window=b.window,let content=window.contentView,let host=content.superview,
          let left=a.enclosingScrollView?.contentView,let right=b.enclosingScrollView?.contentView else{throw WorkError("Missing visible proof scroll views.")}
    window.layoutIfNeeded()
    // AppKit may tile the scroll views on the next display pass after zooming.
    let settleDeadline=Date(timeIntervalSinceNow:1)
    var bounds=[left.bounds,right.bounds],stableSince=Date()
    repeat {
        RunLoop.main.run(until:Date(timeIntervalSinceNow:0.015));window.layoutIfNeeded()
        let current=[left.bounds,right.bounds]
        if current != bounds{bounds=current;stableSince=Date()}
    }while Date().timeIntervalSince(stableSince)<0.06 && Date()<settleDeadline
    try requireWork(Date().timeIntervalSince(stableSince)>=0.06,"proof viewports settle before the wheel · \(bounds)")
    let beforeA=left.bounds,beforeB=right.bounds,point=right.convert(NSPoint(x:beforeB.midX,y:beforeB.midY),to:nil)
    // A bare Quartz wheel inherits the desktop pointer and has no AppKit window.
    guard let wheel=NSEvent.mouseEvent(with:.mouseMoved,location:point,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:0,pressure:0)?.cgEvent?.copy() else{throw WorkError("Cannot create the window-local proof wheel.")}
    wheel.type = .scrollWheel
    wheel.setIntegerValueField(.scrollWheelEventIsContinuous,value:1)
    wheel.setIntegerValueField(.scrollWheelEventPointDeltaAxis2,value:-36)
    guard let event=NSEvent(cgEvent:wheel),event.window === window,event.scrollingDeltaX == -36,
          content.hitTest(host.convert(event.locationInWindow,from:nil)) === b else{
        let made=NSEvent(cgEvent:wheel)
        throw WorkError("The native wheel does not target proof B · same window \(made?.window === window), delta \(String(describing:made?.scrollingDeltaX)), hit \(String(describing:made.flatMap{content.hitTest(host.convert($0.locationInWindow,from:nil))})), B clip \(beforeB) in window \(right.convert(beforeB,to:nil)), window \(window.frame)")
    }
    window.sendEvent(event)
    let deadline=ProcessInfo.processInfo.systemUptime+1
    while right.bounds.origin==beforeB.origin && ProcessInfo.processInfo.systemUptime<deadline {
        RunLoop.main.run(until:Date(timeIntervalSinceNow:0.01))
    }
    try requireWork(left.bounds==beforeA && right.bounds.minX>beforeB.minX && right.bounds.size==beforeB.size,
                    "independent wheel scrolling on B leaves A stationary · A \(beforeA) → \(left.bounds), B \(beforeB) → \(right.bounds)")
}

/// The Profiles page proofing a record, in a window of its own, for checks that drive a proof.
final class ProofPageFixture {
    let browser=ProfileBrowser(),window:NSWindow,settings=ContextInspector()
    init(_ keeper:WorkInspector,size:NSSize=NSSize(width:1180,height:750))throws {
        window=NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:[.titled,.resizable,.closable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        let host=NSViewController();host.view=browser.view;window.contentViewController=host;window.setContentSize(size)
        _=settings.view
        settings.populate={[weak self] pane,files in self?.browser.inspect(pane,files:files)}
        let record=keeper.work.record
        var listed=[CatalogProfile]()
        for id in record.proofPair.map({[$0.a.file,$0.b.file]}) ?? [record.a,record.b].compactMap({$0}) {
            guard let file=keeper.file(id) else{continue}
            let url=try keeper.work.url(file).standardizedFileURL
            if !listed.contains(where:{$0.url==url}),let entry=ProfileCatalog.entry(url,source:.imported,origin:"Check") {listed.append(entry)}
        }
        browser.show(listed,folders:[])
        browser.proofSession={_ in keeper}
        browser.selectionChanged={[weak self] in self?.settings.refresh()}
        if record.proofPair != nil {try browser.proof(keeper)} else {browser.inspect(listed.map(\.url),view:2)}
        window.makeKeyAndOrderFront(nil);window.layoutIfNeeded()
    }
    /// The two pictures now on the page. A change of setting, layout or order draws new ones, so ask again after it.
    var images:[ProofImageView] {descendants(browser.view,ProofImageView.self)}
    func control<T:NSView>(_ type:T.Type,_ name:String)throws->T {
        guard let found=(descendants(browser.view,type)+descendants(settings.view,type)).first(where:{$0.accessibilityLabel()==name}) else{throw WorkError("The proof has no control named "+name+".")}
        return found
    }
    func zoom(_ letter:String?,by factor:Double)throws {
        let slider=try control(NSSlider.self,letter.map{"Zoom for "+$0} ?? "Zoom")
        slider.doubleValue=min(slider.maxValue,max(slider.minValue,slider.doubleValue*factor));_=slider.sendAction(slider.action,to:slider.target)
        window.layoutIfNeeded()
    }
    func choose(_ layout:ProofLayout)throws {
        let picker=try control(NSSegmentedControl.self,"Proof layout")
        picker.selectedSegment=layout.rawValue;_=picker.sendAction(picker.action,to:picker.target);window.layoutIfNeeded()
    }
    func press(_ title:String)throws {
        guard let button=descendants(browser.view,NSButton.self).first(where:{$0.title==title}) else{throw WorkError("The proof has no "+title+" button.")}
        button.performClick(nil);window.layoutIfNeeded()
    }
    func lock()throws->NSButton {try control(NSButton.self,"Lock zoom and pan together")}
    func measured()throws->[MeasuredProofViewport] {
        let shown=images
        guard shown.count==2 else{throw WorkError("The proof does not show two pictures.")}
        return shown.map(MeasuredProofViewport.init)
    }
    /// What each pane shows, without the letter of the pane it is in.
    func subjects()->[String] {images.map{String(($0.accessibilityLabel() ?? "").dropFirst(1))}}
    func close(){window.close()}
}

func verifyProofNavigation(_ owner:WorkInspector,output:URL)throws {
    let original=owner.work.record
    defer{owner.work.record=original}
    let legacy=Data(#"{"layout":0,"swapped":false,"layerVisible":true,"opacity":0.5,"split":0.5}"#.utf8)
    owner.work.record.proofPair?.presentation=try JSONDecoder().decode(ProofPresentation.self,from:legacy)
    let page=try ProofPageFixture(owner);defer{page.close()}
    func toggleLock()throws {try page.lock().performClick(nil);page.window.layoutIfNeeded()}
    try requireWork(try page.lock().state == .on,"a proof saved without navigation settings opens with zoom and pan locked together")

    let initial=try page.measured()
    for _ in 0..<3{try page.zoom("A",by:1.25)}
    let magnified=try page.measured()
    try requireWork(magnified[0].width>initial[0].width*1.8 && magnified[0].matches(magnified[1]),"locked zoom magnifies both displayed images")
    try page.zoom("B",by:0.8);let reduced=try page.measured()
    try requireWork(reduced[0].width<magnified[0].width && reduced[0].matches(reduced[1]),"locked zoom out reduces both images")
    try page.zoom("A",by:1.25)
    try dragProof(page.images[0],dx:-28,dy:14);let leftPan=try page.measured()
    try requireWork(!leftPan[0].matches(magnified[0]) && leftPan[0].matches(leftPan[1]),"panning A moves B to the same source position")
    try dragProof(page.images[1],dx:20,dy:-8);let rightPan=try page.measured()
    try requireWork(!rightPan[1].matches(leftPan[1]) && rightPan[0].matches(rightPan[1]),"panning B moves A to the same source position")

    try toggleLock();try page.zoom("A",by:0.8)
    let aZoom=try page.measured()
    try requireWork(aZoom[0].width<rightPan[0].width && aZoom[1].matches(rightPan[1]),"unlocked, zooming out changes only A")
    for _ in 0..<2{try page.zoom("B",by:1.25)}
    let bZoom=try page.measured()
    try requireWork(bZoom[0].matches(aZoom[0]) && bZoom[1].width>aZoom[1].width,"unlocked, zooming in changes only B")
    try dragProof(page.images[0],dx:42,dy:14);let aPan=try page.measured()
    try requireWork(!aPan[0].matches(bZoom[0]) && aPan[1].matches(bZoom[1]),"unlocked, dragging A leaves B stationary")
    try verifyIndependentProofWheel(page.images[0],page.images[1])
    try dragProof(page.images[1],dx:-54,dy:-35)
    let separate=try page.measured(),named=page.subjects()
    try captureWindow(page.window,to:output.appendingPathComponent("Independent proof navigation.png"))
    try page.press("Swap A and B")
    var placed=try page.measured()
    try requireWork(placed[0].matches(separate[1]) && placed[1].matches(separate[0]) && page.subjects()==[named[1],named[0]],"each proof keeps its own magnification and position after swapping · \(page.subjects()) from \(named)")

    let keeper=try page.browser.keeper()
    let package=owner.scratch.appendingPathComponent("Proof navigation.lightpresswork")
    try keeper.work.selection([],includeComparison:true).keep(to:package,staging:owner.scratch.appendingPathComponent(".navigation-copy"),progress:Progress())
    let reopened=try WorkInspector(work:OpenWork.package(package),library:owner.library,projects:{[]},didKeep:{_,_,_ in})
    defer{reopened.window.close()}
    let again=try ProofPageFixture(reopened);defer{again.close()}
    let retained=try again.measured()
    try requireWork(try again.lock().state == .off && retained[0].matches(placed[0]) && retained[1].matches(placed[1]) && again.subjects()==page.subjects(),"reopening a kept proof restores its panes' own views and their order")
    again.window.orderOut(nil);page.window.makeKeyAndOrderFront(nil)

    try page.choose(.split);let composite=try page.measured()[0]
    try requireWork(composite.matches(separate[1]) && page.images[0].overlayImage != nil && page.images[1].isHiddenOrHasHiddenAncestor,"Split aligns both renderings at the last-used framing")
    try page.choose(.overlay)
    try requireWork(try page.measured()[0].matches(composite) && page.images[0].overlayImage != nil,"Overlay and Split register both images at the same position")
    try dragProof(page.images[0],dx:18,dy:7)
    try page.choose(.pair);placed=try page.measured()
    try requireWork(placed[0].matches(separate[1]) && placed[1].matches(separate[0]),"returning from the composite restores both independent frames")
    try dragProof(page.images[0],dx:20,dy:-12);let first=try page.measured()[0]
    try toggleLock();let fromFirst=try page.measured()
    try requireWork(fromFirst.allSatisfy{$0.matches(first)},"relocking adopts the pane last moved")
    try toggleLock();try page.zoom("A",by:0.8);try dragProof(page.images[1],dx:-34,dy:11)
    let second=try page.measured()[1]
    try toggleLock()
    try requireWork(!second.matches(first) && page.measured().allSatisfy{$0.matches(second)},"relocking adopts the other pane when it was the last moved")

    page.window.setContentSize(NSSize(width:760,height:560));page.window.layoutIfNeeded()
    for name in ["Rendering intent for A","Rendering intent for B","Black-point compensation for A","Black-point compensation for B","Simulate paper for A","Simulate paper for B","Zoom for A","Zoom for B","Lock zoom and pan together","Proof layout"] {
        let found=descendants(page.browser.view,NSControl.self).first{$0.accessibilityLabel()==name}
        try requireWork(found != nil && found?.isHiddenOrHasHiddenAncestor==false && found?.enclosingScrollView==nil,name+" stays on the proof, outside any scrolling area")
    }
    let bounds=page.browser.view.bounds
    for pane in descendants(page.browser.view,LinkedProofScroll.self) where !pane.isHiddenOrHasHiddenAncestor {
        try requireWork(pane.frame.height>=200 && bounds.insetBy(dx:-1,dy:-1).contains(pane.convert(pane.bounds,to:page.browser.view)),"each proof pane fits within a compact window · \(pane.convert(pane.bounds,to:page.browser.view)) in \(bounds)")
    }
    try verifyOrdinaryProofNavigation(owner,output:output)
    print("Verified linked and independent proof navigation, source-identified zoom and pan, native scrolling, swaps, compact controls, saved views and registered comparisons.")
}

private func verifyOrdinaryProofNavigation(_ owner:WorkInspector,output:URL)throws {
    guard let first=owner.file(owner.work.record.a) else{throw WorkError("Missing output ICC for the ordinary proof check.")}
    var work=owner.work
    work.record.proofPair=nil
    let second=work.add(try work.url(first),path:"Second comparison revision.icc")
    work.record.b=second.id
    let plain=try WorkInspector(work:work,library:owner.library,projects:{[]},didKeep:{_,_,_ in})
    defer{plain.window.close()}
    let page=try ProofPageFixture(plain);defer{page.close()}
    try verifyProofPanning(page)
    try verifyProofLayouts(page,output:output)
}

/// A magnified proof pans by dragging, and stays where it was put when a pane's settings change.
func verifyProofPanning(_ page:ProofPageFixture)throws {
    for _ in 0..<6{try page.zoom("A",by:1.25)}
    func panes()->[LinkedProofScroll] {descendants(page.browser.view,LinkedProofScroll.self).filter{!$0.isHiddenOrHasHiddenAncestor}}
    guard panes().count==2,let image=page.images.last,let pane=image.enclosingScrollView as? LinkedProofScroll else{throw WorkError("Missing soft-proof panes · \(panes().count)")}
    // The canvas fills the page, so a wide image leaves little to pan vertically; start where the drag still fits.
    let reach=image.frame.height-pane.contentView.bounds.height
    try requireWork(reach>=19,"the magnified proof can be panned vertically · \(reach)")
    let start=NSPoint(x:140,y:floor(min(125,reach-19)))
    pane.move(to:start);page.window.layoutIfNeeded()
    try dragProof(image,dx:-28,dy:19)
    let offset=NSPoint(x:start.x+28,y:start.y+19)
    func checkPosition(_ action:String)throws {
        let origins=panes().map{$0.contentView.bounds.origin}
        try requireWork(origins.count==2 && origins.allSatisfy{abs($0.x-offset.x)<1.5 && abs($0.y-offset.y)<1.5},"both proof panes after \(action) · expected \(offset), saw \(origins)")
    }
    try checkPosition("dragging the image")
    for name in ["Black-point compensation for A","Simulate paper for B"] {
        let previous=page.images[0].image
        try page.control(NSButton.self,name).performClick(nil);page.window.layoutIfNeeded()
        try requireWork(page.images[0].image !== previous || name.hasSuffix("B"),name+" redraws its pane")
        try checkPosition(name)
    }
    for _ in 0..<2 {
        let intent=try page.control(NSSegmentedControl.self,"Rendering intent for A"),previous=page.images[0].image
        intent.selectedSegment=1-intent.selectedSegment;_=intent.sendAction(intent.action,to:intent.target);page.window.layoutIfNeeded()
        try requireWork(page.images[0].image !== previous && page.images[0].accessibilityLabel()?.contains(intent.selectedSegment==1 ? "Perceptual":"Relative colorimetric")==true,"the intent redraws the visible proof and names itself")
        try checkPosition("changing the intent")
    }
    let width=page.images[0].frame.width
    try page.zoom("A",by:0.8)
    try requireWork(page.images[0].frame.width<width,"proof zoom reduces image width")
    for _ in 0..<5{try page.zoom("A",by:0.8)}
    print("Verified drag-to-pan and stationary proof detail through intent, BPC and paper changes.")
}

func verifyProofLayouts(_ page:ProofPageFixture,output:URL)throws {
    func panes()->[LinkedProofScroll] {descendants(page.browser.view,LinkedProofScroll.self)}
    let named=page.subjects()
    try page.press("Swap A and B")
    try requireWork(page.subjects()==[named[1],named[0]] && page.browser.selected.count>=1,"swap exchanges the painted proofs")
    for _ in 0..<5{try page.zoom("A",by:1.25)}
    guard let canvas=page.images.first,let host=panes().first,let stage=host.superview else{throw WorkError("Missing proof images.")}
    // Off-center, yet far enough from the image's edges that the full-width split view can center there too.
    let spare=canvas.frame.width-stage.bounds.width
    try requireWork(spare>0,"the magnified proof is wider than the whole canvas · \(spare)")
    host.move(to:.init(x:canvas.frame.width/2+min(40,spare/4)-host.contentView.bounds.width/2,y:265))
    let width=canvas.frame.width,focus=host.contentView.bounds
    try page.choose(.split)
    guard let wide=page.images.first,let single=panes().first else{throw WorkError("Missing split proof.")}
    let splitFocus=single.contentView.bounds
    try requireWork(panes()[1].isHidden && wide.overlayImage != nil && abs(width-wide.frame.width)<2 && abs(splitFocus.midX/wide.frame.width-focus.midX/width)<0.004 && abs(splitFocus.midY-focus.midY)<2,"split keeps detail centered at the same magnification · hidden \(panes()[1].isHidden), width \(width) → \(wide.frame.width), focus \(focus) → \(splitFocus)")
    guard let handle=wide.subviews.compactMap({$0 as? NSControl}).first(where:{$0.accessibilityLabel()=="Proof split position"}) else{throw WorkError("Missing draggable divider.")}
    let visible=wide.visibleImageRect
    func event(_ type:NSEvent.EventType,_ x:CGFloat)->NSEvent{
        let point=wide.convert(NSPoint(x:visible.minX+x*visible.width,y:visible.midY),to:nil)
        return NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],timestamp:0,windowNumber:page.window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1)!
    }
    let down=event(.leftMouseDown,0.5)
    guard let content=page.window.contentView,let parent=content.superview else{throw WorkError("Missing proof window.")}
    try requireWork(content.hitTest(parent.convert(down.locationInWindow,from:nil))===handle,"divider receives clicks over image")
    handle.mouseDown(with:down);handle.mouseDragged(with:event(.leftMouseDragged,0.72))
    try requireWork(abs(wide.presentation.split-0.72)<0.005 && single.contentView.bounds==splitFocus,"moving the divider keeps the image still")
    _=handle.accessibilityPerformDecrement()
    try requireWork(abs(wide.presentation.split-0.67)<0.005,"divider can be adjusted without dragging")
    try page.choose(.overlay)
    let slider=try page.control(NSSlider.self,"Opacity of B")
    slider.doubleValue=0.31;_=slider.sendAction(slider.action,to:slider.target)
    guard let layered=page.images.first else{throw WorkError("Missing overlay proof.")}
    try requireWork(layered.presentation.opacity==0.31 && layered.overlayImage != nil && abs(panes()[0].contentView.bounds.midX-splitFocus.midX)<2,"overlay keeps both rendered images, its opacity and the framing")
    let over=page.subjects()
    try page.press("Swap A and B")
    try requireWork(page.subjects()==[over[1],over[0]] && page.images.first?.overlayImage != nil && page.images.first?.presentation.opacity==0.31,"overlay swaps base and top proof and keeps its opacity")
    try page.choose(.pair)
    try requireWork(!panes()[1].isHidden && page.images.first?.overlayImage==nil && panes()[0].contentView.bounds.origin==panes()[1].contentView.bounds.origin,"return to locked proof panes")
    for _ in 0..<5{try page.zoom("A",by:0.8)}
    try page.choose(.split);try captureWindow(page.window,to:output.appendingPathComponent("Split proof.png"))
    try page.choose(.overlay);try captureWindow(page.window,to:output.appendingPathComponent("Overlay proof.png"))
    let views=try page.control(NSSegmentedControl.self,"Inspect view")
    for index in [0,2] {views.selectedSegment=index;_=views.sendAction(views.action,to:views.target);page.window.layoutIfNeeded()}
    try requireWork(try page.control(NSSegmentedControl.self,"Proof layout").selectedSegment==ProofLayout.overlay.rawValue,"the layout survives a visit to another view")
    let size=page.window.contentView?.frame.size ?? .zero
    page.window.setContentSize(NSSize(width:760,height:560));page.window.layoutIfNeeded()
    try page.choose(.split)
    guard let image=page.images.first else{throw WorkError("Missing compact split view.")}
    try requireWork(image.visibleImageRect.width>200 && image.visibleImageRect.height>100 && image.presentation.layout == .split,"split stays a usable canvas in a narrow window")
    page.window.setContentSize(size);try page.choose(.pair)
    try verifyCompositePixels()
    print("Verified A/B identity, linked detail, split dragging, overlay visibility and opacity, and composited pixels.")
}

private func verifyCompositePixels()throws {
    let size=NSSize(width:120,height:60),canvas=ProofImageView(frame:NSRect(origin:.zero,size:size))
    func solid(_ color:NSColor)->NSImage{NSImage(size:size,flipped:false){rect in color.setFill();rect.fill();return true}}
    let window=NSWindow(contentRect:canvas.frame,styleMask:.borderless,backing:.buffered,defer:false)
    window.contentView=canvas;window.layoutIfNeeded()
    defer{withExtendedLifetime(window){}}
    canvas.image=solid(.black);canvas.overlayImage=solid(.white)
    func value(_ x:Int)throws->CGFloat{
        canvas.needsDisplay=true
        guard let bitmap=canvas.bitmapImageRepForCachingDisplay(in:canvas.bounds) else{throw WorkError("Missing proof bitmap.")}
        canvas.cacheDisplay(in:canvas.bounds,to:bitmap)
        guard let color=bitmap.colorAt(x:bitmap.pixelsWide*x/120,y:bitmap.pixelsHigh/2)?.usingColorSpace(.sRGB) else{throw WorkError("Missing composited pixel.")}
        return color.redComponent
    }
    canvas.presentation.layout = .overlay
    for alpha:CGFloat in [0,0.5,1]{
        canvas.presentation.opacity=alpha
        let pixel=try value(25)
        try requireWork(alpha==0 ? pixel<0.02:alpha==1 ? pixel>0.98:(0.2...0.85).contains(pixel),"overlay pixel at opacity \(alpha) was \(pixel)")
    }
    canvas.presentation.layerVisible=false
    try requireWork(try value(90)<0.02,"hidden overlay paints only base")
    canvas.presentation.layout = .split;canvas.presentation.split=0.6
    let left=try value(30),right=try value(94)
    try requireWork(left<0.02 && right>0.98,"wipe shows aligned base on left and overlay on right (\(left), \(right))")
}

func captureWindow(_ window:NSWindow,to url:URL)throws{
    window.layoutIfNeeded()
    let frame=window.contentView!.superview!
    guard let bitmap=frame.bitmapImageRepForCachingDisplay(in:frame.bounds) else{throw WorkError("No native window snapshot.")}
    frame.cacheDisplay(in:frame.bounds,to:bitmap)
    try bitmap.representation(using:.png,properties:[:])!.write(to:url)
}
