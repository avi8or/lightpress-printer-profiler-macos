import AppKit

extension WorkInspector {
    func verifyProofInputs(_ pair:ProofPair)throws {
        guard pair.image != pair.a.file,pair.image != pair.b.file,pair.a.file != pair.b.file || pair.a.digest==pair.b.digest else{throw WorkError("The saved proof contains conflicting file identities.")}
        var expected=[pair.image:pair.imageDigest,pair.a.file:pair.a.digest];expected[pair.b.file]=pair.b.digest
        for (id,digest) in expected {
            guard let f=file(id),try OpenWork.stream(work.url(f)).digest==digest else{throw WorkError("The tagged image or printer ICC changed since this proof was recorded.")}
        }
    }
    func referenceProofURL()throws->URL {
        let url=scratch.appendingPathComponent("Reference ramps.tif")
        if !FileManager.default.fileExists(atPath:url.path){try ProofPixels.reference(at:url)}
        return url
    }
    func configureProofPair(sameProfile:Bool,imageURL:URL?=nil)throws {
        guard let a=file(work.record.a) else{throw WorkError("Select the printer ICC for proof A.")}
        let b=sameProfile ? a:(file(work.record.b) ?? a)
        let url:URL
        if let imageURL {url=imageURL}
        else if let id=work.record.image {
            guard let image=file(id) else{throw WorkError("The selected proof image is missing. Choose the tagged original.")}
            url=try work.url(image)
        }else{url=try referenceProofURL()}
        let source=try OriginalProofImage(url),digest=try OpenWork.stream(url).digest
        let prior=work.record.proofPair.flatMap{$0.a.file==a.id && $0.b.file==b.id ? $0:nil}
        let shared:ProofIntent=work.record.perceptual ? .perceptual:.relative
        let sideA=ProofSide(file:a.id,digest:try profile(a).digest,intent:prior?.a.intent ?? (sameProfile ? .perceptual:shared))
        let sideB=ProofSide(file:b.id,digest:try profile(b).digest,intent:prior?.b.intent ?? (sameProfile ? .relative:shared))
        guard try OpenWork.stream(work.url(a)).digest==sideA.digest, try (a.id==b.id || OpenWork.stream(work.url(b)).digest==sideB.digest) else{throw WorkError("An ICC changed after inspection. Reopen it to start a new pair.")}
        if let prior,prior.imageDigest==digest,prior.a.digest==sideA.digest,prior.b.digest==sideB.digest,let item=file(prior.image) {
            if (try? OpenWork.stream(work.url(item)).digest) != digest{work.urls[item.id]=url}
            return
        }
        let known=work.record.files.first{work.urls[$0.id]?.standardizedFileURL==url.standardizedFileURL && ($0.digest==nil || $0.digest==digest)}
        let item=known ?? work.add(url)
        var next=ProofPair(image:item.id,imageDigest:digest,sourceTag:source.sourceName,sourceProfileDigest:source.profileDigest,crop:source.full,a:sideA,b:sideB,compensation:prior?.compensation ?? work.record.compensation,simulatePaper:prior?.simulatePaper ?? work.record.paper)
        next.bOptions=prior?.bOptions
        next.presentation=prior?.presentation ?? ProofPresentation()
        work.record.image=item.id;work.record.b=b.id;work.record.proofPair=next
        bindDigest(digest,to:item.id)
    }
    func setProofImage(_ url:URL)throws {
        if let pair=work.record.proofPair {
            try configureProofPair(sameProfile:pair.a.file==pair.b.file,imageURL:url)
        }else{
            _=try ProofPixels(url)
            work.record.image=include(url).id
        }
    }
    @objc func saveProof(){
        guard let pair=work.record.proofPair else{return}
        do{try verifyProofInputs(pair)}catch{self.error(error);return}
        let selected=Set([pair.image,pair.a.file,pair.b.file])
        keepDialog(required:selected,includeComparison:true)
    }
    @objc func editProofCrop(){
        guard var pair=work.record.proofPair,let f=file(pair.image) else{return}
        do{
            let original=try OriginalProofImage(work.url(f)),c=pair.crop
            let fields=[c.x,c.y,c.width,c.height].map{NSTextField(string:String($0))}
            let alert=NSAlert();alert.messageText="Crop the tagged original";alert.informativeText="Upright image \(original.width) × \(original.height) pixels. The origin is the top-left pixel."
            let grid=NSGridView(views:zip(["Left","Top","Width","Height"],fields).map{[label($0),$1]})
            alert.addButton(withTitle:"Use crop");alert.addButton(withTitle:"Cancel")
            alert.fitAccessory(grid,relativeTo:window,preferredWidth:220)
            alert.beginSheetModal(for:window){[weak self] result in
                guard result == .alertFirstButtonReturn,let self else{return}
                let values=fields.compactMap{Int($0.stringValue)}
                guard values.count==4 else{self.error(WorkError("Use whole pixel coordinates."));return}
                let crop=ProofCrop(x:values[0],y:values[1],width:values[2],height:values[3])
                guard crop.fits(original.width,original.height) else{self.error(WorkError("The crop falls outside the original."));return}
                pair.recrop(crop);self.work.record.proofPair=pair;self.go("Proof")
            }
        }catch{self.error(error)}
    }
    @objc func editPhysicalProof(){
        guard var pair=work.record.proofPair else{return}
        let fields=[pair.printPreset,pair.a.printID,pair.b.printID,pair.viewingLight,pair.observation].map{NSTextField(string:$0)}
        let shared=pair.a.digest==pair.b.digest
        let labels=[shared ? "Shared printer / media preset":"Printer / media preset","A · physical print ID","B · physical print ID","Viewing light","Print observation"]
        fields[4].setAccessibilityLabel("Print observation")
        let path=NSPopUpButton(),actualCMM=NSTextField(string:pair.printCMM ?? "")
        path.addItems(withTitles:["Choose the actual print path"]+ProofPair.PrintPath.allCases.map(\.rawValue))
        path.selectItem(at:pair.printPath.flatMap{ProofPair.PrintPath.allCases.firstIndex(of:$0)}.map{$0+1} ?? 0)
        actualCMM.placeholderString="CMM used for both external prints"
        func bpcPicker(_ value:Bool?,_ title:String)->NSPopUpButton {
            let picker=NSPopUpButton()
            picker.addItems(withTitles:["Choose external BPC","On","Off"])
            picker.selectItem(at:value.map{$0 ? 1:2} ?? 0);picker.setAccessibilityLabel(title)
            return picker
        }
        func selectedBPC(_ control:NSPopUpButton)->Bool? {
            control.indexOfSelectedItem==0 ? nil:control.indexOfSelectedItem==1
        }
        let separate=pair.bOptions != nil || (pair.printBPCForB != nil && pair.printBPCForB != pair.printBPC)
        let actualA=bpcPicker(pair.printBPC,separate ? "External BPC for A":"External BPC for both prints")
        let actualB=bpcPicker(pair.recordedPrintBPC(forSide:1),"External BPC for B")
        var settings:[[NSView]]=[[label("Shared print path"),path],[label("External CMM"),actualCMM],[label(separate ? "External BPC for A":"External BPC"),actualA]]
        if separate {settings.append([label("External BPC for B"),actualB])}
        let grid=NSGridView(views:settings+zip(labels,fields).map{[label($0),$1]})
        let alert=NSAlert();alert.messageText=shared ? "Record the matched prints":"Record the two prints";alert.informativeText="A uses \(pair.a.intent.rawValue) with BPC \(pair.compensation ? "on":"off"). B uses \(pair.b.intent.rawValue) with BPC \(pair.options(forSide:1).compensation ? "on":"off"). \(shared ? "Record the shared output preset":"Record each side’s output preset"), viewing conditions and what you saw on paper."
        alert.addButton(withTitle:"Apply");alert.addButton(withTitle:"Cancel")
        alert.fitAccessory(grid,relativeTo:window,preferredWidth:520)
        alert.beginSheetModal(for:window){[weak self] result in
            guard result == .alertFirstButtonReturn,let self else{return}
            pair.printPreset=fields[0].stringValue;pair.a.printID=fields[1].stringValue;pair.b.printID=fields[2].stringValue
            pair.printPath=path.indexOfSelectedItem>0 ? ProofPair.PrintPath.allCases[path.indexOfSelectedItem-1]:nil
            pair.printCMM=pair.printPath == .controlled ? pair.cmm:actualCMM.stringValue
            pair.printBPC=pair.printPath == .controlled ? pair.compensation:selectedBPC(actualA)
            pair.printBPCForB=separate ? (pair.printPath == .controlled ? pair.options(forSide:1).compensation:selectedBPC(actualB)):nil
            pair.viewingLight=fields[3].stringValue;let note=fields[4].stringValue
            pair.relativePreserved = pair.relativePreserved && pair.observation==note
            pair.observation=note;pair.relativePreserved=pair.observedRecovery
            self.work.record.proofPair=pair;self.go("Proof")
        }
    }
    @objc func exportProofHandoff(){
        guard let pair=work.record.proofPair,let image=file(pair.image),let a=file(pair.a.file),let b=file(pair.b.file) else{return}
        let panel=NSOpenPanel();panel.title="Choose a folder for the proof handoff";panel.canChooseDirectories=true;panel.canChooseFiles=false;panel.canCreateDirectories=true
        panel.beginSheetModal(for:window){[weak self] result in
            guard result == .OK,let self,let parent=panel.url else{return}
            do{
                let job=ProofHandoff(pair:pair,image:try self.work.url(image),profiles:try [a,b].map(self.work.url))
                let output=parent.appendingPathComponent("Proof pair "+String(UUID().uuidString.prefix(8)))
                self.status.stringValue="Preparing the tagged source, ICCs and print instructions…";self.render()
                DispatchQueue.global(qos:.userInitiated).async{
                    let result=Result{try job.write(to:output)}
                    DispatchQueue.main.async{switch result{
                    case .success:self.status.stringValue="Print handoff saved to "+output.path;self.render()
                    case .failure(let error):self.status.stringValue="";self.render();self.error(error)
                    }}
                }
            }catch{self.error(error)}
        }
    }
}
