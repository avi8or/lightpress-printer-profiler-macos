import AppKit

/// A trailing inspector shared by project stages and standalone file windows.
final class ContextInspector:NSViewController {
    static let toolbarID=NSToolbarItem.Identifier("context-inspector")
    let tabs=NSSegmentedControl(labels:["Summary","Files"],trackingMode:.selectOne,target:nil,action:nil)
    private let content=NSStackView(),scroll=NSScrollView()
    /// Names the pane's two tabs for the page it describes; the second is the reference tab.
    func setTabs(_ titles:[String]){
        guard titles != (0..<tabs.segmentCount).map({tabs.label(forSegment:$0) ?? ""}) else{return}
        for (index,title) in titles.enumerated() {tabs.setLabel(title,forSegment:index);tabs.setWidth(0,forSegment:index)}
        tabs.selectedSegment=0
    }
    /// Shows the first tab, or the reference tab.
    func show(files:Bool){tabs.selectedSegment=files ? 1:0;refresh()}
    var populate:((ContextInspector,Bool)->Void)?
    lazy var item:NSSplitViewItem={
        let item=NSSplitViewItem(inspectorWithViewController:self)
        item.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        item.minimumThickness=236;item.maximumThickness=340
        item.preferredThicknessFraction=0.25;item.canCollapse=true;item.isCollapsed=true
        return item
    }()
    override func loadView(){
        let panel=NSVisualEffectView()
        panel.material = .sidebar;panel.blendingMode = .withinWindow
        view=panel
        tabs.selectedSegment=0;tabs.target=self;tabs.action=#selector(refresh)
        tabs.setAccessibilityLabel("Inspector section")
        let document=WorkFlippedView()
        scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true;scroll.drawsBackground=false
        scroll.documentView=document
        content.orientation = .vertical;content.alignment = .leading;content.spacing=12
        for v in [scroll,document,tabs,content]{v.translatesAutoresizingMaskIntoConstraints=false}
        panel.addSubview(tabs);panel.addSubview(scroll);document.addSubview(content)
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo:panel.safeAreaLayoutGuide.topAnchor,constant:14),tabs.centerXAnchor.constraint(equalTo:panel.centerXAnchor),
            scroll.topAnchor.constraint(equalTo:tabs.bottomAnchor,constant:14),scroll.bottomAnchor.constraint(equalTo:panel.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo:panel.leadingAnchor),scroll.trailingAnchor.constraint(equalTo:panel.trailingAnchor),
            document.topAnchor.constraint(equalTo:scroll.contentView.topAnchor),document.leadingAnchor.constraint(equalTo:scroll.contentView.leadingAnchor),document.widthAnchor.constraint(equalTo:scroll.contentView.widthAnchor),
            content.topAnchor.constraint(equalTo:document.topAnchor,constant:6),content.bottomAnchor.constraint(equalTo:document.bottomAnchor,constant:-16),
            content.leadingAnchor.constraint(equalTo:document.leadingAnchor,constant:16),content.trailingAnchor.constraint(equalTo:document.trailingAnchor,constant:-16)])
    }
    func toolbarItem()->NSToolbarItem{
        let button=NSToolbarItem(itemIdentifier:Self.toolbarID)
        button.label="Inspector";button.toolTip="Show or hide the inspector"
        button.image=NSImage(systemSymbolName:"sidebar.right",accessibilityDescription:button.label)
        button.target=self;button.action=#selector(togglePane)
        return button
    }
    @objc func togglePane(){item.isCollapsed.toggle();if !item.isCollapsed{refresh()}}
    @objc func refresh(){
        for child in content.arrangedSubviews{child.removeFromSuperview()}
        populate?(self,tabs.selectedSegment==1)
    }
    func add(_ child:NSView,full:Bool=false){
        content.addArrangedSubview(child)
        if full{child.widthAnchor.constraint(equalTo:content.widthAnchor).isActive=true}
    }
    func field(_ title:String,_ value:String){
        let text=NSTextField(wrappingLabelWithString:value)
        text.isSelectable=true;text.font = .preferredFont(forTextStyle:.body)
        let field=workStack([inspectorHeading(title),text],vertical:true);field.spacing=3
        add(field,full:true);text.widthAnchor.constraint(equalTo:field.widthAnchor).isActive=true
    }
}
