import CoreGraphics
import Foundation
import ImageIO

/// Local-only reference for one physical board. The image is a tight board crop, not a recording.
struct BoardReferenceDescriptor: Codable {
    let source: [Int]   // full image width, height
    let crop: [Int]     // x, y, width, height in the full source
    let anchors: [BoardPoint]
    let diameterMM: Double
}
enum BoardAutoCalibration {
    struct Result {
        let calibration: BoardCalibration
        let agreement: Double
    }
    struct Raster {
        let w,h:Int
        let pixels:[UInt8]
        init?(_ cg:CGImage, width:Int) {
            guard cg.width>0,cg.height>0,width>1 else { return nil }
            w=width;h=max(2,Int((Double(cg.height)*Double(width)/Double(cg.width)).rounded()))
            let ww=w,hh=h
            var bytes=[UInt8](repeating:0,count:ww*hh)
            let ok=bytes.withUnsafeMutableBytes { p -> Bool in
                guard let ctx=CGContext(data:p.baseAddress,width:ww,height:hh,bitsPerComponent:8,bytesPerRow:ww,
                   space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else { return false }
                ctx.interpolationQuality = .medium
                ctx.draw(cg,in:CGRect(x:0,y:0,width:ww,height:hh))
                return true
            }
            guard ok else { return nil };pixels=bytes
        }
        func value(_ x:Double,_ y:Double)->Double? {
            let xi=Int(x.rounded()),yi=Int(y.rounded())
            guard xi>=0,yi>=0,xi<w,yi<h else { return nil }
            return Double(pixels[yi*w+xi])
        }
    }
    struct Probe {
        let dx,dy,v:Double
    }
    static var directory: URL { LabBuildScope.applicationSupportDirectory
        .appendingPathComponent("PoseTrack",isDirectory:true)
        .appendingPathComponent("BoardReference",isDirectory:true) }

    static func load(_ input:CGImage, directory:URL=directory) throws -> Result {
        let d=try JSONDecoder().decode(BoardReferenceDescriptor.self,
            from:Data(contentsOf:directory.appendingPathComponent("board.json")))
        guard let src=CGImageSourceCreateWithURL(directory.appendingPathComponent("board.png") as CFURL,nil),
              let crop=CGImageSourceCreateImageAtIndex(src,0,nil) else {
            throw BoardError.calibration("盤面のローカル基準画像がありません。")
        }
        return try locate(input,reference:crop,descriptor:d)
    }

