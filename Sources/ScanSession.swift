import Foundation
import Darwin

enum RowMark:Equatable {case unread,read,kept,failed}

/// Where a strip scan stands and what chartread is waiting for, worked out from its events and the person's
/// answers alone. Each change returns the keys to send chartread, so a scripted sequence can check all of it.
struct ScanProgress {
    enum Waiting:Equatable {
        /// Nothing is asked of the person: chartread is starting, or working on an answer just sent.
        case working
        case calibration(whiteReference:Bool),calibrated
        /// A row is wanted on the instrument.
        case scan
        case read
        /// A problem that the next key answers.
        case key
        case unread(location:String)
        case unknown(String)
        case finished
    }
    enum Tone:Equatable {case accent,success,warning,danger}
    /// The lines of the page's top band.
    struct Display:Equatable {
        var tone=Tone.accent,letter="",title="",hint="",key="",useAnyway=false
    }

    let rows:[String],patches:[String:Int],starts:[String:String]
    var policy:ScanRetryPolicy
    private(set) var marks:[String:RowMark]
    private(set) var current:String?
    private(set) var waiting=Waiting.working
    private(set) var problem:ScanProblem?
    private(set) var badPatch=[String:Int]()
    private(set) var allRead=false
    /// chartread has a reading to save: one taken in this run, a row kept after a doubt, or the readings it resumed.
    /// Set from chartread's own events, so it holds on a chart whose locations map no rows.
    private(set) var holdsReadings=false
    private var offersUseAnyway=false,attempt:(Int,Int)?,exhausted=0,note:String?
    private var retries=ScanRetries(),keeping=false,finishing=false,atMenu=false
    /// A menu key held until chartread is at its strip menu.
    private var queued:UInt8?
    private var skipping:(from:String,sent:Bool)?
    /// A row chosen on the chart, reached by chartread's own forward and back keys one row at a time.
    private var travel:(to:String,key:UInt8,left:Int)?

    init(rows:[String],patches:[String:Int],starts:[String:String]=[:],read:Set<String>=[],policy:ScanRetryPolicy) {
        self.rows=rows;self.patches=patches;self.starts=starts;self.policy=policy
        marks=Dictionary(uniqueKeysWithValues:rows.map{($0,read.contains($0) ? RowMark.read:.unread)})
    }

    private func done(_ row:String)->Bool {marks[row] == .read || marks[row] == .kept}
    var unreadRows:Int {rows.filter{!done($0)}.count}
    var patchesRead:Int {completion?.count ?? rows.filter(done).reduce(0){$0+(patches[$1] ?? 0)}}
    var patchTotal:Int {rows.reduce(0){$0+(patches[$1] ?? 0)}}
    /// Rows remain to be read. With no rows mapped, only chartread's ALL ROWS READ says so.
    var unfinished:Bool {rows.isEmpty ? !allRead:unreadRows>0}
    var unreadTitle:String {rows.isEmpty ? "Finish with rows unread?":"Finish with "+rowCount(unreadRows)+" unread?"}
    /// Whether a key now answers chartread: to continue a calibration, or to try a row again.
    var answersKey:Bool {if case .calibration=waiting {return true};return waiting == .key}
    /// chartread is at its strip menu, where a scan or a menu key is taken.
    var atStripMenu:Bool {atMenu}
    /// Whether chartread can take Skip Row, Calibrate or Finish now.
    var takesCommands:Bool {current != nil && travel==nil && [.scan,.key,.read].contains(waiting)}
    /// The row the page keeps in view: the one being moved to, else the one on the instrument.
    var focus:String? {travel?.to ?? current}
    /// How much of the chart is read, from 0 to 1.
    var fraction:Double {patchTotal>0 ? Double(patchesRead)/Double(patchTotal):0}

