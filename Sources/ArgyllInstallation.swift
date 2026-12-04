import AppKit
import MachO

struct ArgyllInstallation {
    static let tools=["targen","printtarg","chartread","spotread","colprof","spec2cie","average","xicclu","extracticc","tiffgamut"]
    static let preference="argyllcms.bin"
    static let credit="Lightpress Printer Profiler is a native macOS interface to Graeme Gill’s ArgyllCMS. ArgyllCMS is the profiling engine and must be installed separately. Its tools generate test charts, drive measuring instruments, process readings, and build ICC profiles."
    static let thanks="Thank you, Graeme, for creating and maintaining ArgyllCMS."
    static let download=URL(string:"https://www.argyllcms.com/downloadmac.html")!
    static let installationGuide=URL(string:"https://www.argyllcms.com/doc/Installing_OSX.html")!
    static let donation=URL(string:"https://www.argyllcms.com/#:~:text=Your%20continued%20support%20is%20important.")!
    static let license="GNU Affero General Public License, version 3 only (AGPL-3.0-only)"
    static let help="Open Help → Set Up ArgyllCMS… to download the tools or choose an existing installation."

    let directory:URL?
    let missing:[String]
    var complete:Bool {missing.isEmpty}
    #if arch(arm64)
    private static let nativeCPU=CPU_TYPE_ARM64,otherCPU=CPU_TYPE_X86_64,otherArch="x86_64"
    #else
    private static let nativeCPU=CPU_TYPE_X86_64,otherCPU=CPU_TYPE_ARM64,otherArch="arm64"
    #endif
    // Ask macOS to run its own universal executable. This also handles an app running under Rosetta.
    private static let canRunOtherCPU:Bool = {
        let probe=Process()
        probe.executableURL=URL(fileURLWithPath:"/usr/bin/arch")
        probe.arguments=["-"+otherArch,"/usr/bin/true"]
        probe.standardError=FileHandle.nullDevice
        do{try probe.run();probe.waitUntilExit();return probe.terminationStatus==0}catch{return false}
    }()
    private static func canRun(_ file:URL)->Bool {
        var isDirectory:ObjCBool=false
        let fm=FileManager.default
        guard fm.fileExists(atPath:file.path,isDirectory:&isDirectory),!isDirectory.boolValue,fm.isExecutableFile(atPath:file.path) else{return false}
        if let architectures=CFBundleCopyExecutableArchitecturesForURL(file as CFURL) as? [Int32] {
            return architectures.contains(nativeCPU) || (architectures.contains(otherCPU) && canRunOtherCPU)
        }
        // Wrappers can be executable scripts. An executable permission bit alone also accepts Linux binaries.
        guard let handle=try? FileHandle(forReadingFrom:file) else{return false}
        defer{try? handle.close()}
        return (try? handle.read(upToCount:2))==Data("#!".utf8)
    }
    private init(_ folder:URL?) {
        directory=folder
        if let folder {
            missing=Self.tools.filter{!Self.canRun(folder.appendingPathComponent($0))}
        }else{missing=Self.tools}
    }
    // A shared bin may contain unrelated commands called "average". Identify the suite by its specialist tools.
    var recognized:Bool {["colprof","printtarg","targen","chartread","spotread","xicclu"].contains{!missing.contains($0)}}
    func executable(_ name:String)throws->URL {
        guard let directory,recognized,!missing.contains(name),Self.canRun(directory.appendingPathComponent(name)) else {
            throw WorkError("Lightpress Printer Profiler couldn’t find the ArgyllCMS tool "+name+". "+Self.help)
        }
        return directory.appendingPathComponent(name)
    }
    static func selected(_ folder:URL)->Self {
        let nested=Self(folder.appendingPathComponent("bin",isDirectory:true))
        return nested.recognized ? nested:Self(folder)
    }
    static func useFolder(_ chosen:URL)throws {
        let found=selected(chosen)
        guard found.recognized,let folder=found.directory else {
            throw WorkError("Choose the extracted ArgyllCMS folder or its bin folder. If colprof and printtarg are already there, check that you downloaded the macOS archive for this Mac’s processor.")
        }
        appPreferences.set(folder.path,forKey:preference)
    }
    static func find(in candidates:[URL])->Self {
        var best=Self(nil),seen=Set<String>()
        for folder in candidates where seen.insert(folder.standardizedFileURL.path).inserted {
            let installed=Self(folder)
            if installed.complete{return installed}
            if installed.recognized,installed.missing.count<best.missing.count{best=installed}
        }
        return best
    }
    static func releaseFolders(in applications:URL)->[URL] {
        let entries=(try? FileManager.default.contentsOfDirectory(at:applications,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)) ?? []
        return entries.filter{$0.lastPathComponent.lowercased().hasPrefix("argyll")}.sorted{
            $0.lastPathComponent.compare($1.lastPathComponent,options:[.numeric,.caseInsensitive]) == .orderedDescending
        }.map{$0.appendingPathComponent("bin",isDirectory:true)}
    }
    static func current(automaticSearch:()->Self = automatic)->Self {
        if let chosen=appPreferences.string(forKey:preference),chosen.hasPrefix("/") {
            let selected=Self(URL(fileURLWithPath:chosen,isDirectory:true))
            if selected.recognized{return selected}
        }
        return automaticSearch()
    }
    private static func automatic()->Self {
        let fm=FileManager.default
        let brew=["/opt/homebrew/opt/argyll-cms/bin","/usr/local/opt/argyll-cms/bin","/opt/homebrew/bin","/usr/local/bin"].map{URL(fileURLWithPath:$0,isDirectory:true)}
        let known=find(in:brew)
        if known.complete{return known}
        let applications=fm.urls(for:.applicationDirectory,in:[.localDomainMask,.userDomainMask])
        let inherited=(ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator:":").filter{$0.hasPrefix("/")}.map{URL(fileURLWithPath:String($0),isDirectory:true)}
        return find(in:applications.flatMap(releaseFolders)+inherited+[known.directory].compactMap{$0})
    }
}

