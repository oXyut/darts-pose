import Foundation
import CoreGraphics
import CoreText
/// Top-left normalized rectangle in the camera frame. Set independently of the board map.
struct ScoreRegion: Equatable {
    let rect: CGRect
    init?(_ rect: CGRect) {
        guard rect.minX >= 0, rect.minY >= 0, rect.maxX <= 1, rect.maxY <= 1,
              rect.width.isFinite, rect.height.isFinite, rect.width >= 0.015, rect.height >= 0.015,
              rect.width <= 0.4, rect.height <= 0.35 else { return nil }
        self.rect=rect
    }
    static func percentCorners(_ left:String,_ top:String,_ right:String,_ bottom:String)->ScoreRegion? {
        let values=[left,top,right,bottom].compactMap { Double($0.trimmingCharacters(in:.whitespaces)) }
        guard values.count==4,values.allSatisfy({$0.isFinite && (0...100).contains($0)}),
              values[2]>values[0],values[3]>values[1] else { return nil }
        return ScoreRegion(CGRect(x:values[0]/100,y:values[1]/100,
                           width:(values[2]-values[0])/100,height:(values[3]-values[1])/100))
    }

    func crop(_ image:CGImage) -> CGImage? {
        let w=CGFloat(image.width), h=CGFloat(image.height)
        let box=CGRect(x:rect.minX*w,y:rect.minY*h,width:rect.width*w,height:rect.height*h).integral
        return image.cropping(to:box)
    }
}

struct ScoreTransitions {
    struct Event: Equatable {
        let displayedTotal:Int
        let delta:Int?
        let observedAt:Double
    }
    private(set) var displayedTotal:Int?
    private var previousTime:Double?
    private var candidate:Int?
    private var count=0
    private var firstTime=0.0

    mutating func accept(_ value:Int?,at seconds:Double) -> Event? {
        guard seconds.isFinite else { return nil }
        if let prev=previousTime,seconds<=prev { return nil }
        if let prev=previousTime,seconds-prev>0.7 { candidate=nil;count=0 }
        previousTime=seconds
        guard let value,(0...1440).contains(value) else { candidate=nil;count=0;return nil }
        if candidate==value { count += 1 }
        else { candidate=value;count=1;firstTime=seconds }
        guard count>=3,seconds-firstTime>=0.24,displayedTotal != value else { return nil }
        let prior=displayedTotal
        displayedTotal=value
        let delta=prior.map { value-$0 }.flatMap { (1...60).contains($0) ? $0 : nil }
        return .init(displayedTotal:value,delta:delta,observedAt:firstTime)
    }
}

