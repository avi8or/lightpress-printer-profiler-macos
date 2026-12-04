import AppKit

/// A color the person wants a print to match: a name and the CIELAB (D50) values new readings are compared with.
struct WantedColor:Codable,Equatable {
    let name:String,lab:Lab
    /// A measured condition or an explicit declaration accompanying the artist’s Lab values.
    var condition:String?
    var suppliedByArtist:Bool?
    init(name:String,lab:Lab,condition:String?=nil,suppliedByArtist:Bool?=nil) {self.name=name;self.lab=lab;self.condition=condition;self.suppliedByArtist=suppliedByArtist}
    /// A color from what was typed, or the reason it cannot be one.
    init(name:String,l:String,a:String,b:String,condition:String?=nil)throws {
        func number(_ text:String,_ axis:String,_ range:ClosedRange<Double>)throws->Double {
            // A single comma is the decimal mark, whatever the Mac's region: no value in these ranges has thousands to separate.
            let typed=text.trimmingCharacters(in:.whitespaces)
            let plain=typed.filter{$0==","}.count==1 && !typed.contains(".") ? typed.replacingOccurrences(of:",",with:"."):typed
            // Double reads "nan" and "inf" as numbers; neither lies in a range.
            guard let value=Double(plain),range.contains(value) else{
                throw WorkError(String(format:"%@ is a number from %g to %g.",axis,range.lowerBound,range.upperBound))
            }
            return value
        }
        self.init(name:name,lab:Lab(l:try number(l,"L*",0...100),a:try number(a,"a*",-150...150),b:try number(b,"b*",-150...150)),condition:condition)
    }
}

/// The person's wanted colors, kept in the app's preferences so they are there at the next launch.
/// Every change is stored as it is made.
struct WantedColors {
    private(set) var all:[WantedColor]
    private let defaults:UserDefaults
    private static let key="spotRead.wantedColours.v1"
    init(defaults:UserDefaults) {
        self.defaults=defaults
        all=defaults.data(forKey:Self.key).flatMap{try? JSONDecoder().decode([WantedColor].self,from:$0)} ?? []
    }
    /// A name as it is kept: trimmed, and no other color's, since a color is chosen and shown by its name.
    private func kept(_ name:String,replacing old:String?=nil)throws->String {
        let name=name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty else{throw WorkError("Give the color a name.")}
        guard name==old || !all.contains(where:{$0.name==name}) else{throw WorkError("There is already a wanted color named “\(name)”.")}
        return name
    }
    private mutating func store(_ colors:[WantedColor])throws {
        defaults.set(try JSONEncoder().encode(colors),forKey:Self.key);all=colors
    }
    /// Adds a color and returns it as kept.
    @discardableResult mutating func add(_ color:WantedColor)throws->WantedColor {
        let made=WantedColor(name:try kept(color.name),lab:color.lab,condition:color.condition,suppliedByArtist:color.suppliedByArtist)
        try store(all+[made]);return made
    }
    /// Puts a color in the place of the one named `old`, and returns it as kept.
    @discardableResult mutating func replace(_ old:String,with color:WantedColor)throws->WantedColor {
        let made=WantedColor(name:try kept(color.name,replacing:old),lab:color.lab,condition:color.condition,suppliedByArtist:color.suppliedByArtist)
        try store(all.map{$0.name==old ? made:$0});return made
    }
    mutating func delete(_ name:String)throws {try store(all.filter{$0.name != name})}
}

