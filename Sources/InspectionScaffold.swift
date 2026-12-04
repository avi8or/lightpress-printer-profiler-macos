import AppKit

/// Verification scaffolding. The app shows every inspection as a page of the workspace window; the older checks
/// resize, close and look inside a window that holds one inspection alone, so they host it in this scratch window.
final class InspectionScaffold:NSObject,NSWindowDelegate,NSToolbarDelegate {
    let window:NSWindow
    private(set) weak var inspection:WorkInspector?
    private let pane=ContextInspector(),preferred:NSSize
    init(showing mode:String){
        switch mode {
        case "Details":preferred=NSSize(width:1180,height:780)
        default:preferred=NSSize(width:1080,height:720)
        }
        window=WorkDropWindow(contentRect:.init(origin:.zero,size:preferred),styleMask:[.titled,.resizable,.closable,.miniaturizable],backing:.buffered,defer:false)
        super.init()
        window.minSize=NSSize(width:740,height:520)
        window.tabbingMode = .preferred;window.tabbingIdentifier="inspection"
        window.isReleasedWhenClosed=false;window.delegate=self
    }
    func adopt(_ inspection:WorkInspector){
        self.inspection=inspection;inspection.hostObject=self
        window.title=inspection.work.record.name
        let main=NSViewController(),split=NSSplitViewController()
        main.view=inspection.page;split.splitView.isVertical=true
        split.addSplitViewItem(NSSplitViewItem(viewController:main))
        split.addSplitViewItem(pane.item);window.contentViewController=split
        inspection.use(inspector:pane)
        let toolbar=NSToolbar(identifier:"work-inspector")
        toolbar.delegate=self;toolbar.displayMode = .iconOnly
        window.toolbarStyle = .unified;window.toolbar=toolbar
        inspection.present={[weak self] _ in self?.window.makeKeyAndOrderFront(nil)}
        inspection.dismiss={[weak self] in self?.window.close()}
        inspection.placeChanged={[weak self] title,kind in self?.window.title=title;self?.window.subtitle=kind}
        // Sized last: taking the content in shrinks the window to what the content needs.
        window.fitOpeningContent(preferred)
    }
    func toolbarAllowedItemIdentifiers(_ toolbar:NSToolbar)->[NSToolbarItem.Identifier] {
        [WorkInspector.backID,.flexibleSpace,ContextInspector.toolbarID]
    }
    func toolbarDefaultItemIdentifiers(_ toolbar:NSToolbar)->[NSToolbarItem.Identifier]{toolbarAllowedItemIdentifiers(toolbar)}
    func toolbar(_ toolbar:NSToolbar,itemForItemIdentifier id:NSToolbarItem.Identifier,willBeInsertedIntoToolbar flag:Bool)->NSToolbarItem? {
        guard id==WorkInspector.backID else{return id==ContextInspector.toolbarID ? pane.toolbarItem():nil}
        let back=NSToolbarItem(itemIdentifier:id)
        back.label="Back";back.image=NSImage(systemSymbolName:"chevron.left",accessibilityDescription:back.label)
        back.target=inspection;back.action=#selector(WorkInspector.goBack(_:));back.isNavigational=true
        return back
    }
    func windowWillClose(_ notification:Notification){inspection?.finish()}
}

extension WorkInspector {
    /// Verification only: an inspection in a scratch window of its own.
    convenience init(work:OpenWork,library:URL,projects:@escaping()->[(UUID,String,String)],didKeep:@escaping(URL,WorkRecord,String?)throws->Void)throws {
        let scaffold=InspectionScaffold(showing:work.record.mode)
        try self.init(work:work,library:library,projects:projects,didKeep:didKeep,window:scaffold.window)
        scaffold.adopt(self)
    }
}
