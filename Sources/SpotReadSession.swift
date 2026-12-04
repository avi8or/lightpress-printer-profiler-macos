import Foundation
import Darwin

/// Earlier readings to compare new ones with: one measured color per patch of a chart.
struct SpotReference {
    struct Patch:Equatable {
        let id:String,location:String?,rgb:[Double],lab:Lab
        /// A color the person asked for, not an earlier reading: the page says which it is showing.
        var wanted=false
        /// The condition a wanted color was read under, when it came from a reading.
        var condition:String?
        /// Where the patch for a wanted color lies on a printed chart of them.
        var place:String?
        var printedID:String?,suppliedByArtist:Bool?
        /// What the person sees on the chart: its place on the sheet when the readings record one.
        var name:String {location ?? id}
    }
    let name:String,patches:[Patch]
    /// What tells these readings from any others. Names repeat: two projects for one print condition share a
    /// title, and a project keeps its title when other readings are chosen in it.
    let key:String
    /// The SHA-256 of the file the readings were taken from, so a saved check names them beyond their title.
    let digest:String?
    /// The project the readings belong to, or that holds the printed chart: a check against them can be saved there.
    let project:UUID?
    /// M0 to M3 when the readings or their scan record say, since a comparison across conditions means nothing.
    let condition:String?
    /// How far the chart's own repeated patches lay from their mean, as a yardstick for a difference found now.
    let repeatSpread:Double?
    /// Readings a stand-in made up: they can still be compared with, but no check against them is kept with a project.
    private(set) var simulated=false

    init(name:String,table:WorkTable,condition:String?,project:UUID?=nil,key:String?=nil)throws {
        guard table.metadata["DEVICE_CLASS"]=="OUTPUT",let map=ColumnMap.standard(table) else{throw WorkError("Choose printer chart readings: a .ti3 with device values and measured Lab or XYZ.")}
        try table.require(.standard)
        let samples=try map.samples(table),id=table.fields.firstIndex(of:"SAMPLE_ID"),location=table.fields.firstIndex(of:"SAMPLE_LOC")
        guard !samples.isEmpty else{throw WorkError("These readings hold no patches.")}
        self.name=name;self.key=key ?? name;digest=table.sourceDigest;self.project=project;self.condition=condition ?? ChartAcquisition.declaredMode(table);simulated=table.simulated
        patches=samples.enumerated().map{index,sample in
            Patch(id:id.map{table.rows[index][$0]} ?? String(index+1),location:location.map{table.rows[index][$0]},rgb:sample.rgb,lab:sample.lab)
        }
        let repeats=Dictionary(grouping:patches,by:\.rgb).values.filter{$0.count>1}
        let distances=repeats.flatMap{group->[Double] in
            let mean=Lab(l:group.map(\.lab.l).reduce(0,+)/Double(group.count),a:group.map(\.lab.a).reduce(0,+)/Double(group.count),b:group.map(\.lab.b).reduce(0,+)/Double(group.count))
            return group.map{workDE00(mean,$0.lab)}
        }
        repeatSpread=distances.isEmpty ? nil:distances.reduce(0,+)/Double(distances.count)
    }
    static let wantedName="Wanted Colors"
    /// What saved readings hold for the list. It keeps the spelling it was first stored with.
    static let wantedKey="Wanted Colours"
    /// The person's wanted colors as a reference: each is a patch a reading can be compared with. They belong
    /// to no project and fix no condition: each carries the one it was read under, if it was read.
    init(wanted colors:[WantedColor]) {
        name=Self.wantedName;key=Self.wantedKey;digest=nil;project=nil;condition=nil;repeatSpread=nil
        patches=colors.map{Patch(id:$0.name,location:nil,rgb:[],lab:$0.lab,wanted:true,condition:$0.condition,suppliedByArtist:$0.suppliedByArtist)}
    }
    /// A printed chart of wanted colors, from its folder: each patch is named for the color it was made for and
    /// compared with the values wanted. Readings against it are kept apart from those against the list.
    /// `owner` names the project holding a chart of this digest, if any, so a check against it can be kept there.
    init(wantedChart folder:URL,owner:((String)->UUID?)?=nil)throws {
        let unreadable=WorkError("Choose the folder of a chart made from wanted colors.")
        let manifest=folder.appendingPathComponent("target-purpose.json")
        guard ProjectFolderExport.regularMember(manifest,in:folder),let plan=try? JSONDecoder().decode(SupplementalTarget.self,from:Data(contentsOf:manifest)),
              let file=(try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil))?.first(where:{$0.pathExtension.lowercased()=="ti2" && ProjectFolderExport.regularMember($0,in:folder)}),
              let chart=try? WorkTable.read(file).first,let id=chart.fields.firstIndex(of:"SAMPLE_ID"),let place=chart.fields.firstIndex(of:"SAMPLE_LOC") else{throw unreadable}
        patches=chart.rows.compactMap{row in
            // The chart numbers its patches from one, in the order they were planned.
            guard let number=Int(row[id]),number>0,number<=plan.patches.count else{return nil}
            let index=number-1
            guard let name=plan.patches[index].name,let lab=plan.patches[index].wanted else{return nil}
            return Patch(id:name,location:nil,rgb:plan.patches[index].rgb,lab:lab,wanted:true,condition:plan.patches[index].condition,place:row[place],printedID:row[id],suppliedByArtist:plan.patches[index].suppliedByArtist)
        }
        guard !patches.isEmpty else{throw unreadable}
        name=Self.wantedName+" · "+folder.lastPathComponent;key="wanted-chart/"+(chart.sourceDigest ?? folder.path);digest=chart.sourceDigest;project=chart.sourceDigest.flatMap{owner?($0)};condition=nil;repeatSpread=nil
    }
    var wanted:Bool {patches.first?.wanted==true}
    /// The person's own list of wanted colors, which can be added to and changed, and not a chart printed from it.
    var wantedList:Bool {key==Self.wantedKey}
    /// The patch whose earlier reading is nearest a color, for when the person is unsure which they read.
    func closest(to lab:Lab)->Patch? {patches.min{workDE00($0.lab,lab)<workDE00($1.lab,lab)}}
}

