import AppKit

struct HelpTopic {
    let heading:String,text:String
    var keywords=""
    var opensGuide=false
    func searchableText(on page:String)->String {[page,heading,text,keywords].joined(separator:" ")}
    static func searchTerms(_ query:String)->[Substring] {
        let words=query.lowercased().split{!$0.isLetter && !$0.isNumber}
        let filler:Set<Substring>=["how","do","i","can","a","an","the","my","to","and"]
        let meaningful=words.filter{!filler.contains($0)}
        return meaningful.isEmpty ? words:meaningful
    }
}

final class HelpMenuSearch:NSObject,NSUserInterfaceItemSearching {
    private let entries:[(page:String,topic:HelpTopic,search:String)]
    private let show:(String,Bool)->Void
    init(_ pages:[(page:String,topics:[HelpTopic])],show:@escaping(String,Bool)->Void) {
        entries=pages.flatMap{page in page.topics.map{(page.page,$0,$0.searchableText(on:page.page))}}
        self.show=show
    }
    func searchForItems(withSearch query:String,resultLimit:Int,matchedItemHandler reply:@escaping ([Any])->Void) {
        let terms=HelpTopic.searchTerms(query)
        guard !terms.isEmpty,resultLimit>0 else{reply([]);return}
        let matches=entries.indices.filter{index in terms.allSatisfy{entries[index].search.localizedStandardContains(String($0))}}
        let titled=matches.filter{index in terms.allSatisfy{(entries[index].page+" "+entries[index].topic.heading).localizedStandardContains(String($0))}}
        let preferred=Set(titled)
        reply(Array((titled+matches.filter{!preferred.contains($0)}).prefix(resultLimit)))
    }
    func localizedTitles(forItem item:Any)->[String] {
        guard let index=item as? Int,entries.indices.contains(index) else{return []}
        return [entries[index].page,entries[index].topic.heading]
    }
    func performAction(forItem item:Any) {
        guard let index=item as? Int,entries.indices.contains(index) else{return}
        let entry=entries[index]
        DispatchQueue.main.async{self.show(entry.page+" "+entry.topic.heading,entry.topic.opensGuide)}
    }
    func showAllHelpTopics(forSearch query:String){DispatchQueue.main.async{self.show(query,false)}}
}

