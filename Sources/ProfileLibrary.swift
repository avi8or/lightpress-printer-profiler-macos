import AppKit

/// One ICC profile the app can show, wherever its file lives.
struct CatalogProfile:Equatable {
    enum Source:Int {case project,imported,colorSync}
    let url:URL,name:String,source:Source,origin:String
    let purpose:String,space:String,version:String
    /// The file's contents, hashed; empty when not known. Two entries with the same digest are the same profile.
    var digest=""
    /// The light and observer retained for this occurrence. A missing receipt uses the standard comparison basis.
    var basis:ProfileBasis?
    var occurrence:UUID?
    var facts:String {purpose+" · "+space.trimmingCharacters(in:.whitespaces)+" · ICC "+version}
}

enum ProfileCatalog {
    /// macOS keeps installed profiles in these three places; the last is the signed-in user's own folder.
    static var colorSyncFolders:[(label:String,url:URL)] {
        [("System",URL(fileURLWithPath:"/System/Library/ColorSync/Profiles")),
         ("All users",URL(fileURLWithPath:"/Library/ColorSync/Profiles")),
         ("This user",FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/ColorSync/Profiles"))]
    }
    /// Nil for a file that is not a readable ICC profile, so one bad file cannot empty the list.
    static func entry(_ url:URL,source:CatalogProfile.Source,origin:String,name:String?=nil,basis:ProfileBasis?=nil,occurrence:UUID?=nil)->CatalogProfile? {
        guard let icc=try? WorkICC(url) else{return nil}
        return CatalogProfile(url:url,name:name ?? icc.name,source:source,origin:origin,purpose:icc.purpose,space:icc.space,version:icc.version,digest:icc.digest,basis:basis,occurrence:occurrence)
    }
    static func scan(_ folders:[(label:String,url:URL)])->[CatalogProfile] {
        var found=[CatalogProfile]()
        for folder in folders {
            guard let files=FileManager.default.enumerator(at:folder.url,includingPropertiesForKeys:nil,options:[.skipsHiddenFiles]) else{continue}
            for case let url as URL in files where ["icc","icm"].contains(url.pathExtension.lowercased()) {
                if let profile=entry(url,source:.colorSync,origin:folder.label){found.append(profile)}
            }
        }
        return ordered(found)
    }
    /// One row per distinct profile: the same file installed in two folders, or imported and installed, is listed
    /// once, under whichever copy comes first. Every project revision keeps its own row, since its file says which
    /// project it belongs to; an import or installed copy of a revision is still folded under the project's row.
    static func distinct(_ profiles:[CatalogProfile])->[CatalogProfile] {
        var seen=Set<String>(),occurrences=Set<UUID>()
        return profiles.filter{entry in
            let firstDigest=entry.digest.isEmpty || seen.insert(entry.digest).inserted
            if let id=entry.occurrence {return occurrences.insert(id).inserted || entry.source == .project}
            return firstDigest || entry.source == .project
        }
    }
    static func matching(_ profiles:[CatalogProfile],_ search:String)->[CatalogProfile] {
        let words=search.split(separator:" ")
        guard !words.isEmpty else{return profiles}
        return profiles.filter{profile in
            let text=profile.name+" "+ProfileBrowser.sourceLabel(profile)+" "+profile.facts
            return words.allSatisfy{text.localizedCaseInsensitiveContains($0)}
        }
    }
    /// Project profiles first, then imports, then installed ones; by name within each.
    static func ordered(_ profiles:[CatalogProfile])->[CatalogProfile] {
        profiles.sorted{$0.source.rawValue != $1.source.rawValue ? $0.source.rawValue<$1.source.rawValue:$0.name.localizedStandardCompare($1.name) == .orderedAscending}
    }
}

/// The measurements a profile was built from, when it carries them: how many patches, read on what, and how closely the profile follows them.
struct ProfileMeasurements {
    let patches:Int,instrument:String?,header:[(String,String)]
    let fit:(median:Double,p95:Double,worst:Double)?
    /// The light and observer the fit is taken under, and why there is no fit when the measurements cannot be taken under them.
    let basis:ProfileBasis,fitIssue:String?
    /// Nil when there are no readable measurements.
    init?(_ icc:WorkICC,training:Data?,basis:ProfileBasis = .standard){
        guard let training,let table=(try? WorkTable.read(training))?.first,!table.rows.isEmpty else{return nil}
        patches=table.rows.count
        instrument=table.metadata["TARGET_INSTRUMENT"]
        header=["DESCRIPTOR","ORIGINATOR","CREATED","DEVICE_CLASS","COLOR_REP","TARGET_INSTRUMENT","INSTRUMENT_TYPE_SPECTRAL"].compactMap{key in table.metadata[key].map{(key,$0)}}
        self.basis=basis
        let measured:WorkTable?
        do{measured=try table.under(basis,bytes:training);fitIssue=nil}catch{measured=nil;fitIssue=error.localizedDescription}
        if let measured,let map=ColumnMap.standard(measured),let check=try? ProfileCheck(icc,table:measured,mapping:map,basis:basis),let worst=check.rows.first?.error {
            fit=(check.median,check.p95,worst)
        }else{fit=nil}
    }
    var patchLine:String {patches.formatted(.number.grouping(.automatic))+(patches==1 ? " patch":" patches")+(instrument.map{"\n"+$0} ?? "")}
    var fitLine:String {fit.map{String(format:"median %.1f\n95%% %.1f\nworst %.1f\n",$0.median,$0.p95,$0.worst)+basis.label} ?? fitIssue ?? "–"}
}

/// The Profiles page: a list of every profile beside an Inspect pane for whichever are selected.
final class ProfileBrowser:NSObject,NSTableViewDataSource,NSTableViewDelegate {
    /// The inspect pane, and the list it chooses from; the workspace puts the list in a leading pane of its own so it can be hidden.
    let view=NSView(),list=NSView(),table=NSTableView()
    /// Called when the selection changes, so the workspace can redraw its inspector pane.
    var selectionChanged:(()->Void)?
    /// The rows listed, after the search; `everything` is the whole catalogue, which the Proof panes choose from.
    private(set) var profiles=[CatalogProfile]()
    private(set) var everything=[CatalogProfile]()
    let search=NSSearchField()
    private var installed=[CatalogProfile](),local=[CatalogProfile](),scanning=false
    private var gamuts=[URL:GamutSamples]()
    private let subjects=NSStackView(),mode=NSSegmentedControl(labels:["Gamut","3D","Proof","Numbers","Readings"],trackingMode:.selectOne,target:nil,action:nil)
    private let canvas=NSView(),result=NSTextField(labelWithString:"")
    private var plot:WorkPlot?
    private var lightness=50.0
    private var meshes=[URL:GamutMesh](),looks=[URL:SolidLook]()
    /// Color spaces a gamut can be judged against, from the profiles macOS installs.
    /// "This display" has no file: it is whichever screen the window is on.
    static let references=[("This display",""),("sRGB","sRGB Profile.icc"),("Adobe RGB (1998)","AdobeRGB1998.icc"),("Display P3","Display P3.icc"),("ProPhoto RGB","ROMM RGB.icc")]
    private var reference:Int?
    private static let referenceGrey=NSColor(white:0.75,alpha:1)
    /// A reference space starts as a pale cage, so it frames the profiles without hiding them.
    private var referenceLook=SolidLook(style:.wireframe,opacity:0.5,paint:.single(ProfileBrowser.referenceGrey))
    private var paints=[Int:NSSegmentedControl](),wells=[Int:NSColorWell]()
    private var outlineCache=[URL:[[NSPoint]]]()
    private(set) lazy var solid=GamutSolid()
    private var proofing:Bool {mode.selectedSegment==2}
    private var proofImage:URL?,proofPixels:ProofPixels?
    /// The image file's date and size when its pixels were read, so a file saved over since is noticed.
    private var imageDigest:String?,imageInspection=UUID()
    /// One pane of the Proof view: a profile and how the image is rendered through it.
    private struct ProofSide {
        var profile:CatalogProfile?
        var perceptual:Bool
        // The same starting switches a file's own proof uses.
        var compensation=false,paper=true
    }
    private var sides=[ProofSide(perceptual:false),ProofSide(perceptual:true)]
    private var adopted=[URL]()
    private var presentation=ProofPresentation()
    private var stage:ProofStage?
    /// One zoom control under each pane. While the panes are locked together every control shows the same figure.
    private var zoomControls=[(slider:NSSlider,percent:NSTextField)]()
    /// What the proofed image measures through the two panes' profiles.
    struct ProofFigures {
        /// Every pixel in CIELAB as the image holds it and as each pane prints it, in ColorSync's scaling.
        var original:[Float],prints:[[Float]]
        /// Per pane, how far outside its profile's gamut each pixel lies, in ΔE*ab.
        var distances:[[Float]]
        /// ΔE*ab between the two panes' prints, across the image.
        var mean:Double,most:Double,largest:Double
        /// Per pane, the share of the image more than `tolerance` outside its gamut.
        func outside(_ tolerance:Float)->[Double] {distances.map{Double($0.filter{$0>tolerance}.count)/Double(max(1,$0.count))}}
        /// One pixel as CIELAB from a result of `ProofPixels.lab`. ColorSync's generic Lab puts neutral at one half,
        /// which is 127.5 on this scale, not 128.
        static func lab(_ values:[Float],_ pixel:Int)->Lab {Lab(l:Double(values[pixel*3])*100,a:Double(values[pixel*3+1])*255-127.5,b:Double(values[pixel*3+2])*255-127.5)}
    }
    /// A color counts as out of gamut when the profile's colorimetric tables return it further than this from where it started.
    private(set) var gamutTolerance:Float=3
    private var gradedWarning=false
    /// The pointer's color under the proof: a fixed line, so nothing moves as it fills and empties.
    private let readout=NSTextField(labelWithString:ProfileBrowser.readoutHint(nil))
    private var proofSize=(width:0,height:0)
    /// The resting line: what pointing does, and the Option gesture for the kind of mark chosen.
    static func readoutHint(_ kind:ProofMark.Kind?)->String {
        "Point at the image to read a color · "+(kind==nil ? "Option-click pins a color":kind == .line ? "Option-drag marks a line":"Option-drag marks an area")
    }
    static func readoutLine(image:Lab,a:Lab,b:Lab)->String {
        "Image  "+compact(image)+"   ·   A  "+compact(a)+"   ·   B  "+compact(b)+String(format:"   ·   A–B  %.1f ΔE*ab",((a.l-b.l)*(a.l-b.l)+(a.a-b.a)*(a.a-b.a)+(a.b-b.b)*(a.b-b.b)).squareRoot())
    }
    /// Shows the color at a point of the picture, each axis from 0 to 1, or the hint when the pointer has left it.
    func point(at place:NSPoint?){
        guard let place,let figures=proofFigures(),proofSize.width>0,figures.prints.count==2 else{readout.stringValue=Self.readoutHint(markKind);readout.textColor = .tertiaryLabelColor;return}
        let x=min(proofSize.width-1,max(0,Int(place.x*Double(proofSize.width)))),y=min(proofSize.height-1,max(0,Int(place.y*Double(proofSize.height))))
        let pixel=y*proofSize.width+x
        readout.stringValue=Self.readoutLine(image:ProofFigures.lab(figures.original,pixel),a:ProofFigures.lab(figures.prints[0],pixel),b:ProofFigures.lab(figures.prints[1],pixel))
        readout.textColor = .secondaryLabelColor
    }
    private var figuresCache:(key:String,value:ProofFigures)?
    private var gamutWarning=false,warningColor=NSColor.magenta
    /// Proof commands for the window toolbar; each is enabled only while it applies.
    /// Shown only in the Proof view, on the canvas.
    private(set) lazy var chooseImage=WorkButton("Choose Image…"){[weak self] in self?.pickImage()}
    private(set) lazy var swapSides=WorkButton("Swap A and B"){[weak self] in
        guard let self else{return}
        if let session=self.session,session.key==self.sessionKey,let pair=session.keeper.work.record.proofPair {
            let turned=self.aligned(pair).mirrored
            session.keeper.work.record.proofPair=turned
            session.keeper.work.record.a=turned.a.file;session.keeper.work.record.b=turned.b.file
        }
        self.sides.swapAt(0,1)
        // Each profile takes its own zoom and position with it.
        if var framing=self.presentation.framing {swap(&framing.a,&framing.b);framing.lastB.toggle();self.presentation.framing=framing}
        self.redraw();self.selectionChanged?()
    }
    var selected:[CatalogProfile] {table.selectedRowIndexes.filter{profiles.indices.contains($0)}.map{profiles[$0]}}

    override init(){
        super.init()
        // One column, with each profile's source under its name: the pane is too narrow for two columns of full names.
        table.addTableColumn(NSTableColumn(identifier:.init("name")));table.headerView=nil
        table.allowsMultipleSelection=true;table.rowHeight=40;table.delegate=self;table.dataSource=self
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.setAccessibilityLabel("Profiles")
        let rows=NSScrollView();rows.documentView=table;rows.hasVerticalScroller=true;rows.autohidesScrollers=true;rows.drawsBackground=false
        // The list lives in a pane the user can resize, so its columns are refitted whenever its width changes.
        rows.contentView.postsFrameChangedNotifications=true
        NotificationCenter.default.addObserver(forName:NSView.frameDidChangeNotification,object:rows.contentView,queue:.main){[weak self] _ in MainActor.assumeIsolated{self?.table.sizeToFit()}}
        // An image saved over in another app is read again on coming back, before anything shows or measures the old one.
        NotificationCenter.default.addObserver(forName:NSApplication.didBecomeActiveNotification,object:nil,queue:.main){[weak self] _ in MainActor.assumeIsolated{self?.reloadChangedImage()}}
        search.placeholderString="Search profiles";search.target=self;search.action=#selector(filter);search.sendsSearchStringImmediately=true
        search.setAccessibilityLabel("Search profiles")
        for child in [search,rows] as [NSView] {child.translatesAutoresizingMaskIntoConstraints=false;list.addSubview(child)}
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo:list.safeAreaLayoutGuide.topAnchor,constant:10),search.leadingAnchor.constraint(equalTo:list.leadingAnchor,constant:12),search.trailingAnchor.constraint(equalTo:list.trailingAnchor,constant:-12),
            rows.topAnchor.constraint(equalTo:search.bottomAnchor,constant:8),rows.leadingAnchor.constraint(equalTo:list.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo:list.trailingAnchor),rows.bottomAnchor.constraint(equalTo:list.bottomAnchor)])
        mode.selectedSegment=0;mode.target=self;mode.action=#selector(switchView);mode.setAccessibilityLabel("Inspect view")
        subjects.orientation = .horizontal;subjects.spacing=14
        let bar=NSStackView(views:[subjects,NSView(),mode]);bar.orientation = .horizontal
        result.textColor = .secondaryLabelColor;result.lineBreakMode = .byTruncatingTail
        // A long line must shorten itself, not push the pane and the window wider.
        result.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        let divider=NSBox();divider.boxType = .separator
        let pane=view
        for child in [bar,canvas,divider,result] as [NSView] {child.translatesAutoresizingMaskIntoConstraints=false;pane.addSubview(child)}
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo:pane.topAnchor),bar.leadingAnchor.constraint(equalTo:pane.leadingAnchor,constant:16),bar.trailingAnchor.constraint(equalTo:pane.trailingAnchor,constant:-16),
            canvas.topAnchor.constraint(equalTo:bar.bottomAnchor,constant:10),canvas.leadingAnchor.constraint(equalTo:pane.leadingAnchor),canvas.trailingAnchor.constraint(equalTo:pane.trailingAnchor),
            divider.topAnchor.constraint(equalTo:canvas.bottomAnchor),divider.leadingAnchor.constraint(equalTo:pane.leadingAnchor),divider.trailingAnchor.constraint(equalTo:pane.trailingAnchor),
            result.topAnchor.constraint(equalTo:divider.bottomAnchor,constant:8),result.leadingAnchor.constraint(equalTo:pane.leadingAnchor,constant:16),
            result.trailingAnchor.constraint(lessThanOrEqualTo:pane.trailingAnchor,constant:-16),result.bottomAnchor.constraint(equalTo:pane.bottomAnchor,constant:-10)])
        redraw()
    }
    /// Shows the app's own profiles at once and reads the installed folders again on every call, so a profile
    /// installed or removed outside the app is listed or dropped; the list is redrawn only when the folders changed.
    func show(_ own:[CatalogProfile],folders:[(label:String,url:URL)]=ProfileCatalog.colorSyncFolders){
        // A file rewritten in place keeps its address, so what was read from it is read again; its look stays, as the row's drawing choice.
        for held in local where own.contains(where:{$0.url==held.url && $0.digest != held.digest}) {
            gamuts[held.url]=nil;meshes[held.url]=nil;outlineCache[held.url]=nil;iccs[held.url]=nil;measured[held.url]=nil
        }
        local=own;merge();reloadChangedImage()
        // With no folders there is nothing to scan, and so no second listing to redraw for.
        guard !scanning,!folders.isEmpty else{return}
        scanning=true
        DispatchQueue.global(qos:.userInitiated).async {[weak self] in
            let found=ProfileCatalog.scan(folders)
            DispatchQueue.main.async {[weak self] in
                guard let self else{return}
                scanning=false
                guard found != installed else{return}
                // A file replaced under the same name keeps its address, so what was read from the old file is dropped.
                for held in installed where !found.contains(held) {
                    gamuts[held.url]=nil;meshes[held.url]=nil;outlineCache[held.url]=nil;iccs[held.url]=nil;measured[held.url]=nil
                }
                installed=found;merge()
            }
        }
    }
    /// Selects these profiles and shows them in one of the Inspect views; false if none of them is in the list.
    /// Any search is cleared first, so a profile it was hiding can be found.
    @discardableResult func inspect(_ urls:[URL],view index:Int)->Bool {
        search.stringValue="";merge()
        // Each address selects its own row; only a file with no row of its own is found by its contents, at the
        // first row holding them. One file can be spelled two ways, so addresses are compared in their standard form.
        let rows=IndexSet(urls.map(\.standardizedFileURL).compactMap{url in profiles.firstIndex{$0.url.standardizedFileURL==url}
            ?? (local+installed).first{$0.url.standardizedFileURL==url && !$0.digest.isEmpty}.flatMap{copy in let matches=profiles.indices.filter{profiles[$0].digest==copy.digest};return matches.count==1 ? matches[0]:nil}})
        table.selectRowIndexes(rows,byExtendingSelection:false)
        if let first=rows.first {table.scrollRowToVisible(first)}
        mode.selectedSegment=index
        adoptSelection();redraw();reloadChangedImage();selectionChanged?()
        return !rows.isEmpty
    }
    // A search that hides a selected profile drops it from the selection, so the panes and the inspector follow.
    @objc private func filter(){merge();adoptSelection();redraw();selectionChanged?()}
    private func merge(){
        let kept=Set(selected.map(\.url))
        everything=ProfileCatalog.distinct(ProfileCatalog.ordered(local)+installed)
        // Each pane takes the entry now listed at its address, so its menu selects it and its contents are current.
        for index in sides.indices {sides[index].profile=sides[index].profile.map{held in everything.first{$0.url==held.url} ?? held}}
        profiles=ProfileCatalog.matching(everything,search.stringValue)
        table.reloadData()
        table.selectRowIndexes(IndexSet(profiles.indices.filter{kept.contains(profiles[$0].url)}),byExtendingSelection:false)
        redraw()
    }
    func numberOfRows(in tableView:NSTableView)->Int {profiles.count}
    func tableView(_ tableView:NSTableView,viewFor column:NSTableColumn?,row:Int)->NSView? {
        let profile=profiles[row]
        let id=NSUserInterfaceItemIdentifier("profile"),cell=(tableView.makeView(withIdentifier:id,owner:nil) as? NSTableCellView) ?? {
            let cell=NSTableCellView(),name=NSTextField(labelWithString:""),source=NSTextField(labelWithString:"")
            name.font = .preferredFont(forTextStyle:.body);name.lineBreakMode = .byTruncatingMiddle
            source.font = .preferredFont(forTextStyle:.footnote);source.textColor = .secondaryLabelColor;source.lineBreakMode = .byTruncatingTail
            let lines=workStack([name,source],vertical:true);lines.spacing=1;lines.translatesAutoresizingMaskIntoConstraints=false
            for line in [name,source] {line.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)}
            cell.identifier=id;cell.textField=name;cell.addSubview(lines)
            NSLayoutConstraint.activate([lines.leadingAnchor.constraint(equalTo:cell.leadingAnchor,constant:4),lines.trailingAnchor.constraint(lessThanOrEqualTo:cell.trailingAnchor,constant:-4),lines.centerYAnchor.constraint(equalTo:cell.centerYAnchor)])
            return cell
        }()
        cell.textField?.stringValue=profile.name
        ((cell.subviews.first as? NSStackView)?.arrangedSubviews.last as? NSTextField)?.stringValue=Self.sourceLabel(profile)
        cell.toolTip=profile.name+"\n"+profile.facts+"\n"+profile.url.path
        return cell
    }
    static func sourceLabel(_ profile:CatalogProfile)->String {
        switch profile.source {
        case .project:return profile.origin
        case .imported:return "Imported"
        case .colorSync:return "ColorSync · "+profile.origin
        }
    }
    func tableViewSelectionDidChange(_ notification:Notification){adoptSelection();redraw();selectionChanged?()}

    private func gamut(_ profile:CatalogProfile)->GamutSamples? {
        if let known=gamuts[profile.url]{return known}
        guard let icc=try? WorkICC(profile.url),let samples=try? GamutSamples(icc) else{return nil}
        gamuts[profile.url]=samples;return samples
    }
    private func mesh(_ profile:CatalogProfile,_ samples:GamutSamples)->GamutMesh? {
        if let known=meshes[profile.url]{return known}
        let built=GamutMesh(samples);meshes[profile.url]=built;return built
    }
    var screenSpace:NSColorSpace {(view.window?.screen ?? NSScreen.main)?.colorSpace ?? .sRGB}
    /// The reference space's samples, with the key its outlines and solid are cached under.
    private func referenceSamples()->(key:URL,samples:GamutSamples)? {
        guard let reference else{return nil}
        let file=Self.references[reference].1
        if file.isEmpty {
            guard let data=screenSpace.iccProfileData,let icc=try? WorkICC(data:data,fallbackName:"Display") else{return nil}
            // Keyed by the profile's contents, so moving to another screen measures that screen.
            let key=URL(fileURLWithPath:"/display/"+icc.digest)
            if gamuts[key]==nil {gamuts[key]=try? GamutSamples(icc)}
            return gamuts[key].map{(key,$0)}
        }
        let key=URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/"+file)
        if gamuts[key]==nil {gamuts[key]=(try? WorkICC(key)).flatMap{try? GamutSamples($0)}}
        return gamuts[key].map{(key,$0)}
    }
    private func referenceMesh()->GamutMesh? {
        guard let found=referenceSamples() else{return nil}
        if let known=meshes[found.key]{return known}
        let built=GamutMesh(found.samples);meshes[found.key]=built;return built
    }
    private func outlines(_ key:URL,_ samples:GamutSamples)->[[NSPoint]] {
        if let known=outlineCache[key]{return known}
        let built=GamutCoverage.outlines(samples);outlineCache[key]=built;return built
    }
    /// A gamut's size, and against the reference space how much of that space it covers and how much of it lies outside.
    private func coverage(_ profile:CatalogProfile)->(volume:Double,covered:Double?,outside:Double?)? {
        guard let samples=gamut(profile) else{return nil}
        let own=outlines(profile.url,samples),volume=GamutCoverage.volume(own)
        guard let found=referenceSamples(),volume>0 else{return (volume,nil,nil)}
        let frame=outlines(found.key,found.samples),whole=GamutCoverage.volume(frame),shared=GamutCoverage.shared(own,frame)
        return (volume,whole>0 ? shared/whole:nil,1-shared/volume)
    }
    private var referenceName:String? {reference.map{Self.references[$0].0}}
    /// The line under the canvas for the 3D view, with the key to the difference colors while they are in use.
    private func solidLine(_ chosen:[CatalogProfile])->String {
        var line=Self.summary(chosen)
        if let referenceName {
            line+=" · Reference: "+referenceName
            if chosen.contains(where:{looks[$0.url]?.paint == .difference}) {line+=" · Orange falls short of it, blue exceeds it"}
        }
        return line+" · Drag to orbit"
    }
    /// The Numbers view: one column per profile, its headline figures first and then its neutral ramp.
    private func numbers(_ drawable:[(CatalogProfile,GamutSamples)])->NSView {
        let found=drawable.map{coverage($0.0)}
        func percent(_ share:Double?)->String {share.map{"\(Int(($0*100).rounded()))%"} ?? "–"}
        // The same pair the inspector shows: the device's two ends through the profile, absolute.
        let ends=drawable.map{icc($0.0).flatMap(Self.ends)}
        var rows=[["Paper white"]+ends.map{($0?.white).map(Self.compact) ?? "–"},["Device black"]+ends.map{($0?.black).map(Self.compact) ?? "–"},
                  ["Gamut volume (cubic L*a*b* units)"]+found.map{($0?.volume ?? 0).rounded().formatted(.number.grouping(.automatic))}]
        if let referenceName {
            rows += [["Covers "+referenceName]+found.map{percent($0?.covered)},["Outside "+referenceName]+found.map{percent($0?.outside)}]
        }
        if proofSize.width>0,let proof=figuresCache?.value {
            let matches=drawable.map{entry in sides.firstIndex{$0.profile?.url==entry.0.url}}
            if matches.contains(where:{$0 != nil}) {
                let denominator=" of \(proofSize.width) × \(proofSize.height) preview pixels"
                rows.append(["Transform error > \(Int(gamutTolerance)) ΔE*ab"]+matches.map{index in
                    index.map{String(format:"%.1f%%",100*proof.outside(gamutTolerance)[$0])+denominator} ?? "–"
                })
            }
        }
        let rgb=drawable.allSatisfy{$0.0.space=="RGB "},ramp=rgb ? "R=G=B":"Black to white"
        rows += (0...32).map{step in [String(format:ramp+" %.1f%%",Double(step)*100/32)]+drawable.map{$0.1.ramp[step].label}}
        // Each profile's column shows a swatch wherever its value is a color; the figures that are not colors show none.
        let grid=WorkGrid(["Figure"]+drawable.map{$0.0.name},rows,title:"Profile numbers",swatches:drawable.indices.map{SwatchColumn(.lab(.d50),[$0+1])})
        let note=Self.footnote(Self.endsNote+(rgb ? " The R=G=B rows are every channel at the same amount, relative to paper white, D50.":" The Black to white rows run from the device’s black end at 0% to its white end at 100%, relative to paper white, D50: for RGB and gray profiles every channel at that amount, for CMYK black ink alone, from full at 0% to none at 100%."))
        let both=NSStackView(views:[grid,note]);both.orientation = .vertical;both.alignment = .leading;both.spacing=6
        grid.widthAnchor.constraint(equalTo:both.widthAnchor).isActive=true;note.leadingAnchor.constraint(equalTo:both.leadingAnchor,constant:12).isActive=true
        return both
    }
    @objc private func switchView(){redraw();selectionChanged?();reloadChangedImage()}
    @objc private func redraw(){
        let chosen=selected
        for old in subjects.arrangedSubviews {subjects.removeArrangedSubview(old);old.removeFromSuperview()}
        canvas.subviews.forEach{$0.removeFromSuperview()}
        plot=nil;stage=nil;zoomControls=[];readingsShown=nil;mode.isEnabled = !chosen.isEmpty
        if proofing,!chosen.isEmpty {
            do{place(try proof(),filling:true)}
            catch{stage=nil;place(Self.message(error.localizedDescription),filling:false);result.stringValue=Self.summary(chosen)}
            return
        }
        if mode.selectedSegment==4,!chosen.isEmpty {
            let checked=Array(chosen.prefix(2))
            for (index,profile) in checked.enumerated() {
                let name=NSTextField(labelWithString:(index==0 ? "A · ":"B · ")+profile.name);name.lineBreakMode = .byTruncatingMiddle
                name.setContentCompressionResistancePriority(.defaultLow,for:.horizontal);subjects.addArrangedSubview(name)
            }
            // Only the names share out the bar's width; the menu and its explanation keep their own size.
            evenNames();subjects.addArrangedSubview(readingsMenu);subjects.addArrangedSubview(profilesInfo(.readings))
            let shown=readings(checked)
            place(shown.view,filling:shown.fills)
            result.stringValue=shown.line+(chosen.count>2 ? " · Checking the first two of \(chosen.count) selected":"")
            return
        }
        let drawable=chosen.compactMap{profile in gamut(profile).map{(profile,$0)}}
        for (index,item) in drawable.enumerated() {
            let dot=NSImageView(image:NSImage(systemSymbolName:"circle.fill",accessibilityDescription:nil) ?? NSImage())
            dot.contentTintColor=WorkPlot.color(index);dot.symbolConfiguration = .init(pointSize:8,weight:.regular)
            let name=NSTextField(labelWithString:item.0.name);name.lineBreakMode = .byTruncatingTail
            name.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
            let chip=NSStackView(views:[dot,name]);chip.spacing=5;subjects.addArrangedSubview(chip)
        }
        let content:NSView
        if drawable.isEmpty {
            content=Self.message(chosen.isEmpty ? "Select a profile to inspect it. Select several to compare them.":"This profile has no gamut the app can draw.")
        }else if mode.selectedSegment==1 {
            let solids=drawable.compactMap{item in mesh(item.0,item.1).map{(item.0,$0,item.1)}}
            do{
                // The reference space is one more solid, after the profiles'.
                let frame=referenceMesh().map{[$0]} ?? []
                let edge=referenceSamples().map{outlines($0.key,$0.samples)}
                try solid.show(solids.map(\.1)+frame,colors:solids.indices.map(WorkPlot.color)+frame.map{_ in Self.referenceGrey},
                               looks:solids.map{looks[$0.0.url] ?? SolidLook()}+frame.map{_ in referenceLook},screen:screenSpace,
                               excess:solids.map{item in edge.map{edge in let own=outlines(item.0.url,item.2)
                                   return GamutCoverage.difference(item.1.points,of:own,against:edge)}})
                content=solid.view
            }catch{content=Self.message(error.localizedDescription)}
        }else if mode.selectedSegment==3 {
            content=numbers(drawable)
        }else{
            let drawing=WorkPlot(drawable.map(\.1),names:drawable.map(\.0.name),l:lightness)
            plot=drawing;content=drawing
        }
        evenNames();place(content,filling:!drawable.isEmpty)
        result.stringValue=content===solid.view ? solidLine(chosen):Self.summary(chosen)
    }
    /// When the subject bar is short of room, every name gives up the same share instead of the first one vanishing.
    private func evenNames(){
        let names=subjects.arrangedSubviews
        for other in names.dropFirst() {
            let equal=other.widthAnchor.constraint(equalTo:names[0].widthAnchor);equal.priority = .init(251);equal.isActive=true
        }
    }
    private static func message(_ text:String)->NSView {
        let label=NSTextField(wrappingLabelWithString:text);label.textColor = .secondaryLabelColor;label.alignment = .center
        label.widthAnchor.constraint(lessThanOrEqualToConstant:320).isActive=true
        return label
    }
    /// A drawing fills the canvas; a message sits in its middle.
    private func place(_ content:NSView,filling:Bool){
        content.translatesAutoresizingMaskIntoConstraints=false;canvas.addSubview(content)
        if filling {
            NSLayoutConstraint.activate([content.topAnchor.constraint(equalTo:canvas.topAnchor),content.bottomAnchor.constraint(equalTo:canvas.bottomAnchor),
                content.leadingAnchor.constraint(equalTo:canvas.leadingAnchor),content.trailingAnchor.constraint(equalTo:canvas.trailingAnchor)])
        }else{
            NSLayoutConstraint.activate([content.centerXAnchor.constraint(equalTo:canvas.centerXAnchor),content.centerYAnchor.constraint(equalTo:canvas.centerYAnchor)])
        }
    }

    private static let referenceImage=FileManager.default.temporaryDirectory.appendingPathComponent("Lightpress Printer Profiler Reference ramps.tif")
    private func pixels()throws->ProofPixels {
        if let proofPixels{return proofPixels}
        if proofImage==nil,!FileManager.default.fileExists(atPath:Self.referenceImage.path){try ProofPixels.reference(at:Self.referenceImage)}
        let loaded=try ProofPixels(proofImage ?? Self.referenceImage,crop:crop);proofPixels=loaded;return loaded
    }
    private func reloadChangedImage(){
        guard proofing || mode.selectedSegment==3,let image=proofImage else{return}
        let inspection=UUID();imageInspection=inspection
        DispatchQueue.global(qos:.utility).async { [weak self] in
            let digest=try? OpenWork.stream(image).digest
            DispatchQueue.main.async {
                guard let self,self.imageInspection==inspection,self.proofImage==image,let digest else{return}
                self.refreshArtwork(digest)
            }
        }
    }
    private func refreshArtwork(_ digest:String){
        guard imageDigest != digest else{return}
        let whole=wholeCache?.area,wasKnown=imageDigest != nil
        let resized=whole.map{(try? OriginalProofImage(imageURL))?.full != $0} ?? false
        imageDigest=digest;figuresCache=nil;wholeCache=nil;proofPixels=nil
        if resized {crop=nil;pins=[];marks=[];presentation.framing=nil}
        if proofing || mode.selectedSegment==3 {
            redraw();selectionChanged?()
            if proofing && (wasKnown || resized) {result.stringValue=imageURL.lastPathComponent+" changed on disk. The proof shows it as it is now."+(resized ? " Its size changed, so the crop, pins and marks were cleared.":"")}
        }
    }
    // MARK: Readings
    /// Makes the keeper of a readings check for these profiles; the workspace supplies it, since a project's
    /// revision is checked with what the project knows about its readings.
    var readingsSession:(([CatalogProfile])throws->WorkInspector)?
    /// Names what a check of these profiles starts from, such as a project's chosen readings; a check made under
    /// another basis is set aside and made again.
    var readingsBasis:(([CatalogProfile])->String)?
    private var checker:(profiles:[CatalogProfile],measurements:String,keeper:WorkInspector)?
    static let readingsCommands=["Choose Readings…","Interpret Columns…","Record Source for A…","Record Source for B…","Save Check to Library…"]
    private(set) lazy var readingsMenu:NSPopUpButton={
        let menu=NSPopUpButton(frame:.zero,pullsDown:true);menu.addItem(withTitle:"Readings");menu.autoenablesItems=false
        for (index,title) in Self.readingsCommands.enumerated() {
            let item=menu.menu?.addItem(withTitle:title,action:#selector(runReadingsCommand(_:)),keyEquivalent:"");item?.target=self;item?.tag=index
        }
        menu.controlSize = .small;menu.font = .systemFont(ofSize:NSFont.smallSystemFontSize);menu.setAccessibilityLabel("Readings commands")
        return menu
    }()
    private var handedChecker:WorkInspector?
    /// Checks these profiles against the readings a record already holds, keeping what the record knows about them.
    /// False if none of the profiles is listed.
    @discardableResult func check(_ urls:[URL],with keeper:WorkInspector)->Bool {
        handedChecker=keeper;defer{handedChecker=nil}
        return inspect(urls,view:4)
    }
    private func readingsKeeper(_ chosen:[CatalogProfile])throws->WorkInspector {
        let measurements=readingsBasis?(chosen) ?? ""
        if handedChecker==nil,let checker,checker.profiles==chosen,checker.measurements==measurements {return checker.keeper}
        guard let make=readingsSession else{throw WorkError("Readings cannot be checked here.")}
        let made=try handedChecker ?? make(chosen)
        made.changed={[weak self,weak made] in if let made,self?.checker?.keeper===made,self?.mode.selectedSegment==4 {self?.redraw();self?.selectionChanged?()}}
        checker?.keeper.finish();checker=(chosen,measurements,made);return made
    }
    /// The check now on show, for the inspector and the commands.
    private(set) var readingsShown:(keeper:WorkInspector,files:[WorkFile],check:ReadingsCheck?)?
    /// The Readings view: each profile's accuracy against the chosen readings, then every patch, worst first.
    private func readings(_ chosen:[CatalogProfile])->(view:NSView,fills:Bool,line:String) {
        readingsShown=nil
        func offer(_ commands:Set<Int>){for item in readingsMenu.itemArray.dropFirst() {item.isEnabled=commands.contains(item.tag)}}
        offer([0])
        func prompt(_ text:String)->(NSView,Bool,String) {
            let choose=WorkButton("Choose Readings…"){[weak self] in self?.chooseReadings()}
            let stack=workStack([Self.message(text),choose],vertical:true);stack.alignment = .centerX;stack.spacing=12
            return (stack,false,Self.summary(chosen))
        }
        do{
            let keeper=try readingsKeeper(chosen),record=keeper.work.record
            // A handed-over record may hold its profiles at other addresses and in the other order, so each is matched by its contents.
            let known=[keeper.file(record.a),keeper.file(record.b)].compactMap{$0}
            let files=chosen.compactMap{entry -> WorkFile? in
                if let occurrence=entry.occurrence,let identified=known.first(where:{$0.id==occurrence}) {return identified}
                if let exact=known.first(where:{(try? keeper.work.url($0).standardizedFileURL)==entry.url.standardizedFileURL}) {return exact}
                let matches=known.filter{(try? keeper.profile($0).digest)==entry.digest}
                return matches.count==1 ? matches[0]:nil
            }
            guard files.count==chosen.count else{throw WorkError("These profiles could not be opened for a check.")}
            guard let readings=try keeper.chosenReadings() else{return prompt("Choose the readings to check "+(chosen.count==1 ? "this profile":"these profiles")+" against.")}
            let check=try keeper.readingsCheck(files,try files.map(keeper.profile))
            readingsShown=(keeper,files,check)
            guard let check else{
                offer([0,1])
                let interpret=WorkButton("Interpret Columns…"){[weak self] in self?.runReadings(1)}
                let stack=workStack([Self.message(readings.file.name+" has no standard columns. Say which hold the device values and the measurements."),interpret],vertical:true)
                stack.alignment = .centerX;stack.spacing=12
                return (stack,false,readings.file.name)
            }
            // Readings in a standard layout need no interpreting; any others can be interpreted again.
            // A check against a stand-in's readings is not kept, so it cannot be saved.
            offer(Set([0,2]+(readings.table.simulated ? []:[4])+(files.count>1 ? [3]:[])+(ColumnMap.standard(readings.table)==nil ? [1]:[])))
            let figures=NSStackView(views:(check.lines.joined()+check.notes.map{ReadingsCheck.Line(text:$0,headline:false)}).map{line in
                let text=NSTextField(wrappingLabelWithString:line.text);text.isSelectable=true
                text.font = .preferredFont(forTextStyle:line.headline ? .body:.footnote);text.textColor=line.headline ? .labelColor:.secondaryLabelColor
                return text
            })
            figures.orientation = .vertical;figures.alignment = .leading;figures.spacing=4;figures.edgeInsets = .init(top:4,left:16,bottom:10,right:16)
            // The selected patch is spelled out under the canvas, where a narrow column cannot cut it short.
            let grid=WorkGrid(check.fields,check.rows,title:"Patch measurements",swatches:check.swatches){[weak self] row in
                guard check.rows.indices.contains(row) else{return}
                self?.result.stringValue=zip(check.fields,check.rows[row]).filter{!$0.0.contains("recipe") && !$0.0.contains("evidence")}.map{$0+"  "+$1}.joined(separator:"   ·   ")
            }
            let whole=NSStackView(views:[figures,grid]);whole.orientation = .vertical;whole.alignment = .leading;whole.spacing=0
            for part in [figures,grid] as [NSView] {part.widthAnchor.constraint(equalTo:whole.widthAnchor).isActive=true}
            figures.setContentHuggingPriority(.required,for:.vertical)
            return (whole,true,check.source)
        }catch{return (Self.message(error.localizedDescription),false,Self.summary(chosen))}
    }
    private func chooseReadings(){runReadings(0)}
    @objc private func runReadingsCommand(_ sender:NSMenuItem){runReadings(sender.tag)}
    private func runReadings(_ command:Int){
        do{
            let keeper=try readingsKeeper(Array(selected.prefix(2)))
            switch command {
            case 0:keeper.chooseReadings()
            case 1:if let readings=try keeper.chosenReadings() {keeper.mapDialog(readings.file,readings.table,index:readings.index)}
            case 2,3:
                if let shown=readingsShown,let check=shown.check,shown.files.indices.contains(command-2) {keeper.identifyEvidence(for:shown.files[command-2],reading:check.evidence,index:check.index)}
            default:try keeper.saveCheck()
            }
        }catch{if let window=view.window {NSAlert(error:error).beginSheetModal(for:window)}}
    }
    // MARK: The proof as a record
    /// Makes the keeper of a proof's record for these ICC files; the workspace supplies it. The keeper owns what a
    /// proof needs beyond a picture: its crop sheet, transition inspection, print record, export and saving.
    var proofSession:(([URL])throws->WorkInspector)?
    private var session:(key:String,keeper:WorkInspector)?
    /// Part of the original to proof, or nil for all of it, and the colors pinned in it, in the original's pixels.
    private(set) var crop:ProofCrop?,pins=[ProofPoint]()
    /// Lines and areas marked in the original, and which of them an Option-drag marks next; nil pins single colors.
    private(set) var marks=[ProofMark](),markKind:ProofMark.Kind?
    private lazy var markKinds:NSSegmentedControl={
        let kinds=NSSegmentedControl(labels:["Point"]+ProofMark.Kind.allCases.map(\.rawValue),trackingMode:.selectOne,target:self,action:#selector(chooseMarkKind(_:)))
        kinds.selectedSegment=0;kinds.controlSize = .small;kinds.font = .systemFont(ofSize:NSFont.smallSystemFontSize);kinds.setAccessibilityLabel("Mark kind")
        return kinds
    }()
    /// How many places each kind of mark is sampled at; only the chosen kind's count is shown.
    private lazy var markCounts:[CountField]=ProofMark.Kind.allCases.map{kind in
        let name=kind == .line ? "Samples along a line":"Samples per side of an area"
        let count=CountField(kind.usual,min:kind.counts.lowerBound,max:kind.counts.upperBound,label:name)
        let caption=label(kind == .line ? "Samples":"Per side",11,.regular);caption.textColor = .secondaryLabelColor
        for case let control as NSControl in count.arrangedSubviews {control.controlSize = .small;control.font = .systemFont(ofSize:NSFont.smallSystemFontSize)}
        count.insertArrangedSubview(caption,at:0);count.toolTip=name;count.isHidden=true
        return count
    }
    @objc private func chooseMarkKind(_ sender:NSSegmentedControl){
        markKind=sender.selectedSegment>0 ? ProofMark.Kind.allCases[sender.selectedSegment-1]:nil
        for (kind,count) in zip(ProofMark.Kind.allCases,markCounts) {count.isHidden=kind != markKind}
        if readout.textColor == .tertiaryLabelColor {readout.stringValue=Self.readoutHint(markKind)}
        showPins()
    }
    private var imageURL:URL {proofImage ?? Self.referenceImage}
    private var sessionKey:String? {
        guard sides.count==2,let a=sides[0].profile,let b=sides[1].profile else{return nil}
        // The same two profiles in either order are the same record, so swapping the panes keeps it; a file rewritten in place starts another.
        return ([a.url.path+" "+a.digest,b.url.path+" "+b.digest].sorted()+[imageURL.path]).joined(separator:"|")
    }
    /// The record's pair with its sides in the panes' order: mirrored only when pane A holds the contents of the record's B.
    private func aligned(_ pair:ProofPair)->ProofPair {
        guard sides.count==2,let first=sides[0].profile else{return pair}
        func settings(_ candidate:ProofPair)->Bool {
            candidate.a.intent.perceptual==sides[0].perceptual && candidate.b.intent.perceptual==sides[1].perceptual &&
            candidate.compensation==sides[0].compensation && candidate.options(forSide:1).compensation==sides[1].compensation
        }
        if pair.a.digest != pair.b.digest {return pair.b.digest==first.digest ? pair.mirrored:pair}
        return !settings(pair) && settings(pair.mirrored) ? pair.mirrored:pair
    }
    /// The whole upright original, which pins and crops are measured in.
    private func original()->ProofCrop? {
        if let wholeCache,wholeCache.url==imageURL {return wholeCache.area}
        _=try? pixels()
        guard let area=(try? OriginalProofImage(imageURL))?.full else{return nil}
        wholeCache=(imageURL,area);return area
    }
    private var wholeCache:(url:URL,area:ProofCrop)?
    /// Shows a proof a record already holds: its profiles in the panes with their settings, its image, crop, pins
    /// and layout, and the record kept for the print commands.
    func proof(_ keeper:WorkInspector)throws {
        guard let pair=keeper.work.record.proofPair,let a=keeper.file(pair.a.file),let b=keeper.file(pair.b.file),let image=keeper.file(pair.image) else{throw WorkError("This record holds no proof pair.")}
        let files=try [a,b].map{try keeper.work.url($0).standardizedFileURL},picture=try keeper.work.url(image)
        inspect(files,view:2)
        // A profile listed under another copy of the same file is found by its contents.
        let found=zip(files,[pair.a.digest,pair.b.digest]).map{file,digest in everything.first{$0.url.standardizedFileURL==file} ?? everything.first{$0.digest==digest}}
        guard let first=found[0],let second=found[1] else{throw WorkError("The proof's profiles are not listed.")}
        sides=[ProofSide(profile:first,perceptual:pair.a.intent.perceptual,compensation:pair.aOptions.compensation,paper:pair.aOptions.simulatePaper),
               ProofSide(profile:second,perceptual:pair.b.intent.perceptual,compensation:pair.options(forSide:1).compensation,paper:pair.options(forSide:1).simulatePaper)]
        imageInspection=UUID();imageDigest=pair.imageDigest;proofImage=picture;proofPixels=nil;figuresCache=nil;wholeCache=nil
        crop=pair.crop==original() ? nil:pair.crop;proofPixels=nil
        pins=pair.points;marks=pair.marks ?? [];presentation=pair.presentation
        if let key=sessionKey {
            keeper.changed={[weak self,weak keeper] in if let keeper {self?.follow(keeper)}}
            if session?.keeper !== keeper {session?.keeper.finish()}
            session=(key,keeper)
        }
        redraw();selectionChanged?()
    }
    /// The record with this page's panes, image, crop and pins put into it, ready for one of its commands.
    func keeper()throws->WorkInspector {
        if proofImage != nil {imageInspection=UUID();refreshArtwork(try OpenWork.stream(imageURL).digest)}
        guard let make=proofSession,let key=sessionKey,let a=sides[0].profile,let b=sides[1].profile else{throw WorkError("Choose a profile for each pane.")}
        _=try pixels()
        let same=a.url==b.url
        if session?.key != key {
            let made=try make(same ? [a.url]:[a.url,b.url])
            // A record made for one profile names no side yet and opens on its file page; one handed over already does both.
            if same,made.work.record.a==nil {made.work.record.a=made.work.record.files.first(where:\.isProfile)?.id;made.work.record.mode="Proof"}
            made.changed={[weak self,weak made] in if let made {self?.follow(made)}}
            session?.keeper.finish();session=(key,made)
        }
        let keeper=session!.keeper
        if let kept=keeper.work.record.proofPair {
            let turned=aligned(kept)
            if turned.a.file != kept.a.file {keeper.work.record.a=turned.a.file;keeper.work.record.b=turned.b.file}
            keeper.work.record.proofPair=turned
        }
        try keeper.configureProofPair(sameProfile:same,imageURL:imageURL)
        guard let pair=keeper.work.record.proofPair else{throw WorkError("Choose a proof pair.")}
        imageDigest=pair.imageDigest
        var next=pair
        next.a.intent=sides[0].perceptual ? .perceptual:.relative;next.b.intent=sides[1].perceptual ? .perceptual:.relative
        next.aOptions=ProofOptions(compensation:sides[0].compensation,simulatePaper:sides[0].paper)
        // B gets settings of its own only once they differ from A's, so a pair that shares them is recorded as sharing.
        let second=ProofOptions(compensation:sides[1].compensation,simulatePaper:sides[1].paper)
        if pair.bOptions != nil || second != next.aOptions {next.bOptions=second}
        if let crop {next.crop=crop} else if let whole=original() {next.crop=whole}
        next.points=pins;next.marks=marks.isEmpty ? nil:marks;next.presentation=presentation
        // Prints recorded for other settings belonged to a different experiment.
        if !Self.sameExperiment(next,pair) {next.clearPrints()}
        keeper.work.record.proofPair=next
        return keeper
    }
    static func sameExperiment(_ a:ProofPair,_ b:ProofPair)->Bool {
        a.a.intent==b.a.intent && a.b.intent==b.b.intent && a.compensation==b.compensation && a.options(forSide:1).compensation==b.options(forSide:1).compensation && a.crop==b.crop
    }
    /// Takes back what a command changed in the record: the crop, the pins, and through `recorded` the print record.
    private func follow(_ keeper:WorkInspector){
        guard session?.keeper===keeper,let pair=keeper.work.record.proofPair else{return}
        let cropped=pair.crop==original() ? nil:pair.crop
        if cropped != crop {crop=cropped;proofPixels=nil;figuresCache=nil;presentation.framing=nil}
        pins=pair.points;marks=pair.marks ?? []
        redraw();selectionChanged?()
        if !keeper.status.stringValue.isEmpty {result.stringValue=keeper.status.stringValue}
    }
    /// The record as last kept, while it still describes what the panes show.
    var recorded:ProofPair? {
        guard let session,session.key==sessionKey,let kept=session.keeper.work.record.proofPair,kept.imageDigest==imageDigest,sides.count==2 else{return nil}
        let pair=aligned(kept)
        var now=pair
        now.a.intent=sides[0].perceptual ? .perceptual:.relative;now.b.intent=sides[1].perceptual ? .perceptual:.relative
        now.compensation=sides[0].compensation;now.bOptions=ProofOptions(compensation:sides[1].compensation,simulatePaper:sides[1].paper)
        if let crop {now.crop=crop} else if let whole=original() {now.crop=whole}
        return Self.sameExperiment(now,pair) ? pair:nil
    }
    /// Pins the color at a point of the picture, each axis from 0 to 1.
    func pin(at place:NSPoint){
        guard let area=crop ?? original() else{return}
        let point=area.point(at:place)
        guard !pins.contains(point) else{return}
        pins.append(point);showPins();selectionChanged?()
    }
    /// Where each pin falls in the picture, each axis from 0 to 1.
    private func pinPlaces()->[NSPoint] {
        guard let area=crop ?? original() else{return []}
        return pins.filter(area.contains).map{NSPoint(x:(CGFloat($0.x-area.x)+0.5)/CGFloat(area.width),y:(CGFloat($0.y-area.y)+0.5)/CGFloat(area.height))}
    }
    /// Marks a line or an area between two places of the picture, each axis from 0 to 1, sampled at the chosen count.
    func mark(from start:NSPoint,to end:NSPoint){
        guard let kind=markKind,let index=ProofMark.Kind.allCases.firstIndex(of:kind),let area=crop ?? original() else{return}
        let mark=ProofMark(kind:kind,from:area.point(at:start),to:area.point(at:end),count:markCounts[index].value)
        guard !marks.contains(mark) else{return}
        marks.append(mark);showPins();selectionChanged?()
    }
    /// Removes one mark, by its place in the inspector's list.
    func removeMark(at index:Int){
        guard marks.indices.contains(index) else{return}
        marks.remove(at:index);showPins();selectionChanged?()
    }
    @objc private func removeMark(_ sender:NSMenuItem){removeMark(at:sender.tag)}
    private func showPins(){
        let places=pinPlaces(),area=crop ?? original()
        func place(_ point:ProofPoint)->NSPoint {
            area.map{NSPoint(x:(CGFloat(point.x-$0.x)+0.5)/CGFloat($0.width),y:(CGFloat(point.y-$0.y)+0.5)/CGFloat($0.height))} ?? .zero
        }
        let drawn=marks.map{(kind:$0.kind,from:place($0.from),to:place($0.to),samples:$0.points.map(place))}
        for image in stage?.images ?? [] {
            image.pins=places;image.marks=drawn;image.marking=markKind
            image.toolTip="Drag to pan. "+(markKind.map{"Option-drag to mark "+($0 == .line ? "a line.":"an area.")} ?? "Option-click to pin a color.")
        }
    }
    private func editMark(){
        guard let window=view.window,let area=crop ?? original() else{return}
        let alert=NSAlert();alert.messageText="Proof marks"
        alert.informativeText="Enter pixel coordinates from the top left of the upright original. Option-Up and Option-Down select a mark. Return saves. Command-Delete removes the selected mark."
        let save=alert.addButton(withTitle:"Save Mark"),remove=alert.addButton(withTitle:"Remove Mark")
        remove.keyEquivalent="\u{8}";remove.keyEquivalentModifierMask = .command
        alert.addButton(withTitle:"Cancel")
        let choice=LivePopUpButton();choice.setAccessibilityLabel("Mark");choice.addItems(withTitles:["New line","New area"]+marks.enumerated().map{"\($0.offset+1) · "+$0.element.kind.rawValue})
        let fields=["Start X","Start Y","End X","End Y","Samples per axis"].map{name in
            let f=LiveTextField(string:"");f.setAccessibilityLabel(name);return f
        }
        func kind()->ProofMark.Kind {
            let i=choice.indexOfSelectedItem
            return i<2 ? (i==0 ? .line:.area):marks[i-2].kind
        }
        func fill(){
            let i=choice.indexOfSelectedItem,old=i<2 ? nil:marks[i-2]
            let values=[old?.from.x ?? area.x,old?.from.y ?? area.y,old?.to.x ?? (area.x+area.width-1),old?.to.y ?? (area.y+area.height-1),old?.count ?? kind().usual]
            for (field,value) in zip(fields,values){field.stringValue=String(value)}
            remove.isEnabled=old != nil
        }
        func value()->ProofMark? {
            let v=fields.compactMap{Int($0.stringValue)}
            guard v.count==5,kind().counts.contains(v[4]) else{return nil}
            let a=ProofPoint(x:v[0],y:v[1]),b=ProofPoint(x:v[2],y:v[3])
            guard area.contains(a),area.contains(b) else{return nil}
            return ProofMark(kind:kind(),from:a,to:b,count:v[4])
        }
        let grid=NSGridView(views:[[label("Mark"),choice]]+fields.map{[label($0.accessibilityLabel() ?? ""),$0]})
        fill()
        let gate=formGate(grid,confirm:save,watching:fields){value()==nil ? "Enter endpoints inside the crop and a supported sample count (\(kind().counts.lowerBound)–\(kind().counts.upperBound)).":nil}
        choice.changed={fill();gate.refresh();window.attachedSheet?.makeFirstResponder(fields[0])}
        alert.fitAccessory(gate.view,relativeTo:window)
        alert.window.initialFirstResponder=fields[0]
        let monitor=NSEvent.addLocalMonitorForEvents(matching:.keyDown){event in
            guard window.attachedSheet===alert.window,event.window===alert.window || event.window===window else{return event}
            let modifiers=event.modifierFlags.intersection([.option,.command,.shift,.control])
            switch (modifiers,event.keyCode) {
            case (.option,125),(.option,126):
                let next=choice.indexOfSelectedItem+(event.keyCode==125 ? 1:-1)
                choice.selectItem(at:max(0,min(choice.numberOfItems-1,next)));choice.changed?()
            case ([],36),([],76):
                if value() != nil {save.performClick(nil)}
            case (.command,51):
                if remove.isEnabled {remove.performClick(nil)}
            default:return event
            }
            return nil
        }
        alert.beginSheetModal(for:window){[weak self] response in
            if let monitor{NSEvent.removeMonitor(monitor)}
            choice.changed=nil
            for field in fields{field.changed=nil}
            guard let self else{return}
            let i=choice.indexOfSelectedItem-2
            if response == .alertFirstButtonReturn,let mark=value(){
                if i>=0 {self.marks[i]=mark}else if !self.marks.contains(mark){self.marks.append(mark)}
            }else if response == .alertSecondButtonReturn,i>=0{self.marks.remove(at:i)}else{return}
            self.showPins();self.selectionChanged?()
        }
    }
    static let proofCommands=["Use Reference Ramps","Remove Pins and Marks","Crop Image…","Inspect Transition…","Record Print Comparison…","Export for Printing…","Save Pair to Library…","Edit Marks…"]
    /// The Proof view's commands, kept out of the scrolling inspector and beside the image they act on.
    private(set) lazy var proofMenu:NSPopUpButton={
        let menu=NSPopUpButton(frame:.zero,pullsDown:true);menu.addItem(withTitle:"Proof")
        for (index,title) in Self.proofCommands.enumerated() {
            if index==2 {menu.menu?.addItem(.separator())}
            let item=menu.menu?.addItem(withTitle:title,action:#selector(runProofCommand(_:)),keyEquivalent:"");item?.target=self;item?.tag=index
        }
        menu.controlSize = .small;menu.font = .systemFont(ofSize:NSFont.smallSystemFontSize);menu.setAccessibilityLabel("Proof commands")
        return menu
    }()
    /// Whether a proof command can run now; the pull-down and the menu bar both ask.
    func canRun(proofCommand index:Int)->Bool {
        guard proofing,sessionKey != nil,view.window?.attachedSheet==nil else{return false}
        return index==0 ? proofImage != nil:index==1 ? !pins.isEmpty || !marks.isEmpty:proofSession != nil
    }
    @objc func validateMenuItem(_ item:NSMenuItem)->Bool {item.action != #selector(runProofCommand(_:)) || canRun(proofCommand:item.tag)}
    @objc func runProofCommand(_ sender:NSMenuItem){
        switch sender.tag {
        case 0:imageDigest=nil;imageInspection=UUID();proofImage=nil;proofPixels=nil;figuresCache=nil;crop=nil;pins=[];marks=[];presentation.framing=nil;redraw();selectionChanged?()
        case 1:pins=[];marks=[];showPins();selectionChanged?()
        case 7:editMark()
        default:
            do{
                let keeper=try keeper()
                switch sender.tag {
                case 2:keeper.editProofCrop()
                case 3:keeper.inspectTransition()
                case 4:keeper.editPhysicalProof()
                case 5:keeper.exportProofHandoff()
                default:keeper.saveProof()
                }
            }catch{if let window=view.window {NSAlert(error:error).beginSheetModal(for:window)}}
        }
    }
    /// Proofs the image through this file from now on. Throws, changing nothing, if the image cannot be proofed.
    func setProofImage(_ url:URL)throws {
        let loaded=try ProofPixels(url)
        imageInspection=UUID();imageDigest=nil;proofImage=url;proofPixels=loaded;figuresCache=nil;wholeCache=nil;crop=nil;pins=[];marks=[];presentation.framing=nil;redraw();selectionChanged?()
    }
    private func pickImage(){
        guard let window=view.window else{return}
        let panel=NSOpenPanel();panel.title="Choose an image to proof";panel.prompt="Choose"
        panel.allowedContentTypes=[.tiff,.jpeg,.png,.heic]
        panel.beginSheetModal(for:window){[weak self] response in
            guard response == .OK,let url=panel.url else{return}
            do{try self?.setProofImage(url)}catch{NSAlert(error:error).beginSheetModal(for:window)}
        }
    }
    /// The image as each pane's profile would print it, with that pane's own choices above it.
    private func proof()throws->NSView {
        let source=try pixels(),distances=gamutWarning ? proofFigures()?.distances:nil
        proofSize=(source.width,source.height)
        let images=try sides.enumerated().map{place,side in
            guard let profile=side.profile else{throw WorkError("Choose a profile for each pane.")}
            return NSImage(cgImage:try source.render(try WorkICC(profile.url),perceptual:side.perceptual,bpc:side.compensation,paper:side.paper,warning:distances.map{($0[place],gamutTolerance,gradedWarning,warningColor)},in:screenSpace),size:.zero)
        }
        let state=presentation
        let drawn=ProofStage(count:2,aspect:CGFloat(source.width)/CGFloat(source.height),zoom:1,presentation:state)
        for (place,pane) in drawn.images.enumerated() {
            let side=sides[place]
            pane.image=images[place]
            pane.setAccessibilityLabel((place==0 ? "A":"B")+" proof, "+(side.profile?.name ?? "")+", "+(side.perceptual ? ProofIntent.perceptual:ProofIntent.relative).rawValue)
        }
        let base=drawn.images[0]
        base.presentation=state;base.overlayImage=state.layout == .pair ? nil:images[1]
        base.onSplit={[weak self,weak base] position in
            self?.presentation.split=position;base?.presentation.split=position;base?.updateDivider();base?.needsDisplay=true
        }
        drawn.onFrameChange={[weak self,weak drawn] in
            guard let self,let drawn else{return}
            self.presentation.framing=drawn.framing
            for (place,control) in self.zoomControls.enumerated() {control.slider.doubleValue=Double(drawn.zoom(at:place))*100;control.percent.stringValue=Self.percent(drawn.zoom(at:place))}
        }
        drawn.onHover={[weak self] in self?.point(at:$0)}
        for image in drawn.images {image.onSample={[weak self] in self?.pin(at:$0)};image.onMark={[weak self] in self?.mark(from:$0,to:$1)}}
        readout.font = .monospacedDigitSystemFont(ofSize:NSFont.smallSystemFontSize,weight:.regular);readout.alignment = .center
        readout.lineBreakMode = .byTruncatingTail;readout.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        readout.setAccessibilityLabel("Color under the pointer");point(at:nil)
        stage=drawn;showPins()
        // The subject bar names what is being proofed; the panes' own choices sit in a card above each pane.
        let image=NSTextField(labelWithString:proofImage?.lastPathComponent ?? "Reference ramps");image.lineBreakMode = .byTruncatingMiddle
        image.toolTip=image.stringValue;image.setAccessibilityLabel("Artwork · "+image.stringValue)
        // Both commands act on this view alone, so they sit by what they change: the image by its name, the
        // swap with the panes' arrangement.
        for command in [chooseImage,swapSides] {command.controlSize = .small;command.font = .systemFont(ofSize:NSFont.smallSystemFontSize)}
        subjects.addArrangedSubview(chooseImage);subjects.addArrangedSubview(proofMenu)
        // What an Option-drag marks is chosen beside the commands that use the marks.
        let markCaption=NSTextField(labelWithString:"Mark");markCaption.font = .systemFont(ofSize:NSFont.smallSystemFontSize);markCaption.textColor = .secondaryLabelColor
        markKinds.toolTip="What Option marks in the original: Option-click pins a point; with Line or Area chosen, Option-drag marks one"
        for control in [markCaption,markKinds]+markCounts {subjects.addArrangedSubview(control)}
        let cards=NSStackView(views:sides.indices.map(sideCard));cards.distribution = .fillEqually;cards.spacing=8;cards.alignment = .top
        let layout=NSSegmentedControl(labels:ProofLayout.allCases.map(\.title),trackingMode:.selectOne,target:self,action:#selector(chooseLayout(_:)))
        layout.selectedSegment=state.layout.rawValue;layout.controlSize = .small;layout.setAccessibilityLabel("Proof layout")
        // One explanation covers the panes' settings and how the panes are laid out.
        let whole=NSView(),arrangement=workStack([layout,swapSides,profilesInfo(.panes)])
        if state.layout == .overlay {
            let opacity=WorkSlider(value:state.opacity,min:0,max:1){[weak self,weak base] value in
                self?.presentation.opacity=value;base?.presentation.opacity=value;base?.needsDisplay=true
            }
            opacity.controlSize = .small;opacity.setAccessibilityLabel("Opacity of B");opacity.widthAnchor.constraint(equalToConstant:120).isActive=true
            let caption=label("Opacity of B",11,.regular);caption.textColor = .secondaryLabelColor
            arrangement.addArrangedSubview(caption);arrangement.addArrangedSubview(opacity)
        }
        // A pair has a zoom control under each pane; the layouts that draw one picture have one.
        let zooms=NSStackView(views:(state.layout == .pair ? ["A","B"]:[nil]).enumerated().map{place,letter in zoomControl(drawn,place,letter)})
        zooms.spacing=16
        readout.removeFromSuperview()
        let moving=profilesInfo(.navigation)
        for child in [cards,arrangement,drawn,zooms,readout,moving,image] as [NSView] {child.translatesAutoresizingMaskIntoConstraints=false;whole.addSubview(child)}
        if state.layout == .pair {
            // Locked, the panes zoom and pan as one; unlocked, each keeps its own.
            let lock=NSButton(image:NSImage(systemSymbolName:"lock.open",accessibilityDescription:nil) ?? NSImage(),target:self,action:#selector(lockPanes(_:)))
            lock.setButtonType(.toggle);lock.alternateImage=NSImage(systemSymbolName:"lock.fill",accessibilityDescription:nil);lock.controlSize = .small;lock.bezelStyle = .accessoryBarAction
            lock.state=drawn.framing.linked ? .on:.off;lock.setAccessibilityLabel("Lock zoom and pan together")
            lock.toolTip="Locked: both panes zoom and pan together. Unlocked: each pane keeps its own."
            // The lock is a member of the row, so the stack's spacing always separates it from both zoom controls.
            let cells=zooms.arrangedSubviews
            zooms.insertArrangedSubview(lock,at:1);cells[0].widthAnchor.constraint(equalTo:cells[1].widthAnchor).isActive=true
        }
        NSLayoutConstraint.activate([
            cards.topAnchor.constraint(equalTo:whole.topAnchor),cards.leadingAnchor.constraint(equalTo:whole.leadingAnchor,constant:12),cards.trailingAnchor.constraint(equalTo:whole.trailingAnchor,constant:-12),
            arrangement.topAnchor.constraint(equalTo:cards.bottomAnchor,constant:10),arrangement.centerXAnchor.constraint(equalTo:whole.centerXAnchor),
            drawn.topAnchor.constraint(equalTo:arrangement.bottomAnchor,constant:10),drawn.leadingAnchor.constraint(equalTo:whole.leadingAnchor),
            drawn.trailingAnchor.constraint(equalTo:whole.trailingAnchor),
            zooms.topAnchor.constraint(equalTo:drawn.bottomAnchor,constant:6),readout.topAnchor.constraint(equalTo:zooms.bottomAnchor,constant:6),
            image.topAnchor.constraint(equalTo:readout.bottomAnchor,constant:2),image.bottomAnchor.constraint(equalTo:whole.bottomAnchor,constant:-4),image.leadingAnchor.constraint(equalTo:whole.leadingAnchor,constant:12),image.trailingAnchor.constraint(equalTo:whole.trailingAnchor,constant:-12),readout.leadingAnchor.constraint(equalTo:whole.leadingAnchor,constant:40),
            readout.trailingAnchor.constraint(equalTo:whole.trailingAnchor,constant:-40),
            moving.trailingAnchor.constraint(equalTo:whole.trailingAnchor,constant:-12),moving.centerYAnchor.constraint(equalTo:readout.centerYAnchor),
            zooms.leadingAnchor.constraint(equalTo:whole.leadingAnchor,constant:12),zooms.trailingAnchor.constraint(equalTo:whole.trailingAnchor,constant:-12)])
        var line="Image profile: "+source.sourceName
        if selected.count>2{line+=" · Started from the first two of \(selected.count) selected"}
        result.stringValue=line
        return whole
    }
    @objc private func lockPanes(_ sender:NSButton){stage?.setLinked(sender.state == .on)}
    /// Measured once for each image and pair of pane settings; nil when a profile cannot be measured.
    func proofFigures()->ProofFigures? {
        guard let source=try? pixels(),sides.allSatisfy({$0.profile != nil}) else{return nil}
        let key=([proofImage?.path ?? "",crop.map{"\($0.x) \($0.y) \($0.width) \($0.height)"} ?? ""]+sides.map{"\($0.profile!.url.path) \($0.profile!.digest) \($0.perceptual) \($0.compensation)"}).joined(separator:"|")
        if let figuresCache,figuresCache.key==key {return figuresCache.value}
        guard let original=try? source.lab() else{return nil}
        var distances=[[Float]](),prints=[[Float]]()
        for side in sides {
            guard let icc=try? WorkICC(side.profile!.url),let nearest=try? source.lab(printedBy:icc),
                  let print=try? source.lab(printedBy:icc,perceptual:side.perceptual,bpc:side.compensation) else{return nil}
            distances.append(ProofPixels.difference(original,nearest));prints.append(print)
        }
        let apart=ProofPixels.difference(prints[0],prints[1]).sorted()
        let value=ProofFigures(original:original,prints:prints,distances:distances,
                               mean:Double(apart.reduce(0,+))/Double(max(1,apart.count)),most:Double(apart.isEmpty ? 0:apart[apart.count*95/100]),largest:Double(apart.last ?? 0))
        figuresCache=(key,value);return value
    }
    @objc private func toggleGamutWarning(_ sender:NSButton){gamutWarning=sender.state == .on;redraw()}
    @objc private func chooseWarningStyle(_ sender:NSSegmentedControl){gradedWarning=sender.selectedSegment==1;if gamutWarning{redraw()}}
    /// The threshold changes what counts as out of gamut, so the picture and the inspector's shares both follow it.
    @objc private func chooseTolerance(_ sender:NSSlider){gamutTolerance=Float(sender.doubleValue.rounded());if gamutWarning{redraw()};selectionChanged?()}
    @objc private func chooseWarningColor(_ sender:NSColorWell){warningColor=sender.color;if gamutWarning{redraw()}}
    private static func percent(_ zoom:CGFloat)->String {"\(Int((zoom*100).rounded()))%"}
    private func zoomControl(_ stage:ProofStage,_ place:Int,_ letter:String?)->NSView {
        let slider=WorkSlider(value:Double(stage.zoom(at:place))*100,min:25,max:400){[weak stage] percent in
            guard let stage else{return}
            stage.zoom(by:CGFloat(percent)/100/stage.zoom(at:place),at:place)
        }
        slider.controlSize = .small;slider.setAccessibilityLabel(letter.map{"Zoom for "+$0} ?? "Zoom")
        // The slider gives up width first, so a narrow pane never pushes the controls into the lock between them.
        let wide=slider.widthAnchor.constraint(equalToConstant:140);wide.priority = .defaultLow
        NSLayoutConstraint.activate([wide,slider.widthAnchor.constraint(greaterThanOrEqualToConstant:60)])
        let caption=label("Zoom",11,.regular),percent=label(Self.percent(stage.zoom(at:place)),11,.regular)
        caption.textColor = .secondaryLabelColor;percent.textColor = .secondaryLabelColor
        percent.font = .monospacedDigitSystemFont(ofSize:11,weight:.regular);percent.widthAnchor.constraint(equalToConstant:38).isActive=true
        zoomControls.append((slider,percent))
        let row=workStack([caption,slider,percent]),cell=NSView()
        row.translatesAutoresizingMaskIntoConstraints=false;cell.addSubview(row)
        NSLayoutConstraint.activate([row.centerXAnchor.constraint(equalTo:cell.centerXAnchor),row.topAnchor.constraint(equalTo:cell.topAnchor),row.bottomAnchor.constraint(equalTo:cell.bottomAnchor),
            row.leadingAnchor.constraint(greaterThanOrEqualTo:cell.leadingAnchor),row.trailingAnchor.constraint(lessThanOrEqualTo:cell.trailingAnchor)])
        return cell
    }
    /// One pane's choices on a card directly above it: which profile, which rendering intent, and the two proof switches.
    private func sideCard(_ index:Int)->NSView {
        let side=sides[index],letter=index==0 ? "A":"B"
        let profile=NSPopUpButton(frame:.zero,pullsDown:false)
        // Added as menu items because a pop-up button given titles drops any it already has, and profiles share names.
        for entry in everything {
            let item=NSMenuItem(title:entry.name,action:nil,keyEquivalent:"");item.toolTip=Self.sourceLabel(entry)+"\n"+entry.url.path
            profile.menu?.addItem(item)
        }
        profile.selectItem(at:side.profile.flatMap{everything.firstIndex(of:$0)} ?? -1)
        profile.tag=index;profile.target=self;profile.action=#selector(chooseSideProfile(_:));profile.setAccessibilityLabel("Profile for "+letter)
        profile.setContentCompressionResistancePriority(.defaultLow,for:.horizontal);profile.setContentHuggingPriority(.init(1),for:.horizontal)
        let badge=label(letter,13,.bold);badge.textColor = .secondaryLabelColor
        let intent=NSSegmentedControl(labels:["Relative","Perceptual"],trackingMode:.selectOne,target:self,action:#selector(chooseSideIntent(_:)))
        intent.selectedSegment=side.perceptual ? 1:0;intent.tag=index;intent.segmentDistribution = .fillEqually
        intent.setAccessibilityLabel("Rendering intent for "+letter);intent.toolTip="Rendering intent"
        let compensation=NSButton(checkboxWithTitle:"Black point",target:self,action:#selector(toggleSideCompensation(_:)))
        compensation.state=side.compensation ? .on:.off;compensation.tag=index
        compensation.toolTip="Black-point compensation";compensation.setAccessibilityLabel("Black-point compensation for "+letter)
        let paper=NSButton(checkboxWithTitle:"Simulate Paper",target:self,action:#selector(toggleSidePaper(_:)))
        paper.state=side.paper ? .on:.off;paper.tag=index
        paper.toolTip="Simulate the paper's white";paper.setAccessibilityLabel("Simulate paper for "+letter)
        for box in [compensation,paper] {box.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)}
        let rows=workStack([workStack([badge,profile]),intent,workStack([compensation,paper])],vertical:true)
        rows.alignment = .leading;rows.spacing=8
        for row in rows.arrangedSubviews.prefix(2) {row.widthAnchor.constraint(equalTo:rows.widthAnchor).isActive=true}
        // The box only paints the card; a box sized by its content view does not take part in layout, so the rows
        // are pinned to a plain view over it.
        let fill=NSBox();fill.boxType = .custom;fill.cornerRadius=8;fill.borderWidth=0;fill.fillColor = .quaternarySystemFill
        let card=NSView()
        for child in [fill,rows] as [NSView] {child.translatesAutoresizingMaskIntoConstraints=false;card.addSubview(child)}
        NSLayoutConstraint.activate([
            fill.topAnchor.constraint(equalTo:card.topAnchor),fill.bottomAnchor.constraint(equalTo:card.bottomAnchor),
            fill.leadingAnchor.constraint(equalTo:card.leadingAnchor),fill.trailingAnchor.constraint(equalTo:card.trailingAnchor),
            rows.topAnchor.constraint(equalTo:card.topAnchor,constant:10),rows.bottomAnchor.constraint(equalTo:card.bottomAnchor,constant:-10),
            rows.leadingAnchor.constraint(equalTo:card.leadingAnchor,constant:10),rows.trailingAnchor.constraint(equalTo:card.trailingAnchor,constant:-10)])
        return card
    }
    /// The list's selection is where the panes start: its first profile in A and its second in B. With one selected,
    /// both panes take it and differ by rendering intent. Each pane can then be changed on its own.
    private func adoptSelection(){
        let chosen=selected
        guard chosen.map(\.url) != adopted else{return}
        adopted=chosen.map(\.url)
        sides[0].profile=chosen.first;sides[1].profile=chosen.count>1 ? chosen[1]:chosen.first
    }
    @objc private func chooseSideProfile(_ sender:NSPopUpButton){
        guard everything.indices.contains(sender.indexOfSelectedItem) else{return}
        // A profile with no print transform would replace the whole canvas, this menu included, with an error; the pane keeps its profile instead.
        let chosen=everything[sender.indexOfSelectedItem],side=sides[sender.tag]
        do{_=try pixels().render(try WorkICC(chosen.url),perceptual:side.perceptual,bpc:side.compensation,paper:side.paper)}catch{
            sender.selectItem(at:side.profile.flatMap{everything.firstIndex(of:$0)} ?? -1)
            if let window=view.window {
                let alert=NSAlert();alert.messageText=chosen.name+" cannot be shown in a proof pane";alert.informativeText=error.localizedDescription
                alert.beginSheetModal(for:window)
            }
            return
        }
        sides[sender.tag].profile=chosen;redraw();selectionChanged?()
    }
    // Intent and black point change what is printed, so the inspector's figures are redrawn too.
    @objc private func chooseSideIntent(_ sender:NSSegmentedControl){sides[sender.tag].perceptual=sender.selectedSegment==1;redraw();selectionChanged?()}
    @objc private func toggleSideCompensation(_ sender:NSButton){sides[sender.tag].compensation=sender.state == .on;redraw();selectionChanged?()}
    @objc private func toggleSidePaper(_ sender:NSButton){sides[sender.tag].paper=sender.state == .on;redraw()}
    /// The line under the canvas: one profile's facts, or how many are being compared.
    static func summary(_ chosen:[CatalogProfile])->String {
        switch chosen.count {
        case 0:return ""
        case 1:return chosen[0].facts+" · "+sourceLabel(chosen[0])
        default:return "\(chosen.count) profiles · "+chosen.map(\.name).joined(separator:" · ")
        }
    }

    private var iccs=[URL:WorkICC?](),measured=[URL:ProfileMeasurements?]()
    private func icc(_ profile:CatalogProfile)->WorkICC? {
        if let known=iccs[profile.url]{return known}
        let read=try? WorkICC(profile.url);iccs[profile.url]=read;return read
    }
    private func measurements(_ profile:CatalogProfile)->ProfileMeasurements? {
        if let known=measured[profile.url],known?.basis==(profile.basis ?? .standard){return known}
        let read=icc(profile).flatMap{ProfileMeasurements($0,training:$0.training,basis:profile.basis ?? .standard)};measured[profile.url]=read;return read
    }
    /// A heading naming one profile. Long names lose their middle, never their edge, and the tooltip has the whole name.
    static func subjectHeading(_ title:String)->NSTextField {
        let heading=inspectorHeading(title);heading.lineBreakMode = .byTruncatingMiddle;heading.toolTip=title
        heading.setContentCompressionResistancePriority(.defaultLow,for:.horizontal);return heading
    }
    /// Captioned figures in two columns, so the same row can be read across two profiles' blocks.
    static func figures(_ rows:[(String,String)])->NSGridView {
        let grid=NSGridView(views:rows.map{row in
            let caption=NSTextField(wrappingLabelWithString:row.0)
            caption.font = .preferredFont(forTextStyle:.footnote);caption.textColor = .secondaryLabelColor
            let value=NSTextField(wrappingLabelWithString:row.1);value.isSelectable=true
            value.font = .monospacedDigitSystemFont(ofSize:NSFont.preferredFont(forTextStyle:.body).pointSize,weight:.regular)
            value.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
            value.setAccessibilityLabel(row.0+": "+row.1)
            return [caption,value]
        })
        grid.rowSpacing=5;grid.columnSpacing=10;grid.rowAlignment = .firstBaseline
        // One caption width for every block, so values line up down the whole pane.
        grid.column(at:0).xPlacement = .leading;grid.column(at:0).width=92;grid.column(at:1).xPlacement = .fill
        return grid
    }
    /// A heading with the one button that explains the group under it.
    static func explained(_ heading:NSTextField,_ topic:ProfilesHelp)->NSStackView {
        let row=workStack([heading,profilesInfo(topic)]);row.spacing=5;return row
    }
    static func footnote(_ text:String)->NSTextField {
        let note=NSTextField(wrappingLabelWithString:text)
        note.font = .preferredFont(forTextStyle:.footnote);note.textColor = .secondaryLabelColor;return note
    }
    static let endsNote="Paper white and Device black are the device’s two ends through the profile, absolute colorimetric, D50: RGB at 100 % and at 0 %, or for CMYK no ink and black ink alone."
    /// Paper white and the darkest neutral as colors in their own right. Measured relative to the paper, white
    /// would read 100 0 0 for every profile, which says nothing about the paper.
    static func ends(_ icc:WorkICC)->(white:Lab,black:Lab)? {
        let count=icc.channels
        let device:[Float]=count==4 ? [0,0,0,0,0,0,0,1]:Array(repeating:1,count:count)+Array(repeating:0,count:count)
        guard count>0,let found=try? icc.predict(device,absolute:true),found.count==2 else{return nil}
        return (found[0],found[1])
    }
    /// A color for a narrow column: one decimal, single spaces, and no "-0.0" for a value that rounds to zero.
    static func compact(_ lab:Lab)->String {
        [lab.l,lab.a,lab.b].map{value in let rounded=(value*10).rounded()/10;return String(format:"%.1f",rounded==0 ? 0:rounded)}.joined(separator:"  ")
    }
    static func sharedLine(shared:Double,a:Double,b:Double)->String {
        func percent(_ whole:Double)->String {whole>0 ? "\(Int((shared/whole*100).rounded()))%":"–"}
        return percent(a)+" of A\n"+percent(b)+" of B"
    }
    /// The inspector describes the profiles being looked at, top to bottom: the current view's options, what each
    /// profile is, then how they differ. In Proof those profiles are the panes; elsewhere they are the selection in order.
    func inspect(_ pane:ContextInspector,files:Bool){
        let subjects:[(place:Int,letter:String,profile:CatalogProfile)] = proofing
            ? sides.enumerated().compactMap{place,side in side.profile.map{(place,place==0 ? "A":"B",$0)}}
            : selected.enumerated().map{($0,["A","B","C","D","E","F"][$0%6],$1)}
        guard !subjects.isEmpty else{pane.add(Self.footnote("Choose a profile in the list."),full:true);return}
        if files {
            for subject in subjects {
                let profile=subject.profile,read=icc(profile)
                pane.add(Self.subjectHeading(subject.letter+" · "+profile.name),full:true)
                var rows=[("File",profile.url.path),("Kind",profile.purpose),("Color space",profile.space.trimmingCharacters(in:.whitespaces)),
                          ("ICC version",profile.version),("Source",Self.sourceLabel(profile))]
                if !profile.digest.isEmpty {rows.append(("SHA-256",profile.digest))}
                if let read {rows.append(("Tags",read.tags.map{$0.signature+"  "+$0.size.formatted(.number.grouping(.automatic))+" bytes"}.joined(separator:"\n")))}
                pane.add(Self.figures(rows),full:true)
                if let found=measurements(profile),!found.header.isEmpty {
                    pane.add(Self.footnote("Measurements stored in the profile"),full:true)
                    pane.add(Self.figures(found.header.map{($0.0.replacingOccurrences(of:"_",with:" ").capitalized,$0.1)}),full:true)
                }
            }
            return
        }
        let proofed=proofing ? proofFigures():nil
        // The view's own controls come first so they are never below the fold; the long 3D look controls go last.
        if proofing {
            let warning=NSButton(checkboxWithTitle:"Show transform error",target:self,action:#selector(toggleGamutWarning(_:)))
            warning.state=gamutWarning ? .on:.off
            let well=NSColorWell();well.color=warningColor;well.target=self;well.action=#selector(chooseWarningColor(_:));well.setAccessibilityLabel("Transform error color")
            well.widthAnchor.constraint(equalToConstant:44).isActive=true;well.heightAnchor.constraint(equalToConstant:24).isActive=true
            let style=NSSegmentedControl(labels:["Flat","Graded"],trackingMode:.selectOne,target:self,action:#selector(chooseWarningStyle(_:)))
            style.selectedSegment=gradedWarning ? 1:0;style.setAccessibilityLabel("Warning style")
            style.toolTip="Flat marks all samples above the threshold alike. Graded increases the color strength with the round-trip error."
            // The picture is redrawn when the slider is let go, not while it moves: each redraw renders both panes.
            let tolerance=NSSlider(value:Double(gamutTolerance),minValue:1,maxValue:10,target:self,action:#selector(chooseTolerance(_:)))
            tolerance.numberOfTickMarks=10;tolerance.allowsTickMarkValuesOnly=true;tolerance.isContinuous=false;tolerance.setAccessibilityLabel("Transform error threshold")
            let caption=NSTextField(labelWithString:"Threshold");caption.font = .preferredFont(forTextStyle:.footnote);caption.textColor = .secondaryLabelColor
            pane.add(Self.explained(inspectorHeading("Transform error"),.gamutWarning));pane.add(workStack([warning,well]));pane.add(style)
            let threshold=workStack([caption,tolerance]);pane.add(threshold,full:true)
            pane.add(Self.footnote("Marks each pixel whose color, sent to the profile colorimetrically and back, returns more than \(Int(gamutTolerance)) ΔE*ab from where it started."),full:true)
            if proofSize.width>0,let whole=crop ?? original() {
                let reduced=whole.width==proofSize.width && whole.height==proofSize.height ? "":", reduced from \(whole.width) × \(whole.height)"
                pane.add(Self.footnote("The pointer readout and whole-image estimates use the preview: \(proofSize.width) × \(proofSize.height) pixels at 8 bits a channel"+reduced+". For each pin, Original comes from the source pixel. Preview A and Preview B come from these previews. Inspect Transition… uses the source pixels."),full:true)
            }
            if let crop {
                pane.add(inspectorHeading("Crop"))
                pane.add(Self.figures([("From","\(crop.x), \(crop.y)"),("Size","\(crop.width) × \(crop.height) pixels")]),full:true)
            }
            let places=pinPlaces()
            if !places.isEmpty,let source=try? OriginalProofImage(imageURL),let area=crop ?? original(),let read=proofFigures(),proofSize.width>0,read.prints.count==2 {
                pane.add(inspectorHeading("Pins"))
                pane.add(Self.figures(places.enumerated().map{index,place in
                    let pixel=min(proofSize.height-1,Int(place.y*Double(proofSize.height)))*proofSize.width+min(proofSize.width-1,Int(place.x*Double(proofSize.width)))
                    let point=area.point(at:place),sample=ProofCrop(x:point.x,y:point.y,width:1,height:1)
                    let lab=try? source.sourceLabs(source.values(sample)).first
                    return (String(index+1),"Original  "+(lab.map(Self.compact) ?? "Unavailable")+"\nPreview A  "+Self.compact(ProofFigures.lab(read.prints[0],pixel))+"\nPreview B  "+Self.compact(ProofFigures.lab(read.prints[1],pixel)))
                }),full:true)
            }
            if !marks.isEmpty {
                pane.add(inspectorHeading("Marks"))
                let list=Self.figures(marks.enumerated().map{index,mark in
                    let count=mark.points.count
                    return (mark.kind.rawValue+" \(index+1)","\(count) "+(count==1 ? "sample":"samples"))
                })
                // Each row removes its own mark from its context menu; the inspector scrolls, so it holds no button.
                for (index,mark) in marks.enumerated() {
                    let menu=NSMenu(),item=menu.addItem(withTitle:"Remove "+mark.kind.rawValue+" \(index+1)",action:#selector(removeMark(_:)),keyEquivalent:"")
                    item.target=self;item.tag=index
                    for column in 0..<2 {
                        let cell=list.cell(atColumnIndex:column,rowIndex:index).contentView
                        // A selectable label answers a Control-click with the text menu, so these are not selectable.
                        cell?.menu=menu;cell?.toolTip="Control-click to remove this mark";(cell as? NSTextField)?.isSelectable=false
                    }
                }
                pane.add(list,full:true)
            }
            if let pair=recorded,![pair.a.printID,pair.b.printID,pair.observation,pair.viewingLight].allSatisfy(\.isEmpty) {
                pane.add(inspectorHeading("Print record"))
                pane.add(Self.figures([("Print A",pair.a.printID),("Print B",pair.b.printID),("Printed by",pair.printPath?.rawValue ?? ""),("Viewing light",pair.viewingLight),("Observation",pair.observation)].map{($0.0,$0.1.isEmpty ? "–":$0.1)}),full:true)
            }
        }else if mode.selectedSegment==4 {
            pane.add(inspectorHeading("Readings"))
            if let check=readingsShown?.check {
                pane.add(Self.figures([("File",check.evidence.name),("Table",String(check.index+1)),("Patches",check.rows.count.formatted(.number.grouping(.automatic)))]),full:true)
                pane.add(Self.footnote("Compared through ColorSync, absolute colorimetric, under the light and observer each profile was built for, as each figure names."),full:true)
            }else{pane.add(Self.footnote("No readings chosen."),full:true)}
        }else if mode.selectedSegment==0 {
            let slider=NSSlider(value:lightness,minValue:5,maxValue:95,target:self,action:#selector(adjust(_:)))
            slider.setAccessibilityLabel("Lightness slice")
            pane.add(Self.explained(inspectorHeading("Lightness slice"),.slice));pane.add(slider,full:true)
        }else{
            let against=NSPopUpButton(frame:.zero,pullsDown:false)
            against.addItems(withTitles:["Nothing"]+Self.references.map(\.0));against.selectItem(at:(reference ?? -1)+1)
            against.target=self;against.action=#selector(chooseReference(_:));against.setAccessibilityLabel("Reference color space")
            pane.add(Self.explained(inspectorHeading("Reference color space"),.reference));pane.add(against)
            if referenceName != nil {
                let covers=subjects.compactMap{subject in coverage(subject.profile).flatMap{found in
                    found.covered.flatMap{covered in found.outside.map{(subject.letter,"covers \(Int((covered*100).rounded()))% · \(Int(($0*100).rounded()))% outside")}}}}
                if !covers.isEmpty {pane.add(Self.figures(covers),full:true)}
            }
        }
        func share(_ part:Double)->String {part>0 && part<0.001 ? "under 0.1%":String(format:"%.1f%%",part*100)}
        var fitted=false
        for subject in subjects {
            let profile=subject.profile,ends=icc(profile).flatMap(Self.ends),found=measurements(profile)
            fitted=fitted || found?.fit != nil
            // The first block carries the explanation of the figures every block shares.
            if subject.place==subjects[0].place {pane.add(Self.explained(Self.subjectHeading(subject.letter+" · "+profile.name),.figures),full:true)}
            else {pane.add(Self.subjectHeading(subject.letter+" · "+profile.name),full:true)}
            // Every block has the same rows in the same order, with a dash where a profile has nothing to say.
            var rows=[("Paper white",(ends?.white).map(Self.compact) ?? "–"),("Device black",(ends?.black).map(Self.compact) ?? "–"),
                      ("Gamut volume",coverage(profile).map{$0.volume.rounded().formatted(.number.grouping(.automatic))+"\ncubic L*a*b* units"} ?? "–"),
                      ("Measurements",found?.patchLine ?? "None stored"),("Fit ΔE00",found?.fitLine ?? "–")]
            if let proofed {rows.append(("Transform error",share(proofed.outside(gamutTolerance)[subject.place])+" above \(Int(gamutTolerance)) ΔE*ab\n\(proofSize.width) × \(proofSize.height) preview pixels"))}
            pane.add(Self.figures(rows),full:true)
        }
        pane.add(Self.footnote(Self.endsNote),full:true)
        if fitted {pane.add(Self.footnote("Fit compares a profile with the measurements it was built from. It is not a test of print accuracy."),full:true)}
        if subjects.count==2 {
            var rows=[(String,String)]()
            if let a=gamut(subjects[0].profile),let b=gamut(subjects[1].profile) {
                let first=outlines(subjects[0].profile.url,a),second=outlines(subjects[1].profile.url,b)
                rows.append(("Shared gamut",Self.sharedLine(shared:GamutCoverage.shared(first,second),a:GamutCoverage.volume(first),b:GamutCoverage.volume(second))))
            }
            if let proofed {rows.append(("Preview ΔE*ab",String(format:"average %.1f\n95%% within %.1f\nlargest %.1f",proofed.mean,proofed.most,proofed.largest)+"\n\(proofSize.width) × \(proofSize.height) preview pixels"))}
            if !rows.isEmpty {pane.add(Self.explained(inspectorHeading("A against B"),.against));pane.add(Self.figures(rows),full:true)}
        }
        let ramps=subjects.compactMap{subject in gamut(subject.profile).map{(name:subject.letter,ramp:$0.ramp)}}
        if !ramps.isEmpty {pane.add(Self.explained(inspectorHeading("Neutral axis"),.neutralAxis));pane.add(NeutralAxisView(ramps),full:true)}
        if !proofing,mode.selectedSegment==1 {
            paints=[:];wells=[:]
            let drawn=selected.filter{meshes[$0.url] != nil}
            /// One solid's drawing settings. `index` is its place among the solids, which the reference space follows.
            func lookControls(_ name:String,_ look:SolidLook,_ index:Int,single:NSColor){
                let style=NSSegmentedControl(labels:SolidLook.Style.allCases.map(\.title),trackingMode:.selectOne,target:self,action:#selector(chooseStyle(_:)))
                style.selectedSegment=look.style.rawValue;style.tag=index;style.segmentDistribution = .fillEqually
                style.setAccessibilityLabel("Drawing style for "+name)
                let opacity=NSSlider(value:look.opacity,minValue:0.05,maxValue:1,target:self,action:#selector(chooseOpacity(_:)))
                opacity.tag=index;opacity.setAccessibilityLabel("Opacity of "+name)
                let own=NSSegmentedControl(labels:["True","Single","Difference"],trackingMode:.selectOne,target:self,action:#selector(choosePaint(_:)))
                own.tag=index;own.segmentDistribution = .fillEqually;own.setAccessibilityLabel("Color for "+name)
                own.toolTip="True: each part in its own color. Single: one color you pick, shaded. Difference: how far each part falls short of or exceeds the reference color space."
                // Only a profile measured against a chosen reference space has a difference to show.
                own.setEnabled(reference != nil && index<drawn.count,forSegment:2)
                var chosenColor=single
                switch look.paint {
                case .own:own.selectedSegment=0
                case .single(let color):own.selectedSegment=1;chosenColor=color
                case .difference:own.selectedSegment=2
                }
                let well=NSColorWell();well.color=chosenColor;well.tag=index
                well.target=self;well.action=#selector(chooseTint(_:));well.setAccessibilityLabel("Single color for "+name)
                well.widthAnchor.constraint(equalToConstant:44).isActive=true;well.heightAnchor.constraint(equalToConstant:24).isActive=true
                paints[index]=own;wells[index]=well
                func caption(_ text:String)->NSTextField {
                    let caption=label(text,11,.medium);caption.textColor = .secondaryLabelColor;return caption
                }
                // One labelled group per setting, so the three controls read as a short form.
                let form=workStack([workStack([caption("Style"),style],vertical:true),workStack([caption("Color"),own,well],vertical:true),
                                    workStack([caption("Opacity"),opacity],vertical:true)],vertical:true)
                form.alignment = .leading;form.spacing=10
                for group in form.arrangedSubviews.compactMap({$0 as? NSStackView}) {group.alignment = .leading;group.spacing=3}
                for wide in [style,own,opacity] as [NSView] {wide.widthAnchor.constraint(equalTo:form.widthAnchor).isActive=true}
                pane.add(form,full:true)
            }
            if let reference {
                pane.add(Self.explained(Self.subjectHeading(Self.references[reference].0),.look),full:true)
                lookControls(Self.references[reference].0,referenceLook,drawn.count,single:Self.referenceGrey)
            }
            let chosen=selected
            for (index,profile) in drawn.enumerated() {
                pane.add(Self.subjectHeading(["A","B","C","D","E","F"][(chosen.firstIndex{$0.url==profile.url} ?? index)%6]+" · "+profile.name),full:true)
                lookControls(profile.name,looks[profile.url] ?? SolidLook(),index,single:WorkPlot.color(index))
            }
        }
    }
    @objc private func chooseLayout(_ sender:NSSegmentedControl){
        guard let layout=ProofLayout(rawValue:sender.selectedSegment) else{return}
        // The framing is kept, so a detail zoomed into side by side is still there to compare in Split or Overlay.
        presentation.layout=layout;redraw()
    }
    @objc private func adjust(_ slider:NSSlider){lightness=slider.doubleValue;plot?.lightness=lightness}
    private func restyle(_ index:Int,_ change:(inout SolidLook)->Void){
        let drawn=selected.filter{meshes[$0.url] != nil}
        if index==drawn.count,reference != nil {
            change(&referenceLook);solid.apply(referenceLook,color:Self.referenceGrey,to:index);return
        }
        guard drawn.indices.contains(index) else{return}
        var look=looks[drawn[index].url] ?? SolidLook()
        change(&look);looks[drawn[index].url]=look;solid.apply(look,color:WorkPlot.color(index),to:index)
    }
    @objc private func chooseStyle(_ sender:NSSegmentedControl){restyle(sender.tag){$0.style=SolidLook.Style(rawValue:sender.selectedSegment) ?? .both}}
    @objc private func chooseOpacity(_ sender:NSSlider){restyle(sender.tag){$0.opacity=sender.doubleValue}}
    @objc private func choosePaint(_ sender:NSSegmentedControl){
        let single=wells[sender.tag]?.color ?? WorkPlot.color(sender.tag)
        restyle(sender.tag){$0.paint=[.own,.single(single),.difference][sender.selectedSegment]}
        result.stringValue=solidLine(selected)
    }
    /// Picking a color is itself the choice to draw in one color.
    @objc private func chooseTint(_ sender:NSColorWell){
        paints[sender.tag]?.selectedSegment=1
        restyle(sender.tag){$0.paint = .single(sender.color)}
        result.stringValue=solidLine(selected)
    }
    // The reference space brings its own drawing settings, so the inspector is rebuilt too.
    @objc private func chooseReference(_ sender:NSPopUpButton){reference=sender.indexOfSelectedItem>0 ? sender.indexOfSelectedItem-1:nil;redraw();selectionChanged?()}
}
