import AVFoundation
import CoreGraphics
import Foundation

@main enum BoardMeasurementSmoke {
    static func main() async throws {
        func project(_ x:Double,_ y:Double)->BoardPoint {
            let q=1+0.11*x-0.09*y
            return .init(x:(0.52+0.27*x+0.032*y)/q,y:(0.48+0.035*x+0.23*y)/q)
        }
        let radii=[0.039,0.10,0.55,0.61,0.92]
        let landmarks=[project(0,-1),project(1,0),project(0,1),project(-1,0),project(0,0)] + radii.map { project($0,0) }
        let c=try BoardCalibration(points:landmarks,diameterMM:400)
        precondition(c.centerResidualMM<0.001)
        precondition(BoardSetupSnapshot(calibration:c,frameWidth:0,frameHeight:1080)==nil)
        let saved=BoardSetupSnapshot(calibration:c,frameWidth:1920,frameHeight:1080)!
        let copy=try JSONDecoder().decode(BoardSetupSnapshot.self,from:JSONEncoder().encode(saved))
        precondition(copy.matchesFrame(width:1920,height:1080) && !copy.matchesFrame(width:1080,height:1920))
        precondition(copy.calibration.landmarks==landmarks)
        let t=try c.measure(project(0,-0.58))
        precondition(t.sector=="T20" && t.estimatedPoints==60 && abs(t.distanceMM-116)<1e-7)
        let d6=try c.measure(project(0.96,0))
        precondition(d6.sector=="D6" && d6.estimatedPoints==12)
        let s11=try c.measure(project(-0.73,0))
        precondition(s11.sector=="S11" && s11.estimatedPoints==11)
        let sb=try c.measure(project(0.07,0))
        precondition(sb.sector=="SB" && sb.estimatedPoints==50)
        let off=try c.measure(project(0,1.12))
        precondition(off.estimatedPoints==0)
        let boundary=try c.measure(project(0,-0.55))
        precondition(boundary.nearBoundary && boundary.estimatedPoints==nil)
        let six=project(0.7,0)
        precondition(c.canMatchObservedScore(6,at:six) && !c.canMatchObservedScore(13,at:six))
        precondition(c.canMatchObservedScore(20,at:project(0,-0.55)))
        precondition(c.canMatchObservedScore(60,at:project(0,-0.55)))
        precondition(c.tripleBandSide(for:[project(0.7,0),project(0.8,0)]) == .outside)
        precondition(c.tripleBandSide(for:[project(0.3,0),project(0.4,0)]) == .inside)
        precondition(c.tripleBandSide(for:[project(0.4,0),project(0.8,0)]) == nil)
        precondition(c.tripleBandSide(for:[project(0.62,0),project(0.8,0)]) == nil)
        let elbowFrames=(0..<4).map { i -> BoardPoseLink in
            let joints=[12,14,16].map { id in
                BoardPoseJoint(i:id,x:0.4,y:id==14 ? 0.5+Double(i)*0.025 : 0.48,z:0,visibility:0.99,presence:0.99)
            }
            return BoardPoseLink(device:"iphone",estimatedMacTimeS:1.52+Double(i)*0.13,
                                 millisecondsBeforeImpact:480-Double(i)*130,frame:.init(t_ms:i*130,joints:joints))
        }
        precondition(abs((BoardPoseSummary.rightElbowVerticalTravel(elbowFrames) ?? -100)-7.5)<1e-7)
        precondition(BoardPoseSummary.rightElbowVerticalTravel(Array(elbowFrames.prefix(2)))==nil)
        let proposal=BoardImpactProposal(id:UUID(),imagePoint:project(0,-0.55),landing:boundary,
             tipFrameS:10.7,opticalImpactS:nil,scoreObservedAtS:10.3,observedPoints:17)
        let confirmed=try proposal.confirmed(round:1,slot:1,poses:elbowFrames)
        precondition(confirmed.poses.isEmpty && confirmed.poseAnchorS==nil)
        var withFlight=proposal
        withFlight.firstVisibleFlightS=10.2
        let approximate=try withFlight.confirmed(round:1,slot:2,poses:elbowFrames)
        precondition(approximate.poses.count==4 && approximate.impactS==nil && approximate.poseAnchorS==10.2)
        let decodedApprox=try JSONDecoder().decode(BoardThrow.self,from:JSONEncoder().encode(approximate))
        precondition(decodedApprox.firstVisibleFlightS==10.2 && decodedApprox.scoreObservedAtS==10.3)

        let fromJSON=try JSONDecoder().decode(BoardThrow.self,from:JSONEncoder().encode(confirmed))
        precondition(fromJSON.observedPoints==17 && fromJSON.estimatedPoints==nil && fromJSON.impactS==nil
                     && fromJSON.scoreObservedAtS==10.3)
        var legacy=try JSONSerialization.jsonObject(with:JSONEncoder().encode(confirmed)) as! [String:Any]
        legacy.removeValue(forKey:"scoreObservedAtS")
        let old=try JSONDecoder().decode(BoardThrow.self,from:JSONSerialization.data(withJSONObject:legacy))
        precondition(old.scoreObservedAtS==nil && old.observedPoints==17)
        let divider=try c.measure(project(sin(.pi/20)*0.7,-cos(.pi/20)*0.7))
        precondition(divider.nearBoundary && divider.estimatedPoints==nil)
        let mapped=c.map.sourcePoint(.init(x:0.41,y:-0.27))
        precondition(mapped!.distance(project(0.41,-0.27))<1e-8)
        do {
            _=try BoardCalibration(points:Array(repeating:.init(x:0.5,y:0.5),count:10),diameterMM:400)
            fatalError("accepted invalid calibration")
        } catch is BoardError { }
        let joint=BoardPoseJoint(i:16,x:0.5,y:0.7,z:0,visibility:0.9,presence:0.9)
        precondition(BoardLiveFeedback.text([]).contains("揃って"))
        let clipped=BoardPoseJoint(i:16,x:0.98,y:0.5,z:0,visibility:0.9,presence:0.9)
        let links=[joint,clipped].enumerated().map { i,j in
            BoardPoseLink(device:"iphone",estimatedMacTimeS:102+Double(i),millisecondsBeforeImpact:90,
                          frame:.init(t_ms:i*100,joints:[j]))
        }
        precondition(BoardLiveFeedback.text(links).contains("画面端"))
        let wire=LabMessage(kind:"live-pose",id:UUID(),a:102,pose:[.init(i:16,x:0.98,y:0.5,v:0.9,p:0.9)])
        let bytes=try JSONEncoder().encode(wire)
        precondition(bytes.count<2048)
        let decoded=try JSONDecoder().decode(LabMessage.self,from:bytes)
        precondition(decoded.pose?.first?.valid == true)
        let phone=BoardPoseSequence(device:"iphone",videoZeroOnMacS:0.2,frames:
            [600,700,850,900].map { .init(t_ms:$0,joints:[joint]) })
        let pad=BoardPoseSequence(device:"ipad",videoZeroOnMacS:-0.2,frames:
            [500,1000,1100,1180,1250].map { .init(t_ms:$0,joints:[joint]) })
        let matches=phone.preceding(1)+pad.preceding(1)
        precondition(matches.map(\.frame.t_ms)==[600,700,1000,1100,1180])
        precondition(matches.allSatisfy { $0.millisecondsBeforeImpact >= 0 })
        precondition(phone.preceding(4).isEmpty)
        func item(_ round:Int,_ slot:Int,_ kind:BoardThrow.Kind,_ observed:Int?) throws -> BoardThrow {
            try .init(round:round,slot:slot,kind:kind,tipFrameS:kind == .hit ? 1.1 : nil,impactS:1,
                      imagePoint:kind == .hit ? project(0,-0.58) : nil,landing:kind == .hit ? t : nil,
                      observedPoints:observed,poses:matches)
        }
        let shots=try [item(1,1,.hit,60),item(1,2,.miss,0),item(1,3,.unknown,nil),
                       item(2,1,.hit,60),item(2,2,.miss,0),item(2,3,.miss,0)]
        let rounds=BoardRound.summarize(shots)
        precondition(rounds[0].estimatedTotal==nil && rounds[0].recordedThrows==3 && rounds[0].estimatedKnownSubtotal==60)
        precondition(rounds[1].estimatedTotal==60 && rounds[1].observedTotal==60)
        let n=BoardChangeDetector.w*BoardChangeDetector.h
        let empty=[UInt8](repeating:100,count:n)
        var changed=empty.map{$0+7}
        let x=52,y=29
        for v in y...y+2 { for u in x...x+1 { changed[v*BoardChangeDetector.w+u]=180 } }
        let cue=BoardChangeDetector.candidate(before:empty,after:changed,map:c.map)
        precondition(cue != nil && cue!.distance(.init(x:0.552,y:0.477))<0.025)
        precondition(BoardChangeDetector.candidate(before:empty,after:empty.map{$0+12},map:c.map)==nil)
        if CommandLine.arguments.count==2 {
            let asset=AVURLAsset(url:URL(fileURLWithPath:CommandLine.arguments[1]))
            let g=BoardVideo.generator(asset)
            let frame=try await BoardVideo.frame(g,at:0.25)
            precondition(frame.image.width>100 && abs(frame.seconds-0.25)<0.05)
            let out=BoardWarp().corrected(frame.image,by:c.map)
            precondition(out?.width==480 && out?.height==480)
            let seek=try await BoardVideo.frame(g,at:12)
            precondition(seek.image.width>100 && abs(seek.seconds-12)<0.05)
            print("Existing MOV: two frame reads and 480×480 perspective rendering passed (synthetic landmarks)")
        }
        print("Board: oblique geometry, score, boundary, missing throws, 2-device pose matching, luma candidate passed")
    }
}
