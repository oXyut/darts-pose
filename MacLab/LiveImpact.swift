import Foundation
import CoreGraphics

struct LiveImpactConfig: Sendable {
    let width:Int, height:Int
    let crop:CGRect
    let w:Int, h:Int
    let board:[Bool]
    init?(_ setup:BoardSetupSnapshot,tipMode:Bool=false) {
        width=setup.frameWidth;height=setup.frameHeight
        let marks=setup.calibration.landmarks.prefix(4)
        guard marks.count==4, width>0, height>0 else { return nil }
        let dw=Double(setup.frameWidth),dh=Double(setup.frameHeight)
        let xs=marks.map { $0.x*dw }, ys=marks.map { $0.y*dh }
        let pad=tipMode ? 14 : 20
        let x=max(0,Int(xs.min()!)-pad)/2*2,y=max(0,Int(ys.min()!)-pad)/2*2
        let x1=min(width,Int(xs.max()!)+pad)/2*2,y1=min(height,Int(ys.max()!)+pad)/2*2
        let cropW=x1-x,cropH=y1-y
        guard (40...1000).contains(cropW),(40...1000).contains(cropH) else { return nil }
        crop=CGRect(x:x,y:y,width:cropW,height:cropH)
        let ww=tipMode ? cropW : 300
        let hh=tipMode ? cropH : max(50,min(340,Int((300*Double(cropH)/Double(cropW)).rounded())))
        w=ww;h=hh
        let map=setup.calibration.map
        let cw=Double(width),ch=Double(height)
        board=(0..<ww*hh).map { i in
            let p=BoardPoint(x:(Double(x)+(Double(i%ww)+0.5)*Double(cropW)/Double(ww))/cw,
                             y:(Double(y)+(Double(i/ww)+0.5)*Double(cropH)/Double(hh))/ch)
            return (map.transform(p)?.radius ?? 2)<1
        }
        guard board.count(where: { $0 })>=150 else { return nil }
    }
    func point(_ x:Int,_ y:Int)->BoardPoint {
        .init(x:(crop.minX+(Double(x)+0.5)*crop.width/Double(w))/Double(width),
              y:(crop.minY+(Double(y)+0.5)*crop.height/Double(h))/Double(height))
    }
    func capture(_ image:CGImage,at t:Double)->ImpactSlice? {
        guard image.width==width,image.height==height,
              let part=image.cropping(to:crop) else { return nil }
        return Self.captureCropped(part,w:w,h:h,at:t)
    }
    static func captureCropped(_ image:CGImage,w:Int,h:Int,at t:Double)->ImpactSlice? {
        guard let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:4*w,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue),
              let buffer=ctx.data else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        let bytes=Array(UnsafeBufferPointer(start:buffer.bindMemory(to:UInt8.self,capacity:w*h*4),count:w*h*4))
        let y=(0..<w*h).map { i in UInt8((54*Int(bytes[i*4])+183*Int(bytes[i*4+1])+19*Int(bytes[i*4+2]))/256) }
        return ImpactSlice(t:t,pixels:bytes,gray:y)
    }
}
struct ImpactSlice: Sendable {
    let t:Double
    let pixels:[UInt8]
    let gray:[UInt8]
}

enum LiveImpactEstimator {
    static let wait=1.72
    static let tolerance=0.8
    static let retention=4.0
    struct Candidate {
        let point:BoardPoint
        let motionAt:Double
    }