/// One reading as spotread reported it. Nothing here is changed afterwards except whether it counts.
struct SpotReading:Equatable {
    let number:Int,xyz:[Double],lab:Lab,condition:String
    var spectrum:(start:Double,end:Double,values:[Double])?
    /// The sample it belongs to, as the page names it: a patch of the reference, or a numbered sample of the person's own.
    var sample:String
    /// What makes readings one sample. Two charts can both have a patch A2, and one patch can be read under two
    /// conditions; those are different samples with the same name.
    var group:String
    /// The key of the earlier readings its patch came from.
    var reference:String?
    var patch:SpotReference.Patch?
    var referenceName:String?,referenceDigest:String?,referenceCondition:String?
    /// Left out of its sample's average when false. The reading itself is always kept.
    var used=true
    /// Returned by a stand-in, not measured. It is never kept with a project.
    var simulated=false
    static func ==(a:Self,b:Self)->Bool {a.number==b.number && a.sample==b.sample && a.used==b.used && a.lab==b.lab}
}

/// The readings of one sample, taken together.
struct SpotSample:Equatable {
    let group:String,name:String,patch:SpotReference.Patch?,readings:[SpotReading]
    var used:[SpotReading] {readings.filter(\.used)}
    /// The mean of the readings that count, averaged as XYZ because that is what the instrument measures.
    var lab:Lab? {
        let used=used
        guard used.count != 1 else{return used[0].lab}
        guard !used.isEmpty else{return nil}
        let mean=(0..<3).map{axis in used.map{$0.xyz[axis]}.reduce(0,+)/Double(used.count)}
        return labFromXYZ(mean[0]/100,mean[1]/100,mean[2]/100)
    }
    /// How far the readings that count lie from their mean: on average, and at most.
    var spread:(average:Double,most:Double)? {
        guard let lab,used.count>1 else{return nil}
        let distances=used.map{workDE00(lab,$0.lab)}
        return (distances.reduce(0,+)/Double(distances.count),distances.max()!)
    }
    /// ΔE00 from the patch's earlier reading to this sample.
    var difference:Double? {
        guard let patch,let lab else{return nil}
        return workDE00(patch.lab,lab)
    }
}

