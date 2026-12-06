import Foundation
import CoreGraphics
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
        print("session key validation, enable and disable passed")
        print("review lifetime: capture stopped, later event and recalibration")
        print("choice validation, abstention, score rectangles and rendered contact sheet passed; no network")
    }
}