final class ArgyllSetupPane {
    private let state=NSTextField(wrappingLabelWithString:"")
    private let location=NSTextField(wrappingLabelWithString:"")
    private var automatic:WorkButton!
    var onChange:(()->Void)?

    func makeView(width:CGFloat)->NSView {
        let contentWidth=width-40
        func paragraph(_ text:String)->NSTextField {
            let field=NSTextField(wrappingLabelWithString:text)
            field.preferredMaxLayoutWidth=contentWidth
            return field
        }
        let intro=paragraph(ArgyllInstallation.credit+"\n\n"+ArgyllInstallation.thanks)
        let steps=paragraph("1. Download the macOS archive for your Mac: ARM 64-bit for Apple silicon or AMD 64-bit for Intel.\n2. Double-click the archive in Finder. Keep the extracted folder together and move it to Applications or another permanent location.\n3. Click Check Again. If the tools are still missing, choose the extracted folder or its bin folder.")
        state.font = .preferredFont(forTextStyle:.headline)
        location.isSelectable=true;location.lineBreakMode = .byCharWrapping
        automatic=WorkButton("Use Automatic Search"){[weak self] in
            appPreferences.removeObject(forKey:ArgyllInstallation.preference);self?.refresh();self?.onChange?()
        }
        let buttons=NSStackView(views:[WorkButton("Choose Folder…"){[weak self] in self?.choose()},WorkButton("Check Again"){[weak self] in self?.refresh();self?.onChange?()},automatic])
        let resources=workStack([
            WorkButton("Download ArgyllCMS…"){NSWorkspace.shared.open(ArgyllInstallation.download)},
            WorkButton("Installation Guide…"){NSWorkspace.shared.open(ArgyllInstallation.installationGuide)},
            WorkButton("Donate to ArgyllCMS…"){NSWorkspace.shared.open(ArgyllInstallation.donation)}
        ])
        let body=NSStackView(views:[intro,state,location,buttons,inspectorHeading("Install ArgyllCMS"),steps,resources])
        body.orientation = .vertical;body.alignment = .leading;body.spacing=12
        let host=NSView();host.addSubview(body);body.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([host.widthAnchor.constraint(equalToConstant:width),body.topAnchor.constraint(equalTo:host.topAnchor,constant:20),
            body.bottomAnchor.constraint(equalTo:host.bottomAnchor,constant:-20),body.leadingAnchor.constraint(equalTo:host.leadingAnchor,constant:20),
            body.trailingAnchor.constraint(equalTo:host.trailingAnchor,constant:-20)])
        for field in [intro,state,location,steps]{field.widthAnchor.constraint(equalToConstant:contentWidth).isActive=true}
        refresh()
        return host
    }
    func refresh(){
        let result=ArgyllInstallation.current()
        state.stringValue=result.complete ? "All \(ArgyllInstallation.tools.count) ArgyllCMS tools found":(result.recognized ? "Incomplete ArgyllCMS installation":"ArgyllCMS tools not found")
        var details=[String]()
        let saved=appPreferences.string(forKey:ArgyllInstallation.preference)
        if let saved,saved != result.directory?.path{details.append("Saved folder has no usable ArgyllCMS tools here: "+saved)}
        if let directory=result.directory{details.append("Using "+directory.path)}
        if result.recognized && !result.complete{details.append("Missing or unable to run on this Mac: "+result.missing.joined(separator:", "))}
        if !result.recognized{details.append("Choose an existing installation or follow the download steps below.")}
        location.stringValue=details.joined(separator:"\n")
        automatic?.isEnabled=saved != nil
        if let controller=state.window?.contentViewController as? NSTabViewController,
           let item=controller.tabViewItems.first(where:{$0.label=="ArgyllCMS"}),let pane=item.viewController{
            let size=pane.view.fittingSize
            if pane.preferredContentSize != size{
                pane.preferredContentSize=size
                if controller.tabView.selectedTabViewItem===item{state.window?.setContentSize(size)}
            }
        }
    }
    private func choose(){
        guard let window=state.window else{return}
        let panel=NSOpenPanel();panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.allowsMultipleSelection=false
        panel.prompt="Use Folder";panel.message="Choose the extracted ArgyllCMS folder or the bin folder that contains its tools."
        panel.beginSheetModal(for:window){[weak self] response in
            guard response == .OK,let chosen=panel.url else{return}
            do{try ArgyllInstallation.useFolder(chosen);self?.refresh();self?.onChange?()}
            catch{NSAlert(error:error).beginSheetModal(for:window)}
        }
    }
}