/// Where a spot-reading session stands and what spotread is waiting for, worked out from its events and the
/// person's answers alone. Each change returns the keys to send spotread, so a scripted sequence can check it.
struct SpotReadState {
    enum Waiting:Equatable {
        case disconnected
        /// Nothing is asked of the person: spotread is starting, or working on a key just sent.
        case working
        case calibrate(instruction:String)
        case ready
        case problem(SpotProblem)
        case unknown(String)
    }
    private(set) var waiting=Waiting.disconnected
    /// The condition spotread was started with. It cannot change while the instrument is connected.
    private(set) var condition="M0"
    /// What the instrument said of itself, in its own words and order.
    private(set) var instrument=[(key:String,value:String)]()
    private(set) var readings=[SpotReading]()
    var reference:SpotReference? {didSet {target=nil}}
    /// The patch the next reading is of.
    var target:SpotReference.Patch?
    /// How many readings make a sample when no patch is chosen. Further readings start the next sample.
    /// A sample already full at the old count is finished: readings at the new count start the next one.
    var perSample=1 {didSet {if readings.filter({$0.group==Self.numbered(sampleNumber)}).count>=max(1,oldValue) {startNew=true}}}
    /// The stand-in's name while one is connected in place of an instrument.
    private(set) var simulated:String?
    /// Whether spotread has asked for anything yet. Some instruments print nothing about themselves before it does.
    private(set) var heard=false
    private var sampleNumber=1,retrying=false,startNew=false
    /// spotread prints a reading's spectrum before its result line, so it is held for the reading that follows.
    private var held:(start:Double,end:Double,values:[Double])?
    /// The patch and reference chosen when a reading was asked for. Either can move on while the instrument is
    /// still measuring; the reading belongs to the patch and reference it was asked of.
    private var aimed:(patch:SpotReference.Patch?,source:SpotReference?)?
    private static func numbered(_ number:Int)->String {"Sample \(number)"}

    var connected:Bool {waiting != .disconnected}
    var instrumentName:String? {instrument.first{["Instrument Type","Product Name","Device"].contains($0.key)}?.value}
    var serial:String? {instrument.first{["Serial Number","Serial No"].contains($0.key)}?.value}
    /// Whether the instrument said it can take polarised (M3) readings; nil when it did not say.
    var polarised:Bool? {instrument.first{$0.key.lowercased().hasPrefix("polarized")}.map{$0.value.lowercased().hasPrefix("y")}}
    var last:SpotReading? {readings.last}

    /// Newest first, as the page lists them.
    var samples:[SpotSample] {
        var order=[String](),groups=[String:[SpotReading]]()
        for reading in readings {if groups[reading.group]==nil {order.append(reading.group)};groups[reading.group,default:[]].append(reading)}
        return order.reversed().map{SpotSample(group:$0,name:groups[$0]![0].sample,patch:groups[$0]!.last!.patch,readings:groups[$0]!)}
    }
    /// The sample the latest reading belongs to.
    var current:SpotSample? {last.flatMap{reading in samples.first{$0.group==reading.group}}}
    /// The differences found so far against the reference: how many patches, their mean, and the largest.
    var comparison:(count:Int,mean:Double,largest:(name:String,value:Double))? {tally(samples)}
    /// The same, for the patches read against one set of earlier readings only: the check kept with their project,
    /// so a stand-in's samples are left out.
    func comparison(reference key:String)->(count:Int,mean:Double,largest:(name:String,value:Double))? {
        tally(samples.filter{$0.readings.first.map{matches($0,key)}==true})
    }
    private func tally(_ samples:[SpotSample])->(count:Int,mean:Double,largest:(name:String,value:Double))? {
        let found=samples.compactMap{sample in sample.difference.map{(sample.name,$0)}}
        guard let largest=found.max(by:{$0.1<$1.1}) else{return nil}
        return (found.count,found.map(\.1).reduce(0,+)/Double(found.count),largest)
    }

