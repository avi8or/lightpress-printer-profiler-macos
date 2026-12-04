import AppKit

/// An instrument the bundled stand-ins can imitate, so the measuring pages can be tried with none attached.
/// The pages learn nothing from this about how to treat an instrument: they read what the stand-in prints, as they
/// read chartread and spotread themselves. It says only which stand-in to run and what to warn the person of.
struct SimulatedInstrument:Equatable {
    enum Reads:String {case strip,patch,xy}
    let id:String,name:String
    /// How chartread reads a chart with it.
    let reads:Reads
    /// The measurement conditions it accepts, of M0 to M3. It refuses the rest in ArgyllCMS's words and ends.
    let conditions:[String]
    let spectral:Bool
    /// The first line of its calibration request, and the lines it prints about itself.
    let calibration:String,banner:[String]

    /// The ORIGINATOR of every TI3 a stand-in saves: what marks readings that were never measured.
    static let originator="Lightpress Printer Profiler scripted instrument"
    /// What stand-in readings are, wherever a result is drawn from them.
    static let unmeasured="These readings came from a simulated instrument, not a print."
    static let refusal=unmeasured+" A profile cannot be built from them."
    /// Why a scan cannot add to readings of the other kind: `simulated` says what the earlier readings are.
    static func mismatch(_ simulated:Bool)->String {
        simulated ? "These readings came from a simulated instrument. Only a simulated instrument can add to them.":"These readings were measured. A simulated instrument cannot add to them."
    }

    /// Every instrument listed with the stand-ins, in that file's order.
    static let all:[SimulatedInstrument]={
        guard let file=Bundle.main.url(forResource:"mock-instruments",withExtension:"tsv"),let text=try? String(contentsOf:file,encoding:.utf8) else{return []}
        return text.split(separator:"\n").filter{!$0.hasPrefix("#")}.compactMap{line in
            let cells=line.split(separator:"\t",omittingEmptySubsequences:false).map(String.init)
            guard cells.count>=6,let reads=Reads(rawValue:cells[2]) else{return nil}
            let conditions=ChartAcquisition.modes.filter{cells[3].contains($0.1.last!)}.map(\.0)
            return SimulatedInstrument(id:cells[0],name:cells[1],reads:reads,conditions:conditions,spectral:cells[4]=="yes",calibration:cells[5],
                                       banner:cells.count>6 ? cells[6].split(separator:"|").map(String.init):[])
        }
    }()
    /// The stand-in for an ArgyllCMS program, "chartread" or "spotread". Never the program itself: a stand-in that
    /// has gone missing must not quietly become a real measurement.
    func program(_ tool:String)throws->URL {
        guard let url=Bundle.main.url(forResource:"mock-"+tool,withExtension:"sh") else{throw WorkError("The simulated instrument is missing from the app.")}
        return url
    }
    var environment:[String:String] {["LIGHTPRESS_MOCK_INSTRUMENT":id]}
    var notice:String {Self.notice(name)}
    static func notice(_ name:String)->String {"Simulated instrument: \(name). Nothing is measured. Its readings are marked as simulated, and no profile or saved check is made from them."}
}

extension WorkTable {
    /// Whether a stand-in saved these readings.
    var simulated:Bool {metadata["ORIGINATOR"]==SimulatedInstrument.originator}
}

/// The strip across the top of a measuring page while what it reads is not real.
final class SimulationNotice:NSView {
    private let words=NSTextField(wrappingLabelWithString:"")
    private var collapsed:NSLayoutConstraint!
    /// Nil folds the strip away.
    var text:String? {didSet {words.stringValue=text ?? "";isHidden=text==nil;collapsed.isActive=text==nil}}

    init(_ text:String?=nil) {
        super.init(frame:.zero)
        words.font = .systemFont(ofSize:12,weight:.semibold);words.maximumNumberOfLines=2
        words.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        words.translatesAutoresizingMaskIntoConstraints=false;addSubview(words)
        collapsed=heightAnchor.constraint(equalToConstant:0)
        // Folded away, the strip's height wins over the room its words would take.
        let top=words.topAnchor.constraint(equalTo:topAnchor,constant:6),bottom=words.bottomAnchor.constraint(equalTo:bottomAnchor,constant:-6)
        top.priority = .defaultHigh;bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([top,bottom,words.leadingAnchor.constraint(equalTo:leadingAnchor,constant:20),words.trailingAnchor.constraint(equalTo:trailingAnchor,constant:-20)])
        setAccessibilityElement(true);setAccessibilityRole(.staticText);setAccessibilityLabel("Simulated instrument notice")
        defer{self.text=text}
    }
    required init?(coder:NSCoder) {fatalError("init(coder:) is not used")}
    override func accessibilityValue()->Any? {text}
    override func draw(_ dirtyRect:NSRect) {
        NSColor.systemOrange.withAlphaComponent(0.22).setFill();bounds.fill()
    }
}
