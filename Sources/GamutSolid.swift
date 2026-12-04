import AppKit
import SwiftUI
import RealityKit

/// A profile's gamut boundary in CIELAB, as sheets of points that tile its surface.
struct GamutMesh {
    /// A grid of points, row by row. Neighbours in the grid are neighbours on the surface, so a picture with one
    /// pixel per point can color the sheet without colors from elsewhere bleeding in.
    struct Sheet {
        let columns:Int,points:[Lab]
        var rows:Int {points.count/columns}
    }
    let sheets:[Sheet]
    var points:[Lab] {sheets.flatMap(\.points)}
    var triangles:[UInt32] {
        var found=[UInt32](),base=0
        for sheet in sheets {
            for row in 0..<sheet.rows-1 {for column in 0..<sheet.columns-1 {
                let corner=base+row*sheet.columns+column
                found += [corner,corner+1,corner+sheet.columns+1,corner,corner+sheet.columns+1,corner+sheet.columns].map(UInt32.init)
            }}
            base+=sheet.points.count
        }
        return found
    }
    /// Nil when the samples enclose no volume, as for a grayscale profile.
    init?(_ samples:GamutSamples){
        if samples.channels==3 {
            // The gamut boundary of a three-channel device is exactly the six faces of its device cube.
            let side=samples.side,strides=[1,side,side*side]
            sheets=(0..<3).flatMap{axis in [0,side-1].map{fixed in
                let u=strides[(axis+1)%3],v=strides[(axis+2)%3]
                return Sheet(columns:side,points:(0..<side*side).map{samples.grid[fixed*strides[axis]+($0%side)*u+($0/side)*v]})
            }}
            return
        }
        // Other devices have no simple boundary in device space, so stack the convex outline of each lightness level.
        let around=48
        var rings=[[Lab]](),middles=[Lab]()
        for level in stride(from:1.0,through:99,by:2) {
            let outline=samples.slice(level)
            guard outline.count>2 else{continue}
            let cx=outline.map(\.x).reduce(0,+)/Double(outline.count),cy=outline.map(\.y).reduce(0,+)/Double(outline.count)
            // The first point is repeated at the end so the sheet closes on itself.
            rings.append((0...around).map{step in
                let angle=2*Double.pi*Double(step%around)/Double(around),dx=cos(angle),dy=sin(angle)
                let reach=GamutCoverage.reach(outline,from:NSPoint(x:cx,y:cy),dx:dx,dy:dy)
                return Lab(l:level,a:cx+reach*dx,b:cy+reach*dy)
            })
            middles.append(Lab(l:level,a:cx,b:cy))
        }
        guard rings.count>1 else{return nil}
        // A row of the end ring's middle point closes the dark end and the light end.
        let closed=[[Lab](repeating:middles[0],count:around+1)]+rings+[[Lab](repeating:middles[middles.count-1],count:around+1)]
        sheets=[Sheet(columns:around+1,points:closed.flatMap{$0})]
    }
    /// Each point's own color as a screen with this color space can show it, four bytes a point. Colors the
    /// space cannot hold are clipped to it, so they are painted as its nearest edge.
    static func paint(_ points:[Lab],in space:NSColorSpace)->[UInt8] {
        points.flatMap{point->[UInt8] in
            guard let colour=TableColorSpace.lab(.d50).color([point.l,point.a,point.b])?.usingColorSpace(space),colour.numberOfComponents==4 else{return [128,128,128,255]}
            return [colour.redComponent,colour.greenComponent,colour.blueComponent].map{UInt8((min(1,max(0,$0))*255).rounded())}+[255]
        }
    }
}

/// How one profile's solid is drawn.
struct SolidLook:Equatable {
    enum Style:Int,CaseIterable {
        case solid,wireframe,both
        var title:String {["Solid","Wireframe","Both"][rawValue]}
    }
    var style=Style.solid
    var opacity=1.0
    /// Its own colors, one color with shading, or how far each part falls short of or exceeds the reference space.
    enum Paint:Equatable {case own,single(NSColor),difference}
    var paint=Paint.own
}

