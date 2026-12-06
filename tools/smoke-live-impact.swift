import Foundation
import CoreGraphics
@main struct TestImpact {
    static func main() throws {
        let args=CommandLine.arguments
        guard args.count>=4,let rate=Double(args[2]) else { fatalError("session fps score-times...") }
        let folder=URL(fileURLWithPath:args[1],isDirectory:true)
        let manifest=try JSONSerialization.jsonObject(with:Data(contentsOf:folder.appendingPathComponent("three-sync-request.json"))) as! [String:Any]
        let config=try JSONDecoder().decode(BoardSetupSnapshot.self,from:JSONSerialization.data(withJSONObject:manifest["board_calibration"]!))
        guard let target=LiveImpactConfig(config,tipMode:true) else { fatalError("invalid board") }
        let events=args.dropFirst(3).compactMap(Double.init)
        let f=target.crop
        let proc=Process()
        proc.executableURL=URL(fileURLWithPath:"/usr/bin/env")
        proc.arguments=["ffmpeg","-nostdin","-v","error","-i",folder.appendingPathComponent("mac.mov").path,"-t",String(events.max()!+2),
                       "-vf","fps=\(rate),crop=\(Int(f.width)):\(Int(f.height)):\(Int(f.minX)):\(Int(f.minY)),scale=\(target.w):\(target.h),format=rgba","-f","rawvideo","-"]
        let pipe=Pipe();proc.standardOutput=pipe;try proc.run()
        let size=target.w*target.h*4
        var ring=[ImpactSlice](), clear:ImpactSlice?, index=0,pending=events
        while true {
            var data=Data()
            while data.count<size {
                let slice=pipe.fileHandleForReading.readData(ofLength:size-data.count)
                if slice.isEmpty { break }
                data.append(slice)
            }
            guard data.count==size else { break }
            let rgb=Array(data)
            let y=(0..<(size/4)).map { i in UInt8((54*Int(rgb[i*4])+183*Int(rgb[i*4+1])+19*Int(rgb[i*4+2]))/256) }
            let t=Double(index)/rate
            let sample=ImpactSlice(t:t,pixels:rgb,gray:y)
            ring.append(sample)
            if clear==nil && ring.count==5 { clear=LiveImpactEstimator.emptyReference(ring) }
            ring.removeAll { t-$0.t>4 }
            while let first=pending.first,t>=first+1.72 {
                pending.removeFirst()
                let started=ProcessInfo.processInfo.systemUptime
                let cue=LiveImpactEstimator.motion(ring,scoreAt:first,config:target)
                let hit=cue==nil ? nil : LiveImpactEstimator.stableTip(ring,clear:clear!,scoreAt:first,config:target)
                let ms=(ProcessInfo.processInfo.systemUptime-started)*1000
                if let hit,let m=try? config.calibration.measure(hit) {
                    print(first,m.distanceMM,m.sector,ms,"motion",String(describing:cue))
                } else { print(first,"withhold",ms) }
            }
            index+=1
        }
        proc.waitUntilExit()
        precondition(proc.terminationStatus==0 && pending.isEmpty)
    }
}
