import Foundation
import CoreGraphics
import ImageIO
@main struct Smoke {
    static func check(_ type:String="choice", _ name:String="candidate", _ choice:String="crop_0", _ confidence:Any=0.96) throws -> String? {
        let json = try JSONSerialization.data(withJSONObject:["answers":[["type":type,"name":name,"choice":choice,"confidence":confidence]]])
        return DartVisionReview.approvedChoice(json,ids:["crop_0","crop_1"])
    }
    static func main() throws {
        let a=try check(), b=try check("refusal"), c=try check("choice","other"),
            d=try check("choice","candidate","none"), e=try check("choice","candidate","bad"),
            f=try check("choice","candidate","crop_0",0.48), g=try check("choice","candidate","crop_0",true)
        precondition(a=="crop_0" && [b,c,d,e,f,g].allSatisfy{$0==nil})
        func verdict(_ answer:[String:Any])->DartVisionReview.Verdict {
            let data=try! JSONSerialization.data(withJSONObject:["answers":[answer]])
            return DartVisionReview.decodeVerdict(data,ids:["crop_0"])
        }
        precondition(verdict(["name":"candidate","type":"refusal"]) == .refused)
        precondition(verdict(["name":"candidate","type":"choice","choice":"none","confidence":0.99]) == .abstained)
        precondition(verdict(["name":"candidate","type":"choice","choice":"crop_0","confidence":0.5]) == .lowConfidence)
        precondition(verdict(["name":"candidate","type":"choice","choice":"unknown","confidence":0.99]) == .malformed)
        let entered=ScoreRegion.percentCorners("41","82","47","87")
        precondition(entered != nil && ScoreRegion.percentCorners("41","82","40","87")==nil)
        precondition(ScoreRegion.percentCorners("nan","82","47","87")==nil)
        precondition(ScoreRegion.percentCorners("41","82","47","101")==nil)
        let base=ScoreRegion(CGRect(x:0.4,y:0.6,width:0.1,height:0.06))!
        let variants=DartVisionReview.scoreVariants(base)
        precondition(variants.count==4 && variants.allSatisfy{base.rect.insetBy(dx:-1e-9,dy:-1e-9).contains($0.rect)})
        let ctx=CGContext(data:nil,width:60,height:25,bitsPerComponent:8,bytesPerRow:240,
             space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
        let pic=ctx.makeImage()!
        precondition(DartVisionReview.scoreContactSheet([pic,pic,pic,pic])?.height==328)
        var run=ImpactReviewLifetime()
        let first=run.startEvent()
        // Starting/finishing file capture does not change the review lifetime.
        precondition(run.disposition(first) == .current)
        let next=run.startEvent()
        precondition(run.disposition(first) == .earlier && run.disposition(next) == .current)
        run.invalidate()
        precondition(run.disposition(first) == .expired && run.disposition(next) == .expired)
        precondition(!DartVisionReview.setSessionKey("not a key"))
        precondition(DartVisionReview.setSessionKey("sk-proj-FAKE_TEST_123456789"))
        precondition(DartVisionReview.configured)
        DartVisionReview.disableForSession()
        precondition(!DartVisionReview.configured)
        let fixture = #"{"answers":{"target":{"type":"box","box":{"left":0.1,"top":0.2,"right":0.5,"bottom":0.6},"confidence":0.95}}}"#
        guard case .box(let box)=JevBox.decode(Data(fixture.utf8)) else { preconditionFailure("Box did not decode") }
        precondition(abs(box.width-0.4)<1e-8)
        for invalid in [fixture.replacingOccurrences(of:"0.95",with:"0.55"),
                        fixture.replacingOccurrences(of:"0.5",with:"1.1"),
                        fixture.replacingOccurrences(of:"0.5",with:"0.001"),
                        fixture.replacingOccurrences(of:"target",with:"other")] {
            guard case .failed=JevBox.decode(Data(invalid.utf8)) else { preconditionFailure("Invalid Box was accepted") }
        }
        let mapped=JevBox.scoreRegion(box:box.offsetBy(dx:0.06,dy:0),crop:CGRect(x:300,y:400,width:200,height:100),width:1000,height:800)!
        precondition(abs(mapped.rect.midX-0.372)<1e-8 && abs(mapped.rect.midY-0.55)<1e-8)
        let singleDigit=JevBox.scoreRegion(box:CGRect(x:0.43,y:0.38,width:0.105,height:0.25),
            crop:CGRect(x:740,y:840,width:220,height:144),width:1920,height:1080)!
        precondition(singleDigit.rect.width*1920>=120)
        precondition(abs(singleDigit.rect.midX*1920-(740+0.4825*220))<1e-7)
        print("One-digit score detection reserves horizontal room for later digits")
        let req=JevBox.makeRequest([pic,pic],instruction:"Synthetic only",token:"fake_typesafe_test_key_12345")!
        precondition(req.url?.absoluteString=="https://api.typesafe.ai/v1/systemone")
        precondition(req.value(forHTTPHeaderField:"TypeSafe-Danger-Zone-Images")=="true")
        precondition(JevBox.makeRequest([pic],instruction:"a",token:"sk-proj-FAKE_TEST_123456789")==nil)
        let body=try JSONSerialization.jsonObject(with:req.httpBody!) as! [String:Any]
        let assets=body["assets"] as! [String:[String:String]], state=body["state"] as! [String:String]
        precondition(Set(state.keys)==["current","before"] && Set(state.values)==Set(assets.keys))
        for asset in assets.values {
            let png=Data(base64Encoded:asset["data_base64"]!)!
            let src=CGImageSourceCreateWithData(png as CFData,nil)!
            let padded=CGImageSourceCreateImageAtIndex(src,0,nil)!
            precondition(padded.width==672 && padded.height==280)
        }
        print("Jev Box: endpoint, request schema, image dimensions, score mapping and rejection checks passed; no network")
        let clean=(0..<40).map { ImpactSlice(t:Double($0)/24,pixels:[],gray:[]) }
        let missing=clean.filter { abs($0.t-Double(8)/24)>0.001 }
        for sequence in [clean,missing] {
            let selected=LiveImpactEstimator.framesNear(sequence,start:0.25)!
            precondition(Set(selected.map{$0.t}).count==5)
        }
        let longGap=clean.filter { !(0.25...0.47).contains($0.t) }
        precondition(LiveImpactEstimator.framesNear(longGap,start:0.25)==nil)
        print("Timing: nominal and one dropped frame accepted; large gap rejected")
        func project(_ x:Double,_ y:Double)->BoardPoint { .init(x:0.5+0.37*x,y:0.5+0.37*y) }
        let landmarks=[project(0,-1),project(1,0),project(0,1),project(-1,0),project(0,0)] +
            [0.039,0.10,0.55,0.61,0.92].map { project($0,0) }
        let board=try BoardCalibration(points:landmarks,diameterMM:400)
        let cfg=LiveImpactConfig(BoardSetupSnapshot(calibration:board,frameWidth:160,frameHeight:160)!,tipMode:true)!
        let rw=cfg.w,rh=cfg.h
        let rgb=[UInt8](repeating:127,count:rw*rh*4)
        func lime(_ input:[UInt8],x:Int)->[UInt8] {
            var out=input
            for y in (rh/2-2)...(rh/2+2) {
                for xx in x...x+5 {
                    let j=(y*rw+xx)*4
                    out[j]=117;out[j+1]=174;out[j+2]=78
                }
            }
            return out
        }
        let dart=lime(rgb,x:rw/2)
        let two=lime(dart,x:rw/2+30)
        func frames(_ before:[UInt8],_ first:[UInt8],_ last:[UInt8])->[ImpactSlice] {
            (-43...44).map { i in
                let t=Double(i)/24
                return ImpactSlice(t:t,pixels:t<0 ? before : t<1.2 ? first : last,gray:[])
            }
        }
        precondition(LiveImpactEstimator.persistentLime(frames(rgb,dart,dart),scoreAt:0,config:cfg) != nil)
        for rejected in [frames(rgb,rgb,rgb),frames(dart,dart,dart),frames(rgb,dart,rgb),frames(rgb,two,two)] {
            precondition(LiveImpactEstimator.persistentLime(rejected,scoreAt:0,config:cfg)==nil)
        }
        print("Lime cue: persistent new flight accepted; empty, existing, transient and two distant cues rejected")
        let flight=CGRect(x:110,y:25,width:7,height:6)
        let zoom=JevBox.BoardCrop(width:160,height:140,flight:flight)!
        precondition(zoom.pixels.width<160 && zoom.pixels.height<140 && zoom.pixels.contains(flight))
        let full=zoom.boardBox(CGRect(x:0,y:0,width:1,height:1))
        precondition(abs(full.minX*160-zoom.pixels.minX)<1e-8 && abs(full.height*140-zoom.pixels.height)<1e-8)
        precondition(zoom.containsFlight(flight,in:full))
        precondition(!zoom.containsFlight(flight,in:CGRect(x:0,y:0,width:0.1,height:0.1)))
        print("Jev crop: no out-of-bounds pixels; normalized back-mapping and flight anchor tested")
        print("session key validation, enable and disable passed")
        print("review lifetime: capture stopped, later event and recalibration")
        print("choice validation, abstention, score rectangles and rendered contact sheet passed; no network")
    }
}
