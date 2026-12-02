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
        try sourceGap()
        try writerBackpressure()
    }

    static func writerBackpressure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let writer = DispatchQueue(label:"test.encoder")
        let take = try Take(root:root,targetFPS:30,captureFPS:30,cameraPosition:"back",writerQueue:writer)
        take.prewarm(width:64,height:96)
        writer.sync {}
        func offer(_ ms: Int, host: Double) throws -> FrameTicket? {
            let sample = try frame(at:ms)
            take.noteRawCallback(host:host)
            return take.offerVideo(sample,pts:CMSampleBufferGetPresentationTimeStamp(sample),
                width:64,height:96,hostPTS:100+Double(ms)/1000,callbackHost:host)
        }
        let first = try offer(0,host:101)!
        take.appendPose([],latency:1,ticket:first)
        writer.sync {}
        // Gate the actual writer queue without slowing the simulated frame producer.
        let release = DispatchSemaphore(value:0)
        writer.async { precondition(release.wait(timeout:.now()+5) == .success) }
        for (i,ms) in [33,66,99,132].enumerated() {
            let ticket = try offer(ms,host:101+Double(ms)/1000)
            precondition((ticket != nil) == (i < 2))
            if let ticket { take.appendPose([],latency:1,ticket:ticket) }
        }
        release.signal()
        writer.sync {}
        let next = try offer(165,host:101.165)!
        take.appendPose([],latency:1,ticket:next)
        // Separate the count of delivered callbacks from portrait inputs.
        take.noteRawCallback(host:101.198)
        take.noteOrientationRejection()
        let done = DispatchSemaphore(value:0)
        var result: Result<URL,Error>?
        take.finish { result = $0; done.signal() }
        precondition(done.wait(timeout:.now()+10) == .success)
        let dir = try result!.get()
        let raw = try Data(contentsOf:dir.appendingPathComponent("run.json"))
        let obj = try JSONSerialization.jsonObject(with:raw) as! [String:Any]
        let timing = obj["capture_timing"] as! [String:Any]
        precondition(obj["video_frames"] as! Int == 4)
        precondition(obj["pose_rows"] as! Int == 4)
        precondition(timing["writer_queue_drops"] as! Int == 2)
        precondition(timing["raw_callbacks"] as! Int == 7)
        precondition(timing["orientation_rejected_callbacks"] as! Int == 1)
        for key in ["max_raw_callback_gap_ms","max_capture_pts_gap_ms","max_capture_callback_gap_ms"] {
            precondition(abs((timing[key] as! Double)-33) < 0.1)
        }
        precondition(abs((timing["max_saved_pts_gap_ms"] as! Double)-99) < 0.1)
        let rows = try String(contentsOf:dir.appendingPathComponent("landmarks.ndjson"),encoding:.utf8)
            .split(separator:"\n").map { try JSONDecoder().decode(PoseFrame.self,from:Data($0.utf8)).t_ms }
        precondition(rows == [0,33,66,165])
        print("Writer queue stall with continuous synthetic input: two queue drops, matched pose rows, saved PTS gap only")
    }

    static func sourceGap() throws {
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