final class ScoreReader: Sendable {
    private struct Template: Sendable {
        let value:Int
        let samples:[Float]
    }
    private let templates:[Template]
    init() {
        var items=[Template]()
        for face in ["Helvetica-Bold","HelveticaNeue-Bold","HelveticaNeue-CondensedBold","AvenirNext-Bold","AvenirNext-DemiBold"] {
            let font=CTFontCreateWithName(face as CFString,64,nil)
            for value in 0...9 {
                for slant in [-0.07,0.0,0.07] {
                    guard let ctx=CGContext(data:nil,width:96,height:96,bitsPerComponent:8,bytesPerRow:96,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:0),
                          let out=ctx.data else { continue }
                    ctx.setFillColor(gray:0,alpha:1);ctx.fill(CGRect(x:0,y:0,width:96,height:96))
                    let text=NSAttributedString(string:String(value),attributes:[
                        NSAttributedString.Key(kCTFontAttributeName as String):font,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String):CGColor(gray:1,alpha:1)])
                    ctx.textMatrix=CGAffineTransform(a:1,b:0,c:slant,d:1,tx:0,ty:0)
                    ctx.textPosition=CGPoint(x:18,y:18);CTLineDraw(CTLineCreateWithAttributedString(text),ctx)
                    let ptr=out.bindMemory(to:UInt8.self,capacity:96*96)
                    let mask=(0..<96*96).map { ptr[$0]>127 }
                    if let f=Self.feature(mask,w:96,h:96) { items.append(.init(value:value,samples:f)) }
                }
            }
        }
        templates=items
    }

    // Normalize each glyph independently, preserving the holes and edges.
    private static func feature(_ mask:[Bool],w:Int,h:Int) -> [Float]? {
        var x0=w,y0=h,x1 = -1,y1 = -1
        for i in mask.indices where mask[i] {
            let x=i%w,y=i/w
            x0=min(x0,x);y0=min(y0,y);x1=max(x1,x);y1=max(y1,y)
        }
        guard x1>=x0,y1>=y0 else { return nil }
        let bw=Float(x1-x0+1),bh=Float(y1-y0+1)
        var output=[Float]()
        output.reserveCapacity(24*32)
        for y in 0..<32 { for x in 0..<24 {
            let px=min(Float(x1),max(Float(x0),Float(x0)+(Float(x)+0.5)*bw/24-0.5))
            let py=min(Float(y1),max(Float(y0),Float(y0)+(Float(y)+0.5)*bh/32-0.5))
            let a=Int(px),b=Int(py),u=px-Float(a),v=py-Float(b)
            let i=b*w+a,j=b*w+min(x1,a+1),k=min(y1,b+1)*w+a,l=min(y1,b+1)*w+min(x1,a+1)
            let top=(mask[i] ? 1-u:0)+(mask[j] ? u:0)
            let bottom=(mask[k] ? 1-u:0)+(mask[l] ? u:0)
            output.append(top*(1-v)+bottom*v)
        }}
        return output
    }

    private func digit(_ data:[Bool],w:Int,h:Int,x0:Int,x1:Int) -> (Int,Float)? {
        let width=x1-x0
        guard width>=max(6,Int(Double(h)*0.14)) else { return nil }
        let rows=(0..<h).filter { y in (x0..<x1).count { data[y*w+$0] } >= 2 }
        guard let top=rows.first,let bottom=rows.last, bottom-top>=Int(Double(h)*0.43) else { return nil }
        var cut=[Bool]()
        for y in top...bottom { cut.append(contentsOf:data[(y*w+x0)..<(y*w+x1)]) }
        guard let f=Self.feature(cut,w:width,h:bottom-top+1) else { return nil }
        var distances=Array(repeating:Float.infinity,count:10)
        for item in templates {
            var dist:Float=0
            for i in f.indices { dist+=abs(item.samples[i]-f[i]) }
            distances[item.value]=min(distances[item.value],dist/Float(f.count))
        }
        let rank=distances.indices.sorted { distances[$0]<distances[$1] }
        guard distances[rank[0]]<=0.24,distances[rank[1]]-distances[rank[0]]>=0.025 else { return nil }
        return (rank[0],distances[rank[0]])
    }

    /// Read the isolated score digits, not the surrounding round/player labels.
    /// If two touching digits admit competing readings, return nil.
    func read(_ crop:CGImage) -> Int? {
        let w=crop.width,h=crop.height
        guard (24...840).contains(w),(20...500).contains(h),
              let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,
                space:CGColorSpaceCreateDeviceGray(),bitmapInfo:0),let pixels=ctx.data else { return nil }
        ctx.draw(crop,in:CGRect(x:0,y:0,width:w,height:h))
        let bytes=pixels.bindMemory(to:UInt8.self,capacity:w*h)
        let mask=(0..<w*h).map { bytes[$0]>127 }
        let columns=(0..<w).map { x in (0..<h).count { mask[$0*w+x] } }
        var groups=[Range<Int>](), first:Int?
        for x in 0...w {
            let active=x<w && columns[x]>=max(3,h/18)
            if active { if first==nil { first=x } }
            else if let start=first { if x-start>=max(6,h/7) { groups.append(start..<x) };first=nil }
        }
        guard !groups.isEmpty,groups.first!.lowerBound>0,groups.last!.upperBound<w else { return nil }
        var parts=[Int]()
        for g in groups {
            if Double(g.count)>Double(h)*0.70 {
                let margin=max(6,h/4), mid=(g.lowerBound+g.upperBound)/2, spread=max(2,h/9)
                let from=max(g.lowerBound+margin,mid-spread), to=min(g.upperBound-margin,mid+spread)
                guard from<to else { return nil }
                let cuts=(from...to).sorted { columns[$0-1]+columns[$0]<columns[$1-1]+columns[$1] }
                var readings=[Int:Float]()
                for cut in cuts.prefix(3) {
                    if let l=digit(mask,w:w,h:h,x0:g.lowerBound,x1:cut),
                       let r=digit(mask,w:w,h:h,x0:cut,x1:g.upperBound) {
                        let value=l.0*10+r.0
                        readings[value]=min(readings[value] ?? .infinity,l.1+r.1)
                    }
                }
                let ranked=readings.sorted { $0.value<$1.value }
                guard let chosen=ranked.first,ranked.count==1 || ranked[1].value-chosen.value>0.025 else { return nil }
                parts.append(chosen.key/10);parts.append(chosen.key%10)
            } else {
                guard let value=digit(mask,w:w,h:h,x0:g.lowerBound,x1:g.upperBound) else { return nil }
                parts.append(value.0)
            }
        }
        guard parts.count<=4,parts.count==1 || parts.first != 0 else { return nil }
        let score=parts.reduce(0) { 10*$0+$1 }
        return score<=1440 ? score:nil
    }
}
