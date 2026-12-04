import AppKit

extension WorkInspector {
    func collectChartArtifacts(for reading:WorkFile,table:WorkTable)throws {
        if work.joinedCutSource(for:reading) != nil{return}
        if work.record.roundMerges?[reading.id.uuidString] != nil {return}
        let fm=FileManager.default,raw=try work.url(reading)
        var target=match(reading,table)?.0
        if target==nil {
            let root=raw.deletingLastPathComponent(),manifest=root.appendingPathComponent("patch-roles.csv")
            let known=["preset.json","target-purpose.json","Target.txt","commands.json"].filter{fm.fileExists(atPath:root.appendingPathComponent($0).path)}
            if ChartAssets.requiresRoles(known),!fm.fileExists(atPath:manifest.path) {throw WorkError("This generated target is missing patch-roles.csv. Restore its role manifest before fitting.")}
            if fm.fileExists(atPath:manifest.path),let roles=try WorkTable.read(manifest).first,let col=roles.fields.firstIndex(of:"chart") {
                let matches=try Set(roles.rows.map{$0[col]}).compactMap{ name->URL? in
                    guard (name as NSString).lastPathComponent==name else{throw WorkError("Invalid chart name in role manifest.")}
                    let path=root.appendingPathComponent(name+".ti2")
                    guard fm.fileExists(atPath:path.path),let chart=try WorkTable.read(path,indexOnly:true).first,ChartMatch.assess(table,chart).verified else{return nil}
                    return path
                }
                guard matches.count==1,let chart=matches.first else{throw WorkError("Choose the TI2 that matches these readings and their role manifest.")}
                target=include(chart)
            }else if fm.fileExists(atPath:manifest.path) {
                throw WorkError("The saved patch role manifest is unreadable. Restore the matching target folder.")
            }
        }
        guard let target else{return}
        try work.bindChartArtifacts(target)
        work.record.targets[reading.id.uuidString]=target.id.uuidString
    }

    func importVerificationChart(){
        openPanel("Select the verification chart’s TI2",ext:["ti2"]){[weak self] targetURL in
            guard let self,let chart=try WorkTable.read(targetURL,indexOnly:true).first,chart.kind=="CTI2" else{throw WorkError("Choose a readable RGB verification TI2.")}
            self.openPanel("Select measurements from that chart",ext:["ti3"]){[weak self] readingsURL in
                guard let self,let t=try WorkTable.read(readingsURL).first else{throw WorkError("Missing verification readings.")}
                try ProjectChart.check(t,against:chart)
                let target=self.include(targetURL),reading=self.include(readingsURL)
                self.work.record.targets[reading.id.uuidString]=target.id.uuidString
                try self.collectChartArtifacts(for:reading,table:t)
                _=try self.work.patchPlan(reading,table:t,target:target)
                self.work.record.evidence=reading.id;self.work.record.evidenceTable=0
                // The source is recorded in whatever holds the record now, which is the Profiles page's keeper in the app.
                let holder=self.go("Check")
                if let profile=holder.file(holder.work.record.a){holder.identifyEvidence(for:profile,reading:reading,index:0)}
            }
        }
    }

    func identifyEvidence(for profile:WorkFile,reading:WorkFile,index:Int){
        let key=profile.id.uuidString+"/"+reading.id.uuidString+"/\(index)"
        let prior=work.record.evidenceOrigins?[key],origin=LivePopUpButton()
        origin.addItems(withTitles:PatchOrigin.Kind.allCases.map(\.rawValue))
        if let prior,let index=PatchOrigin.Kind.allCases.firstIndex(of:prior.kind){origin.selectItem(at:index)}
        let reference=LiveTextField(string:prior?.reference ?? "")
        reference.placeholderString="Print or session identifier and condition record"
        let alert=NSAlert();alert.messageText="Identify the printed observations"
        alert.informativeText="For a separate verification run, confirm that the printer, paper, media settings, quality, target bypass and measurement condition match this revision. Record the source job or evidence below."
        let confirm=alert.addButton(withTitle:"Record source");alert.addButton(withTitle:"Cancel")
        let grid=NSGridView(views:[[label("Source"),origin],[label("Job reference"),reference]])
        let gated=formGate(grid,confirm:confirm,watching:[reference]){[weak origin] in
            guard let origin,PatchOrigin.Kind.allCases[origin.indexOfSelectedItem] != .unknown,
                  reference.stringValue.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{return nil}
            return "Include a job, scan or condition reference for this source."
        }
        origin.changed=gated.refresh
        alert.fitAccessory(gated.view,relativeTo:window,preferredWidth:465)
        alert.beginSheetModal(for:window){[weak self] result in
            guard let self,result == .alertFirstButtonReturn else{return}
            let kind=PatchOrigin.Kind.allCases[origin.indexOfSelectedItem],id=reference.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
            if self.work.record.evidenceOrigins==nil{self.work.record.evidenceOrigins=[:]}
            self.work.record.evidenceOrigins?[key]=PatchOrigin(kind:kind,reference:id)
            self.render()
        }
    }
}
