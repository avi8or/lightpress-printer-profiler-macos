import AppKit
import simd

struct SwatchWhite {
    let xyz:SIMD3<Double>
    let toD50:simd_double3x3
    private static let pcs=SIMD3(0.9642,1,0.8249)
    static let d50=SwatchWhite(pcs),d65=SwatchWhite(SIMD3(0.95047,1,1.08883))

    private init(_ xyz:SIMD3<Double>){
        self.xyz=xyz
        // ColorSync's generic XYZ space uses D50. Adapt other reference whites with Bradford.
        let m=simd_double3x3(rows:[SIMD3(0.8951,0.2664,-0.1614),SIMD3(-0.7502,1.7135,0.0367),SIMD3(0.0389,-0.0685,1.0296)])
        toD50=xyz==Self.pcs ? matrix_identity_double3x3:m.inverse * simd_double3x3(diagonal:(m * Self.pcs)/(m * xyz)) * m
    }
    static func reference(for t:WorkTable)->Self {
        let key=["CTI1","CTI2"].contains(t.kind) ? "APPROX_WHITE_POINT":"ILLUMINANT_WHITE_POINT_XYZ"
        let parts=t.metadata[key]?.split(whereSeparator:\.isWhitespace).compactMap{Double($0)} ?? []
        guard parts.count==3,parts.allSatisfy({$0.isFinite && $0>0}) else{return .d50}
        return Self(SIMD3(parts[0]/parts[1],1,parts[2]/parts[1]))
    }
}

enum TableColorSpace {
    case rgb(Double),xyz(SwatchWhite),lab(SwatchWhite),cmyk,gray(maximum:Double,ink:Bool)
    private static let pcs=CGColorSpace(name:CGColorSpace.genericXYZ)!
    private static let display=CGColorSpace(name:CGColorSpace.extendedSRGB)!
    var hint:String {
        switch self {
        case .rgb:return "RGB values shown as sRGB"
        case .cmyk:return "Generic CMYK preview"
        case .gray:return "Grayscale recipe preview"
        case .lab:return "Color-managed Lab preview"
        case .xyz:return "Color-managed XYZ preview"
        }
    }
    func color(_ v:[Double])->NSColor? {
        guard v.allSatisfy(\.isFinite) else{return nil}
        switch self {
        case .rgb(let maximum):
            guard v.count==3,maximum>0,v.allSatisfy({(0...maximum).contains($0)}) else{return nil}
            return NSColor(srgbRed:v[0]/maximum,green:v[1]/maximum,blue:v[2]/maximum,alpha:1)
        case .gray(let maximum,let ink):
            guard v.count==1,(0...maximum).contains(v[0]) else{return nil}
            let n=ink ? 1-v[0]/maximum:v[0]/maximum
            return NSColor(srgbRed:n,green:n,blue:n,alpha:1)
        case .cmyk:
            guard v.count==4,v.allSatisfy({(0...100).contains($0)}) else{return nil}
            return NSColor(colorSpace:.genericCMYK,components:v.map{CGFloat($0/100)}+[1],count:5).usingColorSpace(.extendedSRGB)
        case .xyz(let white),.lab(let white):
            guard v.count==3 else{return nil}
            var xyz=SIMD3(v[0],v[1],v[2])/100
            if case .lab=self {
                let fy=(v[0]+16)/116
                func inverse(_ f:Double)->Double {f>6.0/29 ? f*f*f:(116*f-16)*27/24389}
                xyz=white.xyz * SIMD3(inverse(fy+v[1]/500),inverse(fy),inverse(fy-v[2]/200))
            }
            let p=white.toD50 * xyz
            guard p.x.isFinite,p.y.isFinite,p.z.isFinite,let source=CGColor(colorSpace:Self.pcs,components:[p.x,p.y,p.z,1]),
                  let result=source.converted(to:Self.display,intent:.relativeColorimetric,options:nil) else{return nil}
            return NSColor(cgColor:result)
        }
    }
}

