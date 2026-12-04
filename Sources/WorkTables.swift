import Foundation
import CryptoKit

struct WorkError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct WorkTable {
    var sourceDigest: String?
    var kind: String
    var metadata: [String:String] = [:]
    var fields: [String] = []
    var rows: [[String]] = []
    var paddingCount=0
    /// The light and observer these values were computed under from the file's spectra; nil for the values as recorded.
    var basis: ProfileBasis?

    func indices(_ names: [String]) -> [Int]? {
        let result = names.compactMap { fields.firstIndex(of: $0) }
        return result.count == names.count ? result : nil
    }
    func values(_ row: [String], _ indices: [Int]) -> [Double]? {
        let numbers = indices.compactMap { Double(row[$0]) }.filter(\.isFinite)
        return numbers.count == indices.count ? numbers : nil
    }

    static func read(_ url: URL, indexOnly:Bool=false) throws -> [WorkTable] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try read(data, extension: url.pathExtension.lowercased(), indexOnly:indexOnly)
    }

    static func read(_ data:Data, extension ext:String="ti3", indexOnly:Bool=false)throws->[WorkTable] {
        guard let string = String(data:data, encoding:.utf8) ?? String(data:data, encoding:.isoLatin1) else { throw WorkError("Unreadable text encoding.") }
        let text = string.trimmingCharacters(in:CharacterSet(charactersIn:"\u{feff}"))
        let digest=SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
        if ["csv","tsv"].contains(ext) {
            var table=try delimited(text,separator:ext=="csv" ? ",":"\t");table.sourceDigest=digest;return [table]
        }
        var tables: [WorkTable] = [], table = WorkTable(kind:"CGATS")
        var mode = "", lineNumber = 0, projected:[Int]=[]
        for line in text.split(whereSeparator:\.isNewline) {
            lineNumber += 1
            let tokens = try words(line)
            guard let first = tokens.first else { continue }
            switch (mode,first) {
            case ("","BEGIN_DATA_FORMAT"):
                mode = "fields"
            case ("fields","END_DATA_FORMAT"):
                guard !table.fields.isEmpty else { throw WorkError("Empty data format at line \(lineNumber).") }
                mode = ""
            case ("fields",_): table.fields += tokens
            case ("","BEGIN_DATA"):
                guard !table.fields.isEmpty else { throw WorkError("Missing data format at line \(lineNumber).") }
                if indexOnly{let wanted=Set(rgbFields+["SAMPLE_ID","SAMPLE_LOC"]);projected=table.fields.indices.filter{wanted.contains(table.fields[$0])}}
                mode = "rows"
            case ("rows","END_DATA"):
                table.sourceDigest=digest
                if let count = table.metadata["NUMBER_OF_SETS"], Int(count) != table.rows.count { throw WorkError("Declared row count differs from the data at line \(lineNumber).") }
                if let count = table.metadata["NUMBER_OF_FIELDS"], Int(count) != table.fields.count { throw WorkError("Declared column count differs from the data format.") }
                if indexOnly{table.fields=projected.map{table.fields[$0]}}
                // chartread omits printtarg's ID-zero strip padding when it writes the TI3.
                if table.kind=="CTI2",table.metadata["ORIGINATOR"]=="Argyll printtarg",
                   let id=table.fields.firstIndex(of:"SAMPLE_ID") {
                    let printed=table.rows.count
                    table.rows.removeAll{$0[id]=="0"}
                    table.paddingCount=printed-table.rows.count
                }
                if indexOnly{return [table]}
                tables.append(table)
                table = WorkTable(kind:"CGATS")
                mode = ""
            case ("rows",_):
                guard tokens.count == table.fields.count else { throw WorkError("Row at line \(lineNumber) has \(tokens.count) values for \(table.fields.count) columns.") }
                table.rows.append(indexOnly ? projected.map{tokens[$0]}:tokens)
            default:
                if tokens.count == 1 { table.kind = first }
                else { table.metadata[first] = tokens.dropFirst().joined(separator:" ") }
            }
        }
        guard mode.isEmpty, !tables.isEmpty else { throw WorkError("Incomplete or missing CGATS data table.") }
        return tables
    }

    static func words(_ line: Substring) throws -> [String] {
        var result: [String] = [], token = "", quoted = false, started = false
        for ch in line {
            if ch == "\"" { quoted.toggle(); started = true }
            else if !quoted && ch == "#" { break }
            else if !quoted && ch.isWhitespace {
                if started { result.append(token); token = ""; started = false }
            } else { token.append(ch); started = true }
        }
        guard !quoted else { throw WorkError("Unterminated quoted field.") }
        if started { result.append(token) }
        return result
    }

    static func delimited(_ text: String, separator: Character) throws -> WorkTable {
        var records: [[String]] = [], row: [String] = [], field = "", quoted = false, closed = false
        var cursor = text.startIndex
        while cursor < text.endIndex {
            let ch = text[cursor]
            cursor = text.index(after:cursor)
            if quoted {
                if ch == "\"" {
                    if cursor < text.endIndex && text[cursor] == "\"" { field.append(ch); cursor = text.index(after:cursor) }
                    else { quoted = false; closed = true }
                } else { field.append(ch) }
            } else if ch == separator {
                row.append(field); field = ""; closed = false
            } else if ch.isNewline {
                if !row.isEmpty || !field.isEmpty || closed { row.append(field); records.append(row) }
                row = []; field = ""; closed = false
            } else if ch == "\"" && field.isEmpty && !closed { quoted = true }
            else {
                guard !closed && ch != "\"" else { throw WorkError("Unexpected character in quoted column.") }
                field.append(ch)
            }
        }
        guard !quoted else { throw WorkError("Unterminated quoted column.") }
        if !row.isEmpty || !field.isEmpty || closed { row.append(field); records.append(row) }
        guard let fields = records.first, !fields.isEmpty else { throw WorkError("Empty table.") }
        for (index,row) in records.dropFirst().enumerated() where row.count != fields.count { throw WorkError("Row \(index+2) has \(row.count) values for \(fields.count) columns.") }
        return WorkTable(kind:"Delimited",fields:fields,rows:Array(records.dropFirst()))
    }
}

