import AppKit

/// An instrument tool's own words under its page: one line when closed, a transcript with an answer field when
/// open, and a window of its own when popped out. The scan page and Spot Read share it.
final class InstrumentConsole:NSObject,NSWindowDelegate {
    let host=NSView(),bar:NSStackView,text=NSTextView(),line=label("",11),entry=NSTextField()
    private let body=NSStackView(),chevron=NSButton(),popOut=NSButton(),windowTitle:String,subtitle:String
    private(set) var window:NSWindow?
    private(set) var isOpen=false
    var send:((String)->Void)?

    init(windowTitle:String,subtitle:String="") {
        self.windowTitle=windowTitle;self.subtitle=subtitle
        bar=workStack([chevron,line,popOut])
        super.init()
        text.isEditable=false;text.isRichText=false
        text.font = .monospacedSystemFont(ofSize:NSFont.preferredFont(forTextStyle:.callout).pointSize,weight:.regular)
        text.textContainerInset=NSSize(width:6,height:6);text.setAccessibilityLabel("Instrument console")
        let log=NSScrollView();log.documentView=text;log.hasVerticalScroller=true;log.autohidesScrollers=true;log.borderType = .bezelBorder
        text.autoresizingMask=[.width];text.isVerticallyResizable=true
        entry.placeholderString="Instrument response";entry.setAccessibilityLabel("Instrument response")
        entry.target=self;entry.action=#selector(sendEntry);entry.setContentHuggingPriority(.defaultLow,for:.horizontal)
        let answer=workStack([entry,WorkButton("Send"){[weak self] in self?.sendEntry()}])
        body.orientation = .vertical;body.alignment = .leading;body.spacing=8;body.edgeInsets = .init(top:10,left:14,bottom:10,right:14)
        body.addArrangedSubview(log);body.addArrangedSubview(answer)
        NSLayoutConstraint.activate([log.widthAnchor.constraint(equalTo:body.widthAnchor,constant:-28),answer.widthAnchor.constraint(equalTo:log.widthAnchor),
            log.heightAnchor.constraint(greaterThanOrEqualToConstant:96)])
        chevron.bezelStyle = .accessoryBarAction;chevron.isBordered=false;chevron.imagePosition = .imageLeading
        chevron.title="Console";chevron.font = .systemFont(ofSize:12,weight:.semibold);chevron.target=self;chevron.action=#selector(toggle)
        line.font = .monospacedSystemFont(ofSize:11,weight:.regular);line.textColor = .secondaryLabelColor;line.lineBreakMode = .byTruncatingTail
        line.setContentCompressionResistancePriority(.defaultLow,for:.horizontal);line.setContentHuggingPriority(.init(1),for:.horizontal)
        line.setAccessibilityLabel("Latest console line")
        popOut.bezelStyle = .accessoryBarAction;popOut.isBordered=false;popOut.imagePosition = .imageLeading
        popOut.image=NSImage(systemSymbolName:"macwindow.on.rectangle",accessibilityDescription:nil)
        popOut.font = .systemFont(ofSize:12);popOut.target=self;popOut.action=#selector(togglePopOut)
        for button in [chevron,popOut] {button.setContentHuggingPriority(.required,for:.horizontal)}
        bar.distribution = .fill;bar.edgeInsets = .init(top:5,left:12,bottom:5,right:12)
        show(false)
    }
    func append(_ words:String) {
        // The terminal's carriage returns would each show as a line of their own.
        let words=words.replacingOccurrences(of:"\r",with:"")
        text.textStorage?.append(NSAttributedString(string:words,attributes:[.font:text.font!,.foregroundColor:NSColor.textColor]))
        text.scrollToEndOfDocument(nil)
        line.stringValue=text.string.suffix(400).split(separator:"\n").last{!$0.allSatisfy(\.isWhitespace)}.map{$0.trimmingCharacters(in:.whitespaces)} ?? ""
    }
    /// The last few lines, for when the tool ends by itself.
    var lastWords:String {text.string.split(separator:"\n").filter{!$0.allSatisfy(\.isWhitespace)}.suffix(4).joined(separator:"\n")}
    @objc private func sendEntry(){send?(entry.stringValue+"\r");entry.stringValue=""}
    func show(_ open:Bool) {
        isOpen=open
        let docked=window==nil
        chevron.image=NSImage(systemSymbolName:open && docked ? "chevron.down":"chevron.up",accessibilityDescription:nil)
        chevron.setAccessibilityLabel(open && docked ? "Hide console":"Show console")
        host.subviews.forEach{$0.removeFromSuperview()}
        host.constraints.forEach{host.removeConstraint($0)}
        if open && docked {
            body.translatesAutoresizingMaskIntoConstraints=false;host.addSubview(body)
            NSLayoutConstraint.activate([body.topAnchor.constraint(equalTo:host.topAnchor),body.bottomAnchor.constraint(equalTo:host.bottomAnchor),
                body.leadingAnchor.constraint(equalTo:host.leadingAnchor),body.trailingAnchor.constraint(equalTo:host.trailingAnchor),
                host.heightAnchor.constraint(lessThanOrEqualToConstant:170)])
            // The console takes its full height only where the page has it to give.
            let tall=host.heightAnchor.constraint(equalToConstant:170);tall.priority = .init(490);tall.isActive=true
        }else{host.heightAnchor.constraint(equalToConstant:0).isActive=true}
        popOut.title=docked ? "Pop Out":"Dock";popOut.setAccessibilityLabel(docked ? "Pop out console":"Dock console")
    }
    @objc func toggle() {
        if let window {window.makeKeyAndOrderFront(nil);return}
        show(!isOpen)
    }
    /// Moves the console to a window of its own, or brings it back.
    @objc func togglePopOut() {
        if let window {window.close();return}
        let made=NSWindow(contentRect:.init(x:0,y:0,width:700,height:420),styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:false)
        made.title=windowTitle;made.subtitle=subtitle;made.isReleasedWhenClosed=false;made.contentMinSize=NSSize(width:420,height:220);made.delegate=self
        window=made;show(false)
        body.removeFromSuperview();body.translatesAutoresizingMaskIntoConstraints=true
        body.frame=made.contentView!.bounds;body.autoresizingMask=[.width,.height]
        made.contentView!.addSubview(body);made.initialFirstResponder=entry
        made.fitOpeningContent(NSSize(width:700,height:420));made.makeKeyAndOrderFront(nil)
        text.scrollToEndOfDocument(nil)
    }
    func windowWillClose(_ notification:Notification) {
        // Closing its window puts the console back on the page, open, where it was taken from.
        body.removeFromSuperview();window=nil;show(true)
        DispatchQueue.main.async{[weak self] in self?.text.scrollToEndOfDocument(nil)}
    }
    func close() {if let window {window.delegate=nil;self.window=nil;window.close()}}
}