/// Gamut solids in one RealityKit scene that the pointer can orbit. L* runs up; a* runs right; b* runs away from the first view.
final class GamutSolid {
    let view:NSView
    private let root=Entity()
    private var solids=[(fill:ModelEntity,wire:ModelEntity,colours:TextureResource,difference:TextureResource?)]()
    var count:Int {solids.count}
    /// See-through parts share one drawing order. Left to RealityKit they are ordered by distance, and solids that
    /// share a middle swap places as the view turns, so one would vanish behind another.
    private static let order=ModelSortGroup(depthPass:nil)
    /// Whether a part at this opacity is blended over what is behind it. A fully opaque part is not: blended parts
    /// skip the depth test against each other, so a solid's far side could be drawn over its near side.
    static func seeThrough(_ opacity:Double)->Bool {opacity<1}
    init(){
        let root=self.root
        let host=NSHostingView(rootView:RealityView{content in
            content.add(root);content.cameraTarget=root
        }.realityViewCameraControls(.orbit))
        // Left on, the hosting view sizes itself from SwiftUI and collapses the canvas it is placed in.
        host.sizingOptions=[]
        view=host
        var grey=UnlitMaterial(color:.gray);grey.blending = .transparent(opacity:0.6)
        // The neutral axis from L* 0 to 100, then the a* and b* axes through L* 50, each ±100.
        for size:SIMD3<Float> in [[0.004,1,0.004],[2,0.004,0.004],[0.004,0.004,2]] {
            let axis=ModelEntity(mesh:.generateBox(size:size),materials:[grey])
            axis.components.set(ModelSortGroupComponent(group:Self.order,order:-1));root.addChild(axis)
        }
        // One light from above the viewer's shoulder, so a solid drawn in a single color shows its form.
        let light=DirectionalLight();light.light.intensity=1000
        light.look(at:.zero,from:[1.5,2.5,3],relativeTo:nil);root.addChild(light)
    }
    /// Replaces the solids shown, keeping the camera where the viewer left it.
    /// `screen` is the color space of the display the solids are seen on; true colors are painted in it.
    /// `excess` gives, for a solid compared with the reference space, each point's distance beyond that space.
    func show(_ meshes:[GamutMesh],colors:[NSColor],looks:[SolidLook],screen:NSColorSpace = .sRGB,excess:[[Double]?]=[])throws {
        for old in solids {old.fill.removeFromParent();old.wire.removeFromParent()}
        solids=[]
        for (index,mesh) in meshes.enumerated() {
            let resource=try Self.resource(mesh)
            // A display that is not RGB cannot take these pixels, so it gets sRGB ones.
            let space=screen.colorSpaceModel == .rgb && screen.cgColorSpace != nil ? screen:NSColorSpace.sRGB
            let beyond=excess.indices.contains(index) ? excess[index]:nil
            let pair=(fill:ModelEntity(mesh:resource),wire:ModelEntity(mesh:resource),
                      colours:try Self.picture(mesh,GamutMesh.paint(mesh.points,in:space),in:space),
                      difference:try beyond.map{try Self.picture(mesh,$0.flatMap(GamutCoverage.heat),in:.sRGB)})
            pair.fill.components.set(ModelSortGroupComponent(group:Self.order,order:Int32(index)))
            pair.wire.components.set(ModelSortGroupComponent(group:Self.order,order:Int32(meshes.count+index)))
            root.addChild(pair.fill);root.addChild(pair.wire);solids.append(pair)
            apply(looks[index],color:colors[index],to:index)
        }
    }
    private static func resource(_ mesh:GamutMesh)throws->MeshResource {
        var shape=MeshDescriptor()
        let places=mesh.points.map{SIMD3(Float($0.a),Float($0.l-50),Float(-$0.b))/100},triangles=mesh.triangles
        shape.positions=MeshBuffers.Positions(places)
        shape.normals=MeshBuffers.Normals(normals(places,triangles))
        shape.textureCoordinates=MeshBuffers.TextureCoordinates(pictureCoordinates(mesh))
        shape.primitives = .triangles(triangles)
        return try MeshResource.generate(from:[shape])
    }
    /// The picture has one pixel per point: each sheet's rows in turn, under the last sheet's.
    private static func pictureSize(_ mesh:GamutMesh)->(width:Int,height:Int) {
        (mesh.sheets.map(\.columns).max() ?? 1,mesh.sheets.map(\.rows).reduce(0,+))
    }
    /// Where each point's pixel sits, aimed at the pixel's middle so neighbouring points blend only with each other.
    static func pictureCoordinates(_ mesh:GamutMesh)->[SIMD2<Float>] {
        let size=pictureSize(mesh)
        var found=[SIMD2<Float>](),top=0
        for sheet in mesh.sheets {
            for index in sheet.points.indices {
                let column=index%sheet.columns,row=top+index/sheet.columns
                found.append([(Float(column)+0.5)/Float(size.width),1-(Float(row)+0.5)/Float(size.height)])
            }
            top+=sheet.rows
        }
        return found
    }
    private static func picture(_ mesh:GamutMesh,_ colours:[UInt8],in space:NSColorSpace)throws->TextureResource {
        let size=pictureSize(mesh)
        var bytes=[UInt8](repeating:255,count:size.width*size.height*4)
        var top=0,next=0
        for sheet in mesh.sheets {
            for index in sheet.points.indices {
                let at=((top+index/sheet.columns)*size.width+index%sheet.columns)*4
                bytes.replaceSubrange(at..<at+4,with:colours[next..<next+4]);next+=4
            }
            top+=sheet.rows
        }
        guard let image=CGImage(width:size.width,height:size.height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:size.width*4,
                                space:space.cgColorSpace!,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),
                                provider:CGDataProvider(data:Data(bytes) as CFData)!,decode:nil,shouldInterpolate:false,intent:.defaultIntent)
        else{throw WorkError("Cannot color this gamut.")}
        // Smaller copies of the picture would average unrelated sheets together.
        return try TextureResource(image:image,options:.init(semantic:.color,mipmapsMode:.none))
    }
    /// Outward normals. Triangles from different faces wind both ways, so each is turned to face away from the solid's middle.
    static func normals(_ places:[SIMD3<Float>],_ triangles:[UInt32])->[SIMD3<Float>] {
        let middle=places.reduce(SIMD3<Float>(),+)/Float(max(1,places.count))
        var sums=[SIMD3<Float>](repeating:.zero,count:places.count)
        for start in stride(from:0,to:triangles.count,by:3) {
            let corners=(0..<3).map{Int(triangles[start+$0])},a=places[corners[0]]
            var facing=simd_cross(places[corners[1]]-a,places[corners[2]]-a)
            if simd_dot(facing,a-middle)<0 {facing = -facing}
            for corner in corners {sums[corner]+=facing}
        }
        return sums.map{simd_length($0)>0 ? simd_normalize($0):[0,1,0]}
    }
    /// What a part of a solid is drawn with.
    enum Ink:Equatable {case own,difference,flat(NSColor)}
    /// What the look asks of each part. `color` identifies the profile in the list.
    static func parts(_ look:SolidLook,color:NSColor)->(fill:Ink,wire:Ink,wireOpacity:Double) {
        let fill:Ink
        switch look.paint {
        case .own:fill = .own
        case .difference:fill = .difference
        case .single(let chosen):fill = .flat(chosen)
        }
        // Over a painted surface a wireframe painted the same way would vanish, so it takes the list color.
        let wire:Ink
        if case .flat=fill {wire=fill}else{wire=look.style == .both ? .flat(color):fill}
        // Alone, the wireframe is all there is to fade; over a surface it stays crisp while the surface fades.
        return (fill,wire,look.style == .wireframe ? look.opacity:1)
    }
    func apply(_ look:SolidLook,color:NSColor,to index:Int){
        guard solids.indices.contains(index) else{return}
        let solid=solids[index],parts=Self.parts(look,color:color)
        func material(_ ink:Ink,opacity:Double,lines:Bool)->any RealityKit.Material {
            // A solid with no reference to differ from keeps its own colors.
            let picture=ink == .difference ? solid.difference ?? solid.colours:solid.colours
            if case .flat(let chosen)=ink,!lines {
                var surface=PhysicallyBasedMaterial();surface.faceCulling = .none
                surface.baseColor = .init(tint:chosen);surface.roughness=0.9
                if Self.seeThrough(opacity) {surface.blending = .transparent(opacity:.init(floatLiteral:Float(opacity)))}
                return surface
            }
            // Unlit, so each color reaches the screen as measured instead of darkened by the light.
            var surface=UnlitMaterial();surface.faceCulling = .none
            if case .flat(let chosen)=ink {surface.color = .init(tint:chosen)}else{surface.color = .init(tint:.white,texture:.init(picture))}
            if lines {surface.triangleFillMode = .lines}
            if Self.seeThrough(opacity) {surface.blending = .transparent(opacity:.init(floatLiteral:Float(opacity)))}
            return surface
        }
        solid.fill.model?.materials=[material(parts.fill,opacity:look.opacity,lines:false)]
        solid.wire.model?.materials=[material(parts.wire,opacity:parts.wireOpacity,lines:true)]
        solid.fill.isEnabled=look.style != .wireframe;solid.wire.isEnabled=look.style != .solid
    }
}