enum WorkflowHelp {
    static let guideTitle="Check a profile against a printed sheet"
    static let printSheet=HelpTopic(heading:"Print and inspect a target",text:"Open the generated chart pages in your printing application. Print at actual size with color correction off, using the paper, media setting and quality you intend to profile. On the sheet, check that the row labels, marks and patches are complete. Record the job in Print & inspect. Keep the matching TI2 with the sheet so Measure & review can identify its patches.",keywords:"print job raster scaling 100 percent chart TI2")
    static let refine=HelpTopic(heading:"Decide which patches to add",text:"For more detail in dark tones, add new patches in Shadows. Shared controls repeat recipes from the first print so you can compare the two runs. Fresh check patches stay out of the new fit so you can test its predictions.",keywords:"refine refinement shared controls fresh holdout shadows")
    static let tasks:[String:[HelpTopic]]=[
        "Projects":[HelpTopic(heading:"Keep work as a project",text:"After working with No project in the subtitle, choose File → Keep Work as a Project. A new project keeps that work together. Adding it to an existing project keeps the destination’s print condition and patch plan.",keywords:"save draft unfiled library"),
                    HelpTopic(heading:"Find or move a project",text:"In Projects, press Command-F and search by name, printer, paper or print setting. Open a project to see its goal, steps and history. Export Folder… on its overview makes a copy for import into another library.",keywords:"project overview open export import backup")],
        "Printers":[HelpTopic(heading:"Reuse a printer setup",text:"Select a saved printer to see which projects use it. To save a printer while filling in Printer setup, type its name and choose Add from the Printer menu.")],
        "Papers":[HelpTopic(heading:"Find projects that use a paper",text:"Select a stock in Papers to list its projects. To save a new stock while filling in Printer setup, type its name and choose Add from the Paper menu.")],
        "Printer setup":[HelpTopic(heading:"Record the print settings",text:"Copy the paper name, media setting, quality and color-correction setting from the print application and driver. These fields describe the intended print. Print & inspect records what you actually used for each sheet.",keywords:"printer setup media preset driver")],
        "Design patches":[HelpTopic(heading:"Reserve patches to check a profile",text:"Open Allocation before generating the target. Validation sets aside colors on this chart to check later. Repeats prints extra copies of build colors so you can measure how their readings vary. For a check on another print run, choose New Verification Chart… in Validate.",keywords:"holdouts same sheet patch budget")],
        "Target layout":[HelpTopic(heading:"Fit a chart on sheets or a roll",text:"Under Start with, Patch count shows how much paper your chosen colors need. Sheet allowance and Roll allowance work from the paper available. Select the instrument before sizing the patches. Generate Targets… saves the printable pages and their TI2 references.",keywords:"layout generate target print chart roll cuts")],
        "Profiles":[HelpTopic(heading:"Compare two profiles on an image",text:"Select the profiles, open Proof and choose a tagged image. Check each pane’s profile, rendering intent and paper simulation. In Split, move the divider across the detail you want to compare.",keywords:"soft proof compare artwork rendering intent")],
        "Print & inspect":[printSheet],
        "Measure & review":[HelpTopic(heading:"Start or resume a scan",text:"Scan Chart… starts from the printed chart’s TI2. Select the sheet and its measurement condition. Finish… saves the rows already read. To finish a partial chart later, select that measurement set and choose Continue Scanning… with the same sheet and condition. Stop Scan discards rows read since this scan began.",keywords:"pause resume scan partial save retry instrument TI3"),
                            HelpTopic(heading:"Choose a measurement condition",text:"Target layout groups modes that use the same patch size. At the instrument, choose the mode for this scan. For comparison with an earlier print, check which mode was used for that print. "+ChartAcquisition.modes.map{SpotSurface.explain($0.0)}.joined(separator:" "),keywords:"M0 M1 M2 M3 filter brighteners UV")],
        "Build profile":[HelpTopic(heading:"Build a revision from chart readings",text:"Select a complete measured TI3 in Build profile. Fit inputs shows which observations the new revision will use. Keeping the original allocation leaves its holdouts available for a check. Refitting all observations uses those holdouts and printed controls in the fit.",keywords:"build profile ICC refit average repeats")],
        "Validate":[HelpTopic(heading:guideTitle,text:"Choose a revision and readings, identify the sheet they came from, inspect the largest difference and save the check. The illustrated guide follows one sheet through all four steps.",keywords:"verify verification validate compare measured chart independent check record source save results tutorial screenshots",opensGuide:true)],
        "Refine":[refine],
        "Spot Read":[HelpTopic(heading:"Check one color against a print",text:"Under Compare with, choose earlier readings or Wanted Colors, then select the patch or color and read it. The two swatches show the reference and the new reading. Export… writes a CSV. Save to Project keeps a measured check when its reference belongs to a project.",keywords:"spot read match color compare sample export save wanted colors")],
        "Settings":[HelpTopic(heading:"Install or locate ArgyllCMS",text:ArgyllInstallation.credit+" Open Help → Set Up ArgyllCMS… to see which folder this Mac is using. Lightpress Printer Profiler checks again if a saved folder disappears. If it finds no tools, download the macOS archive from Graeme Gill’s site, extract it and choose its folder.",keywords:"install installation download setup find locate missing folder Homebrew bin dependencies moved migration new Mac"),
                    HelpTopic(heading:"Credits and software license",text:"Graeme Gill wrote ArgyllCMS. Lightpress Studios built the Mac interface and project workflow around his tools. About Lightpress Printer Profiler links to his project, installation guide, and donation page, along with the app’s license. Lightpress Printer Profiler uses the "+ArgyllInstallation.license+".",keywords:"author attribution copyright licence license open source donate donation support"),
                    HelpTopic(heading:"Practise without an instrument",text:"In Settings → Measuring, select a simulated instrument to try scanning or Spot Read. The colors are generated for practice. For a profile build or a saved check, switch the simulator off and use measured data.",keywords:"practice simulation demo connect scanner")]
    ]
}