    mutating func started(condition:String,simulated:String?=nil) {
        self.simulated=simulated;heard=false
        // Readings under another condition, or a stand-in's beside measured ones, are not averaged with what came before.
        if let last=readings.last,last.condition != condition || last.simulated != (simulated != nil),readings.contains(where:{$0.group==Self.numbered(sampleNumber)}) {startNew=true}
        self.condition=condition;waiting = .working;instrument=[];retrying=false;held=nil;aimed=nil
    }
    mutating func ended() {waiting = .disconnected;retrying=false;aimed=nil;simulated=nil}

    mutating func apply(_ event:SpotEvent)->[UInt8] {
        if case .instrument=event {} else {heard=true}
        switch event {
        case .instrument(let key,let value):
            if !instrument.contains(where:{$0.key==key}) {instrument.append((key,value))}
        case .calibrate(let instruction):
            // After a calibration the instrument is on its tile, not on the sample: nothing is read unasked.
            retrying=false;waiting = .calibrate(instruction:instruction)
        case .ready:
            held=nil
            if retrying {retrying=false;waiting = .working;return [32]}
            aimed=nil;waiting = .ready
        case .reading(let xyz,let lab):
            retrying=false;waiting = .working
            // A reading from the instrument's own switch was asked of no patch in particular: it is of the one chosen now.
            let aim=aimed ?? (target,reference),place=nextSample(aim.patch,aim.source)
            readings.append(SpotReading(number:readings.count+1,xyz:xyz,lab:lab,condition:condition,spectrum:held,sample:place.name,group:place.group,
                                        reference:aim.patch==nil ? nil:aim.source?.key,patch:aim.patch,referenceName:aim.patch==nil ? nil:aim.source?.name,referenceDigest:aim.patch==nil ? nil:aim.source?.digest,referenceCondition:aim.patch==nil ? nil:(aim.patch?.condition ?? aim.source?.condition)))
            readings[readings.count-1].simulated=simulated != nil
            held=nil;aimed=nil
        case .spectrum(let start,let end,let values):
            held=(start,end,values)
        case .problem(let problem):
            retrying=false;held=nil;waiting = .problem(problem)
        case .stopped:
            waiting = .working
        case .unknownPrompt(let words):
            waiting = .unknown(words)
        }
        return []
    }
    // The color is part of it: a wanted color deleted and added again under its name with other values is another sample.
    // So is a stand-in: its readings of a patch are never averaged with measured ones.
    private static func group(_ key:String?,_ patch:SpotReference.Patch,_ condition:String,digest:String?,referenceCondition:String?,simulated:Bool)->String {
        ([key ?? "",digest ?? "",patch.printedID ?? patch.id,patch.name,patch.suppliedByArtist==true ? "artist":"", "\(patch.lab)",condition,referenceCondition ?? ""]+(simulated ? ["simulated"]:[])).joined(separator:"\u{1f}")
    }
    private mutating func nextSample(_ patch:SpotReference.Patch?,_ source:SpotReference?)->(name:String,group:String) {
        if let patch {return (patch.name,Self.group(source?.key,patch,condition,digest:source?.digest,referenceCondition:patch.condition ?? source?.condition,simulated:simulated != nil))}
        // A sample is full at its count, however many of its readings are later left out.
        if startNew || readings.filter({$0.group==Self.numbered(sampleNumber)}).count>=max(1,perSample) {sampleNumber+=1}
        startNew=false
        return (Self.numbered(sampleNumber),Self.numbered(sampleNumber))
    }

