import Foundation

/// Why chartread stopped a scan and is waiting for an answer.
enum ScanProblem:Equatable {
    /// The instrument could not turn a pass into the strip's patches; `reason` is its own word for why.
    case misread(reason:String)
    case wrongStrip(read:String,wanted:String)
    /// A patch is far from the color the chart expects there.
    case unexpected(deltaE:Double)
    case needsCalibration
    case communication
    case other(String)
}

/// A step of a strip scan, as chartread reports it on its terminal.
enum ScanEvent:Equatable {
    /// Waiting for the instrument to be made ready to calibrate and a key pressed. Each instrument asks for
    /// its own preparation; `whiteReference` when it is the usual one, placing it on its white reference.
    case calibrate(whiteReference:Bool)
    case calibrated
    case ready(strip:String,allRead:Bool)
    /// At the strip menu: a scan or a menu key is taken from here on. Keys sent sooner are thrown away.
    case awaiting
    case read(reversed:Bool,again:Bool)
    /// `useAnyway` when chartread will keep the reading if told to.
    case problem(ScanProblem,useAnyway:Bool)
    /// Asked to finish while patches are unread; `location` is the first of them.
    case confirmUnread(location:String)
    /// chartread is waiting on a question this reader does not know. The console has its exact words.
    case unknownPrompt(String)
}

/// Turns chartread's terminal text into scan events. chartread has no other interface, so this reads the
/// phrases it has used since at least 2.x and treats any question it cannot place as unknown, never as answered.
struct ChartreadReader {
    private var pending="",problem:ScanProblem?,last=""

    /// Text arrives in arbitrary pieces; a prompt ends a line without a newline, so the unfinished line is read too.
    mutating func feed(_ text:String)->[ScanEvent] {
        var events=[ScanEvent]()
        pending += text
        var lines=pending.components(separatedBy:CharacterSet(charactersIn:"\r\n"))
        pending=lines.removeLast()
        for line in lines {events += read(line,complete:true)}
        let prompt=read(pending,complete:false)
        if !prompt.isEmpty {pending="";events += prompt}
        return events
    }

    private mutating func read(_ raw:String,complete:Bool)->[ScanEvent] {
        let line=raw.trimmingCharacters(in:.whitespaces)
        guard !line.isEmpty else{return []}
        func between(_ open:String,_ close:String)->String? {
            guard let start=line.range(of:open),let end=line.range(of:close,range:start.upperBound..<line.endIndex) else{return nil}
            return String(line[start.upperBound..<end.lowerBound])
        }
        defer{if complete {last=line}}
        // Questions end a line without a newline, so they are recognised in an unfinished line as well.
        if line.contains("to retry") {
            let found=problem ?? .other(last);problem=nil
            return [.problem(found,useAnyway:line.contains("use it anyway"))]
        }
        // Not until its last words arrive: the patch it names comes midway through the line.
        if line.hasPrefix("Done ?"),line.contains("unread patch"),line.contains("[y/n]") {
            return [.confirmUnread(location:between(", ",")") ?? "")]
        }
        // Whole or not: what was typed at the menu can arrive on the same line as its prompt.
        if line.contains("any other key to start:") {return [.awaiting]}
        guard complete else{
            // A question nothing above placed. The standing prompts that follow a known line are not questions,
            // and neither is a header such as "Serial Number:" that has only half arrived.
            // Reading patch by patch asks for <return>, and a table asks for the sheet with no colon after its words.
            let standing=["Trigger instrument switch","or hit Esc or Q to abort","and then hit any key"],asks=["hit ","press ","key","[y/n]","<return>"]
            let asking=line.hasSuffix(":") || line.hasSuffix("return to continue, Esc or 'q' to give up")
            let question=asking && asks.contains(where:line.lowercased().contains) && !standing.contains(where:line.contains) && !line.hasPrefix("Done ?")
            return question ? [.unknownPrompt(line)]:[]
        }
        // Every instrument's calibration request ends with this line, whatever it asks to be done first.
        if line.hasPrefix("and then hit any key to continue") {problem=nil;return [.calibrate(whiteReference:last.contains("white reference"))]}
        if line.hasPrefix("Calibration complete") {return [.calibrated]}
        if line.hasPrefix("Ready to read strip pass ") {
            let name=line.dropFirst("Ready to read strip pass ".count).prefix{!$0.isWhitespace}
            return [.ready(strip:String(name),allRead:line.contains("ALL ROWS READ"))]
        }
        if line.hasPrefix("Strip read OK") {return [.read(reversed:line.contains("reverse direction"),again:line.contains("Already read"))]}
        if line.contains("failed due to misread") {problem = .misread(reason:between("(",")") ?? "")}
        else if line.contains("Seem to have read strip pass"),let read=between("strip pass "," rather"),let wanted=between("rather than ","!") {problem = .wrongStrip(read:read,wanted:wanted)}
        else if line.contains("unexpected response") {problem = .unexpected(deltaE:between("(DeltaE ",")").flatMap(Double.init) ?? 0)}
        else if line.contains("needs calibration") {problem = .needsCalibration}
        else if line.contains("communication problem") {problem = .communication}
        else if line.contains("read failed due unexpected error") {problem = .other(between(":'","'") ?? line)}
        return []
    }
}