let rgbFields = ["RGB_R","RGB_G","RGB_B"]
let labFields = ["LAB_L","LAB_A","LAB_B"]
let xyzFields = ["XYZ_X","XYZ_Y","XYZ_Z"]

struct ChartMatch {
    let slots: [Int:Int]
    let total: Int
    let observed: Int
    let comparedLocations: Bool
    var verified: Bool { observed > 0 && slots.count == observed }
    static func assess(_ readings: WorkTable, _ target: WorkTable) -> ChartMatch {
        let loc = readings.fields.firstIndex(of:"SAMPLE_LOC"), targetLoc = target.fields.firstIndex(of:"SAMPLE_LOC")
        var slots: [Int:Int] = [:]
        if let id = readings.fields.firstIndex(of:"SAMPLE_ID"), let targetID = target.fields.firstIndex(of:"SAMPLE_ID"),
           let rgb = readings.indices(rgbFields), let targetRGB = target.indices(rgbFields) {
            let index = Dictionary(grouping:target.rows.indices, by:{target.rows[$0][targetID]})
            let readIDs = Dictionary(grouping:readings.rows.indices, by:{readings.rows[$0][id]})
            for (i,row) in readings.rows.enumerated() {
                guard readIDs[row[id]]?.count == 1, let candidates = index[row[id]], candidates.count == 1, let slot = candidates.first,
                      let a = readings.values(row,rgb), let b = target.values(target.rows[slot],targetRGB),
                      zip(a,b).allSatisfy({abs($0-$1) <= 0.00051}) else { continue }
                if let loc, let targetLoc, row[loc] != target.rows[slot][targetLoc] { continue }
                slots[i] = slot
            }
        }
        return ChartMatch(slots:slots,total:target.rows.count,observed:readings.rows.count,comparedLocations:loc != nil && targetLoc != nil)
    }
}