    static func motion(_ input:[ImpactSlice],scoreAt:Double,config:LiveImpactConfig)->Double? {
        guard let first=input.first?.t,let last=input.last?.t,last>=scoreAt+1.60,first<=scoreAt-1.25 else { return nil }
        guard zip(input,input.dropFirst()).allSatisfy({ (0.0...0.14).contains($1.t-$0.t) }) else { return nil }
        let fps=16.0, origin=floor(first*fps)/fps
        var frames=[ImpactSlice](), cursor=0
        for tick in Int(ceil(first*fps))...Int(floor(last*fps)) {
            let t=origin+Double(tick-Int(origin*fps))/fps
            while cursor+1<input.count && input[cursor+1].t<=t { cursor += 1 }
            if abs(input[cursor].t-t)<=0.105 { frames.append(.init(t:t,pixels:input[cursor].pixels,gray:input[cursor].gray)) }
            else { return nil }
        }
        guard frames.count>28 else { return nil }
        let ids=config.board.indices.filter{config.board[$0]}, w=config.w, h=config.h
        var scored=[(Int,Int)]()
        var before=[UInt8](repeating:0,count:ids.count)
        var after=before, stable=before
        var changes=[Bool](repeating:false,count:ids.count)
        // Five-frame medians at 16 Hz; candidates must still exist later.
        func grayMedian(at k:Int,into row:inout [UInt8]) {
            let a=frames[k].gray,b=frames[k+1].gray,c=frames[k+2].gray,d=frames[k+3].gray,e=frames[k+4].gray
            for (j,i) in ids.enumerated() { row[j]=median5(a[i],b[i],c[i],d[i],e[i]) }
        }
        for k in 8..<(frames.count-16) where abs(frames[k].t-scoreAt)<=tolerance {
            grayMedian(at:k-8,into:&before);grayMedian(at:k+3,into:&after)
            var histogram=[Int](repeating:0,count:511)
            for j in ids.indices { histogram[Int(after[j])-Int(before[j])+255]+=1 }
            let offset=midpoint(histogram,total:ids.count)-255
            var area=0,x0=w,x1=0,y0=h,y1=0
            for (j,i) in ids.enumerated() {
                let yes=abs(Int(after[j])-Int(before[j])-offset)>24
                changes[j]=yes
                if yes { area+=1;let x=i%w,y=i/w;x0=min(x0,x);x1=max(x1,x);y0=min(y0,y);y1=max(y1,y) }
            }
            guard area>=max(9,Int(0.002*Double(ids.count))),area<=Int(0.055*Double(ids.count)),
                  x1-x0<=w/2,y1-y0<=h/2 else { continue }
            grayMedian(at:k+10,into:&stable)
            histogram=Array(repeating:0,count:511)
            for j in ids.indices { histogram[Int(stable[j])-Int(before[j])+255]+=1 }
            let lateOffset=midpoint(histogram,total:ids.count)-255
            var kept=0
            for j in ids.indices where changes[j] && abs(Int(stable[j])-Int(before[j])-lateOffset)>18 { kept+=1 }
            if Double(kept)>=Double(area)*0.55 { scored.append((area,k)) }
        }
        var distinct=[Int]()
        for (_,k) in scored.sorted(by: { $0.0==$1.0 ? $0.1>$1.1 : $0.0>$1.0 }) {
            if distinct.allSatisfy({ abs(k-$0)>=16 }) { distinct.append(k) }
        }
        guard distinct.count==1,let i=distinct.first else { return nil }
        return frames[i].t
    }

    static func emptyReference(_ frames:[ImpactSlice])->ImpactSlice? {
        guard frames.count>=5 else { return nil }
        let a=frames[0],b=frames[1],c=frames[2],d=frames[3],e=frames[4]
        guard [b,c,d,e].allSatisfy({$0.pixels.count==a.pixels.count}) else { return nil }
        return .init(t:a.t,pixels:a.pixels.indices.map { i in median5(a.pixels[i],b.pixels[i],c.pixels[i],d.pixels[i],e.pixels[i]) },gray:[])
    }
    static func stableTip(_ input:[ImpactSlice],clear:ImpactSlice,scoreAt:Double,config:LiveImpactConfig)->BoardPoint? {
        tipEvidence(input,clear:clear,scoreAt:scoreAt,config:config).stable
    }

