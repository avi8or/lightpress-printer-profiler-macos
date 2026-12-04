import AppKit

struct JoinedCutBundle {
    let names:[String],targets:[String:String],manifestSHA256:String,inventorySHA256:String
    static func names(in design:ImportedTargetDesign)throws->[String]{
        guard let item=design.companions.first(where:{$0.0.name=="patch-roles.csv"}) else{return []}
        guard let table=try WorkTable.read(item.1).first,let i=table.fields.firstIndex(of:"chart") else{throw WorkError("Unreadable chart role manifest.")}
        var seen=Set<String>()
        return table.rows.map{$0[i]}.filter{seen.insert($0).inserted}
    }
    init(_ design:ImportedTargetDesign)throws {
        names=try Self.names(in:design)
        guard names.count>1,let manifest=design.companions.first(where:{$0.0.name=="patch-roles.csv"}),
              let inventory=design.companions.first(where:{$0.0.name=="SHA256SUMS"}) else{throw WorkError("Restore the complete multi-cut bundle with its original role manifest and SHA256SUMS.")}
        manifestSHA256=try OpenWork.stream(manifest.1).digest;inventorySHA256=try OpenWork.stream(inventory.1).digest
        var hashes=[String:String]()
        for line in try String(contentsOf:inventory.1,encoding:.utf8).split(whereSeparator:\.isNewline){
            let parts=line.split(separator:" ",maxSplits:1,omittingEmptySubsequences:true)
            guard parts.count==2 else{throw WorkError("Invalid target inventory.")}
            let name=String(parts[1]).trimmingCharacters(in:.whitespaces)
            guard hashes[name]==nil,parts[0].count==64 else{throw WorkError("Duplicate or malformed target inventory entry.")}
            hashes[name]=String(parts[0])
        }
        guard hashes["patch-roles.csv"]==manifestSHA256 else{throw WorkError("The roles differ from the recorded multi-cut target.")}
        var targets=[String:String]()
        for name in names {
            guard !name.isEmpty,name==(name as NSString).lastPathComponent,let digest=hashes[name+".ti2"] else{throw WorkError("Missing cut in the target inventory: "+name)}
            targets[name]=digest
        }
        self.targets=targets
    }
}

struct JoinedCutReceipt:Codable {
    struct Member:Codable {
        let name:String,chart:UUID,chartSHA256:String,raw:UUID,rawSHA256:String,printJobID:UUID?
        let sampleIDs:[String],roles:[ChartPatchRole]
    }
    let inputSHA256:String,manifestSHA256:String,inventorySHA256:String,precision:PatchPrecision
    let conditionSHA256:String?,condition:[String:String]?,physicalConditionID:String?,conditionEvidence:String,mode:String
    let members:[Member],manifest:UUID,document:UUID
}

extension OpenWork {
    func joinedCutSource(for reading:WorkFile)->(WorkFile,JoinedCutReceipt)? {
        guard record.roundMerges?[reading.id.uuidString]==nil,let receipts=record.joinedCuts else{return nil}
        let occurrence=record.files.first{$0.id==reading.id} ?? reading
        if let receipt=receipts[occurrence.id.uuidString]{return (occurrence,receipt)}
        for id in occurrence.dependencies ?? [] {
            if let parent=record.files.first(where:{$0.id==id}),let receipt=receipts[id.uuidString] {return (parent,receipt)}
        }
        return nil
    }
    func joinedCutPlan(_ reading:WorkFile,table:WorkTable)throws->PatchPlan? {
        guard let (source,receipt)=joinedCutSource(for:reading) else{return nil}
        let original=source.id==reading.id ? table:try WorkTable.read(url(source)).first
        guard let original,original.sourceDigest==receipt.inputSHA256,original.fields==table.fields,
              let id=table.fields.firstIndex(of:"SAMPLE_ID") else{throw WorkError("Joined-cut observations differ from their saved receipt.")}
        let roles=receipt.members.flatMap(\.roles)
        guard roles.count==original.rows.count else{throw WorkError("The joined role count differs from the saved TI3.")}
        var used=Set<Int>()
        let selected=try table.rows.map{row->ChartPatchRole in
            guard let number=Int(row[id]),number>0,number<=roles.count,used.insert(number).inserted,
                  original.rows[number-1]==row else{throw WorkError("A row differs from the joined cut inputs.")}
            return roles[number-1]
        }
        var plan=PatchPlan(roles:selected,chartSHA256:receipt.inventorySHA256,manifestSHA256:receipt.manifestSHA256,conditionSHA256:receipt.conditionSHA256,condition:receipt.condition,precision:receipt.precision)
        plan.files=record.files.filter{[receipt.manifest,receipt.document].contains($0.id)}
        return plan
    }
}