    mutating func apply(_ event:ScanEvent)->[UInt8] {
        if event != .awaiting {atMenu=false}
        switch event {
        case .calibrate(let whiteReference):
            waiting = .calibration(whiteReference:whiteReference);problem=nil
        case .calibrated:
            waiting = .calibrated
        case .ready(let row,let all):
            // chartread says nothing more about a kept row than that it has moved on.
            if keeping,let was=current,was != row {
                // An unmapped row has no mark, and chartread prints no 'read' after Use Anyway.
                holdsReadings=true
                if marks[was] == .failed {marks[was] = .kept;badPatch[was]=nil}
            }
            keeping=false
            if row != current {problem=nil;attempt=nil}
            if travel?.to==row {travel=nil}
            if let skip=skipping,skip.sent {
                // 'n' can leave chartread on the row it was asked to pass; 'f' always moves on.
                skipping=nil
                if skip.from==row,rows.count>1 {queued=102}
            }
            current=row;allRead=all;waiting = .scan
        case .awaiting:
            atMenu=true
            if let key=queued {queued=nil;return sendMenu(key)}
            if let moving=travel {
                // chartread's order is its own: stop when the row arrives, or after one whole turn of the chart.
                guard moving.left>0 else{travel=nil;return []}
                travel?.left-=1;return sendMenu(moving.key)
            }
        case .read:
            if let row=current {marks[row]=keeping ? .kept:.read;badPatch[row]=nil}
            holdsReadings=true;keeping=false;problem=nil;attempt=nil;note=nil;retries.stripRead();waiting = .read
        case .problem(let found,let useAnyway):
            // A second doubt about a reading the person has just chosen to keep is theirs to answer too.
            let kept=keeping
            problem=found;offersUseAnyway=useAnyway;keeping=false;note=nil
            let row=current ?? ""
            if !done(row),marks[row] != nil {
                switch found {
                case .misread,.wrongStrip,.unexpected:marks[row] = .failed;badPatch[row]=found.patch
                default:break
                }
            }
            // A command waiting for the menu outranks another try at this row.
            if queued != nil || travel != nil {attempt=nil;waiting = .working;return [32]}
            if !kept,let automatic=retries.automatic(found,strip:row,policy:policy) {attempt=automatic;waiting = .working;return [32]}
            attempt=nil;exhausted=policy.attempts(for:found);waiting = .key
        case .confirmUnread(let location):
            if finishing {waiting = .working;return [121]}
            waiting = .unread(location:location)
        case .unknownPrompt(let words):
            waiting = .unknown(words)
        }
        return []
    }

    private mutating func sendMenu(_ key:UInt8)->[UInt8] {
        if key==110,skipping != nil {skipping?.sent=true}
        atMenu=false;return [key]
    }
    private mutating func menu(_ key:UInt8)->[UInt8] {
        if atMenu {return sendMenu(key)}
        queued=key
        // A problem's question takes any key as "try again", which leads back to the menu.
        if waiting == .key {waiting = .working;return [32]}
        return []
    }

    /// Any key: continues a calibration, or tries a row again. It sends nothing at the strip menu, where a key
    /// would start a reading with no instrument on the row.
    mutating func anyKey()->[UInt8] {
        guard answersKey else{return []}
        waiting = .working;return [32]
    }
    mutating func useAnyway()->[UInt8] {
        guard waiting == .key,offersUseAnyway else{return []}
        keeping=true;waiting = .working;return [13]
    }
    mutating func skipRow()->[UInt8] {
        guard takesCommands,let row=current else{return []}
        if !done(row) {marks[row] = .failed}
        problem=nil;attempt=nil;skipping=(row,false)
        note="Row \(row) skipped. It stays marked until it is read."
        return menu(110)
    }
    /// chartread's own moves: back a row, forward a row, or on to the next row not yet read.
    enum Move:UInt8 {case previous=98,next=102,nextUnread=110}
    mutating func move(_ move:Move)->[UInt8] {
        guard takesCommands,rows.count>1 else{return []}
        problem=nil;attempt=nil;note=nil
        return menu(move.rawValue)
    }
    /// Goes to a row picked on the chart, the shorter way round.
    mutating func go(to row:String)->[UInt8] {
        guard takesCommands,row != current,let from=current.flatMap(rows.firstIndex(of:)),let to=rows.firstIndex(of:row) else{return []}
        let forward=(to-from+rows.count)%rows.count
        problem=nil;attempt=nil;note=nil
        travel=(row,forward*2<=rows.count ? 102:98,rows.count)
        if atMenu {travel?.left-=1;return sendMenu(travel!.key)}
        if waiting == .key {waiting = .working;return [32]}
        return []
    }
    /// Ends the scan and has chartread save what it has, read or not.
    mutating func finish()->[UInt8] {
        guard takesCommands else{return []}
        finishing=true;return menu(100)
    }
    mutating func answerUnread(_ save:Bool)->[UInt8] {
        guard case .unread=waiting else{return []}
        waiting = .working;return [save ? 121:110]
    }
    private(set) var completion:(title:String,hint:String,success:Bool,count:Int)?
    mutating func ended(_ result:Result<AcquisitionAttempt,Error>?=nil){
        if let result {
            switch result {
            case .success(let attempt):
                let n=attempt.observations,total=attempt.expected
                switch attempt.outcome {
                case .complete,.partial:completion=("Saved \(n) of \(total) patches",attempt.outcome == .partial ? "Resume this scan to finish the chart.":attempt.message,attempt.outcome == .complete,n)
                case .unchanged:completion=("No new readings",attempt.message,false,n)
                default:completion=("0 patches saved",attempt.message,false,0)
                }
            case .failure(let error):completion=("Could not save the scan",error.localizedDescription,false,0)
            }
        }
        waiting = .finished;atMenu=false;queued=nil;travel=nil}
    /// chartread was started with -r, so it holds the readings it resumed.
    mutating func resumed(){holdsReadings=true}

