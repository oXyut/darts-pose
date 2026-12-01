import AVFoundation
import Foundation

@main struct TakeTimingSmoke {
    static func frame(at ms: Int) throws -> CMSampleBuffer {
        var pixel: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil,64,96,kCVPixelFormatType_32BGRA,nil,&pixel) == kCVReturnSuccess)
        let buf = pixel!
        CVPixelBufferLockBaseAddress(buf,[])
        memset(CVPixelBufferGetBaseAddress(buf),82,CVPixelBufferGetBytesPerRow(buf)*96)
        CVPixelBufferUnlockBaseAddress(buf,[])
        var desc: CMVideoFormatDescription?
        precondition(CMVideoFormatDescriptionCreateForImageBuffer(allocator:nil,imageBuffer:buf,formatDescriptionOut:&desc) == noErr)
        var timing = CMSampleTimingInfo(duration:CMTime(value:1,timescale:30),
             presentationTimeStamp:CMTime(value:Int64(ms),timescale:1000),decodeTimeStamp:.invalid)
        var sample: CMSampleBuffer?
        precondition(CMSampleBufferCreateReadyWithImageBuffer(allocator:nil,imageBuffer:buf,formatDescription:desc!,
            sampleTiming:&timing,sampleBufferOut:&sample) == noErr)
        return sample!
    }
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let take = try Take(root:root,targetFPS:30,captureFPS:30,cameraPosition:"back",plannedStart:99.95)
        take.prewarm(width:64,height:96)
        Thread.sleep(forTimeInterval:0.5)
        for (i,ms) in [0,33,7333,7366].enumerated() {
            let sample = try frame(at: ms)
            let ticket = take.offerVideo(sample,pts:CMSampleBufferGetPresentationTimeStamp(sample),
                width:64,height:96,hostPTS:100+Double(ms)/1000,callbackHost:101+Double(i)*0.033)
            precondition(ticket != nil)
            take.info.pose_attempts += 1
            take.appendPose([],latency:1,ticket:ticket!)
            Thread.sleep(forTimeInterval:0.25)
        }
        take.noteDrop("fixture")
        let done = DispatchSemaphore(value:0)
        var result: Result<URL,Error>?
        take.finish { result = $0; done.signal() }
        precondition(done.wait(timeout:.now()+10) == .success)
        let dir = try result!.get()
        let raw = try Data(contentsOf:dir.appendingPathComponent("run.json"))
        let obj = try JSONSerialization.jsonObject(with:raw) as! [String:Any]
        let clock = obj["capture_timing"] as! [String:Any]
        precondition(obj["video_frames"] as! Int == 4)
        precondition(obj["pose_rows"] as! Int == 4)
        precondition(clock["first_saved_frame_host_s"] as! Double == 100)
        precondition(abs((clock["max_saved_pts_gap_ms"] as! Double)-7300) < 0.1)
        precondition(abs((clock["max_capture_pts_gap_ms"] as! Double)-7300) < 0.1)
        precondition((clock["max_capture_callback_gap_ms"] as! Double) < 100)
        let rows = try String(contentsOf:dir.appendingPathComponent("landmarks.ndjson"),encoding:.utf8)
            .split(separator:"\n").map { try JSONDecoder().decode(PoseFrame.self,from:Data($0.utf8)).t_ms }
        precondition(rows == [0,33,7333,7366])
        print("Actual AVAssetWriter on synthetic pixels: 4 video/pose rows, shared timestamps, missing interval reported")
    }
}
