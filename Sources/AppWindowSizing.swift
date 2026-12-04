import AppKit

enum AppWindowSizing {
    static let workspaceContent=NSSize(width:1440,height:900)

    static func frame(for preferredFrameSize:NSSize,within visible:NSRect)->NSRect {
        let margin:CGFloat=16
        let width=min(preferredFrameSize.width,max(1,visible.width-2*margin))
        let height=min(preferredFrameSize.height,max(1,visible.height-2*margin))
        return NSRect(x:floor(visible.midX-width/2),y:floor(visible.midY-height/2),width:width,height:height)
    }
}

extension NSScrollView {
    /// Keep the containing split pane flexible when an individual form or table needs more width.
    func allowHorizontalOverflow(of document:NSView) {
        hasHorizontalScroller=true;autohidesScrollers=true
        let width=document.widthAnchor.constraint(equalTo:contentView.widthAnchor)
        width.priority = .defaultLow
        NSLayoutConstraint.activate([width,document.widthAnchor.constraint(greaterThanOrEqualTo:contentView.widthAnchor)])
    }
}

func inspectorStageViewport(_ page:NSView)->NSScrollView {
    let scroll=NSScrollView(),document=WorkFlippedView()
    scroll.drawsBackground=false;scroll.hasVerticalScroller=true
    scroll.documentView=document;document.addSubview(page)
    document.translatesAutoresizingMaskIntoConstraints=false;page.translatesAutoresizingMaskIntoConstraints=false
    scroll.allowHorizontalOverflow(of:document)
    let clip=scroll.contentView,height=document.heightAnchor.constraint(equalTo:clip.heightAnchor)
    height.priority = .defaultLow
    NSLayoutConstraint.activate([document.leadingAnchor.constraint(equalTo:clip.leadingAnchor),document.topAnchor.constraint(equalTo:clip.topAnchor),
        document.heightAnchor.constraint(greaterThanOrEqualTo:clip.heightAnchor),height,page.topAnchor.constraint(equalTo:document.topAnchor),
        page.bottomAnchor.constraint(equalTo:document.bottomAnchor),page.leadingAnchor.constraint(equalTo:document.leadingAnchor),
        page.trailingAnchor.constraint(equalTo:document.trailingAnchor)])
    return scroll
}

extension NSWindow {
    /// For sheets, the parent supplies the display and the room: a sheet opens no larger than its window's content.
    func fitOpeningContent(_ preferred:NSSize,relativeTo parent:NSWindow?=nil) {
        guard let screen=parent?.screen ?? NSApp.keyWindow?.screen ?? NSScreen.main else {
            setContentSize(preferred)
            return
        }
        let ideal=frameRect(forContentRect:NSRect(origin:.zero,size:preferred)).size
        var available=screen.visibleFrame
        if let parent {
            let attachment=parent.convertToScreen(parent.contentLayoutRect).maxY
            available.size.width=min(available.width,parent.frame.width)
            available.size.height=min(available.height,max(0,attachment-available.minY),parent.contentLayoutRect.height)
        }
        var frame=AppWindowSizing.frame(for:ideal,within:available)
        let minimum=frameRect(forContentRect:NSRect(origin:.zero,size:contentMinSize)).size
        frame.size.width=min(screen.visibleFrame.width,max(frame.width,minSize.width,minimum.width))
        frame.size.height=min(screen.visibleFrame.height,max(frame.height,minSize.height,minimum.height))
        if parent != nil {
            setContentSize(contentRect(forFrameRect:frame).size)
        }else{
            frame.origin=NSPoint(x:floor(available.midX-frame.width/2),y:floor(available.midY-frame.height/2))
            setFrame(frame,display:false)
        }
    }
}