    /// Map a 24 Hz window to unique real frames. With sparse input, use nearby
    /// distinct frames only when the resulting window still spans about 0.17 s.
    static func framesNear(_ input:[ImpactSlice],start:Double)->[ImpactSlice]? {
        let pool=input.filter { $0.t>=start-0.065 && $0.t<=start+4.0/24+0.065 }
        guard pool.count>=5 else { return nil }
        var best:[ImpactSlice]?,cost=Double.infinity
        for first in 0...(pool.count-5) {
            let set=Array(pool[first..<(first+5)])
            let span=set[4].t-set[0].t
            let errors=set.enumerated().map { abs($0.element.t-(start+Double($0.offset)/24)) }
            guard (0.09...0.27).contains(span),errors.allSatisfy({$0<=0.065}),
                  zip(set,set.dropFirst()).allSatisfy({ (0.0001...0.105).contains($1.t-$0.t) }) else { continue }
            let score=errors.reduce(0,+)
            if score<cost { best=set;cost=score }
        }
        return best
    }

    /// Independent cue when gray-level motion is too weak or ambiguous. A compact
    /// lime flight must be absent before the score update and persist in two late
    /// windows. An onset, if found, is the first stable appearance, not exact contact.
    static func persistentLime(_ input:[ImpactSlice],scoreAt:Double,config:LiveImpactConfig)
        -> (before:ImpactSlice,after:ImpactSlice,flight:CGRect,firstVisibleS:Double?)? {
        guard let early=framesNear(input,start:scoreAt-1.15),
              let late1=framesNear(input,start:scoreAt+0.61),
              let late2=framesNear(input,start:scoreAt+1.36),
              let before=early.dropFirst(2).first,let after=late2.dropFirst(2).first else { return nil }
        guard let flight=limeFlight(before:early,after:late1,settled:late2,config:config) else { return nil }
        let w=config.w,h=config.h
        let times=input.filter { abs($0.t-scoreAt)<=1.10 && $0.pixels.count==w*h*4 }
        let visible=times.map(flight.isVisible)
        var onsets=[Double]()
        if times.count>=7 {
            for i in 3...(times.count-4) where abs(times[i].t-scoreAt)<=0.9 {
                let area=times[(i-3)...(i+3)]
                if visible[(i-3)..<i].allSatisfy({!$0}),visible[i...(i+3)].allSatisfy({$0}),
                   zip(area,area.dropFirst()).allSatisfy({ (0.0001...0.09).contains($1.t-$0.t) }) {
                    onsets.append(times[i].t)
                }
            }
        }
        return (before,after,flight.box,onsets.count==1 ? onsets.first : nil)
    }

    struct LimeFlight {
        let box:CGRect
        fileprivate let pixels:[Int]

        func hasSingleCluster(width:Int)->Bool {
            var unchecked=Set(pixels)
            var stack=[pixels[0]]
            unchecked.remove(pixels[0])
            while let i=stack.popLast() {
                for dy in -1...1 {
                    for dx in -1...1 where (0..<width).contains(i%width+dx) {
                        let adjacent=i+dy*width+dx
                        if unchecked.remove(adjacent) != nil { stack.append(adjacent) }
                    }
                }
            }
            return unchecked.isEmpty
        }

        func isVisible(in sample:ImpactSlice)->Bool {
            let threshold=max(5,Int(Double(pixels.count)*0.65))
            return pixels.count { i in
                let j=i*4
                return LiveImpactEstimator.lime((Double(sample.pixels[j]),Double(sample.pixels[j+1]),Double(sample.pixels[j+2])))
            }>=threshold
        }
    }

    private static func lime(_ rgb:(Double,Double,Double))->Bool {
        rgb.1>=95 && rgb.1-rgb.0>=12 && rgb.1-rgb.2>=24
    }

