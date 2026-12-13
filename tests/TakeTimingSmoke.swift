import AVFoundation
import Foundation

@main struct TakeTimingSmoke {
    static func frame(at ms: Int,width:Int=64,height:Int=96) throws -> CMSampleBuffer {
        var pixel: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil,width,height,kCVPixelFormatType_32BGRA,nil,&pixel) == kCVReturnSuccess)
        let buf = pixel!
        CVPixelBufferLockBaseAddress(buf,[])
        memset(CVPixelBufferGetBaseAddress(buf),82,CVPixelBufferGetBytesPerRow(buf)*height)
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
        try writerPreparation()
        try sourceGap()
        try writerBackpressure()
        try landscapeRecording()
    }

    static func writerPreparation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DispatchQueue(label: "test.prewarm")
        let broken = try Take(root: root, targetFPS: 30, captureFPS: 30, cameraPosition: "back", writerQueue: queue)
        let staging = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first!
        // The real writer cannot create its output when the expected path is a directory.
        try FileManager.default.createDirectory(at: staging.appendingPathComponent("video.mov"), withIntermediateDirectories: false)
        var brokenResult: Result<Void, Error>?
        broken.prewarm(width: 64, height: 96) { brokenResult = $0 }
        queue.sync {}
        guard case .failure? = brokenResult else { preconditionFailure("failed writer was reported ready") }
        broken.abort()
        queue.sync {}

        let healthy = try Take(root: root, targetFPS: 30, captureFPS: 30, cameraPosition: "back", writerQueue: queue)
        var healthyResult: Result<Void, Error>?
        healthy.prewarm(width: 64, height: 96) { healthyResult = $0 }
        queue.sync {}
        try healthyResult!.get()
        healthy.abort()
        queue.sync {}

        let oldID = UUID(), retryID = UUID(), devices = Set(LabSlot.allCases)
        var failed = LabWriterPreparation(due: 10, requiresCommit: true)
        var delayed = LabWriterPreparation(due: 10, requiresCommit: true)
        var first = ThreeRun(id: oldID, due: 10)
        first.macPrepared = true
        first.arm(.phone, id: oldID)
        precondition(!failed.finish(token: failed.token, succeeded: false, now: 9))
        precondition(!failed.finish(token: failed.token, succeeded: true, now: 9.1))
        precondition(!delayed.finish(token: delayed.token, succeeded: true, now: 9.75))
        precondition(!failed.commit(now: 9.1) && !delayed.commit(now: 9.8))
        precondition(!first.commit(now: 9.2, connected: devices))
        precondition(!first.fullyConfirmed)

        // A cancelled writer's callback may arrive during a fresh reservation.
        let cancelled = LabWriterPreparation(due: 20, requiresCommit: true)
        var retry = LabWriterPreparation(due: 20, requiresCommit: true)
        var next = ThreeRun(id: retryID, due: 20)
        next.macPrepared = true
        precondition(!retry.finish(token: cancelled.token, succeeded: true, now: 19))
        precondition(!retry.commit(now: 19))
        next.arm(.tablet, id: oldID)
        next.arm(.phone, id: retryID)
        precondition(!next.commit(now: 19, connected: devices))
        precondition(retry.finish(token: retry.token, succeeded: true, now: 19))
        precondition(!retry.canStart)
        next.arm(.tablet, id: retryID)
        precondition(next.commit(now: 19, connected: devices))
        precondition(retry.commit(now: 19) && retry.canStart)
        print("PASS: real writer prewarm success/failure; deadline and cancelled token gate; either missing arm blocks the three-device commit")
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
        precondition(abs((timing["last_saved_frame_host_s"] as! Double)-100.165) < 0.000001)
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

    static func landscapeRecording() throws {
        precondition(CaptureLayout.landscapeLeft.matches(width:1920,height:1080))
        precondition(CaptureLayout.landscapeRight.matches(width:1280,height:720))
        precondition(!CaptureLayout.landscapeRight.matches(width:720,height:1280))
        precondition(!CaptureLayout.portrait.matches(width:1920,height:1080))
        precondition(Set([CaptureLayout.portrait.angle,CaptureLayout.upsideDown.angle,
                          CaptureLayout.landscapeRight.angle,CaptureLayout.landscapeLeft.angle])==Set([0,90,180,270]))
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let q=DispatchQueue(label:"test.landscape.writer")
        let layout=CaptureLayout.landscapeLeft
        let take=try Take(root:root,targetFPS:30,captureFPS:30,cameraPosition:"back",
                          coordinateSpace:layout.coordinateSpace,orientation:layout.rawValue,writerQueue:q)
        take.prewarm(width:96,height:64)
        q.sync {}
        for ms in [0,33,66] {
            let sample=try frame(at:ms,width:96,height:64)
            let ticket=take.offerVideo(sample,pts:sample.presentationTimeStamp,width:96,height:64,
                                       hostPTS:100+Double(ms)/1000,callbackHost:101+Double(ms)/1000)!
            take.appendPose([Joint(i:16,x:0.7,y:0.4,z:0,visibility:1,presence:1)],latency:0,ticket:ticket)
            q.sync {}
        }
        let done=DispatchSemaphore(value:0)
        var result: Result<URL,Error>?
        take.finish { result=$0;done.signal() }
        precondition(done.wait(timeout:.now()+10) == .success)
        let folder=try result!.get()
        let decoder=JSONDecoder();decoder.dateDecodingStrategy = .iso8601
        let meta=try decoder.decode(RunInfo.self,from:Data(contentsOf:folder.appendingPathComponent("run.json")))
        precondition(meta.width==96 && meta.height==64 && meta.pose_rows==3)
        precondition(meta.capture_orientation=="landscape_left" && meta.coordinate_space=="normalized_unmirrored_landscape")
        let video=AVURLAsset(url:folder.appendingPathComponent("video.mov"))
        let size=video.tracks(withMediaType:.video).first?.naturalSize
        precondition(size?.width==96 && size?.height==64)
        print("Landscape: four orientation modes, actual 96×64 MOV and 3 aligned pose rows passed")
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
        precondition(abs((clock["last_saved_frame_host_s"] as! Double)-107.366) < 0.000001)
        precondition(abs((clock["last_saved_frame_native_s"] as! Double)-7.366) < 0.000001)
        precondition(abs((clock["max_saved_pts_gap_ms"] as! Double)-7300) < 0.1)
        precondition(abs((clock["max_capture_pts_gap_ms"] as! Double)-7300) < 0.1)
        precondition((clock["max_capture_callback_gap_ms"] as! Double) < 100)
        let rows = try String(contentsOf:dir.appendingPathComponent("landmarks.ndjson"),encoding:.utf8)
            .split(separator:"\n").map { try JSONDecoder().decode(PoseFrame.self,from:Data($0.utf8)).t_ms }
        precondition(rows == [0,33,7333,7366])
        print("Actual AVAssetWriter on synthetic pixels: 4 video/pose rows, shared timestamps, missing interval reported")
    }
}
