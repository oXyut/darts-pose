import AVFoundation
import Foundation
@main enum MacRecordingSmoke {
 static func sample(_ seconds:Double) throws -> CMSampleBuffer {
  var pixel:CVPixelBuffer?;precondition(CVPixelBufferCreate(nil,320,240,kCVPixelFormatType_32BGRA,nil,&pixel)==kCVReturnSuccess)
  CVPixelBufferLockBaseAddress(pixel!,[])
  memset(CVPixelBufferGetBaseAddress(pixel!),0,CVPixelBufferGetDataSize(pixel!))
  CVPixelBufferUnlockBaseAddress(pixel!,[])
  var format:CMVideoFormatDescription?;precondition(CMVideoFormatDescriptionCreateForImageBuffer(allocator:nil,imageBuffer:pixel!,formatDescriptionOut:&format)==noErr)
  var info=CMSampleTimingInfo(duration:CMTime(value:1,timescale:30),presentationTimeStamp:CMTime(seconds:seconds,preferredTimescale:60000),decodeTimeStamp:.invalid)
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
  print("PASS: synthetic native-PTS writer; prepare-before-commit; actual first frame retained; stop; cancellation; start and duration assessed separately")
 }
}