    static func limeFlight(before early:[ImpactSlice],after late1:[ImpactSlice],settled late2:[ImpactSlice],
                           config:LiveImpactConfig)->LimeFlight? {
        guard [early,late1,late2].allSatisfy({$0.count==5}) else { return nil }
        let w=config.w,h=config.h
        guard w>0,h>0,config.board.count==w*h,
              (early+late1+late2).allSatisfy({$0.pixels.count==w*h*4}) else { return nil }
        func signal(_ frames:[ImpactSlice],_ p:Int)->(Double,Double,Double) {
            let r=rg(frames,i:p),g=rg(frames,i:p+1),b=rg(frames,i:p+2)
            return (r,g,b)
        }
        var hits=[Int](),boardSize=0
        for i in config.board.indices where config.board[i] {
            boardSize+=1
            let j=i*4, e=signal(early,j),l1=signal(late1,j),l2=signal(late2,j)
            guard !lime(e),lime(l1),lime(l2),
                  min(l1.1-e.1,l2.1-e.1)>=12,
                  min(l1.1-l1.2,l2.1-l2.2)-(e.1-e.2)>=16 else { continue }
            hits.append(i)
        }
        let limit=max(9,Int(0.012*Double(boardSize)))
        guard (8...limit).contains(hits.count) else { return nil }
        let xs=hits.map{$0%w},ys=hits.map{$0/w}
        let limitSide=max(12,Int(Double(min(w,h))*0.15))
        guard xs.max()!-xs.min()!<=limitSide,ys.max()!-ys.min()!<=limitSide else { return nil }
        let box=CGRect(x:xs.min()!,y:ys.min()!,width:xs.max()!-xs.min()!+1,height:ys.max()!-ys.min()!+1)
        return .init(box:box,pixels:hits)
    }

    static func tipEvidence(_ input:[ImpactSlice],clear:ImpactSlice,scoreAt:Double,config:LiveImpactConfig,searchBox:CGRect?=nil,allowTip:((BoardPoint)->Bool)?=nil)
        -> (stable:BoardPoint?, candidates:[BoardPoint]) {
        let windows=searchBox==nil ? [(0.75,0.55),(1.10,0.55),(0.75,0.70)]
                                   : [(0.75,0.70),(1.10,1.02),(1.10,1.36)]
        let comparisons=windows.compactMap { lead,lag -> ([ImpactSlice],[ImpactSlice])? in
            guard let pre=framesNear(input,start:scoreAt-lead),let post=framesNear(input,start:scoreAt+lag) else { return nil }
            return (pre,post)
        }
        return tipEvidence(comparisons,clear:clear,config:config,searchBox:searchBox,allowTip:allowTip)
    }

    static func tipEvidence(_ comparisons:[([ImpactSlice],[ImpactSlice])],clear:ImpactSlice,config:LiveImpactConfig,
                            searchBox:CGRect?=nil,allowTip:((BoardPoint)->Bool)?=nil)
        -> (stable:BoardPoint?, candidates:[BoardPoint]) {
        let points=comparisons.compactMap { pre,post in
            tip(pre,post,clear,config:config,searchBox:searchBox,allowTip:allowTip)
        }
        var distinct=[(Int,Int)]()
        for p in points where !distinct.contains(where: { hypot(Double($0.0-p.0),Double($0.1-p.1))<4 }) {
            distinct.append(p)
        }
        let candidates=distinct.map { config.point($0.0,$0.1) }
        guard points.count>=2, points.allSatisfy({ a in
            points.allSatisfy { b in hypot(Double(a.0-b.0),Double(a.1-b.1))<=10 }
        }) else { return (nil,candidates) }
        return (config.point(Int(median(points.map{Double($0.0)}).rounded()),
                            Int(median(points.map{Double($0.1)}).rounded())),candidates)
    }