struct JoinedCuts {
    static func choose(_ cuts:[ProjectMeasurements],bundle:JoinedCutBundle,window:NSWindow,
                       accept:@escaping([ProjectMeasurements],String?,String)->Void)throws {
        let choices=try zip(bundle.names,cuts).map{name,data->[ProjectMeasurements.Input] in
            let complete=data.sets.filter(data.isComplete)
            guard !complete.isEmpty else{throw WorkError("Measure or import a complete TI3 for "+name+" before joining this target.")}
            return complete
        }
        var pickers=[NSPopUpButton](),rows=[[NSView]]()
        for i in cuts.indices {
            let picker=NSPopUpButton()
            for input in choices[i]{picker.menu?.addItem(withTitle:input.file.name+" · "+String((input.file.digest ?? "").prefix(10)),action:nil,keyEquivalent:"")}
            if let current=choices[i].firstIndex(where:{$0.file.digest==cuts[i].selection?.file.digest}){picker.selectItem(at:current)}
            else if choices[i].count>1{picker.insertItem(withTitle:"Choose a complete scan…",at:0);picker.selectItem(at:0)}
            let cut=NSTextField(labelWithString:bundle.names[i]);cut.lineBreakMode = .byTruncatingMiddle;cut.toolTip=bundle.names[i]
            cut.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
            picker.lineBreakMode = .byTruncatingMiddle;picker.setAccessibilityLabel(bundle.names[i]+" readings")
            pickers.append(picker);rows.append([cut,picker])
        }
        let mode=NSPopUpButton();mode.addItems(withTitles:["Use recorded measurement mode"]+ChartAcquisition.modes.map(\.0))
        let ticket=NSTextField();ticket.placeholderString="Job or setup records for unrecorded settings"
        rows += [[NSTextField(labelWithString:"Common condition / jobs"),ticket],[NSTextField(labelWithString:"Acquisition mode"),mode]]
        let grid=NSGridView(views:rows);grid.column(at:0).xPlacement = .trailing
        let a=NSAlert();a.messageText="Join all characterization cuts";a.informativeText="Choose each completed scan. Confirm that every cut used the same printer, medium, quality, color bypass and acquisition mode. Identify the common condition when its print job was not recorded."
        a.addButton(withTitle:"Prepare build");a.addButton(withTitle:"Cancel")
        a.fitAccessory(grid,relativeTo:window,preferredWidth:460)
        a.beginSheetModal(for:window){response in
            guard response == .alertFirstButtonReturn else{return}
            var selected=cuts
            for i in selected.indices{
                let index=pickers[i].indexOfSelectedItem-(pickers[i].numberOfItems-choices[i].count)
                guard choices[i].indices.contains(index) else{NSAlert(error:WorkError("Choose a completed scan for "+bundle.names[i])).beginSheetModal(for:window);return}
                selected[i].selection=choices[i][index]
            }
            accept(selected,mode.indexOfSelectedItem==0 ? nil:mode.titleOfSelectedItem,ticket.stringValue)
        }
    }
    struct Cut {
        let name:String,work:OpenWork,target:WorkFile,raw:WorkFile
    }
    /// A row's new ID is local to the derived TI3. The receipt retains the original chart and SAMPLE_ID.
    static func assemble(_ cuts:[Cut],bundle:JoinedCutBundle,mode requestedMode:String?,evidence:String,folder:URL)throws->(OpenWork,WorkFile) {
        let fm=FileManager.default
        guard cuts.map(\.name)==bundle.names,let first=cuts.first else{throw WorkError("Choose one complete reading for every cut in the same bundle.")}
        var result=OpenWork(record:WorkRecord(name:"Joined characterization cuts",project:first.work.record.project))
        var captured=[JoinedCutReceipt.Member](),lines=[String](),metadata=[String:String](),allModes=Set<String>(),confirmed=[PrintJobSnapshot]()
        var base:WorkTable?,calibration=[WorkTable](),precision:PatchPrecision?,conditionSHA:String?,condition:[String:String]?,manifest:WorkFile?
        var rawHashes=Set<String>(),dependencies=[WorkFile]()
        let fields=["COLOR_REP","TARGET_INSTRUMENT","SPECTRAL_BANDS","SPECTRAL_START_NM","SPECTRAL_END_NM","SPECTRAL_NORM","NORMALIZED_TO_Y_100","INSTRUMENT_TYPE_SPECTRAL","DEVCALSTD","ILLUMINANT","OBSERVER","INSTRUMENT_FILTER","MEASUREMENT_SOURCE"]
        var missingPhysical=false,missingMode=false
        for cut in cuts {
            let work=cut.work,rawURL=try work.url(cut.raw)
            let tables=try WorkTable.read(rawURL)
            guard let raw=tables.first,let hash=raw.sourceDigest,rawHashes.insert(hash).inserted,
                  cut.raw.digest.map({$0==hash}) ?? true,
                  let target=try WorkTable.read(work.url(cut.target),indexOnly:true).first,let chartHash=target.sourceDigest,
                  bundle.targets[cut.name]==chartHash,raw.rows.count==target.rows.count,
                  let id=raw.fields.firstIndex(of:"SAMPLE_ID"),Set(raw.fields).count==raw.fields.count else{throw WorkError("Missing, incomplete or repeated raw measurement for "+cut.name)}
            try ProjectChart.check(raw,against:target)
            // The joined readings are written afresh, so a stand-in's mark on a cut would not survive the join.
            guard !raw.simulated else{throw WorkError(SimulatedInstrument.refusal)}
            let spectral=raw.fields.indices.filter{raw.fields[$0].hasPrefix("SPEC_")}
            guard raw.metadata["SPECTRAL_BANDS"].map({Int($0)==spectral.count}) ?? true,
                  raw.rows.allSatisfy({raw.values($0,spectral) != nil}) else{throw WorkError("Invalid spectral readings for "+cut.name)}
            let plan=try work.patchPlan(cut.raw,table:raw,target:cut.target)
            guard plan.manifestSHA256==bundle.manifestSHA256,let sum=plan.files.first(where:{$0.name=="SHA256SUMS"}),
                  try OpenWork.stream(work.url(sum)).digest==bundle.inventorySHA256,
                  let roles=plan.files.first(where:{$0.name=="patch-roles.csv"}) else{throw WorkError("Cut belongs to another target bundle: "+cut.name)}
            if let p=precision,plan.precision != p{throw WorkError("Printed RGB precision differs between cuts.")}
            precision=plan.precision
            if let parent=base {
                guard Set(parent.fields)==Set(raw.fields),fields.allSatisfy({parent.metadata[$0]==raw.metadata[$0]}),
                      calibration.count==tables.count-1,
                      zip(calibration,tables.dropFirst()).allSatisfy({a,b in a.kind==b.kind && a.fields==b.fields && a.rows==b.rows && a.metadata.filter{$0.key != "CREATED"}==b.metadata.filter{$0.key != "CREATED"}})
                else{throw WorkError("The instrument, measured fields, spectral sampling or calibration tables differ between cuts.")}
            }else{base=raw;calibration=Array(tables.dropFirst());conditionSHA=plan.conditionSHA256;condition=plan.condition;manifest=roles}
            guard plan.conditionSHA256==conditionSHA else{throw WorkError("The planned print conditions differ between cuts.")}
            let attempt=work.record.acquisition(for:cut.raw)
            if let attempt,attempt.outcome != .complete || attempt.targetSHA256 != chartHash || attempt.rawSHA256 != hash {throw WorkError("Choose a completed acquisition of "+cut.name)}
            let job=work.record.printJobs?.first{$0.id==attempt?.printJobID}
            if let job {
                guard job.targetSHA256==chartHash else{throw WorkError("The printed job belongs to another cut.")}
                for (key,_) in PrintJobSnapshot.compared where PrintJobSnapshot.known(job.condition[key]) {
                    let value=job.condition[key]!.trimmingCharacters(in:.whitespacesAndNewlines)
                    if let earlier=metadata[key],earlier != value{throw WorkError("The printed jobs differ in "+key+".")}
                    metadata[key]=value
                }
                confirmed.append(job)
            }
            if job?.conditionID==nil {missingPhysical=true}
            let modes=[attempt?.mode,ChartAcquisition.declaredMode(raw)].compactMap{$0};allModes.formUnion(modes);if modes.isEmpty{missingMode=true}
            let permutation=base!.fields.map{raw.fields.firstIndex(of:$0)!},commonID=base!.fields.firstIndex(of:"SAMPLE_ID")!,loc=base!.fields.firstIndex(of:"SAMPLE_LOC")
            for row in raw.rows {
                var out=permutation.map{row[$0]};out[commonID]=String(lines.count+1)
                if let loc {out[loc]=cut.name+"-"+out[loc]}
                lines.append(out.map{value in
                    value.isEmpty || value.contains(where:{$0.isWhitespace || $0=="\"" || $0=="#"}) ? "\""+value.replacingOccurrences(of:"\"",with:"\\\"")+"\"":value
                }.joined(separator:" "))
            }
            captured.append(.init(name:cut.name,chart:cut.target.id,chartSHA256:chartHash,raw:cut.raw.id,rawSHA256:hash,printJobID:job?.id,sampleIDs:raw.rows.map{$0[id]},roles:plan.roles))
            let kept=work.selection(Set([cut.target.id,cut.raw.id]+plan.files.map(\.id)),includeComparison:false)
            for f in kept.record.files where result.urls[f.id]==nil{result.record.files.append(f);result.urls[f.id]=try kept.url(f)}
            dependencies += [cut.target,cut.raw]+plan.files
            result.record.targets[cut.raw.id.uuidString]=cut.target.id.uuidString
            for attempt in kept.record.acquisitionAttempts ?? [] where result.record.acquisitionAttempts?.contains(where:{$0.id==attempt.id}) != true {
                result.record.acquisitionAttempts=(result.record.acquisitionAttempts ?? [])+[attempt]
            }
            for j in kept.record.printJobs ?? [] where result.record.printJobs?.contains(where:{$0.id==j.id}) != true{result.record.printJobs=(result.record.printJobs ?? [])+[j]}
        }
        if let requestedMode{allModes.insert(requestedMode)}
        let note=evidence.trimmingCharacters(in:.whitespacesAndNewlines)
        guard allModes.count==1,let mode=allModes.first,ChartAcquisition.modes.contains(where:{$0.0==mode}),
              (!missingMode || requestedMode==mode),(!(missingMode || missingPhysical) || !note.isEmpty)
        else{throw WorkError("Confirm the common acquisition mode and identify the job records for every unrecorded condition. Conflicting modes cannot be combined.")}
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        do {
            let orig=try Data(contentsOf:first.work.url(first.raw)),encoding:String.Encoding=String(data:orig,encoding:.utf8)==nil ? .isoLatin1:.utf8
            var document=String(data:orig,encoding:encoding)!.components(separatedBy:.newlines)
            guard let start=document.firstIndex(where:{$0.trimmingCharacters(in:.whitespaces)=="BEGIN_DATA"}),
                  let end=document[(start+1)...].firstIndex(where:{$0.trimmingCharacters(in:.whitespaces)=="END_DATA"}),
                  let count=document[..<start].lastIndex(where:{$0.split(whereSeparator:\.isWhitespace).first=="NUMBER_OF_SETS"}) else{throw WorkError("Invalid cut data section.")}
            document[count]="NUMBER_OF_SETS "+String(lines.count);document.replaceSubrange((start+1)..<end,with:lines)
            let combined=folder.appendingPathComponent("joined-cuts.ti3"),log=folder.appendingPathComponent("joined-cuts.json")
            try document.joined(separator:"\n").write(to:combined,atomically:false,encoding:encoding)
            guard let verified=try WorkTable.read(combined).first,verified.rows.count==lines.count,let sha=verified.sourceDigest,let manifest,let precision else{throw WorkError("The assembled characterization did not verify.")}
            let file=result.add(combined),receipt=result.add(log)
            let report=JoinedCutReceipt(inputSHA256:sha,manifestSHA256:bundle.manifestSHA256,inventorySHA256:bundle.inventorySHA256,precision:precision,conditionSHA256:conditionSHA,condition:condition,physicalConditionID:missingPhysical ? nil:confirmed.first?.conditionID,conditionEvidence:note,mode:mode,members:captured,manifest:manifest.id,document:receipt.id)
            let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys,.prettyPrinted];try encoder.encode(report).write(to:log,options:.withoutOverwriting)
            var seen=Set<UUID>();result.depend(file,on:([receipt]+dependencies).filter{seen.insert($0.id).inserted})
            result.record.joinedCuts=[file.id.uuidString:report];result.record.targets[file.id.uuidString]="none"
            result.record.selected=file.id;result.record.mode="File";return (result,file)
        }catch{try? fm.removeItem(at:folder);throw error}
    }
}