func labFromXYZ(_ x:Double,_ y:Double,_ z:Double)->Lab {
    func f(_ value:Double)->Double {value > 216/24389.0 ? cbrt(value):(24389/27.0*value+16)/116}
    let fx=f(x/0.9642),fy=f(y),fz=f(z/0.8249)
    return Lab(l:116*fy-16,a:500*(fx-fy),b:200*(fy-fz))
}

struct ColumnMap: Codable, Equatable {
    let device: [Int], measured: [Int], xyz: Bool, maximum: Double
    static func standard(_ table: WorkTable) -> ColumnMap? {
        guard table.kind == "CTI3", let device = table.indices(rgbFields) ?? table.indices(["CMYK_C","CMYK_M","CMYK_Y","CMYK_K"]) ?? table.indices(["GRAY_W"]) else { return nil }
        if let lab = table.indices(labFields) { return ColumnMap(device:device,measured:lab,xyz:false,maximum:100) }
        if let xyz = table.indices(xyzFields) { return ColumnMap(device:device,measured:xyz,xyz:true,maximum:100) }
        return nil
    }
    func samples(_ table: WorkTable) throws -> [(rgb:[Double],lab:Lab)] {
        guard [1,3,4].contains(device.count), measured.count == 3, Set(device+measured).count == device.count+3,
              (device+measured).allSatisfy(table.fields.indices.contains), [1,100,255].contains(maximum) else { throw WorkError("Choose six distinct device and measured columns and their units.") }
        return try table.rows.enumerated().map { index,row in
            guard let rgb = table.values(row,device), rgb.allSatisfy({(0...maximum).contains($0)}),
                  let m = table.values(row,measured) else { throw WorkError("Invalid numeric input at data row \(index+1).") }
            var lab = Lab(l:m[0],a:m[1],b:m[2])
            if xyz {
                lab = labFromXYZ(m[0]/100,m[1]/100,m[2]/100)
            }
            return (rgb.map{$0/maximum},lab)
        }
    }
}

// CIEDE2000, unit parametric factors (Sharma, Wu and Dalal, 2005).
func workDE00(_ p:Lab, _ q:Lab) -> Double {
    let rad=Double.pi/180, c=(hypot(p.a,p.b)+hypot(q.a,q.b))/2
    func ratio(_ x:Double)->Double { 1/(1+pow(25/max(x,1e-20),7)) }
    let g=(1-sqrt(ratio(c)))/2, a=p.a*(1+g), b=q.a*(1+g)
    let c1=hypot(a,p.b), c2=hypot(b,q.b), cm=(c1+c2)/2
    func hue(_ x:Double,_ y:Double)->Double { let h=atan2(y,x)/rad; return h < 0 ? h+360 : h }
    let h1=hue(a,p.b), h2=hue(b,q.b)
    var dh=h2-h1, hm=(h1+h2)/2
    if c1*c2 == 0 { dh=0; hm=h1+h2 }
    else if abs(dh)>180 { dh += dh>0 ? -360:360; hm += hm<180 ? 180:-180 }
    let t=1-0.17*cos((hm-30)*rad)+0.24*cos(2*hm*rad)+0.32*cos((3*hm+6)*rad)-0.2*cos((4*hm-63)*rad)
    let l=pow((p.l+q.l)/2-50,2)
    let dl=(q.l-p.l)/(1+0.015*l/sqrt(20+l)), dc=(c2-c1)/(1+0.045*cm)
    let dH=2*sqrt(c1*c2)*sin(dh*rad/2)/(1+0.015*cm*t)
    let rt = -2*sqrt(ratio(cm))*sin(60*rad*exp(-pow((hm-275)/25,2)))
    return sqrt(max(0,dl*dl+dc*dc+dH*dH+rt*dc*dH))
}
