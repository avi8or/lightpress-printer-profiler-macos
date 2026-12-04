import AppKit
import ImageIO

struct ImportedTargetDesign {
    let file:WorkFile,url:URL,pages:[URL]
    var companions:[(WorkFile,URL)]
    var requiresRoles:Bool
    init(file:WorkFile,url:URL,pages:[URL],companions:[(WorkFile,URL)]=[],requiresRoles:Bool=false){
        self.file=file;self.url=url;self.pages=pages;self.companions=companions;self.requiresRoles=requiresRoles
    }
    init(file:WorkFile,folder:URL,members:[WorkFile]){
        let stem=(file.path as NSString).deletingPathExtension
        let pages=members.filter{ member in
            guard member.isPage else{return false}
            let name=(member.path as NSString).deletingPathExtension
            return name==stem || (name.hasPrefix(stem+"_") && Int(name.dropFirst(stem.count+1)) != nil)
        }.sorted{$0.path.localizedStandardCompare($1.path) == .orderedAscending}
        let parent=(file.path as NSString).deletingLastPathComponent
        let related=members.filter{($0.path as NSString).deletingLastPathComponent==parent && ChartAssets.sidecars.contains($0.name)}+pages
        self.init(file:file,url:OpenWork.member(file,folder),pages:pages.map{OpenWork.member($0,folder)},
                  companions:related.map{($0,OpenWork.member($0,folder))},requiresRoles:ChartAssets.requiresRoles(related.map(\.name)))
    }
}

private final class TargetPagePreview:NSImageView {
    override var intrinsicContentSize:NSSize {
        NSSize(width:NSView.noIntrinsicMetric,height:NSView.noIntrinsicMetric)
    }
}

final class ImportedTargetView:NSStackView {
    let source:ImportedTargetDesign
    private let pagePicker=NSPopUpButton(),preview=TargetPagePreview(),pageStatus=NSTextField(labelWithString:"")
    init(source:ImportedTargetDesign,layout:Bool) {
        self.source=source
        super.init(frame:.zero)
        orientation = .vertical;alignment = .leading;spacing=10
        edgeInsets=NSEdgeInsets(top:6,left:16,bottom:12,right:16)
        addArrangedSubview(inspectorHeading(source.file.name))
        do {
            guard let table=try WorkTable.read(source.url,indexOnly:true).first,table.kind=="CTI2",
                  source.file.digest==table.sourceDigest,let rgb=table.indices(rgbFields),
                  let id=table.fields.firstIndex(of:"SAMPLE_ID"),!table.rows.isEmpty else{throw WorkError("Unable to verify the saved RGB chart.")}
            var facts=["\(table.rows.count) patches"]
            if table.paddingCount>0{facts.append("\(table.paddingCount) strip padding positions")}
            if layout {
                if let size=table.metadata["PAPER_SIZE"]{facts.append(size.replacingOccurrences(of:"x",with:" × ")+" mm")}
                if let n=table.metadata["STEPS_IN_PASS"]{facts.append(n+" patches per pass")}
            }
            addArrangedSubview(label(facts.joined(separator:"   ·   "),13))
            if layout && !source.pages.isEmpty {
                for url in source.pages{pagePicker.addItem(withTitle:url.lastPathComponent)}
                pagePicker.target=self;pagePicker.action=#selector(showPage)
                pagePicker.setAccessibilityLabel("Target page")
                addArrangedSubview(pagePicker);addArrangedSubview(pageStatus)
                preview.imageScaling = .scaleProportionallyUpOrDown
                fillWidth(preview);showPage()
                return
            }
            let cube=RecipeCube()
            cube.imported=try table.rows.map{row in
                guard let values=table.values(row,rgb),values.allSatisfy({(0...100).contains($0)}) else{throw WorkError("Invalid RGB recipe for patch "+row[id]+".")}
                let color=NSColor(srgbRed:values[0]/100,green:values[1]/100,blue:values[2]/100,alpha:1)
                return (row[id],values.map{CGFloat($0)*2.55},color)
            }
            let map=ChartCoverage(table,[])
            map.recipeColors=cube.imported.map(\.color);map.setAccessibilityLabel("Recorded patch locations")
            let hasMap=map.positions.contains{$0 != nil}
            let cols=([id]+[table.fields.firstIndex(of:"SAMPLE_LOC")].compactMap{$0}+rgb)
            let grid=WorkGrid(cols.map{table.fields[$0]},table.rows.map{row in cols.map{row[$0]}},title:"Imported patch recipes"){[weak cube,weak map] i in cube?.importedSelection=i;map?.selected=i}
            let select:(Int)->Void={ [weak grid] i in
                grid?.table.selectSourceRow(i)
            }
            map.onPatch=select;cube.chooseImported=select
            if layout {
                addArrangedSubview(label(hasMap ? "Recorded patch locations":"No page images or mapped patch locations in this import.",13))
                if hasMap {fillWidth(map);map.heightAnchor.constraint(equalTo:heightAnchor,multiplier:0.45).isActive=true}
            }else{
                let canvases=NSStackView(views:hasMap ? [map,cube]:[cube])
                canvases.distribution = .fillEqually;canvases.alignment = .height
                fillWidth(canvases);canvases.heightAnchor.constraint(equalTo:heightAnchor,multiplier:0.42).isActive=true
                cube.setAccessibilityLabel("Imported RGB recipes")
            }
            fillWidth(grid);select(0)
        }catch{addArrangedSubview(label(error.localizedDescription,13))}
    }
    required init?(coder:NSCoder){fatalError()}
    private func fillWidth(_ child:NSView){
        addArrangedSubview(child);child.widthAnchor.constraint(equalTo:widthAnchor,constant:-32).isActive=true
    }
    @objc private func showPage(){
        let index=pagePicker.indexOfSelectedItem
        guard source.pages.indices.contains(index) else{return}
        let url=source.pages[index]
        let options:[CFString:Any]=[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:2200]
        guard let sourceImage=CGImageSourceCreateWithURL(url as CFURL,nil),
              let image=CGImageSourceCreateThumbnailAtIndex(sourceImage,0,options as CFDictionary) else{
            preview.image=nil;pageStatus.stringValue="Unable to open "+url.lastPathComponent;return
        }
        preview.image=NSImage(cgImage:image,size:.zero);preview.setAccessibilityLabel(url.lastPathComponent)
        pageStatus.stringValue="Page \(index+1) of \(source.pages.count)"
    }
}
