import AppKit

private final class LibraryDestination:NSPopUpButton {
    weak var nameField:NSTextField?
    @objc func updateNameField(){nameField?.isEnabled=indexOfSelectedItem==1}
}

extension WorkInspector {
    func keepDialog(required:Set<UUID>=[],includeComparison:Bool=false,then:(()->Void)?=nil){
        guard job==nil else{return}
        let choices=projects()
        let a=NSAlert();a.messageText="Add files to library";let confirm=a.addButton(withTitle:"Add files");a.addButton(withTitle:"Cancel")
        let name=LiveTextField(string:work.record.name),dest=LibraryDestination()
        // Items are added to the menu itself: two projects can share a title, and a pop-up keeps one item per title.
        dest.menu?.addItem(withTitle:"Unassigned",action:nil,keyEquivalent:"");dest.menu?.addItem(withTitle:"New project",action:nil,keyEquivalent:"")
        for p in choices {dest.menu?.addItem(withTitle:p.2,action:nil,keyEquivalent:"").representedObject=p.0}
        dest.selectItem(at:0)
        if let id=work.record.project {let i=dest.indexOfItem(withRepresentedObject:id);if i>1 {dest.selectItem(at:i)}}
        let projectName=NSTextField(string:work.record.projectName ?? "");projectName.placeholderString="New project name"
        if let id=work.record.project,work.record.projectName != nil,!choices.contains(where:{$0.0==id}){dest.selectItem(at:1)}
        dest.nameField=projectName;dest.target=dest;dest.action=#selector(LibraryDestination.updateNameField);dest.updateNameField()
        let grid=NSGridView(views:[[label("Name"),name],[label("Project"),dest],[label("New project"),projectName]])
        grid.column(at:0).xPlacement = .trailing
        let files=work.record.files
        let selection=WorkGrid(["Keep files"],files.map{[$0.path]},title:"Select files to keep")
        selection.table.allowsMultipleSelection=true
        let initiallySelected=includeComparison ? IndexSet(files.indices.filter{required.contains(files[$0].id) || files[$0].id==work.record.evidence}):IndexSet(integersIn:files.indices)
        selection.table.selectRowIndexes(initiallySelected,byExtendingSelection:false)
        let adds=label("",12);adds.textColor = .secondaryLabelColor;adds.lineBreakMode = .byTruncatingTail;adds.maximumNumberOfLines=1
        adds.setAccessibilityLabel("Files that will be added")
        // Below fitting-size compression, so a long list of names truncates instead of widening the sheet.
        adds.setContentCompressionResistancePriority(.init(1),for:.horizontal)
        let form=workStack([grid,selection,adds],vertical:true)
        let viewport=selection.preferredViewport(maxRows:8)
        NSLayoutConstraint.activate([grid.widthAnchor.constraint(equalTo:form.widthAnchor),selection.widthAnchor.constraint(equalTo:form.widthAnchor),
            adds.widthAnchor.constraint(equalTo:form.widthAnchor),selection.heightAnchor.constraint(equalToConstant:viewport.height)])
        let chosen={Set(selection.table.selectedRowIndexes.map{files[selection.table.sourceRow($0)].id}).union(required)}
        // Add files copies what the selection brings with it (WorkStorage selection()), so the line counts and names those too.
        let describe={[weak self] in guard let self else{return}
            let picked=chosen(),copied=self.work.selection(picked,includeComparison:includeComparison).record.files
            let more=copied.filter{!picked.contains($0.id)},n=copied.count,plural=n==1 ? "file":"files"
            if more.isEmpty {adds.stringValue="Adds \(n) \(plural).";adds.toolTip=copied.map(\.path).joined(separator:"\n");return}
            let names=more.map{($0.path as NSString).lastPathComponent}.joined(separator:", ")
            let noChart=more.contains{$0.ext=="ti2"} && files.contains{picked.contains($0.id) && $0.ext=="ti3" && self.work.record.targets[$0.id.uuidString]==nil}
            adds.stringValue="Adds \(n) \(plural): \(n-more.count) selected and \(more.count) more that come with them (\(names))."+(noChart ? " Readings with no chart recorded bring every chart.":"")
            adds.toolTip=copied.map(\.path).joined(separator:"\n")
        }
        let gated=formGate(form,confirm:confirm,watching:[name]){[weak selection] in
            if name.stringValue.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {return ""}
            return required.isEmpty && selection?.table.selectedRowIndexes.isEmpty != false ? "No file is selected to keep.":nil
        }
        selection.selectionChanged={gated.refresh();describe()}
        describe()
        a.fitAccessory(gated.view,relativeTo:window,preferredWidth:max(360,viewport.width));a.window.initialFirstResponder=name
        a.beginSheetModal(for:window){[weak self] res in guard res == .alertFirstButtonReturn,let self else{return}
            do {
                let title=name.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
                let i=dest.indexOfSelectedItem
                var source=self.work.selection(chosen(),includeComparison:includeComparison)
                let newName=i==1 ? (projectName.stringValue.isEmpty ? title:projectName.stringValue):nil
                source.record.project=i==1 ? UUID():dest.selectedItem?.representedObject as? UUID
                source.record.projectName=newName ?? choices.first{$0.0==source.record.project}?.1
                source.record.name=title
                try FileManager.default.createDirectory(at:self.library,withIntermediateDirectories:true)
                let url=self.library.appendingPathComponent(UUID().uuidString+".lightpresswork")
                self.save(to:url,source:source,newProjectName:newName,then:then)
            }catch{self.error(error)}
        }
    }
    func save(to url:URL,staging:URL?=nil,source snapshot:OpenWork?=nil,newProjectName:String?=nil,didFail:((Error)->Void)?=nil,then:(()->Void)?=nil){
        let source=snapshot ?? work,stage=staging ?? url.deletingLastPathComponent().appendingPathComponent(".copy-"+UUID().uuidString)
        // A check's date belongs to the package Save Check to Library keeps. The kept record becomes this keeper's
        // work, which keeps the date it had, so a later save from it is not dated as that check, even if didKeep throws.
        let checked=work.record.checked
        let progress=Progress(totalUnitCount:Int64(source.record.files.count));job=progress
        let panel=NSAlert();panel.messageText="Adding files to library";panel.addButton(withTitle:"Cancel")
        let bar=NSProgressIndicator(frame:.init(x:0,y:0,width:360,height:16));bar.isIndeterminate=false;bar.maxValue=Double(max(1,source.record.files.count));panel.accessoryView=bar
        let timer=Timer.scheduledTimer(withTimeInterval:0.1,repeats:true){_ in bar.doubleValue=Double(progress.completedUnitCount)}
        panel.beginSheetModal(for:window){r in if r == .alertFirstButtonReturn{progress.cancel()}}
        DispatchQueue.global(qos:.userInitiated).async {
            let result=Result{try source.keep(to:url,staging:stage,progress:progress);return try OpenWork.package(url)}
            DispatchQueue.main.async {
                timer.invalidate();if self.window.attachedSheet===panel.window{self.window.endSheet(panel.window,returnCode:.stop)}
                self.job=nil
                switch result{
                case .success(let retained):
                    self.work=retained;self.work.record.checked=checked;self.kept=true
                    do{try self.didKeep(url,retained.record,newProjectName)}catch{didFail?(error);self.render();self.error(error);return}
                    self.status.stringValue="Files added to library."
                    self.render();then?()
                case .failure(let error):
                    didFail?(error)
                    let a=NSAlert();a.messageText="Copy incomplete";a.informativeText="\(progress.completedUnitCount) of \(source.record.files.count) files completed. \(error.localizedDescription)"
                    a.addButton(withTitle:"Retry");a.addButton(withTitle:"Discard partial copy")
                    a.beginSheetModal(for:self.window){r in if r == .alertFirstButtonReturn{self.save(to:url,staging:stage,source:source,newProjectName:newProjectName,didFail:didFail,then:then)}else{try? FileManager.default.removeItem(at:stage)}}
                }
            }
        }
    }
    func buildDialog(_ f:WorkFile,_ table:WorkTable){
        do{try work.record.requireCompletedScan(f,sha256:table.sourceDigest)}catch{self.error(error);return}
        guard !table.simulated else{error(WorkError(SimulatedInstrument.refusal));return}
        guard ColumnMap.standard(table) != nil,table.metadata["DEVICE_CLASS"]=="OUTPUT" else{error(WorkError("Choose an RGB printer TI3."));return}
        if !CandidateBuild.spectral(table) {
            do{try table.require(.standard)}catch{
                let alert=NSAlert();alert.messageText="Choose compatible build readings"
                alert.informativeText=error.localizedDescription+" Choose a D50 printer TI3 or the original spectral readings."
                alert.addButton(withTitle:"Choose Readings…");alert.addButton(withTitle:"Cancel")
                alert.beginSheetModal(for:window){[weak self] result in
                    guard result == .alertFirstButtonReturn,let self else{return}
                    self.selectFile("Build readings",importTitle:"Import printer TI3",candidates:self.readings.filter{$0.id != f.id},ext:["ti3"]){other in
                        do{guard let t=try self.tableList(other).first else{throw WorkError("The file contains no tables.")};self.buildDialog(other,t)}catch{self.error(error)}
                    }
                }
                return
            }
        }
        let partition:PatchPlan
        do{try collectChartArtifacts(for:f,table:table);partition=try work.patchPlan(f,table:table)}
        catch{self.error(error);return}
        guard partition.individualCutOf<=1 else{error(WorkError("This is one cut of a larger target. Open Build profile in its project and choose Build from all cuts."));return}
        guard partition.fitCount>0 else{error(WorkError("This is a check chart. Select characterization readings to build."));return}
        if let (_,_,m)=match(f,table),m.observed<m.total {error(WorkError("This session covers \(m.observed) of \(m.total) chart patches. Choose the complete session to build."));return}
        if !kept {keepDialog(required:[f.id]){[weak self] in self?.buildDialog(f,table)};return}
        let spectral=CandidateBuild.spectral(table)
        let a=NSAlert();a.messageText="Build profile";a.informativeText="High-quality Lab LUT · Adobe RGB (1998) perceptual mapping · \(spectral ? "computed from spectra under the light and observer below":"Lab or XYZ as recorded in the file"). The paper surface is recorded in the profile header. The color tables are the same either way."
        let confirm=a.addButton(withTitle:"Build profile");a.addButton(withTitle:"Cancel")
        let medium=LivePopUpButton();medium.addItems(withTitles:["Choose paper surface","Matte (−Zm)","Not matte: recorded as glossy (colprof default)"])
        let name=NSTextField(string:f.name+" candidate")
        var rows:[[NSView]]=[[label("Description"),name],[label("Paper surface"),medium]]
        let handling=LivePopUpButton();handling.addItem(withTitle:"Keep every fitting observation")
        if let map=ColumnMap.standard(table),let samples=try? map.samples(table){
            let unique=Set(samples.indices.filter{partition.roles[$0] == .fit}.map{partition.precision.recipe(samples[$0].rgb)}).count
            if unique<partition.fitCount{handling.addItem(withTitle:"Average fitting repeats into \(unique) recipes");handling.lastItem?.representedObject="average"}
        }
        if partition.fitCount<partition.roles.count,!partition.roles.contains(.diagnostic){handling.addItem(withTitle:"Refit all \(partition.roles.count) observations in a new revision");handling.lastItem?.representedObject="all"}
        if handling.numberOfItems>1{rows.append([label("Fit inputs"),handling])}
        let counts=NSTextField(wrappingLabelWithString:"")
        counts.preferredMaxLayoutWidth=260;counts.font = .preferredFont(forTextStyle:.callout)
        let controls=partition.controlCount==1 ? "printed control":"printed controls"
        let reserved="\(partition.fitCount) fit · \(partition.holdoutCount) held out · \(partition.controlCount) \(controls)."
        func summary(_ item:NSMenuItem?)->String {
            switch item?.representedObject as? String {
            case "all":return "\(partition.roles.count) fit · 0 held out · 0 reserved controls. Checking this revision against this sheet measures fit."
            case "average":return reserved+" Repeated fitting observations contribute one average per recipe."
            default:return reserved
            }
        }
        // The sheet sizes its accessory once. Leave room for the longest explanation before it opens.
        let tallest=handling.itemArray.map{item -> CGFloat in
            counts.stringValue=summary(item)
            return counts.cell?.cellSize(forBounds:NSRect(x:0,y:0,width:counts.preferredMaxLayoutWidth,height:10000)).height ?? 0
        }.max() ?? 0
        counts.heightAnchor.constraint(greaterThanOrEqualToConstant:ceil(tallest)).isActive=true
        handling.changed={[weak handling,weak counts] in
            counts?.stringValue=summary(handling?.selectedItem)
        }
        handling.changed?()
        rows.append([NSGridCell.emptyContentView,counts])
        let remembered=projectBasis?.read() ?? .standard,light=LivePopUpButton(),observer=LivePopUpButton()
        light.addItems(withTitles:ProfileBasis.lights.map{$0=="D50" ? "D50 (ICC standard)":$0})
        if remembered.light != nil {light.addItem(withTitle:remembered.illuminant+" (measured)")}
        light.addItem(withTitle:"Measured Light File (.sp)…")
        light.selectItem(at:remembered.light != nil ? ProfileBasis.lights.count:ProfileBasis.lights.firstIndex(of:remembered.illuminant) ?? 0)
        observer.addItems(withTitles:["1931 2° (ICC standard)","1964 10°","2015 2°","2015 10°"])
        observer.selectItem(at:ProfileBasis.observers.firstIndex(of:remembered.observer) ?? 0)
        let note=NSTextField(wrappingLabelWithString:"A profile built under another light or observer is not a standard ICC profile. ArgyllCMS’s colprof documentation says it should only be linked with profiles that have the same illuminant and observer.")
        note.font = .preferredFont(forTextStyle:.callout);note.textColor = .secondaryLabelColor;note.preferredMaxLayoutWidth=260
        let showNote:()->Void={[weak light,weak observer,weak note] in note?.isHidden=light?.indexOfSelectedItem==0 && observer?.indexOfSelectedItem==0}
        light.changed=showNote;observer.changed=showNote
        if spectral {rows += [[label("Viewing light"),light],[label("Observer"),observer],[NSGridCell.emptyContentView,note]]}
        // NSGridView shows each view it places, so the note is hidden only after the grid holds it.
        let grid=NSGridView(views:rows);grid.column(at:0).xPlacement = .trailing;showNote()
        let gated=formGate(grid,confirm:confirm,watching:[]){[weak medium] in (medium?.indexOfSelectedItem ?? 0)>0 ? nil:""}
        medium.changed=gated.refresh
        a.fitAccessory(gated.view,relativeTo:window,preferredWidth:400);a.window.initialFirstResponder=name
        a.beginSheetModal(for:window){[weak self] res in guard let self,res == .alertFirstButtonReturn else{return}
            let ref=self.iccs.first{$0.digest==CandidateBuild.mappingReferenceDigest} ?? self.iccs.first{$0.name.lowercased()=="adobergb1998.icc"}
            let choice=handling.selectedItem?.representedObject as? String
            let suffix=choice=="all" ? " · all-row refit":choice=="average" ? " · averaged repeats":""
            let build:(ProfileBasis)->Void={basis in
                if spectral {self.projectBasis?.write(basis)}
                let run:(WorkFile)->Void={ref in self.runBuild(f,ref:ref,matte:medium.indexOfSelectedItem==1,name:name.stringValue+suffix,refitAll:choice=="all",averageRepeats:choice=="average",basis:basis)}
                let system=URL(fileURLWithPath:"/System/Library/ColorSync/Profiles/AdobeRGB1998.icc")
                if let ref{run(ref)}else if (try? OpenWork.stream(system).digest)==CandidateBuild.mappingReferenceDigest{run(self.include(system))}else{self.selectFile("Adobe RGB (1998) mapping reference",importTitle:"Import mapping profile",candidates:[],ext:["icc","icm"],run)}
            }
            let seen=ProfileBasis.observers[observer.indexOfSelectedItem],named=light.indexOfSelectedItem
            if !spectral {build(.standard)}
            else if named<ProfileBasis.lights.count {build(ProfileBasis(illuminant:ProfileBasis.lights[named],observer:seen))}
            else if remembered.light != nil,named==ProfileBasis.lights.count {build(ProfileBasis(illuminant:remembered.illuminant,observer:seen,light:remembered.light))}
            else{self.selectFile("Viewing light spectrum",importTitle:"Import light spectrum",candidates:self.work.record.files.filter{$0.ext=="sp"},ext:["sp"]){sp in
                do{build(ProfileBasis(illuminant:sp.name,observer:seen,light:try Data(contentsOf:self.work.url(sp))))}catch{self.error(error)}
            }}
        }
    }
    func runBuild(_ f:WorkFile,ref:WorkFile,matte:Bool,name:String,mapping:MappingExperiment?=nil,refitAll:Bool=false,averageRepeats:Bool=false,basis:ProfileBasis = .standard){
        let folder=scratch.appendingPathComponent(UUID().uuidString)
        do{
            let input=try work.url(f),source=try work.url(ref)
            guard let t=try tableList(f).first else{throw WorkError("Missing measured TI3.")}
            try work.record.requireCompletedScan(f,sha256:t.sourceDigest)
            var plan=mapping == nil ? try work.patchPlan(f,table:t):nil
            if refitAll,let original=plan{plan=try original.includingAllForRevision()}
            let alert=NSAlert();alert.messageText="Building \(name)";alert.informativeText="colprof · high-quality Lab LUT"
            let progress=NSProgressIndicator();progress.isIndeterminate=true;progress.style = .bar;progress.frame.size=NSSize(width:320,height:16);progress.startAnimation(nil);alert.accessoryView=progress
            alert.addButton(withTitle:"Building…").isEnabled=false;alert.beginSheetModal(for:window)
            DispatchQueue.global(qos:.userInitiated).async {
                let result=Result{try CandidateBuild(input,reference:source,matte:matte,name:name,folder:folder,patches:plan,mapping:mapping,averageRepeats:averageRepeats,basis:basis)}
                DispatchQueue.main.async {
                    self.window.endSheet(alert.window)
                    switch result{
                    case .success(let build):
                        self.installCandidate(build,from:f,reference:ref)
                        self.save(to:self.library.appendingPathComponent(UUID().uuidString+".lightpresswork"))
                    case .failure(let e):self.error(e)
                    }
                }
            }
        }catch{self.error(error)}
    }
    func installCandidate(_ build:CandidateBuild,from f:WorkFile,reference:WorkFile){
        let candidate=include(build.profile),settings=include(build.settings),log=include(build.log)
        let fitted=build.average==nil && build.plan.fitCount==build.plan.roles.count ? f:include(build.fittedReadings)
        let derived=[build.heldOut,build.controls].compactMap{$0}.map(include)
        let chart=build.plan.files.first{$0.ext=="ti2"},manifest=build.plan.files.first{$0.name=="patch-roles.csv"}
        for d in derived+(fitted.id==f.id ? []:[fitted]) {
            work.depend(d,on:[f]+build.plan.files)
            work.record.targets[d.id.uuidString]=work.record.joinedCuts?[f.id.uuidString] != nil ? "none":chart?.id.uuidString
        }
        var dependencies=[f,fitted,reference,settings,log]+build.plan.files+derived+build.mappingFiles.map(include)
        var unaveraged:WorkFile?
        if let a=build.average {
            let observations=include(a.contributors)
            let notes=[include(a.log),include(a.receipt)]+(a.deviceInput==a.contributors ? []:[include(a.deviceInput)])
            work.depend(observations,on:[f]+build.plan.files)
            work.depend(fitted,on:[observations]+notes);dependencies += [observations]+notes;unaveraged=observations
        }
        if let m=build.mapping {dependencies += [m.baseline]+[m.image].compactMap{$0}}
        if let light=build.light {dependencies.append(include(light))}
        work.depend(candidate,on:dependencies)
        work.record.buildInputs[candidate.id.uuidString]=fitted.id
        let fit=build.mapping.flatMap{work.record.candidateFits?[$0.baseline.id.uuidString]} ?? CandidateFitRecord(source:f.id,actual:fitted.id,chartSHA256:build.plan.chartSHA256,manifestSHA256:build.plan.manifestSHA256,conditionSHA256:build.plan.conditionSHA256,precision:build.plan.precision,fitCount:build.plan.fitCount,holdoutCount:build.plan.holdoutCount,controlCount:build.plan.controlCount,chart:chart?.id,manifest:manifest?.id,unaveraged:unaveraged?.id,fittedRecipes:build.average?.count,basis:build.basis)
        if work.record.candidateFits==nil{work.record.candidateFits=[:]}
        work.record.candidateFits?[candidate.id.uuidString]=fit
        if work.record.a==nil,let raw=try? Data(contentsOf:work.url(f),options:.mappedIfSafe){
            work.record.a=iccs.first{p in p.id != candidate.id && (try? profile(p).training)==raw}?.id
        }
        if work.record.a==nil{work.record.a=candidate.id;work.record.b=nil}else{work.record.b=candidate.id}
        work.record.evidence=derived.first?.id ?? f.id;work.record.evidenceTable=0;work.record.mode="Check"
    }
    /// Settles which printed sheet and which measurement condition a scan is of, then hands over the attempt to run.
    /// `settled` answers both when a scan is only being reopened as it was.
    func prepareScan(_ target:WorkFile,_ reading:WorkFile?=nil,settled:(job:PrintJobSnapshot?,mode:String)?=nil,simulating:SimulatedInstrument?=nil,port:Int?=nil,begin:@escaping(ChartAcquisition)->Void){
        do {
            let hash=try OpenWork.stream(work.url(target)).digest
            let jobs=(work.record.printJobs ?? []).filter{$0.targetSHA256==hash}
            let previous=reading.flatMap{work.record.acquisition(for:$0)}
            let priorMode=try reading.flatMap{try tableList($0).first.flatMap(ChartAcquisition.declaredMode)}
            let start:(PrintJobSnapshot?,String)->Void={ job,mode in
                do{
                    begin(try ChartAcquisition(target:self.work.url(target),readings:try reading.map(self.work.url),
                        mode:mode,job:job,previous:previous,folder:self.scratch.appendingPathComponent(UUID().uuidString),port:port,simulating:simulating))
                }catch{self.error(error)}
            }
            if let settled {start(settled.job,settled.mode);return}
            let condition:(PrintJobSnapshot?)->Void={ job in
                let fixed=previous?.mode ?? priorMode
                let modes=ChartAcquisition.modes.filter{fixed==nil || $0.0==fixed}
                let detail=modes.map{SpotSurface.explain($0.0)}.joined(separator:"\n\n")
                self.pick(reading==nil ? "First scan · instrument measurement condition":"Resume · confirm the original measurement condition",modes.map(\.0),detail:detail){start(job,modes[$0].0)}
            }
            if let previous{
                let job=jobs.first{$0.id==previous.printJobID}
                guard job?.id==previous.printJobID else{throw WorkError("Restore the original printed job before resuming this session.")}
                condition(job)
            }else if jobs.isEmpty{condition(nil)}
            else{pick("Which printed sheet is on the instrument?",jobs.map{$0.name+" · "+$0.id.uuidString.prefix(8)}+["Print job unknown"]){index in condition(jobs.indices.contains(index) ? jobs[index]:nil)}}
        }catch{self.error(error)}
    }
    /// Keeps a finished attempt in the library with its target. `then` gets the readings it left, or nil when it
    /// left none that can be used.
    func retainScan(_ result:Result<AcquisitionAttempt,Error>,acquisition:ChartAcquisition,target:WorkFile,reading:WorkFile?,didFail:((Error)->Void)?=nil,then:@escaping(AcquisitionAttempt,WorkFile?)->Void){
        do{
            let attempt=try result.get()
            let selected=try work.retain(attempt,acquisition:acquisition,target:target,prior:reading)
            work.record.selected=selected.id;work.record.tableIndex=0;work.record.mode="File";status.stringValue=attempt.message
            save(to:library.appendingPathComponent(UUID().uuidString+".lightpresswork"),didFail:didFail){then(attempt,attempt.usable ? selected:nil)}
        }catch{didFail?(error);self.error(error)}
    }
}