extension ScanProblem {
    /// The patch the instrument named, counted from 1 along the row, when it named one.
    var patch:Int? {
        guard case .misread(let reason)=self,let named=reason.range(of:#"patch \d+"#,options:[.regularExpression,.caseInsensitive]) else{return nil}
        return Int(reason[named].filter(\.isNumber))
    }
    /// One number per case, whatever it carries, so each kind of problem keeps its own retry count.
    var kind:Int {
        switch self {
        case .misread:return 0
        case .wrongStrip:return 1
        case .unexpected:return 2
        case .needsCalibration:return 3
        case .communication:return 4
        case .other:return 5
        }
    }
}

/// What the page says about a problem: what happened, and what to do with the instrument now.
struct ScanGuidance:Equatable {
    let title:String,advice:String

    init(_ problem:ScanProblem,strip:String) {
        switch problem {
        case .misread(let reason):
            let said=reason.lowercased()
            let (cause,advice):(String,String)
            if said.contains("too short") {(cause,advice)=("the scan ended early","Start on the paper before the first patch and keep moving until you are past the last one.")}
            else if said.contains("slow down") || said.contains("not enough samples") {(cause,advice)=("scanned too fast","Drag more slowly and at an even speed across the whole row.")}
            else if said.contains("not enough patches") {(cause,advice)=("fewer patches were seen than the row has","Scan the whole row at a steady speed, with the instrument flat on the ruler.")}
            else if said.contains("too many") {(cause,advice)=("more patches were seen than the row has","Check the ruler is on row \(strip) and keep the instrument straight along it.")}
            else if said.contains("inconsistent") {
                let named=problem.patch.map{"patch \($0)"}
                (cause,advice)=((named ?? "a patch")+" read unevenly","Keep the instrument flat and straight, and check "+(named ?? "the row")+" for a crease or a mark.")
            }
            else if said.contains("saturated") {(cause,advice)=("too much light reached the sensor","Check the instrument is flat on the paper and set to the measurement mode chosen for this scan.")}
            else if said.contains("position") {(cause,advice)=("the instrument’s head is in the wrong position","Turn the head to its measuring position.")}
            else {(cause,advice)=("the instrument could not make out its patches","Scan the row again at a steady speed. The console has the instrument’s own report.")}
            title="Row \(strip) wasn’t read: "+cause;self.advice=advice
        case .wrongStrip(let read,let wanted):
            title="That looked like row \(read), not row \(wanted)"
            advice="Move the ruler to row \(wanted) and scan again. If you are sure it was row \(wanted), keep the reading."
        case .unexpected(let deltaE):
            title=String(format:"Row \(strip) has a patch far from its expected color (ΔE %.0f)",deltaE)
            advice="Check this is row \(strip) of the right chart, then scan again. On a paper the chart was not designed for, the reading can be right: keep it if so."
        case .needsCalibration:
            title="The instrument needs calibrating";advice="Place it on its white reference, then continue."
        case .communication:
            title="Lost contact with the instrument";advice="Check its cable, then try again."
        case .other:
            title="The instrument reported a problem";advice="The console has its report. Try again, or stop the scan."
        }
    }
}

/// How many times each kind of problem is answered for the person before the scan waits for a key.
/// Only problems that scanning the row again can cure are offered: the rest need hands or a decision.
struct ScanRetryPolicy:Equatable {
    var misread=0,wrongStrip=0,unexpected=0
    func attempts(for problem:ScanProblem)->Int {
        switch problem {
        case .misread:return min(3,max(0,misread))
        case .wrongStrip:return min(3,max(0,wrongStrip))
        case .unexpected:return min(3,max(0,unexpected))
        // A cable that dropped once is worth one more try; a second failure is not a blip.
        case .communication:return 1
        case .needsCalibration,.other:return 0
        }
    }
}

/// Counts the answers given for one strip per kind of problem, so a retry spent on one kind leaves the others'
/// allowances whole, and every count starts afresh on the next strip.
struct ScanRetries {
    private var strip="",used:[Int:Int]=[:]
    /// The attempt this is, out of how many are automatic, or nil when the scan should wait for a key.
    mutating func automatic(_ problem:ScanProblem,strip current:String,policy:ScanRetryPolicy)->(attempt:Int,of:Int)? {
        if current != strip {strip=current;used=[:]}
        let allowed=policy.attempts(for:problem),spent=used[problem.kind] ?? 0
        guard spent<allowed else{return nil}
        used[problem.kind]=spent+1;return (spent+1,allowed)
    }
    mutating func stripRead(){used=[:];strip=""}
}