    // MARK: The person's commands
    /// Takes a reading, or answers the question spotread is waiting on so that a reading follows.
    mutating func read()->[UInt8] {
        switch waiting {
        case .ready:aimed=(target,reference);waiting = .working;return [32]
        // A problem's question takes any key; spotread then returns to its menu, where the reading is asked for.
        case .problem(let problem):
            retrying=problem != .needsCalibration;aimed=retrying ? (target,reference):nil;waiting = .working;return [32]
        case .calibrate:waiting = .working;return [32]
        default:return []
        }
    }
    mutating func calibrate()->[UInt8] {
        guard waiting == .ready else{return []}
        waiting = .working;return [107]
    }
    mutating func quit()->[UInt8] {
        guard connected else{return []}
        waiting = .working;return [113]
    }
    /// The next reading starts a sample of its own, even if the present one is not full.
    mutating func newSample() {if readings.contains(where:{$0.group==Self.numbered(sampleNumber)}) {startNew=true}}
    mutating func setUsed(_ used:Bool,reading number:Int) {
        if let index=readings.firstIndex(where:{$0.number==number}) {readings[index].used=used}
    }
    /// Puts the latest reading on the reference patch nearest its color, and makes that the patch being read.
    mutating func assignClosest() {
        guard let reference,let reading=readings.last,let patch=reference.closest(to:reading.lab) else{return}
        readings[readings.count-1].patch=patch;readings[readings.count-1].sample=patch.name
        readings[readings.count-1].group=Self.group(reference.key,patch,reading.condition,digest:reference.digest,referenceCondition:patch.condition ?? reference.condition,simulated:reading.simulated);readings[readings.count-1].reference=reference.key;target=patch
        readings[readings.count-1].referenceName=reference.name;readings[readings.count-1].referenceDigest=reference.digest
        readings[readings.count-1].referenceCondition=patch.condition ?? reference.condition
    }

    /// A wanted color renamed with its values as they were is still that color: what was read against it goes
    /// under the new name, so its sample and its tick stay with it.
    mutating func renameWanted(_ old:WantedColor,to name:String) {
        for index in readings.indices {
            guard readings[index].reference==SpotReference.wantedKey,let was=readings[index].patch,was.wanted,was.name==old.name,was.lab==old.lab,was.condition==old.condition else{continue}
            let now=SpotReference.Patch(id:name,location:nil,rgb:was.rgb,lab:was.lab,wanted:true,condition:was.condition,suppliedByArtist:was.suppliedByArtist)
            readings[index].patch=now;readings[index].sample=name;readings[index].group=Self.group(readings[index].reference,now,readings[index].condition,digest:readings[index].referenceDigest,referenceCondition:readings[index].referenceCondition,simulated:readings[index].simulated)
        }
    }