    /// Resolve a tip locally from spatially constrained frame differences. A color
    /// patch only anchors the search; neither its center nor the score is a tip.
    static func tipFromLime(_ input:[ImpactSlice],clear:ImpactSlice,scoreAt:Double,
                            config:LiveImpactConfig,flight:CGRect,allowTip:((BoardPoint)->Bool)?=nil)
        -> (stable:BoardPoint?,candidates:[BoardPoint]) {
        guard let roi=flightSearchBox(flight,config:config) else { return (nil,[]) }
        return tipEvidence(input,clear:clear,scoreAt:scoreAt,config:config,searchBox:roi,allowTip:allowTip)
    }

    static func flightSearchBox(_ flight:CGRect,config:LiveImpactConfig)->CGRect? {
        let w=CGFloat(config.w),h=CGFloat(config.h)
        guard w>0,h>0 else { return nil }
        let slack=0.32*min(w,h)
        let pixels=flight.insetBy(dx:-slack,dy:-slack).integral.intersection(CGRect(x:0,y:0,width:w,height:h))
        guard !pixels.isNull else { return nil }
        return CGRect(x:pixels.minX/w,y:pixels.minY/h,width:pixels.width/w,height:pixels.height/h)
    }

    private static func median5(_ a:UInt8,_ b:UInt8,_ c:UInt8,_ d:UInt8,_ e:UInt8)->UInt8 {
        let lo=min(a,b),hi=max(a,b), low=min(c,d),high=max(c,d)
        return max(min(max(lo,low),min(hi,high)), min(e,max(min(hi,high),max(lo,low))))
    }
    private static func midpoint(_ histogram:[Int],total:Int)->Int {
        var sum=0
        for (i,n) in histogram.enumerated() { sum+=n;if sum>total/2 { return i } }
        return 0
    }
    private static func median(_ values:[Double])->Double {
        let a=values.sorted()
        return 0.5*(a[(a.count-1)/2]+a[a.count/2])
    }
    private static func rg(_ sources:[ImpactSlice],i:Int)->Double {
        if sources.count==5 { return Double(median5(sources[0].pixels[i],sources[1].pixels[i],sources[2].pixels[i],sources[3].pixels[i],sources[4].pixels[i])) }
        let a=Double(sources[0].pixels[i]),b=Double(sources[1].pixels[i]),c=Double(sources[2].pixels[i]),d=Double(sources[3].pixels[i])
        return (max(min(a,b),min(c,d))+min(max(a,b),max(c,d)))*0.5
    }

