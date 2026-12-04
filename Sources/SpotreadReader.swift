import Foundation

/// Why spotread did not return a reading and is waiting for an answer.
enum SpotProblem:Equatable {
    /// `reason` is the instrument's own word for why.
    case misread(reason:String)
    case position(String)
    case needsCalibration
    case communication
    case other(String)
}

/// A step of a spot-reading session, as spotread reports it on its terminal.
enum SpotEvent:Equatable {
    /// A line of the instrument's own description of itself, such as its type or serial number.
    case instrument(key:String,value:String)
    /// Waiting for the instrument to be made ready to calibrate and a key pressed; `instruction` is what it asks for.
    case calibrate(instruction:String)
    /// At the menu: a key or the instrument's own switch takes a reading from here on.
    case ready
    /// XYZ on spotread's 0–100 scale, and its own D50 L*a*b*.
    case reading(xyz:[Double],lab:Lab)
    /// The spectrum of the reading about to be reported, from `start` to `end` nanometres in even steps.
    case spectrum(start:Double,end:Double,values:[Double])
    case problem(SpotProblem)
    case stopped
    /// spotread is waiting on a question this reader does not know. The console has its exact words.
    case unknownPrompt(String)
}

/// Turns spotread's terminal text into events. spotread has no other interface and its documentation shows none
/// of its screen text, so this reads the phrases held in the 3.5.0 program and treats any question it cannot
/// place as unknown, never as answered.
struct SpotreadReader {
    private var pending="",problem:SpotProblem?,last="",spectrum:(Double,Double)?,asked=false

    /// Text arrives in arbitrary pieces; a prompt ends a line without a newline, so the unfinished line is read too.
    mutating func feed(_ text:String)->[SpotEvent] {
        var events=[SpotEvent]()
        pending += text
        var lines=pending.components(separatedBy:CharacterSet(charactersIn:"\r\n"))
        pending=lines.removeLast()
        for line in lines {events += read(line,complete:true)}
        let prompt=read(pending,complete:false)
        if !prompt.isEmpty {pending="";events += prompt}
        return events
    }

    private static func numbers(_ text:Substring)->[Double] {
        text.split{$0==" " || $0==","}.compactMap{Double($0)}
    }

    private mutating func read(_ raw:String,complete:Bool)->[SpotEvent] {
        let line=raw.trimmingCharacters(in:.whitespaces)
        guard !line.isEmpty else{return []}
        func between(_ open:String,_ close:String)->String? {
            guard let start=line.range(of:open),let end=line.range(of:close,options:.backwards,range:start.upperBound..<line.endIndex) else{return nil}
            return String(line[start.upperBound..<end.lowerBound])
        }
        defer{if complete {last=line}}
        // Questions end a line without a newline, so they are recognised in an unfinished line as well.
        if line.contains("to retry") {
            let found=problem ?? .other(last);problem=nil
            return [.problem(found)]
        }
        if line.contains("to take a reading:") {asked=true;return [.ready]}
        guard complete else{
            // A question nothing above placed. The lines that lead up to a known prompt are not questions, and
            // neither is a header such as "Serial Number:" that has only half arrived.
            let standing=["or hit Esc or Q to abort","and then hit any key","Enter filename"],asks=["hit ","press ","key","[y/n]"]
            let question=line.hasSuffix(":") && asks.contains(where:line.lowercased().contains) && !standing.contains(where:line.contains)
            return question ? [.unknownPrompt(line)]:[]
        }
        if let range=spectrum {
            spectrum=nil
            let values=Self.numbers(line[...])
            if values.count>1 {return [.spectrum(start:range.0,end:range.1,values:values)]}
        }
        // Every instrument's calibration request ends with one of these lines, whatever it asks to be done first.
        if line.hasPrefix("and then hit any key to continue") || line.hasPrefix("Hit any key to continue") {
            problem=nil;asked=true
            return [.calibrate(instruction:last.trimmingCharacters(in:CharacterSet(charactersIn:", ")))]
        }
        if line.hasPrefix("Result is XYZ:"),let labels=line.range(of:"Lab:") {
            let xyz=Self.numbers(line[line.index(line.startIndex,offsetBy:"Result is XYZ:".count)..<labels.lowerBound]),lab=Self.numbers(line[labels.upperBound...])
            if xyz.count==3,lab.count==3 {return [.reading(xyz:xyz,lab:Lab(l:lab[0],a:lab[1],b:lab[2]))]}
            return []
        }
        if line.hasPrefix("Spectrum from "),let start=between("from "," to").flatMap(Double.init),let end=between("to "," nm").flatMap(Double.init) {
            spectrum=(start,end);return []
        }
        if line.hasPrefix("Spot read stopped") {return [.stopped]}
        if line.contains("failed due to misread") {problem = .misread(reason:between("(",")") ?? "")}
        else if line.contains("sensor being in the wrong position") {problem = .position("")}
        else if case .position("")=problem,line.hasPrefix("(") {problem = .position(between("(",")") ?? "")}
        else if line.contains("needs calibration") {problem = .needsCalibration}
        else if line.contains("communication problem") {problem = .communication}
        else if line.hasPrefix("Got fatal error") {problem = .other(between("'","'") ?? line)}
        // The instrument describes itself in "Name: value" lines, and its abilities as "Name ? : Yes".
        // Only before its first request: later lines with a colon are spotread's answers, not the instrument's.
        else if !asked,let colon=line.firstIndex(of:":"),line.first?.isUppercase==true,!line.hasPrefix("Warning") {
            let key=line[..<colon].trimmingCharacters(in:CharacterSet(charactersIn:" ?")),value=line[line.index(after:colon)...].trimmingCharacters(in:.whitespaces)
            if !key.isEmpty,!value.isEmpty,key.count<=32,!key.contains(",") {return [.instrument(key:key,value:value)]}
        }
        return []
    }
}

extension SpotProblem {
    /// What the page says: what happened, and what to do with the instrument now.
    var guidance:(title:String,advice:String) {
        switch self {
        case .misread(let reason):
            let said=reason.lowercased()
            if said.contains("saturated") {return ("That reading failed: too much light reached the sensor","Hold the instrument flat on the surface so no room light gets in, then read again.")}
            return ("That reading failed","The instrument reported a misread. Hold it flat and still, then read again.")
        case .position(let wanted):
            return ("The instrument’s head is in the wrong position",wanted.isEmpty ? "Turn the head to its measuring position, then read again.":wanted+". Then read again.")
        case .needsCalibration:
            return ("The instrument needs calibrating","Press Read to continue, then place it on its white tile when asked.")
        case .communication:
            return ("Lost contact with the instrument","Check its cable, then read again.")
        case .other:
            return ("The instrument reported a problem","The console has its report. Read again, or disconnect.")
        }
    }
}