    /// The measured readings made against one set of earlier readings, or every reading, a stand-in's included.
    private func matches(_ reading:SpotReading,_ key:String)->Bool {
        reading.reference==key && !reading.simulated && (reference?.key != key || reading.referenceDigest==reference?.digest)
    }
    func readings(reference only:String?)->[SpotReading] {only.map{key in readings.filter{matches($0,key)}} ?? readings}
    /// Every reading with its sample's figures, for a spreadsheet. Spectra follow when the instrument gave them.
    var csv:String {export()}
    /// With `only`, just the readings made against those earlier readings: the check that is saved with their project.
    func export(reference only:String?=nil)->String {
        let readings=readings(reference:only)
        // Readings outlive a connection, so two instruments' spectra can differ: each value goes under its own wavelength.
        func bands(_ spectrum:(start:Double,end:Double,values:[Double]))->[Double] {
            let step=spectrum.values.count>1 ? (spectrum.end-spectrum.start)/Double(spectrum.values.count-1):0
            return spectrum.values.indices.map{spectrum.start+step*Double($0)}
        }
        func title(_ band:Double)->String {String(format:"%g nm",band)}
        let wavelengths=Set(readings.compactMap(\.spectrum).flatMap(bands)).sorted()
        // Named for what the readings were compared with, and for neither when the file holds both.
        let against=readings.compactMap(\.patch),side=against.isEmpty || !against.contains(where:\.wanted) ? "Earlier":against.allSatisfy(\.wanted) ? "Wanted":"Against"
        let header=["Reading","Sample","Used","Condition","X","Y","Z","L*","a*","b*",side+" L*",side+" a*",side+" b*","Sample dE00","Reference","Reference SHA-256","Reference condition"]+wavelengths.map(title)+["Printed patch ID","Chart location","Reference condition source"]
        let samples=Dictionary(uniqueKeysWithValues:samples.map{($0.group,$0)})
        func cell(_ value:Double)->String {String(format:"%.4f",value)}
        func text(_ value:String,quoted:Bool=false)->String {
            guard quoted || value.contains(where:{",\r\n\"".contains($0)}) else{return value}
            return "\""+value.replacingOccurrences(of:"\"",with:"\"\"")+"\""
        }
        var lines=[header.joined(separator:",")]
        for reading in readings {
            var row=[String(reading.number),text(reading.sample,quoted:true),reading.used ? "yes":"no",text(reading.condition+(reading.simulated ? " simulated":""))]
            row += reading.xyz.map(cell)+[reading.lab.l,reading.lab.a,reading.lab.b].map(cell)
            row += reading.patch.map{[$0.lab.l,$0.lab.a,$0.lab.b].map(cell)} ?? ["","",""]
            row.append(samples[reading.group]?.difference.map(cell) ?? "")
            row += [reading.referenceName.map{text($0,quoted:true)} ?? "",text(reading.referenceDigest ?? ""),text(reading.referenceCondition ?? "")]
            let own=reading.spectrum.map{Dictionary(zip(bands($0).map(title),$0.values.map{String(format:"%g",$0)}),uniquingKeysWith:{first,_ in first})} ?? [:]
            row += wavelengths.map{own[title($0)] ?? ""}
            row += [text(reading.patch?.printedID ?? reading.patch?.id ?? ""),text(reading.patch?.place ?? reading.patch?.location ?? ""),reading.referenceCondition==nil ? "":reading.patch?.suppliedByArtist==true ? "Supplied by artist":"Recorded measurement"]
            lines.append(row.joined(separator:","))
        }
        return lines.joined(separator:"\n")+"\n"
    }
}

/// A check of a print against a project's earlier readings, kept with that project.
struct SpotCheck:Codable,Equatable {
    let id:UUID,date:Date
    /// The readings, as exported, in the project's Spot checks folder.
    let file:String
    let condition:String,patches:Int,mean:Double,largest:Double,largestPatch:String
    /// The readings it was compared with and their file's SHA-256: a project's chosen readings change with each import.
    /// Checks saved before these were recorded have neither.
    var reference:String?=nil,referenceSHA256:String?=nil
    var title:String {
        String(format:"Spot check · %@ · %@ · average %.1f ΔE00",date.formatted(date:.abbreviated,time:.shortened),patches==1 ? "1 patch":"\(patches) patches",mean)
    }
}

/// The questions about a surface that change how it should be measured, and what they lead to.
struct SpotSurface:Equatable {
    enum Brighteners:Int,CaseIterable {case yes,no,unsure
        var title:String {["Yes","No","Not sure"][rawValue]}
    }
    enum Texture:Int,CaseIterable {case smooth,textured
        var title:String {["Smooth","Fabric or canvas"][rawValue]}
    }
    var brighteners=Brighteners.unsure,texture=Texture.smooth
    /// Gloss needs no choice: these instruments light the surface at an angle that keeps its shine out of the reading.
    var condition:String {brighteners == .no ? "M0":"M1"}
    /// Fabric and canvas vary from spot to spot, so several readings are averaged.
    var readingsPerSample:Int {texture == .textured ? 4:1}
    static func explain(_ condition:String)->String {
        switch condition {
        case "M0":return "M0 uses the instrument’s lamp. Its UV content can change readings on papers with optical brighteners."
        case "M1":return "M1 targets D50 illumination, including UV. Compare readings made under the same condition."
        case "M2":return "M2 limits UV excitation. The difference from M1 can reveal fluorescence in the paper."
        default:return "M3 uses polarization to reduce surface reflections. Its effect depends on the instrument and material."
        }
    }
}

