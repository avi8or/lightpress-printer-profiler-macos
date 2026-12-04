import AppKit

extension WorkGrid {
    func preferredViewport(maxRows:Int?=nil)->NSSize {
        tile()
        let count=min(rows.count,maxRows ?? rows.count)
        let columnInset=table.numberOfColumns>0 ? max(0,table.rect(ofColumn:0).minX):0
        let rowInset=rows.isEmpty ? 0:max(0,table.rect(ofRow:0).minY)
        let width=table.tableColumns.reduce(2*columnInset){$0+$1.width+table.intercellSpacing.width}
        let height=(table.headerView?.frame.height ?? 0)+2*rowInset+CGFloat(max(1,count))*(table.rowHeight+table.intercellSpacing.height)
        return NSScrollView.frameSize(forContentSize:NSSize(width:ceil(width),height:ceil(height)),
            horizontalScrollerClass:NSScroller.self,verticalScrollerClass:NSScroller.self,
            borderType:borderType,controlSize:.regular,scrollerStyle:scrollerStyle)
    }
}

/// A form with one red line under it for what stops it being confirmed. The confirm button is off until `problem`
/// returns nil: an empty problem only waits, any other is shown. The sheet stays up while the entry is put right,
/// so nothing typed is lost. Call `refresh` when a control that is not one of `fields` changes.
func formGate(_ form:NSView,confirm:NSButton,watching fields:[LiveTextField],problem:@escaping()->String?)->(view:NSView,refresh:()->Void) {
    let note=NSTextField(labelWithString:" ");note.font = .systemFont(ofSize:12);note.textColor = .systemRed
    note.lineBreakMode = .byTruncatingTail;note.setAccessibilityLabel("Problem with this form")
    note.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
    let both=workStack([form,note],vertical:true)
    for view in [form,note] {view.widthAnchor.constraint(equalTo:both.widthAnchor).isActive=true}
    let refresh={[weak confirm,weak note] in
        let found=problem()
        confirm?.isEnabled=found==nil;note?.stringValue=found.flatMap{$0.isEmpty ? nil:$0} ?? " "
    }
    for field in fields {field.changed={_ in refresh()}}
    refresh();return (both,refresh)
}

/// A pop-up button that reports each choice as it is made.
final class LivePopUpButton:NSPopUpButton {
    var changed:(()->Void)? {didSet{target=self;action=#selector(choose)}}
    @objc private func choose(){changed?()}
}

extension NSAlert {
    func fitAccessory(_ form:NSView,relativeTo parent:NSWindow,preferredWidth:CGFloat=0) {
        let available=parent.contentLayoutRect.size,screen=parent.screen?.visibleFrame.size ?? available
        let ideal=(form as? WorkGrid)?.preferredViewport() ?? form.fittingSize
        let width=max(1,min(max(preferredWidth,ceil(ideal.width)),min(available.width,screen.width)-48))
        // Measure the native title, explanatory text and buttons at the final form width.
        let measure=NSView(frame:NSRect(x:0,y:0,width:width,height:1))
        accessoryView=measure;layout()
        let limit=max(1,floor(min(available.height,screen.height)-12-(window.frame.height-measure.frame.height)))
        let widthConstraint=form.widthAnchor.constraint(equalToConstant:width)
        widthConstraint.isActive=true
        let fullHeight=ceil(form is WorkGrid ? ideal.height:form.fittingSize.height)
        widthConstraint.isActive=false
        let size=NSSize(width:width,height:min(fullHeight,limit))
        if fullHeight<=limit || form is NSScrollView {
            form.frame=NSRect(origin:.zero,size:size);accessoryView=form
        }else{
            let scroll=NSScrollView(frame:NSRect(origin:.zero,size:size))
            scroll.hasVerticalScroller=true;scroll.drawsBackground=false
            scroll.tile()
            // The sheet can retile at attachment. A top-origin document keeps the first field in view.
            let document=WorkFlippedView(frame:NSRect(x:0,y:0,width:scroll.contentSize.width,height:fullHeight))
            document.autoresizingMask=[.width];form.frame=document.bounds;form.autoresizingMask=[.width]
            document.addSubview(form);scroll.documentView=document
            accessoryView=scroll
        }
    }
}