    static func locate(_ input:CGImage, reference:CGImage, descriptor d:BoardReferenceDescriptor) throws -> Result {
        let missing=BoardError.calibration("盤面を確かめられませんでした。盤面全体が映るようにして、再検出してください。")
        guard d.source.count==2,d.crop.count==4,d.source.allSatisfy({(240...8000).contains($0)}),
              d.crop[0]>=0,d.crop[1]>=0,d.crop[2]==reference.width,d.crop[3]==reference.height,
              d.crop[2]>=100,d.crop[3]>=100,d.crop[0]+d.crop[2]<=d.source[0],d.crop[1]+d.crop[3]<=d.source[1],
              input.width>=640,input.height>=360,
              abs(Double(input.width)/Double(input.height)-Double(d.source[0])/Double(d.source[1]))<0.10,
              let target=Raster(input,width:960),
              let template=Raster(reference,width:Int(Double(d.crop[2])*960/Double(d.source[0]))) else { throw missing }
        let prior=try BoardCalibration(points:d.anchors,diameterMM:d.diameterMM)
        let refScaleX=Double(template.w)/Double(d.crop[2]),refScaleY=Double(template.h)/Double(d.crop[3])
        let workScaleX=Double(target.w)/Double(d.source[0]),workScaleY=Double(target.h)/Double(d.source[1])
        func templatePoint(_ p:BoardPoint)->BoardPoint {
            .init(x:(p.x*Double(d.source[0])-Double(d.crop[0]))*refScaleX,
                  y:(p.y*Double(d.source[1])-Double(d.crop[1]))*refScaleY)
        }
        let ctr=templatePoint(d.anchors[4])
        let start=(d.anchors[4].x*Double(target.w),d.anchors[4].y*Double(target.h))
        var all=[Probe]()
        for y in stride(from:4,to:template.h-4,by:6) {
            for x in stride(from:4,to:template.w-4,by:6) {
                let normal=BoardPoint(x:(Double(x)/refScaleX+Double(d.crop[0]))/Double(d.source[0]),
                                      y:(Double(y)/refScaleY+Double(d.crop[1]))/Double(d.source[1]))
                guard let board=prior.map.transform(normal),board.radius<1.10 else { continue }
                all.append(.init(dx:Double(x)-ctr.x,dy:Double(y)-ctr.y,v:Double(template.pixels[y*template.w+x])))
            }
        }
        guard all.count>=100 else {throw missing}
        let sx=workScaleX/refScaleX,sy=workScaleY/refScaleY
        struct Fit {
            var m,x,y,s,angle,stretch:Double
        }
        func score(_ probes:[Probe],_ x:Double,_ y:Double,_ scale:Double,_ angle:Double=0,_ stretch:Double=1)->Double {
            let u=cos(angle)*scale,v=sin(angle)*scale
            var n=0.0,a=0.0,b=0.0,aa=0.0,bb=0.0,ab=0.0
            for p in probes {
                let dx=p.dx*sx,dy=p.dy*sy*stretch
                guard let t=target.value(x+dx*u-dy*v,y+dx*v+dy*u) else { return -1 }
                n+=1;a+=p.v;b+=t;aa+=p.v*p.v;bb+=t*t;ab+=p.v*t
            }
            let den=(aa-a*a/n)*(bb-b*b/n)
            guard den>n*n*64 else { return -1 }
            return (ab-a*b/n)/sqrt(den)
        }
        func displaced(_ dx:Double,_ dy:Double,_ f:Fit)->(Double,Double) {
            let x=dx*sx,y=dy*sy*f.stretch
            let u=cos(f.angle)*f.s,v=sin(f.angle)*f.s
            return (f.x+x*u-y*v,f.y+x*v+y*u)
        }
        var best=Fit(m:-1,x:start.0,y:start.1,s:1,angle:0,stretch:1)
        func consider(_ x:Double,_ y:Double,_ s:Double,_ a:Double=0,_ stretch:Double=1) {
            let m=score(all,x,y,s,a,stretch)
            if m>best.m {best = .init(m:m,x:x,y:y,s:s,angle:a,stretch:stretch)}
        }
        for s in [0.82,0.90,1.0,1.10,1.18] {
            for y in stride(from:-54,through:54,by:6) {for x in stride(from:-72,through:72,by:6) {
                consider(start.0+Double(x),start.1+Double(y),s)
            }}
        }
        // A modest sideways shift of the webcam can put the bull just beyond the
        // normal search, even with the full board visible. Search the surrounding
        // motion-only band before paying for a rotated fit. All local landmark
        // and independent bull/ring checks below remain unchanged.
        if best.m<0.77 {
            for s in [0.82,0.90,1.0,1.10,1.18] {
                for y in stride(from:-66,through:66,by:6) {
                    for x in stride(from:-108,through:108,by:6) where abs(x)>72 || abs(y)>54 {
                        consider(start.0+Double(x),start.1+Double(y),s)
                    }
                }
            }
        }
        if best.m<0.77 {
            for a in [-0.21,-0.14,-0.07,0.07,0.14,0.21] {
                for s in [0.78,0.85,0.92,1.0,1.09,1.18] {
                    for y in stride(from:-56,through:72,by:7) {for x in stride(from:-77,through:84,by:7) {
                        consider(start.0+Double(x),start.1+Double(y),s,a)
                    }}
                }
            }
        }
        let coarse=best
        for stretch in [0.92,0.97,1.0,1.03,1.08] {
            for ds in [-0.04,-0.02,0,0.02,0.04] {for da in [-0.035,0,0.035] {
                for y in -4...4 {for x in -4...4 {
                    consider(coarse.x+Double(x),coarse.y+Double(y),coarse.s+ds,coarse.angle+da,stretch)
                }}
            }}
        }
        let refined=best
        for y in -2...2 {for x in -2...2 {for da in [-0.02,0,0.02] {
            consider(refined.x+Double(x),refined.y+Double(y),refined.s,refined.angle+da,refined.stretch)
        }}}
        guard best.m>=0.68 else {throw missing}
        func patch(_ p:BoardPoint, radius:Int=11)->[Probe] {
            let c=templatePoint(p)
            return stride(from:-radius,through:radius,by:2).flatMap { dy in
                stride(from:-radius,through:radius,by:2).compactMap { dx in
                    template.value(c.x+Double(dx),c.y+Double(dy)).map { .init(dx:Double(dx),dy:Double(dy),v:$0) }
                }
            }
        }
        var matched=[BoardPoint]()
        for p in d.anchors.prefix(4) {
            let c=templatePoint(p), probes=patch(p)
            guard probes.count>=70 else {throw missing}
            let (x,y)=displaced(c.x-ctr.x,c.y-ctr.y,best)
            var local=(-1.0,x,y,Double.infinity)
            for dy in -7...7 {for dx in -7...7 {
                let s=score(probes,x+Double(dx),y+Double(dy),best.s,best.angle,best.stretch)
                let shift=hypot(Double(dx),Double(dy))
                if s>local.0 || (s==local.0 && shift<local.3) { local=(s,x+Double(dx),y+Double(dy),shift) }
            }}
            guard local.0>=0.76 else {throw missing}
            matched.append(.init(x:local.1/Double(target.w),y:local.2/Double(target.h)))
        }
        let newMap=try BoardHomography(matched)
        var allPoints=d.anchors.compactMap { prior.map.transform($0).flatMap(newMap.sourcePoint) }
        guard allPoints.count==10 else { throw missing }
        // Test independent edge/number regions and bull, not the four fitted landmarks.
        let checkAngles=(0..<8).map { Double($0)*Double.pi/4+Double.pi/8 }
        let checks=[d.anchors[4]] + checkAngles.compactMap {
            prior.map.sourcePoint(.init(x:sin($0)*0.87,y:-cos($0)*0.87))
        }
        let agreements=checks.enumerated().compactMap { i,p -> Double? in
            guard let q=prior.map.transform(p).flatMap(newMap.sourcePoint) else {return nil}
            let x=q.x*Double(target.w),y=q.y*Double(target.h)
            let probes=patch(p)
            if i==0 {
                var candidate=(-1.0,x,y)
                for dy in [-2.0,-1,0,1,2] {for dx in [-2.0,-1,0,1,2] where hypot(dx,dy)<=2.1 {
                    let m=score(probes,x+dx,y+dy,best.s,best.angle,best.stretch)
                    if m>candidate.0 {candidate=(m,x+dx,y+dy)}
                }}
                allPoints[4] = .init(x:candidate.1/Double(target.w),y:candidate.2/Double(target.h))
                return candidate.0
            }
            return score(probes,x,y,best.s,best.angle,best.stretch)
        }
        guard agreements.count==9,agreements[0]>=0.76,agreements.filter({$0>=0.70}).count>=7 else {throw missing}
        let c=try BoardCalibration(points:allPoints,diameterMM:d.diameterMM)
        return .init(calibration:c,agreement:agreements.reduce(0,+)/Double(agreements.count))
    }
}
