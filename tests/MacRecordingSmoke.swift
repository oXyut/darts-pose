import AVFoundation
import Foundation
@main enum MacRecordingSmoke {
 static func sample(_ seconds:Double, duration:Double = 1.0/30) throws -> CMSampleBuffer {
  var pixel:CVPixelBuffer?;precondition(CVPixelBufferCreate(nil,320,240,kCVPixelFormatType_32BGRA,nil,&pixel)==kCVReturnSuccess)
  CVPixelBufferLockBaseAddress(pixel!,[])
  memset(CVPixelBufferGetBaseAddress(pixel!),0,CVPixelBufferGetDataSize(pixel!))
  CVPixelBufferUnlockBaseAddress(pixel!,[])
  var format:CMVideoFormatDescription?;precondition(CMVideoFormatDescriptionCreateForImageBuffer(allocator:nil,imageBuffer:pixel!,formatDescriptionOut:&format)==noErr)
  var info=CMSampleTimingInfo(duration:CMTime(seconds:duration,preferredTimescale:60000),presentationTimeStamp:CMTime(seconds:seconds,preferredTimescale:60000),decodeTimeStamp:.invalid)
  var sample:CMSampleBuffer?;precondition(CMSampleBufferCreateReadyWithImageBuffer(allocator:nil,imageBuffer:pixel!,formatDescription:format!,sampleTiming:&info,sampleBufferOut:&sample)==noErr)
  return sample!
 }
 static func main() async throws {
  let fm=FileManager.default, root=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at:root,withIntermediateDirectories:true);defer{try? fm.removeItem(at:root)}
  let frame=try sample(1000), url=root.appendingPathComponent("synthetic.mov")
  var clock=9.1
  let writer=try MacRecording(url:url,format:frame.formatDescription!,requestedStart:10,prepareRequested:9,now:{clock})
  precondition(!writer.append(frame,host:10,callback:10)) // No recording before commit.
  writer.commit(now:10.01)
  precondition(!writer.append(frame,host:9.99,callback:10.01)) // No pre-roll.
  for i in 0..<12 {
   let f=try sample(1000+Double(i)/30)
   clock=10.06+Double(i)/30
   var attempts=0
   while !writer.append(f,host:10.04+Double(i)/30,callback:10.05+Double(i)/30) {
    attempts += 1;precondition(attempts<200);try await Task.sleep(nanoseconds:5_000_000)
   }
  }
  precondition(writer.evidence.first_saved_frame_host_s==10.04)
  precondition(writer.evidence.saved_frames==12 && writer.evidence.first_saved_frame_native_s==1000)
  precondition(writer.evidence.first_saved_frame_callback_host_s==10.05)
  precondition(writer.evidence.first_append_completed_host_s==10.06)
  let done=DispatchSemaphore(value:0);writer.stop(now:10.5){done.signal()}
  precondition(done.wait(timeout:.now()+10) == .success)
  precondition(writer.writer.status == .completed)
  let asset=AVURLAsset(url:url)
  let tracks=try await asset.loadTracks(withMediaType:.video)
  precondition(tracks.count==1)
  let reader=try AVAssetReader(asset:asset), output=AVAssetReaderTrackOutput(track:tracks[0],outputSettings:nil)
  reader.add(output);precondition(reader.startReading())
  var encodedFrames=0
  while let encoded=output.copyNextSampleBuffer() {
   if encodedFrames==0 { precondition(abs(encoded.presentationTimeStamp.seconds)<0.001) }
   encodedFrames += CMSampleBufferGetNumSamples(encoded)
  }
  precondition(encodedFrames==12 && reader.status == .completed, "encoded samples: \(encodedFrames), reader status: \(reader.status.rawValue)")
  try writer.persistEvidence(finishedAt:10.6)
  let data=try Data(contentsOf:root.appendingPathComponent("mac-timing.json"))
  let evidence=try JSONDecoder().decode(MacRecording.Evidence.self,from:data)
  precondition(evidence.first_saved_frame_host_s==10.04 && evidence.stop_requested_host_s==10.5)
  let sidecar=root.appendingPathComponent("mac-timing.json")
  try fm.removeItem(at:sidecar);try fm.createDirectory(at:sidecar,withIntermediateDirectories:false)
  do { try writer.persistEvidence(finishedAt:10.7);preconditionFailure("timing write failure hidden") } catch {}
  let late=CaptureTimingAssessment(requestedStart:10,firstSavedFrame:11,savedDuration:3)
  precondition(!late.startWithin(0.05) && late.durationWithin(3...5))
  let early=CaptureTimingAssessment(requestedStart:10,firstSavedFrame:9.96,savedDuration:4.04)
  precondition(early.startWithin(0.05) && early.durationWithin(3.9...4.1))
  let unknown=CaptureTimingAssessment(requestedStart:10,firstSavedFrame:nil,savedDuration:nil)
  precondition(!unknown.startWithin(0.05) && !unknown.durationWithin(3...5))
  let cancel=try MacRecording(url:root.appendingPathComponent("cancel.mov"),format:frame.formatDescription!,requestedStart:20,prepareRequested:19,now:{19.1})
  cancel.cancelPreparation();precondition(!fm.fileExists(atPath:cancel.url.path))
  try await diagnosticDeadline(root)
  try await evidenceDeadline(root)
  try await evidenceWriteLimit(root)
  print("PASS: synthetic native-PTS writer; prepare-before-commit; actual first frame retained; stop; cancellation; start and duration assessed separately")
 }

 static func diagnosticDeadline(_ root: URL) async throws {
  let zero = 10.0
  let format = try sample(100).formatDescription!
  let window = DiagnosticCaptureWindow(start: zero, duration: 4)!
  let mapped = DiagnosticMovieLimit(window: window, captureClock: CMClockGetHostTimeClock())
  precondition(mapped?.nativeDeadline.seconds == 14)
  precondition(DiagnosticMovieLimit(window: window, captureClock: nil) == nil)
  precondition(DiagnosticMovieLimit(window: window, nativeDeadline: .invalid) == nil)
  let limit = DiagnosticMovieLimit(window: window, nativeDeadline: CMTime(value: 104, timescale: 1))!
  let tolerance = 1.0 / Double(DiagnosticMovieLimit.timescale)
  let firstSample = CMTime(value: 100, timescale: 1)
  let lastSample = CMTime(value: 102, timescale: 1)
  let tick = CMTime(value: 1, timescale: DiagnosticMovieLimit.timescale)
  precondition(limit.end(first: firstSample, last: lastSample, lastDuration: .invalid) == lastSample + tick)
  precondition(limit.end(first: firstSample, last: limit.nativeDeadline, lastDuration: tick) == nil)
  let scenarios: [(name: String, diagnostic: Bool, first: Double, last: Double, duration: Double)] = [
   ("bounded", true, 0, 3.99, 4),
   ("late-start", true, 0.75, 3.99, 3.25),
   ("sparse-tail", true, 0.75, 2.71, 2.16),
   ("normal", false, 0, 3.99, 0)
  ]
  for (name, diagnostic, first, last, duration) in scenarios {
   let url = root.appendingPathComponent(name).appendingPathExtension("mov")
   let writer = try MacRecording(url: url, format: format, requestedStart: zero, prepareRequested: 9,
                                 diagnosticMovie: diagnostic ? limit : nil, now: { 9.1 })
   writer.commit(now: 9.9)
   // Host timestamps come from the capture clock. Every callback arrives late.
   for (offset, inside) in [(-0.01, false), (first, true), (1.27, true), (last, true), (4, false), (5, false), (6.9, false)] {
    let sample = try sample(100 + offset, duration: 0.2)
    let expected = diagnostic ? inside : offset >= 0
    if expected {
     var attempts = 0
     while !writer.append(sample, host: zero + offset, callback: 16.95) {
      attempts += 1
      precondition(attempts < 200)
      try await Task.sleep(nanoseconds: 5_000_000)
     }
    } else {
     precondition(!writer.append(sample, host: zero + offset, callback: 16.95))
    }
   }
   let unmapped = try sample(107)
   precondition(!writer.append(unmapped, host: nil, callback: 16.95))
   let done = DispatchSemaphore(value: 0)
   writer.stop(now: 17) { done.signal() }
   precondition(done.wait(timeout: .now() + 10) == .success)
   precondition(writer.writer.status == .completed)
   let asset = AVURLAsset(url: url)
   let tracks = try await asset.loadTracks(withMediaType: .video)
   let reader = try AVAssetReader(asset: asset)
   let output = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: nil)
   reader.add(output)
   precondition(reader.startReading())
   var pts = [Double]()
   while let sample = output.copyNextSampleBuffer() {
    let count = CMSampleBufferGetNumSamples(sample)
    for index in 0..<count {
     var timing = CMSampleTimingInfo()
     precondition(CMSampleBufferGetSampleTimingInfo(sample, at: index, timingInfoOut: &timing) == noErr)
     pts.append(timing.presentationTimeStamp.seconds)
    }
   }
   precondition(reader.status == .completed)
   precondition(pts.count == (diagnostic ? 3 : 6))
   let firstPTS = pts.min()!
   let lastPTS = pts.max()!
   precondition(abs(firstPTS) <= tolerance)
   precondition(abs(lastPTS - (diagnostic ? last - first : 6.9)) <= tolerance)
   let videoRange = try await tracks[0].load(.timeRange)
   let presentation = try await asset.load(.duration).seconds
   if diagnostic {
    let timing = writer.evidence.diagnostic_capture!
    precondition(timing.rejected_before_start == 1 && timing.rejected_at_or_after_end == 3 && timing.rejected_unmapped == 1)
    precondition(writer.evidence.first_saved_frame_host_s == zero + first && writer.evidence.last_saved_frame_host_s == zero + last)
    precondition(writer.evidence.first_saved_frame_native_s == 100 + first && writer.evidence.stop_executed_host_s == 17)
    precondition(abs(timing.movie_session_end_native_s! - (100 + first + duration)) <= tolerance)
    precondition(abs(videoRange.start.seconds) <= tolerance && abs(videoRange.end.seconds - duration) <= tolerance)
    precondition(abs(presentation - duration) <= tolerance && presentation <= 4 - first + tolerance,
                 "MOV \(name): expected \(duration) s, got \(presentation) s")
    print("PASS: Mac \(name) at +7 s: MOV PTS \(firstPTS)...\(lastPTS), duration \(presentation) s; saved host offsets \(first)...\(last) s")
   } else {
    precondition(writer.evidence.diagnostic_capture == nil && presentation > 4)
   }
  }
 }

 static func evidenceDeadline(_ root: URL) async throws {
  let start = 100.0
  let window = DiagnosticCaptureWindow(start: start, duration: EvidenceRecordingPolicy.duration)!
  let limit = DiagnosticMovieLimit(window: window, nativeDeadline: CMTime(value: 1720, timescale: 1))!
  let format = try sample(1000).formatDescription!
  let cases: [(String, Double, Double, Double)] = [
   ("no-stop", 719.99, 750, 660),
   ("finish", 75.25, 75.30, 15.283333),
   ("interrupted", 60.75, 60.95, 0.783333),
   ("normal-30", 29.9, 30, 0.083333)
  ]
  for (name, last, stopped, expectedDuration) in cases {
   let isEvidence = name != "normal-30"
   let first = isEvidence ? 60.0 : last - 0.05
   let folder = root.appendingPathComponent(name)
   try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
   let url = folder.appendingPathComponent("mac.mov")
   let writer = try MacRecording(url: url, format: format, requestedStart: start, prepareRequested: 99,
                                 diagnosticMovie: isEvidence ? limit : nil, evidenceRecording: isEvidence, now: { 99.5 })
   writer.commit(now: 99.9)
   for offset in [first, last] {
    let frame = try sample(1000 + offset)
    var attempts = 0
    while !writer.append(frame, host: start + offset, callback: start + stopped) {
     attempts += 1
     precondition(attempts < 200)
     try await Task.sleep(nanoseconds: 5_000_000)
    }
   }
   if name == "no-stop" {
    for offset in [720.0, 749.9] {
     let outside = try sample(1000 + offset)
     precondition(!writer.append(outside, host: start + offset, callback: start + stopped))
    }
    let lateNative = try sample(1720)
    precondition(!writer.append(lateNative, host: start + 719.999, callback: start + stopped))
   }
   let done = DispatchSemaphore(value: 0)
   writer.stop(now: start + stopped) { done.signal() }
   precondition(done.wait(timeout: .now() + 10) == .success && writer.writer.status == .completed)
   let afterStop = try sample(1000 + stopped)
   precondition(!writer.append(afterStop, host: start + stopped, callback: start + stopped))
   try writer.persistEvidence(finishedAt: start + stopped + 1)
   let asset = AVURLAsset(url: url)
   let tracks = try await asset.loadTracks(withMediaType: .video)
   let audio = try await asset.loadTracks(withMediaType: .audio)
   let reader = try AVAssetReader(asset: asset)
   let output = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: nil)
   reader.add(output); precondition(reader.startReading())
   var actual = [Double]()
   while let frame = output.copyNextSampleBuffer() {
    for index in 0..<CMSampleBufferGetNumSamples(frame) {
     var time = CMSampleTimingInfo()
     precondition(CMSampleBufferGetSampleTimingInfo(frame, at: index, timingInfoOut: &time) == noErr)
     actual.append(time.presentationTimeStamp.seconds)
    }
   }
   let duration = try await asset.load(.duration).seconds
   precondition(audio.isEmpty && reader.status == .completed)
   precondition(actual.count == 2, "\(name) \(actual)")
   precondition(abs(actual.max()! - (last - first)) < 0.001)
   precondition(abs(duration - expectedDuration) < 0.003, "\(name) duration \(duration)")
   precondition(writer.evidence.evidence_storage_failure == nil)
   print("PASS Mac evidence writer \(name): last \(last), duration \(duration), audio tracks \(audio.count)")
  }
 }

 static func evidenceWriteLimit(_ root: URL) async throws {
  let window = DiagnosticCaptureWindow(start: 100, duration: EvidenceRecordingPolicy.duration)!
  let movie = DiagnosticMovieLimit(window: window, nativeDeadline: CMTime(value: 1720, timescale: 1))!
  let format = try sample(1000).formatDescription!
  func capture(_ name: String, limit: Int64, count: Int) async throws -> (URL, MacRecording.Evidence) {
   let folder = root.appendingPathComponent(name)
   try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
   let url = folder.appendingPathComponent("mac.mov")
   let writer = try MacRecording(url: url, format: format, requestedStart: 100, prepareRequested: 99,
                                 diagnosticMovie: movie, evidenceRecording: true, evidenceVideoLimit: limit, now: { 99 })
   writer.commit(now: 99.5)
   frames: for index in 0..<count {
    let offset = Double(index) / 30
    let frame = try sample(1000 + offset)
    var attempts = 0
    while !writer.append(frame, host: 100 + offset, callback: 100 + offset) {
     if limit == 1, writer.evidence.evidence_storage_failure == .videoBudget { break frames }
     attempts += 1; precondition(attempts < 200, "\(name) stalled at sample \(index) failure \(String(describing: writer.evidence.evidence_storage_failure))")
     try await Task.sleep(nanoseconds: 2_000_000)
    }
   }
   let before = try EvidenceRecordingPolicy.fileBytes(url)
   precondition(before <= limit && (limit == 1 || writer.evidence.evidence_storage_failure == nil))
   let done = DispatchSemaphore(value: 0)
   writer.stop(now: 103) { done.signal() }
   precondition(done.wait(timeout: .now() + 10) == .success && writer.writer.status == .completed)
   try writer.persistEvidence(finishedAt: 104)
   let bytes = try EvidenceRecordingPolicy.fileBytes(url)
   precondition(bytes <= limit && writer.evidence.evidence_video_bytes == bytes)
   let reloaded = try JSONDecoder().decode(MacRecording.Evidence.self, from: Data(contentsOf: folder.appendingPathComponent("mac-timing.json")))
   precondition(reloaded.evidence_storage_failure == writer.evidence.evidence_storage_failure)
   precondition(writer.hasSavedEvidenceVideo == ((reloaded.evidence_video_fragments ?? 0) > 0))
   return (url, reloaded)
  }
  let (origin, complete) = try await capture("mac-quota-original", limit: 16384, count: 72)
  let prior = try Data(contentsOf: origin)
  precondition(complete.evidence_storage_failure == nil && (complete.evidence_video_fragments ?? 0) >= 2)
  let (partial, cut) = try await capture("mac-quota-flush", limit: Int64(prior.count) - 32, count: 72)
  precondition(cut.evidence_storage_failure == .videoBudget && (cut.evidence_video_fragments ?? 0) > 0)
  precondition(cut.evidence_video_fragments! < complete.evidence_video_fragments!)
  let playableDuration = try await AVURLAsset(url: partial).load(.duration).seconds
  precondition(playableDuration > 0 && playableDuration < 2.4)
  let (empty, rejected) = try await capture("mac-quota-initialization", limit: 1, count: 4)
  precondition(rejected.evidence_storage_failure == .videoBudget && rejected.evidence_video_fragments == 0)
  let emptyBytes = try EvidenceRecordingPolicy.fileBytes(empty)
  let currentOriginal = try Data(contentsOf: origin)
  precondition(emptyBytes == 0 && currentOriginal == prior)
  print("PASS Mac quota: final flush rejected with \(cut.evidence_video_bytes!) bytes on disk, \(cut.evidence_video_fragments!) playable fragments retained; oversized initialization wrote zero bytes")
 }


}