    var display:Display {
        let row=current ?? ""
        var shown=Display(letter:row)
        switch waiting {
        case .finished:
            shown.tone = completion?.success==true ? .success:.accent
            shown.title=completion?.title ?? "Scan ended";shown.hint=completion?.hint ?? ""
        case .calibration(let whiteReference):
            shown.letter="";shown.title="Calibrate the instrument"
            shown.hint=whiteReference ? "Place it on its white reference.":"Get it ready as the console below describes."
            shown.key=whiteReference ? "Press Space when it is in place.":"Press Space when it is ready."
        case .calibrated:
            shown.letter="";shown.tone = .success;shown.title="Calibrated"
        case .unknown:
            shown.tone = .warning;shown.title="The instrument is asking something this page doesn’t recognize"
            shown.hint="Its question is in the console below. Answer it there."
        case .unread:
            shown.title="Finish with rows unread?";shown.hint=rows.isEmpty ? "":rowCount(unreadRows)+" not read yet."
        case .read:
            shown.tone = .success;shown.title=marks[row] == .kept ? "Row \(row) kept":"Row \(row) read"
        case .working,.scan,.key:
            if let travel {
                shown.letter=travel.to;shown.title="Moving to row \(travel.to)…"
            }else if let problem {
                let guidance=ScanGuidance(problem,strip:row)
                if case .wrongStrip=problem {shown.tone = .warning} else if case .unexpected=problem {shown.tone = .warning} else {shown.tone = .danger}
                shown.title=guidance.title;shown.hint=guidance.advice
                if waiting == .key {
                    let used=["","One automatic attempt used. ","Two automatic attempts used. ","Three automatic attempts used. "]
                    shown.key=used[min(3,max(0,exhausted))]+"Press Space to try again.";shown.useAnyway=offersUseAnyway
                }else if let attempt {shown.key="Retrying automatically, attempt \(attempt.0) of \(attempt.1). Scan row \(row) again."}
                else if waiting == .scan {shown.key="Scan row \(row) again."}
            }else if current==nil {
                shown.title="Starting the instrument…"
            }else if allRead {
                shown.tone = .success;shown.title="Every row is read"
                shown.hint="Choose Finish… to save the scan, or scan a row again to replace its reading."
            }else if done(row) {
                shown.tone = .success;shown.title="Row \(row) is already read"
                shown.hint="Scan it again to replace its reading, or move to another row.";shown.key=note ?? ""
            }else{
                shown.title="Scan row \(row)"
                shown.hint=patches[row].map{"\($0) patches, "+(starts[row].map{"starting at "+$0} ?? "in either direction")} ?? ""
                let next=rows.firstIndex(of:row).flatMap{at in (rows[(at+1)...]+rows[..<at]).first{!done($0)}}
                shown.key=note ?? next.map{"Next: row \($0)"} ?? ""
            }
        }
        return shown
    }
    func rowCount(_ count:Int)->String {count==1 ? "1 row":"\(count) rows"}
}

/// Runs chartread on a pseudo-terminal, as it requires, and keeps `progress` in step with what it prints.
/// It has no window: the scan page shows `progress`, and the console shows the text passed to `onOutput`.
final class ScanSession {
    let acquisition:ChartAcquisition,task=Process()
    private(set) var progress:ScanProgress
    /// chartread's own words, as they arrive.
    var onOutput:((String)->Void)?
    var onChange:(()->Void)?
    private var master:FileHandle?,reader=ChartreadReader()
    var isRunning:Bool {task.isRunning}

