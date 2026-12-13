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
        try diagnosticDeadline()
        try evidenceDeadline()
        try evidenceWriteLimit()
        try writerBackpressure()
        try landscapeRecording()
    }

    static func diagnosticDeadline() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DispatchQueue(label: "test.diagnostic-deadline")
        let window = DiagnosticCaptureWindow(start: 100, duration: 4)!
        let limit = DiagnosticMovieLimit(window: window, nativeDeadline: CMTime(value: 5, timescale: 1))!
        let take = try Take(root: root, targetFPS: 30, captureFPS: 30, cameraPosition: "back",
                            plannedStart: 100, diagnosticMovie: limit, writerQueue: queue)
        var events = [CaptureObservationTap.Event]()
        let tap = CaptureObservationTap(diagnosticWindow: window) { events.append($0) }
        tap.begin(take: UUID(), orientation: "synthetic")
        func stamp(_ host: Double?) -> CaptureObservationTap.Stamp {
            .init(native: host.map { .init(value: Int64(($0 * 1000).rounded()), scale: 1000, epoch: 0) },
                  sourceHostSeconds: host)
        }
        func deliver(_ host: Double?, ms: Int, shouldEnter: Bool) throws {
            let sample = try frame(at: ms)
            // Use the same source admission and actual video writer as Pipeline.
            let accepted = take.admitCapture(host: host, observations: tap)
            precondition(accepted == shouldEnter)
            if accepted {
                take.noteRawCallback(host: 106.99)
                let ticket = take.offerVideo(sample, pts: sample.presentationTimeStamp, width: 64, height: 96,
                                             hostPTS: host, callbackHost: 106.99)
                precondition(ticket != nil)
                tap.resolve(tap.reserve(stamp(host)), as: .noBody)
                queue.sync {}
            } else {
                // Exercise both writer and tap guards even if their caller forgets its own gate.
                precondition(take.offerVideo(sample, pts: sample.presentationTimeStamp, width: 64, height: 96,
                                             hostPTS: host, callbackHost: 106.99) == nil)
                precondition(tap.reserve(stamp(host)) == nil)
                tap.markUncertain(stamp(host), .unknownCaptureDiscontinuity)
            }
        }
        func drop(_ host: Double?, physical: Bool = true) {
            guard take.admitCapture(host: host, observations: tap) else { return }
            take.noteDrop("synthetic")
            if physical { tap.resolve(tap.reserve(stamp(host)), as: .physicalDrop) }
            else { tap.markUncertain(stamp(host), .unknownCaptureDiscontinuity) }
        }
        try deliver(99.999, ms: 999, shouldEnter: false)
        try deliver(100.6, ms: 1600, shouldEnter: true)
        drop(101)
        drop(102, physical: false)
        try deliver(103.99, ms: 4990, shouldEnter: true)
        drop(104)
        try deliver(104, ms: 5000, shouldEnter: false)
        try deliver(106.95, ms: 7950, shouldEnter: false)
        try deliver(nil, ms: 7990, shouldEnter: false)
        drop(nil)
        // The stop callback is held until +7 s in the synthetic timeline.
        tap.end(.requested)
        var frames: [Double] = [], spans: [Double] = []
        var incomplete = false
        for event in events {
            switch event {
            case .frame(_, _, let timing, _): frames.append(timing.sourceHostSeconds!)
            case .indeterminateSpan(_, _, let timing, _): spans.append(timing.sourceHostSeconds!)
            case .ended(_, _, let value): incomplete = value
            default: break
            }
        }
        precondition(frames == [100.6, 101, 103.99] && spans == [102] && incomplete)
        let done = DispatchSemaphore(value: 0)
        var result: Result<URL, Error>?
        take.finish { result = $0; done.signal() }
        precondition(done.wait(timeout: .now() + 10) == .success)
        let folder = try result!.get()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let meta = try decoder.decode(RunInfo.self, from: Data(contentsOf: folder.appendingPathComponent("run.json")))
        let timing = meta.capture_timing!
        precondition(meta.video_frames == 2 && meta.camera_dropped == 2 && timing.raw_callbacks == 2)
        precondition(timing.first_saved_frame_native_s == 1.6 && timing.last_saved_frame_native_s == 4.99)
        precondition(timing.first_saved_frame_host_s == 100.6 && timing.last_saved_frame_host_s == 103.99)
        let diagnostic = timing.diagnostic_capture!
        precondition(diagnostic.rejected_before_start == 1 && diagnostic.rejected_at_or_after_end == 3 && diagnostic.rejected_unmapped == 2)
        let asset = AVURLAsset(url: folder.appendingPathComponent("video.mov"))
        let track = asset.tracks(withMediaType: .video).first!
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        precondition(reader.startReading())
        var pts = [Double]()
        while let sample = output.copyNextSampleBuffer() {
            for index in 0..<CMSampleBufferGetNumSamples(sample) {
                var timing = CMSampleTimingInfo()
                precondition(CMSampleBufferGetSampleTimingInfo(sample, at: index, timingInfoOut: &timing) == noErr)
                pts.append(timing.presentationTimeStamp.seconds)
            }
        }
        let tolerance = 1.0 / Double(DiagnosticMovieLimit.timescale)
        precondition(reader.status == .completed && pts.count == 2)
        precondition(abs(pts.min()!) <= tolerance && abs(pts.max()! - 3.39) <= tolerance)
        precondition(diagnostic.movie_session_end_native_s == 5)
        precondition(abs(track.timeRange.start.seconds) <= tolerance && abs(track.timeRange.end.seconds - 3.4) <= tolerance)
        precondition(abs(asset.duration.seconds - 3.4) <= tolerance)
        print("PASS: iOS at +7 s: MOV PTS \(pts.min()!)...\(pts.max()!), duration \(asset.duration.seconds) s; saved host offsets 0.6...3.99 s, known drop and span retained")
    }

    static func evidenceDeadline() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let previous = root.appendingPathComponent("previous")
        try Data("saved".utf8).write(to: previous)
        let window = DiagnosticCaptureWindow(start: 100, duration: EvidenceRecordingPolicy.duration)!
        let movie = DiagnosticMovieLimit(window: window, nativeDeadline: CMTime(value: 721, timescale: 1))!
        let cases: [(String, Int, Double, Double, CaptureObservationTap.EndReason)] = [
            ("no-stop", 719990, 750, 660, .durationLimit),
            ("finish", 75400, 75.5, 15.433333, .requested),
            ("interrupted", 60800, 60.9, 0.833333, .interrupted),
            ("normal-30", 29900, 30, 0.083333, .durationLimit)
        ]
        for (name, lastMS, stop, expectedDuration, reason) in cases {
            let isEvidence = name != "normal-30"
            let queue = DispatchQueue(label: "test.writer." + name)
            let take = try Take(root: root, targetFPS: 30, captureFPS: 30, cameraPosition: "back", plannedStart: 100,
                                diagnosticMovie: isEvidence ? movie : nil, evidenceRecording: isEvidence, writerQueue: queue)
            var ready = false
            take.prewarm(width: 64, height: 96) { ready = (try? $0.get()) != nil }
            queue.sync {}
            precondition(ready)
            func offer(_ offset: Int, nativeMS: Int? = nil) throws -> FrameTicket? {
                let sample = try frame(at: nativeMS ?? (1000 + offset))
                let host = 100 + Double(offset) / 1000
                return take.offerVideo(sample, pts: sample.presentationTimeStamp, width: 64, height: 96,
                                       hostPTS: host, callbackHost: 100 + stop)
            }
            let firstMS = isEvidence ? 60000 : lastMS - 50
            for offset in [firstMS, lastMS] {
                let ticket = try offer(offset)
                precondition(ticket != nil)
                take.appendPose([], latency: 1, ticket: ticket!)
                queue.sync {}
            }
            if name == "no-stop" {
                let boundary = try offer(720000)
                let late = try offer(749900)
                let badNative = try offer(719999, nativeMS: 721000)
                precondition(boundary == nil && late == nil && badNative == nil)
            }
            let done = DispatchSemaphore(value: 0)
            var result: Result<URL, Error>?
            take.finish(reason: reason) { result = $0; done.signal() }
            precondition(done.wait(timeout: .now() + 10) == .success)
            let folder = try result!.get()
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let manifest = try decoder.decode(RunInfo.self, from: Data(contentsOf: folder.appendingPathComponent("run.json")))
            precondition(manifest.video_frames == 2)
            precondition(manifest.pose_rows == manifest.video_frames)
            precondition((manifest.capture_timing?.evidence_interrupted == true) == (reason == .interrupted))
            precondition(fm.fileExists(atPath: folder.appendingPathComponent("evidence-incomplete").path) == (reason == .interrupted))
            let asset = AVURLAsset(url: folder.appendingPathComponent("video.mov"))
            precondition(asset.tracks(withMediaType: .audio).isEmpty)
            precondition(abs(asset.duration.seconds - expectedDuration) < 0.003, "\(name) duration \(asset.duration.seconds)")
            let track = asset.tracks(withMediaType: .video)[0]
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(output); precondition(reader.startReading())
            var pts = [Double]()
            while let sample = output.copyNextSampleBuffer() {
                for index in 0..<CMSampleBufferGetNumSamples(sample) {
                    var time = CMSampleTimingInfo()
                    precondition(CMSampleBufferGetSampleTimingInfo(sample, at: index, timingInfoOut: &time) == noErr)
                    pts.append(time.presentationTimeStamp.seconds)
                }
            }
            let expectedPTS = Double(lastMS - firstMS) / 1000
            precondition(reader.status == .completed && pts.count == manifest.video_frames)
            precondition(abs(pts.max()! - expectedPTS) < 0.001)
            print("PASS mobile evidence writer \(name): last \(lastMS) ms, duration \(asset.duration.seconds), audio tracks 0")
        }
        let previousBytes = try Data(contentsOf: previous)
        precondition(previousBytes == Data("saved".utf8))
    }

    static func evidenceWriteLimit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let window = DiagnosticCaptureWindow(start: 100, duration: EvidenceRecordingPolicy.duration)!
        let movie = DiagnosticMovieLimit(window: window, nativeDeadline: CMTime(value: 721, timescale: 1))!
        func capture(_ name: String, limit: Int64, count: Int) throws -> (URL, CaptureTiming) {
            let captureRoot = root.appendingPathComponent(name)
            let queue = DispatchQueue(label: "test.quota." + name)
            let take = try Take(root: captureRoot, targetFPS: 30, captureFPS: 30, cameraPosition: "back", plannedStart: 100,
                                diagnosticMovie: movie, evidenceRecording: true, evidenceVideoLimit: limit, writerQueue: queue)
            var ready = false
            take.prewarm(width: 64, height: 96) { ready = (try? $0.get()) != nil }
            queue.sync {}
            precondition(ready)
            for index in 0..<count {
                let offset = Double(index) / 30
                let sample = try frame(at: 1000 + Int((offset * 1000).rounded()))
                let ticket = take.offerVideo(sample, pts: sample.presentationTimeStamp, width: 64, height: 96,
                                             hostPTS: 100 + offset, callbackHost: 100 + offset)
                precondition(ticket != nil)
                take.appendPose([], latency: 1, ticket: ticket!)
                queue.sync {}
                Thread.sleep(forTimeInterval: 0.003)
            }
            let staging = try FileManager.default.contentsOfDirectory(at: captureRoot, includingPropertiesForKeys: nil)[0]
            let before = try EvidenceRecordingPolicy.fileBytes(staging.appendingPathComponent("video.mov"))
            precondition(before <= limit)
            let done = DispatchSemaphore(value: 0)
            var result: Result<URL, Error>?
            take.finish { result = $0; done.signal() }
            precondition(done.wait(timeout: .now() + 10) == .success)
            let folder = try result!.get()
            let data = try Data(contentsOf: folder.appendingPathComponent("run.json"))
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let timing = try decoder.decode(RunInfo.self, from: data).capture_timing!
            let url = folder.appendingPathComponent("video.mov")
            let bytes = try EvidenceRecordingPolicy.fileBytes(url)
            precondition(bytes <= limit && timing.evidence_video_bytes == bytes)
            precondition(FileManager.default.fileExists(atPath: folder.appendingPathComponent("evidence-incomplete").path)
                         == (timing.evidence_storage_failure != nil))
            return (url, timing)
        }
        let (original, complete) = try capture("mobile-quota-original", limit: 16384, count: 72)
        let prior = try Data(contentsOf: original)
        precondition(complete.evidence_storage_failure == nil && (complete.evidence_video_fragments ?? 0) >= 2)
        let (partial, cut) = try capture("mobile-quota-flush", limit: Int64(prior.count) - 32, count: 72)
        precondition(cut.evidence_storage_failure == .videoBudget && (cut.evidence_video_fragments ?? 0) > 0)
        precondition(cut.evidence_video_fragments! < complete.evidence_video_fragments!)
        let duration = AVURLAsset(url: partial).duration.seconds
        precondition(duration > 0 && duration < 2.4)
        let (empty, rejected) = try capture("mobile-quota-initialization", limit: 1, count: 4)
        precondition(rejected.evidence_storage_failure == .videoBudget && rejected.evidence_video_fragments == 0)
        let emptyBytes = try EvidenceRecordingPolicy.fileBytes(empty)
        let currentOriginal = try Data(contentsOf: original)
        precondition(emptyBytes == 0 && currentOriginal == prior)
        print("PASS mobile quota: final flush rejected with \(cut.evidence_video_bytes!) bytes on disk, \(cut.evidence_video_fragments!) playable fragments retained; oversized initialization wrote zero bytes")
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
        precondition(clock["diagnostic_capture"] == nil && obj["last_video_ms"] as! Int == 7366)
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