/// Runs spotread on a pseudo-terminal, as it requires, and keeps `state` in step with what it prints. It has no
/// window: the page shows `state`, and the console shows the text passed to `onOutput`.
final class SpotReadSession {
    private(set) var state:SpotReadState
    private let task=Process()
    /// spotread's own words, as they arrive.
    var onOutput:((String)->Void)?
    var onChange:(()->Void)?
    private var master:FileHandle?,reader=SpotreadReader()
    var isRunning:Bool {task.isRunning}

    /// `ended` is given the readings and settings as they stood, and spotread's exit status.
    init(state:SpotReadState,condition:String,executable:URL?=nil,simulating:SimulatedInstrument?=nil,port:Int?=nil,ended:@escaping(SpotReadState,Int32)->Void)throws {
        guard let choice=ChartAcquisition.modes.first(where:{$0.0==condition}) else{throw WorkError("Select a supported reflective measurement condition.")}
        self.state=state
        // -v has the instrument describe itself; -s gives each reading's spectrum, so nothing measured is thrown away.
        task.executableURL=try simulating?.program("spotread") ?? executable ?? argyllTool("spotread");task.arguments=["-v"]+(port.map{["-c",String($0)]} ?? [])+["-s",choice.1]
        if let simulating {task.environment=ProcessInfo.processInfo.environment.merging(simulating.environment){_,chosen in chosen}}
        task.currentDirectoryURL=FileManager.default.temporaryDirectory
        var m:Int32 = -1,s:Int32 = -1
        guard openpty(&m,&s,nil,nil,nil)==0 else {throw WorkError("Cannot open an instrument console.")}
        let output=FileHandle(fileDescriptor:m,closeOnDealloc:true), terminal=FileHandle(fileDescriptor:s,closeOnDealloc:true)
        master=output;task.standardInput=terminal;task.standardOutput=terminal;task.standardError=terminal
        try task.run()
        try terminal.close()
        self.state.started(condition:choice.0,simulated:simulating?.name)
        // Read to terminal EOF before reporting the end: spotread's last words may follow its exit.
        DispatchQueue.global(qos:.userInitiated).async{[self] in
            var buffer=[UInt8](repeating:0,count:8192),carry=Data()
            while true{
                let n=Darwin.read(output.fileDescriptor,&buffer,buffer.count)
                if n<0 && errno==EINTR{continue};if n<=0{break}
                // A character can arrive split across two reads; hold its first bytes for the next.
                carry.append(Data(buffer.prefix(n)))
                var text:String?
                for held in 0...min(3,carry.count) {
                    if let whole=String(data:carry.dropLast(held),encoding:.utf8) {text=whole;carry=Data(carry.suffix(held));break}
                }
                if text==nil {text=String(decoding:carry,as:UTF8.self);carry=Data()}
                if let text,!text.isEmpty {DispatchQueue.main.async{self.receive(text)}}
            }
            task.waitUntilExit()
            DispatchQueue.main.async{
                self.master=nil;self.state.ended()
                self.onChange?();ended(self.state,self.task.terminationStatus)
            }
        }
    }
    private func receive(_ text:String){
        onOutput?(text)
        for event in reader.feed(text) {write(state.apply(event))}
        onChange?()
    }
    private func write(_ keys:[UInt8]){if !keys.isEmpty {try? master?.write(contentsOf:Data(keys))}}
    private func act(_ change:(inout SpotReadState)->[UInt8]){write(change(&state));onChange?()}
    func read(){act{$0.read()}}
    func calibrate(){act{$0.calibrate()}}
    /// Asks spotread to leave by its own key, so the instrument is released cleanly.
    func quit(){act{$0.quit()}}
    func change(_ change:(inout SpotReadState)->Void){change(&state);onChange?()}
    /// The person's own answer, typed in the console.
    func send(_ text:String){try? master?.write(contentsOf:Data(text.utf8))}
    /// Ends spotread at once, for when it is not at its menu to be asked.
    func stop(){if task.isRunning {task.terminate()}}
}