    init(acquisition:ChartAcquisition,progress:ScanProgress,executable:URL?=nil,complete:@escaping(Result<AcquisitionAttempt,Error>)->Void)throws {
        self.acquisition=acquisition;self.progress=progress
        if acquisition.previousSHA != nil {self.progress.resumed()}
        task.executableURL=try acquisition.simulating?.program("chartread") ?? executable ?? argyllTool("chartread");task.currentDirectoryURL=acquisition.folder;task.arguments=acquisition.arguments
        if let simulating=acquisition.simulating {task.environment=ProcessInfo.processInfo.environment.merging(simulating.environment){_,chosen in chosen}}
        let log=try FileHandle(forWritingTo:acquisition.log);try log.seekToEnd()
        var m:Int32 = -1,s:Int32 = -1
        guard openpty(&m,&s,nil,nil,nil)==0 else {throw WorkError("Cannot open an instrument console.")}
        let output=FileHandle(fileDescriptor:m,closeOnDealloc:true), terminal=FileHandle(fileDescriptor:s,closeOnDealloc:true)
        master=output;task.standardInput=terminal;task.standardOutput=terminal;task.standardError=terminal
        do{try task.run()}catch{
            try log.write(contentsOf:Data(("Unable to start chartread: "+error.localizedDescription+"\n").utf8));try log.close()
            let result=Result{try acquisition.finish(status:-1)}
            DispatchQueue.main.async{self.finished(result,complete)};return
        }
        try terminal.close()
        // Read to terminal EOF before publishing the attempt. The final calibration or save messages may follow process exit.
        DispatchQueue.global(qos:.userInitiated).async{[self] in
            var buffer=[UInt8](repeating:0,count:8192),carry=Data()
            let result=Result{()->AcquisitionAttempt in
                var writeFailure:Error?
                while true{
                    let n=Darwin.read(output.fileDescriptor,&buffer,buffer.count)
                    if n<0 && errno==EINTR{continue};if n<=0{break}
                    let bytes=Data(buffer.prefix(n))
                    do{try log.write(contentsOf:bytes)}catch{writeFailure=error}
                    // A character can arrive split across two reads; hold its first bytes for the next.
                    carry.append(bytes)
                    var text:String?
                    for held in 0...min(3,carry.count) {
                        if let whole=String(data:carry.dropLast(held),encoding:.utf8) {text=whole;carry=Data(carry.suffix(held));break}
                    }
                    if text==nil {text=String(decoding:carry,as:UTF8.self);carry=Data()}
                    if let text,!text.isEmpty {DispatchQueue.main.async{self.receive(text)}}
                }
                task.waitUntilExit()
                try log.write(contentsOf:Data(("\nchartread exit status \(task.terminationStatus)\n").utf8));try log.close()
                if let writeFailure{throw writeFailure}
                return try acquisition.finish(status:task.terminationStatus)
            }
            DispatchQueue.main.async{
                self.finished(result,complete)
            }
        }
    }
    private func finished(_ result:Result<AcquisitionAttempt,Error>,_ complete:(Result<AcquisitionAttempt,Error>)->Void){
        master=nil;progress.ended(result)
        if let end=progress.completion {onOutput?("\n"+end.title+" · "+end.hint+"\n")}
        onChange?();complete(result)
    }
    private func receive(_ text:String){
        onOutput?(text)
        for event in reader.feed(text) {write(progress.apply(event))}
        onChange?()
    }
    private func write(_ keys:[UInt8]){if !keys.isEmpty {try? master?.write(contentsOf:Data(keys))}}
    private func act(_ change:(inout ScanProgress)->[UInt8]){write(change(&progress));onChange?()}
    func anyKey(){act{$0.anyKey()}}
    func useAnyway(){act{$0.useAnyway()}}
    func skipRow(){act{$0.skipRow()}}
    func finish(){act{$0.finish()}}
    func move(_ move:ScanProgress.Move){act{$0.move(move)}}
    func go(to row:String){act{$0.go(to:row)}}
    func answerUnread(_ save:Bool){act{$0.answerUnread(save)}}
    func setPolicy(_ policy:ScanRetryPolicy){progress.policy=policy}
    /// The person's own answer, typed in the console.
    func send(_ text:String){try? master?.write(contentsOf:Data(text.utf8))}
    /// Ends chartread at once. It keeps only what it had already written.
    func stop(){if task.isRunning {task.terminate()}}
}