/// The sheet that takes a wanted color's name and values, for a new color or one being changed. An entry
/// that is refused is explained in the sheet, which stays up with what was typed.
final class WantedColorForm {
    let sheet=NSWindow(contentRect:.zero,styleMask:[.titled],backing:.buffered,defer:true)
    let name=NSTextField(string:""),values=["L*","a*","b*"].map{axis in let field=NSTextField(string:"");field.setAccessibilityLabel(axis);return field}
    let supplied=NSTextField(string:"")
    let problem=NSTextField(wrappingLabelWithString:"")
    private(set) lazy var useLatest=WorkButton("Use Latest Reading"){[weak self] in
        guard let self,let latest=self.latest else{return}
        // Four decimals, as readings are exported: past what any instrument repeats.
        for (field,value) in zip(self.values,[latest.lab.l,latest.lab.a,latest.lab.b]) {field.stringValue=String(format:"%.4f",value)}
        self.read=(self.values.map(\.stringValue),latest.condition);self.supplied.stringValue=""
    }
    private(set) lazy var delete=WorkButton("Delete"){[weak self] in self?.askDelete()}
    /// The question put before a color is deleted, while it is up.
    private(set) var deleting:NSAlert?
    private(set) lazy var cancel=WorkButton("Cancel"){[weak self] in self?.close()}
    private(set) lazy var done=WorkButton(""){[weak self] in
        self?.attempt{
            guard let self else{return}
            // Values changed by hand since they were read are typed values, read under no condition.
            let typed=self.values.map(\.stringValue),condition=self.read.flatMap{$0.values==typed ? $0.condition:nil}
            let declaration=self.supplied.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
            var color=try WantedColor(name:self.name.stringValue,l:typed[0],a:typed[1],b:typed[2],condition:declaration.isEmpty ? condition:declaration)
            color.suppliedByArtist=declaration.isEmpty ? nil:true
            try self.submit(color)
        }
    }
    private let latest:(lab:Lab,condition:String)?,submit:(WantedColor)throws->Void,remove:(()throws->Void)?
    /// The values as a reading filled them in, and the condition of that reading.
    private var read:(values:[String],condition:String)?
    private let kept:String
    /// `editing` is the color being changed, which can also be deleted here; without it the sheet adds one.
    /// `latest` is the color last read, when there is one that can become a wanted color.
    init(editing:WantedColor?=nil,latest:(lab:Lab,condition:String)?,submit:@escaping(WantedColor)throws->Void,remove:(()throws->Void)?=nil) {
        self.latest=latest;self.submit=submit;self.remove=remove;kept=editing?.name ?? ""
        let heading=label(editing.map{"Edit “\($0.name)”"} ?? "Add a wanted color",13,.semibold)
        name.stringValue=editing?.name ?? "";name.placeholderString="Name";name.setAccessibilityLabel("Name")
        // Written in full, so a color saved unchanged keeps the values it had.
        if let lab=editing?.lab {for (field,value) in zip(values,[lab.l,lab.a,lab.b]) {field.stringValue="\(value)"}}
        supplied.placeholderString="Optional";supplied.setAccessibilityLabel("Condition supplied by artist")
        if let condition=editing?.condition {
            if editing?.suppliedByArtist==true {supplied.stringValue=condition}else{read=(values.map(\.stringValue),condition)}
        }
        func row(_ title:String,_ field:NSTextField,_ width:CGFloat)->NSStackView {
            field.widthAnchor.constraint(equalToConstant:width).isActive=true
            return workStack([label(title,13),field])
        }
        useLatest.isEnabled=latest != nil;useLatest.toolTip="Fills in the color last read: for an averaged sample, its average"
        let figures=workStack(zip(["L*","a*","b*"],values).map{row($0,$1,84)}+[useLatest]);figures.spacing=12
        problem.textColor = .systemRed;problem.isHidden=true;problem.setAccessibilityLabel("Problem with this entry")
        done.title=editing==nil ? "Add":"Save";done.keyEquivalent="\r";cancel.keyEquivalent="\u{1b}"
        delete.hasDestructiveAction=true;delete.isHidden=editing==nil
        let spacer=NSView();spacer.setContentHuggingPriority(.init(1),for:.horizontal)
        let buttons=workStack([delete,spacer,cancel,done]),form=workStack([heading,row("Name",name,300),figures,row("Condition supplied by artist",supplied,180),problem,buttons],vertical:true)
        buttons.detachesHiddenViews=true
        form.detachesHiddenViews=true;form.spacing=12;form.edgeInsets = .init(top:18,left:20,bottom:16,right:20)
        for wide in [problem,buttons] as [NSView] {wide.widthAnchor.constraint(equalTo:form.widthAnchor,constant:-40).isActive=true}
        figures.widthAnchor.constraint(lessThanOrEqualTo:form.widthAnchor,constant:-40).isActive=true
        sheet.isReleasedWhenClosed=false;sheet.contentView=form;sheet.initialFirstResponder=name;sheet.setContentSize(form.fittingSize)
    }
    private func askDelete() {
        let alert=NSAlert();alert.messageText="Delete “\(kept)”?"
        alert.informativeText="Readings already compared with it stay on the page."
        alert.addButton(withTitle:"Cancel");alert.addButton(withTitle:"Delete").hasDestructiveAction=true
        deleting=alert
        alert.beginSheetModal(for:sheet){[weak self] answer in
            self?.deleting=nil
            if answer == .alertSecondButtonReturn {self?.attempt{try self?.remove?()}}
        }
    }
    private func attempt(_ change:()throws->Void) {
        do{try change();close()}
        catch{
            problem.stringValue=error.localizedDescription;problem.isHidden=false
            if let form=sheet.contentView {sheet.setContentSize(form.fittingSize)}
        }
    }
    func close() {sheet.sheetParent?.endSheet(sheet)}
}