final class HelpConcepts:NSObject {
    let window=NSWindow(contentRect:NSRect(x:0,y:0,width:560,height:640),styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:true)
    let filter=NSSearchField()
    let noMatch=NSTextField(labelWithString:"No help text matches this search.")
    private var sections:[(title:NSTextField,topics:[(heading:NSTextField,body:NSTextField,link:NSButton?,search:String)])]=[]
    init(_ pages:[(page:String,topics:[HelpTopic])],openGuide:@escaping()->Void,openSources:@escaping()->Void) {
        super.init()
        let list=NSStackView();list.orientation = .vertical;list.alignment = .leading;list.spacing=8
        list.edgeInsets = .init(top:18,left:22,bottom:22,right:22)
        noMatch.textColor = .secondaryLabelColor;noMatch.isHidden=true;list.addArrangedSubview(noMatch)
        for page in pages {
            let title=inspectorHeading(page.page);title.font = .systemFont(ofSize:17,weight:.semibold)
            list.addArrangedSubview(title);list.setCustomSpacing(10,after:title)
            var topics:[(heading:NSTextField,body:NSTextField,link:NSButton?,search:String)]=[]
            for topic in page.topics {
                let heading=inspectorHeading(topic.heading);heading.font = .systemFont(ofSize:13,weight:.semibold)
                let body=NSTextField(wrappingLabelWithString:topic.text);body.font = .preferredFont(forTextStyle:.body);body.isSelectable=true
                list.addArrangedSubview(heading);list.setCustomSpacing(2,after:heading)
                list.addArrangedSubview(body);list.setCustomSpacing(14,after:body)
                body.widthAnchor.constraint(equalTo:list.widthAnchor,constant:-44).isActive=true
                let link=topic.opensGuide ? WorkButton("Open illustrated guide",openGuide):nil
                if let link {
                    list.setCustomSpacing(4,after:body);list.addArrangedSubview(link);list.setCustomSpacing(14,after:link)
                }
                topics.append((heading,body,link,topic.searchableText(on:page.page)))
            }
            if let last=list.arrangedSubviews.last {list.setCustomSpacing(26,after:last)}
            sections.append((title,topics))
        }
        filter.placeholderString="Search by page, task or setting";filter.setAccessibilityLabel(filter.placeholderString)
        filter.sendsSearchStringImmediately=true;filter.target=self;filter.action=#selector(applyFilter)
        let document=WorkFlippedView();document.addSubview(list)
        let scroll=NSScrollView();scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true;scroll.drawsBackground=false;scroll.documentView=document
        let sources=WorkButton("Sources…",openSources)
        let content=NSView();content.addSubview(filter);content.addSubview(sources);content.addSubview(scroll)
        for view in [list,document,filter,sources,scroll] as [NSView] {view.translatesAutoresizingMaskIntoConstraints=false}
        NSLayoutConstraint.activate([list.topAnchor.constraint(equalTo:document.topAnchor),list.bottomAnchor.constraint(equalTo:document.bottomAnchor),
            list.leadingAnchor.constraint(equalTo:document.leadingAnchor),list.trailingAnchor.constraint(equalTo:document.trailingAnchor),
            document.topAnchor.constraint(equalTo:scroll.contentView.topAnchor),document.leadingAnchor.constraint(equalTo:scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo:scroll.contentView.widthAnchor),
            filter.topAnchor.constraint(equalTo:content.topAnchor,constant:12),filter.leadingAnchor.constraint(equalTo:content.leadingAnchor,constant:22),
            filter.trailingAnchor.constraint(equalTo:sources.leadingAnchor,constant:-8),
            sources.centerYAnchor.constraint(equalTo:filter.centerYAnchor),sources.trailingAnchor.constraint(equalTo:content.trailingAnchor,constant:-22),
            scroll.topAnchor.constraint(equalTo:filter.bottomAnchor,constant:6),scroll.bottomAnchor.constraint(equalTo:content.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo:content.leadingAnchor),scroll.trailingAnchor.constraint(equalTo:content.trailingAnchor)])
        window.title="Lightpress Printer Profiler Concepts";window.isReleasedWhenClosed=false;window.contentView=content;window.initialFirstResponder=filter
        window.contentMinSize=NSSize(width:420,height:320);window.center()
    }
    @objc func applyFilter(){
        let terms=HelpTopic.searchTerms(filter.stringValue)
        var any=false
        for section in sections {
            var kept=false
            for topic in section.topics {
                let shown=terms.allSatisfy{topic.search.localizedStandardContains(String($0))}
                topic.heading.isHidden = !shown;topic.body.isHidden = !shown;topic.link?.isHidden = !shown;kept = kept || shown
            }
            section.title.isHidden = !kept;any = any || kept
        }
        noMatch.isHidden=any
    }
    func focusFilter(){window.makeFirstResponder(filter);filter.selectText(nil)}
}
