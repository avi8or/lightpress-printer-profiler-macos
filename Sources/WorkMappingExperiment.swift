import AppKit

enum MappingVariantDialog {
    static let sources=MappingExperiment.WorkingSpace.allCases.map(\.rawValue)+["Other RGB source ICC…","Gamut of tagged TIFF or JPEG…"]

    /// One sheet for the whole request: which revision to vary, what to call the variant and what to map from.
    /// `build` gets the chosen revision's place in `baselines`, the name, and the mapping source's place in `sources`.
    static func present(on window:NSWindow,baselines:[String],build:@escaping(Int,String,Int)->Void) {
        let alert=NSAlert();alert.messageText="Build a mapping variant"
        alert.informativeText="A variant keeps the baseline’s fitted measurements and recorded paper surface and changes only what its perceptual table maps from. Its colorimetric tables are the baseline’s."
        let confirm=alert.addButton(withTitle:"Build Variant");alert.addButton(withTitle:"Cancel")
        let baseline=NSPopUpButton(),title=LiveTextField(),source=NSPopUpButton()
        baseline.addItems(withTitles:baselines);baseline.selectItem(at:baselines.count-1)
        baseline.cell?.lineBreakMode = .byTruncatingMiddle;baseline.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        title.placeholderString="Variant name";source.addItems(withTitles:sources)
        let grid=NSGridView(views:[[label("Baseline"),baseline],[label("Name"),title],[label("Mapping reference"),source]])
        grid.column(at:0).xPlacement = .trailing
        alert.fitAccessory(grid,relativeTo:window,preferredWidth:400);alert.window.initialFirstResponder=title
        func name()->String {title.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)}
        // A variant is told from its baseline by its name alone, so there is nothing to build until it has one.
        confirm.isEnabled=false
        title.changed={[weak confirm] _ in confirm?.isEnabled = !name().isEmpty}
        alert.beginSheetModal(for:window){response in
            if response == .alertFirstButtonReturn {build(baseline.indexOfSelectedItem,name(),source.indexOfSelectedItem)}
        }
    }
}

extension WorkInspector {
    /// Builds a named variant of `baseline` from its own fit input, asking for a file only when `source` needs one.
    func buildMappingVariant(_ baseline:WorkFile,name:String,source:Int) {
        do {
            guard let linked=file(baseline.id),let fitted=file(work.record.buildInputs[baseline.id.uuidString]),
                  let receipt=(linked.dependencies ?? []).compactMap({file($0)}).first(where:{$0.name=="build.json"})
            else{throw WorkError("This revision’s build package is not kept with it, so its fitted measurements and settings cannot be recovered.")}
            let settings=try JSONSerialization.jsonObject(with:Data(contentsOf:work.url(receipt))) as? [String:Any]
            guard let flags=settings?["arguments"] as? [String],let expected=settings?["inputSHA256"] as? String,
                  settings?["profileSHA256"] as? String == (try OpenWork.stream(work.url(linked)).digest),
                  try OpenWork.stream(work.url(fitted)).digest==expected else{throw WorkError("The candidate, fit input and build receipt do not match.")}
            guard settings?["referenceSHA256"] as? String==CandidateBuild.mappingReferenceDigest,!flags.contains("-g") else{
                throw WorkError("Choose the baseline Adobe RGB (1998) build for a new mapping variant.")
            }
            let run:(WorkFile,WorkFile?,URL?)->Void={ ref,image,url in
                self.work.record.a=baseline.id;self.work.record.b=nil
                self.runBuild(fitted,ref:ref,matte:flags.contains("-Zm"),name:name,
                    mapping:MappingExperiment(name:name,baseline:linked,expectedFitDigest:expected,image:image,imageURL:url),basis:self.work.basis(of:linked))
            }
            if source==MappingVariantDialog.sources.count-1 {
                selectFile("Image-derived gamut",importTitle:"Import tagged artwork",candidates:work.record.files.filter{["tif","tiff","jpg","jpeg"].contains($0.ext)},ext:["tif","tiff","jpg","jpeg"]){image in
                    do{let url=try self.work.url(image),dir=self.scratch.appendingPathComponent(UUID().uuidString)
                        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
                        let tag=dir.appendingPathComponent("artwork-source.icc")
                        try MappingExperiment.embeddedReference(in:url,to:tag)
                        run(self.include(tag),image,url)
                    }catch{self.error(error)}
                }
            }else{
                let space=MappingExperiment.WorkingSpace(rawValue:MappingVariantDialog.sources[source])
                if let url=space?.installedReference {run(include(url),nil,nil);return}
                selectFile((space?.rawValue ?? "RGB")+" mapping reference",importTitle:"Import source profile",candidates:iccs.filter{$0.id != baseline.id},ext:["icc","icm"]){run($0,nil,nil)}
            }
        }catch{self.error(error)}
    }
}