struct SwatchColumn {
    let space:TableColorSpace,channels:[Int]
    var reading:((Int)->[Double]?)?
    var column:Int {channels[0]}
    init(_ space:TableColorSpace,_ channels:[Int]){self.space=space;self.channels=channels}
    func color(in row:[String],at index:Int)->NSColor? {
        if let reading {return reading(index).flatMap(space.color)}
        guard channels.allSatisfy(row.indices.contains) else{return nil}
        let parts=channels.count==1 ? row[column].split(whereSeparator:\.isWhitespace):channels.map{row[$0][...]}
        let numbers=parts.compactMap{Double($0)}
        return numbers.count==parts.count ? space.color(numbers):nil
    }
    static func standard(_ fields:[String],white:SwatchWhite = .d50,rgbMaximum:Double=100)->[Self] {
        let groups:[([String],TableColorSpace)]=[(rgbFields,.rgb(rgbMaximum)),(labFields,.lab(.d50)),(xyzFields,.xyz(white)),
            (["CMYK_C","CMYK_M","CMYK_Y","CMYK_K"],.cmyk),(["GRAY_W"],.gray(maximum:100,ink:false)),(["GRAY_K"],.gray(maximum:100,ink:true))]
        return groups.compactMap{names,space in
            let indices=names.compactMap{fields.firstIndex(of:$0)}
            return indices.count==names.count ? Self(space,indices):nil
        }
    }
    static func imported(_ table:WorkTable,mapping:ColumnMap?)->[Self] {
        var columns=standard(table.fields,white:.reference(for:table),rgbMaximum:table.kind=="CAL" ? 1:100)
        if table.kind=="Delimited",table.fields.contains("ramp"),table.fields.contains("position"),
           let source=table.indices(["source_R","source_G","source_B"]),let device=table.indices(["device_R","device_G","device_B"]),
           let mapped=table.indices(["mapped_L","mapped_a","mapped_b"]) {
            columns += [Self(.rgb(1),source),Self(.rgb(1),device),Self(.lab(.d50),mapped)]
        }
        if table.kind=="Delimited",let locations=table.indices(["gray_code","strip_index_1based","patch_index_1based","panel_1based"]) {
            columns.append(Self(.gray(maximum:255,ink:false),[locations[0]]))
        }
        if let m=mapping,m.device.count==3,m.measured.count==3,Set(m.device+m.measured).count==6,
           (m.device+m.measured).allSatisfy(table.fields.indices.contains) {
            let used=Set(m.device+m.measured)
            columns.removeAll{!used.isDisjoint(with:$0.channels)}
            columns += [Self(.rgb(m.maximum),m.device),Self(m.xyz ? .xyz(.d50):.lab(.d50),m.measured)]
        }
        return columns
    }
}

final class SwatchCell:NSTableCellView {
    let chip=NSView()
    init(){
        super.init(frame:.zero)
        let field=NSTextField(labelWithString:"");field.lineBreakMode = .byTruncatingTail
        textField=field;addSubview(field);addSubview(chip)
        chip.setAccessibilityElement(false)
    }
    required init?(coder:NSCoder){fatalError()}
    func show(_ text:String,color:NSColor?,hint:String?,font:NSFont?,alignment:NSTextAlignment = .left){
        textField?.stringValue=text;textField?.font=font;textField?.alignment=alignment
        chip.isHidden=color==nil
        if let color {
            chip.wantsLayer=true;chip.layer?.cornerRadius=3;chip.layer?.borderWidth=0.8;chip.layer?.backgroundColor=color.cgColor
        }
        toolTip=color==nil ? nil:hint
        needsLayout=true
    }
    override func layout(){
        super.layout()
        let size=min(16,bounds.height-2)
        chip.frame=NSRect(x:floor(bounds.midX-size/2),y:floor(bounds.midY-size/2),width:size,height:size)
        chip.layer?.borderColor=NSColor.labelColor.withAlphaComponent(0.40).cgColor
        if let field=textField{
            let height=field.intrinsicContentSize.height
            let trailing:CGFloat=field.alignment == .right ? 4:1
            field.frame=NSRect(x:1,y:floor(bounds.midY-height/2),width:max(0,bounds.width-1-trailing),height:height)
        }
    }
    static func render(in table:NSTableView,text:String,color:NSColor?,hint:String?,font:NSFont?,alignment:NSTextAlignment = .left)->SwatchCell {
        let id=NSUserInterfaceItemIdentifier("color-value-cell")
        let cell=(table.makeView(withIdentifier:id,owner:nil) as? SwatchCell) ?? SwatchCell()
        cell.identifier=id;cell.show(text,color:color,hint:hint,font:font,alignment:alignment)
        return cell
    }
}
