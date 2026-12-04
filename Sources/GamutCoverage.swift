import AppKit

/// Gamut size and overlap, measured from the convex outline of each lightness level: the same outlines the Gamut
/// view draws. A level with a dented outline is counted as if the dent were filled.
enum GamutCoverage {
    /// One outline per unit of L*, taken at the middle of each unit.
    static let levels=Array(stride(from:0.5,to:100,by:1))
    static func outlines(_ samples:GamutSamples)->[[NSPoint]] {levels.map(samples.slice)}
    private static func twiceSigned(_ outline:[NSPoint])->Double {
        outline.indices.reduce(0){sum,i in
            let p=outline[i],q=outline[(i+1)%outline.count]
            return sum+Double(p.x*q.y-q.x*p.y)
        }
    }
    static func area(_ outline:[NSPoint])->Double {outline.count>2 ? abs(twiceSigned(outline))/2:0}
    /// The part of one convex outline that lies inside another.
    static func clip(_ subject:[NSPoint],to frame:[NSPoint])->[NSPoint] {
        guard subject.count>2,frame.count>2 else{return []}
        let edges=twiceSigned(frame)<0 ? Array(frame.reversed()):frame
        var kept=subject
        for i in edges.indices {
            let a=edges[i],b=edges[(i+1)%edges.count],input=kept
            kept=[]
            func side(_ p:NSPoint)->Double {Double((b.x-a.x)*(p.y-a.y)-(b.y-a.y)*(p.x-a.x))}
            for j in input.indices {
                let p=input[j],q=input[(j+1)%input.count],sp=side(p),sq=side(q)
                if sp>=0 {kept.append(p)}
                if (sp>=0) != (sq>=0) {
                    let t=sp/(sp-sq)
                    kept.append(NSPoint(x:Double(p.x)+t*Double(q.x-p.x),y:Double(p.y)+t*Double(q.y-p.y)))
                }
            }
            if kept.count<3 {return []}
        }
        return kept
    }
    /// In cubic CIELAB units: each level's area times its one unit of L*.
    static func volume(_ outlines:[[NSPoint]])->Double {outlines.map(area).reduce(0,+)}
    static func shared(_ a:[[NSPoint]],_ b:[[NSPoint]])->Double {zip(a,b).map{area(clip($0,to:$1))}.reduce(0,+)}
    /// How far along a direction from `centre` an outline reaches.
    static func reach(_ outline:[NSPoint],from centre:NSPoint,dx:Double,dy:Double)->Double {
        var reach=0.0
        for i in outline.indices {
            let p=outline[i],q=outline[(i+1)%outline.count]
            let ex=Double(q.x-p.x),ey=Double(q.y-p.y),cross=dx*ey-dy*ex
            guard abs(cross)>1e-12 else{continue}
            let px=Double(p.x-centre.x),py=Double(p.y-centre.y)
            let along=(px*ey-py*ex)/cross,across=(px*dy-py*dx)/cross
            if along>0,across>=0,across<=1 {reach=max(reach,along)}
        }
        return reach
    }
    /// A point's distance to an outline's edge, and whether the point is inside it.
    private static func gap(_ a:Double,_ b:Double,_ outline:[NSPoint])->(distance:Double,inside:Bool) {
        var nearest=Double.infinity,positive=0,negative=0
        for i in outline.indices {
            let p=outline[i],q=outline[(i+1)%outline.count]
            let ex=Double(q.x-p.x),ey=Double(q.y-p.y),px=a-Double(p.x),py=b-Double(p.y)
            let cross=ex*py-ey*px
            if cross>0 {positive+=1}else if cross<0 {negative+=1}
            let length=ex*ex+ey*ey,t=length>0 ? min(1,max(0,(px*ex+py*ey)/length)):0
            nearest=min(nearest,hypot(px-t*ex,py-t*ey))
        }
        return (nearest,positive==0 || negative==0)
    }
    /// How far a color lies beyond a gamut's surface, in CIELAB units: positive outside it, negative inside.
    /// The distance runs across lightness levels too, so the flat top and bottom of a gamut are not read as shortfall.
    static func excess(_ point:Lab,over frame:[[NSPoint]])->Double {
        let own=min(levels.count-1,max(0,Int(point.l)))
        let inside=frame[own].count>2 && gap(point.a,point.b,frame[own]).inside
        var nearest=Double.infinity
        for (index,outline) in frame.enumerated() where outline.count>2 {
            let rise=abs(point.l-levels[index]),here=gap(point.a,point.b,outline)
            // A level where the color is on the other side of the outline means the surface is crossed on the way
            // there, so the rise alone is as far as it can be.
            nearest=min(nearest,here.inside==inside ? hypot(rise,here.distance):rise)
        }
        return nearest.isFinite ? (inside ? -nearest:nearest):hypot(point.a,point.b)
    }
    static func difference(_ points:[Lab],of subject:[[NSPoint]],against reference:[[NSPoint]])->[Double] {
        if subject==reference {return Array(repeating:0,count:points.count)}
        return points.map{excess($0,over:reference)-excess($0,over:subject)}
    }
    /// Shortfall in orange, excess in blue, a match in pale gray; 20 units either way is full strength.
    static func heat(_ excess:Double)->[UInt8] {
        let strength=min(1,abs(excess)/20),grey=[0.82,0.82,0.82]
        let end=excess<0 ? [0.93,0.36,0.10]:[0.15,0.45,0.95]
        return (0..<3).map{UInt8(((grey[$0]+(end[$0]-grey[$0])*strength)*255).rounded())}+[255]
    }
}