    static func tip(_ pre:[ImpactSlice],_ post:[ImpactSlice],_ clear:ImpactSlice,config:LiveImpactConfig,searchBox:CGRect?=nil,allowTip:((BoardPoint)->Bool)?=nil)->(Int,Int)? {
        let w=config.w,h=config.h, n=w*h
        var dr=[Double](repeating:0,count:n),dg=dr,db=dr
        var oldR=dr,oldG=dr,oldB=dr
        var rg1=dr,gb1=dr
        for i in 0..<n {
            let j=4*i, r=rg(pre,i:j),g=rg(pre,i:j+1),b=rg(pre,i:j+2)
            let r1=rg(post,i:j),g1=rg(post,i:j+1),b1=rg(post,i:j+2)
            dr[i]=r1-r;dg[i]=g1-g;db[i]=b1-b
            rg1[i]=g1-r1;gb1[i]=g1-b1
            oldR[i]=r-Double(clear.pixels[j]);oldG[i]=g-Double(clear.pixels[j+1]);oldB[i]=b-Double(clear.pixels[j+2])
        }
        let ids=config.board.indices.filter{config.board[$0]}
        let offsets=([dr,dg,db,oldR,oldG,oldB]).map { row in median(ids.map { row[$0] }) }
        var green=[Bool](repeating:false,count:n),motion=green,old=green
        var gx=[Double](), gy=[Double]()
        let window=searchBox.map { box in
            CGRect(x:box.minX*CGFloat(w),y:box.minY*CGFloat(h),width:box.width*CGFloat(w),height:box.height*CGFloat(h))
                .insetBy(dx:-max(7,box.width*CGFloat(w)*0.18),dy:-max(7,box.height*CGFloat(h)*0.18))
        }
        for i in 0..<n {
            if let window,(!config.board[i] || !window.contains(CGPoint(x:i%w,y:i/w))) { continue }
            let r=dr[i]-offsets[0],g=dg[i]-offsets[1],b=db[i]-offsets[2]
            let strength=r*r+g*g+b*b
            if strength>22*22 && rg1[i]>8 && gb1[i]>15 && g-0.6*max(r,b)>10 {
                green[i]=true;gx.append(Double(i%w));gy.append(Double(i/w))
            }
            motion[i]=strength>24*24
            let pr=oldR[i]-offsets[3],pg=oldG[i]-offsets[4],pb=oldB[i]-offsets[5]
            old[i]=pr*pr+pg*pg+pb*pb>23*23
        }
        guard gx.count>=12,Double(gx.count)<=0.035*Double(ids.count),
              (gx.max()!-gx.min()!)<=Double(min(w,h))*0.28,(gy.max()!-gy.min()!)<=Double(min(w,h))*0.28 else { return nil }
        let maskOld=ids.count(where:{old[$0]}) < Int(0.12*Double(ids.count))
        let cx=median(gx),cy=median(gy),length=Double(min(w,h))*0.36
        let binCount=Int(length/4)+1
        guard binCount>=6 else { return nil }
        let shafts=(0..<n).compactMap { i -> (Double,Double)? in
            guard motion[i],!green[i] else { return nil }
            let x=i%w,y=i/w,dx=Double(x)-cx,dy=Double(y)-cy
            guard dx*dx+dy*dy>49,dx*dx+dy*dy<length*length else { return nil }
            if maskOld {
                for jj in max(0,y-2)...min(h-1,y+2) {
                    if (max(0,x-2)...min(w-1,x+2)).contains(where:{ old[jj*w+$0] }) { return nil }
                }
            }
            return (dx,dy)
        }
        var rays=[(Int,Double,Int,Int)]()
        for angle in 0..<180 {
            let a=Double(angle)*Double.pi/90,c=cos(a),s=sin(a)
            var bins=[Int](repeating:0,count:binCount)
            for (x,y) in shafts {
                let along=x*c+y*s
                if along>8, abs(-x*s+y*c)<=3.2 { bins[Int(along/4)]+=1 }
            }
            guard let first=(2...4).first(where:{bins[$0]>=2}) else { continue }
            var end=first,support=1
            for k in (first+1)..<bins.count where bins[k]>=2 {
                if k-end>2 { break }
                support+=1;end=k
            }
            guard end>=5,support>=4 else { continue }
            let dist=(Double(end)+0.5)*4
            let projected=zip(gx,gy).map{($0-cx)*c+($1-cy)*s}.sorted()
            guard dist>=projected[Int(0.95*Double(projected.count-1))]+8 else { continue }
            let x=Int((cx+dist*c).rounded()),y=Int((cy+dist*s).rounded())
            guard (0..<w).contains(x),(0..<h).contains(y),config.board[y*w+x],
                  window?.contains(CGPoint(x:x,y:y)) ?? true else { continue }
            rays.append((support,dist,x,y))
        }
        // Apply contextual filtering only to endpoints already supported by
        // the image, never project a point onto a scoring sector. A much
        // weaker line is not promoted merely because the score fits.
        let peakSupport=rays.map{$0.0}.max() ?? 0
        let admissible=allowTip.map { filter in
            rays.filter { $0.0>=max(4,peakSupport-2) && filter(config.point($0.2,$0.3)) }
        } ?? rays
        guard let best=admissible.max(by: { $0.0==$1.0 ? $0.1<$1.1 : $0.0<$1.0 }),
              !admissible.contains(where:{ $0.0==best.0 && hypot(Double($0.2-best.2),Double($0.3-best.3))>14 }) else { return nil }
        return (best.2,best.3)
    }
}
