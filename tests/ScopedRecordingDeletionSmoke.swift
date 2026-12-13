import Foundation
@main enum ScopedRecordingDeletionSmoke {
 static func expect(_ value:Bool,_ label:String)throws {if !value{throw NSError(domain:label,code:1)}}
 enum Interrupted: Error { case afterIsolation }
 static func main() throws {
  let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer{try? fm.removeItem(at:root)}
  let mac=try CaptureTraceOwner(applicationSupport:root.appendingPathComponent("mac"),optedIn:true)
  let phone=try CaptureTraceOwner(applicationSupport:root.appendingPathComponent("phone"),optedIn:true)
  let id=UUID(),other=UUID()
  func sealed(_ owner:CaptureTraceOwner,_ take:UUID)throws->CaptureTraceOwner.Lease {
   let lease=try owner.begin(takeID:take)
   try owner.append(.init(schemaVersion:1,takeID:take,index:0,records:[.began(take:take,session:nil,orientation:"synthetic"),.ended(take:take,reason:.requested,observationsIncomplete:true)]),under:lease)
   _=try owner.end(.finished,under:lease,expectedChunks:1);return lease
  }
  let m=try sealed(mac,id),p=try sealed(phone,id),neighbor=try sealed(phone,other)
  var forged=try JSONSerialization.jsonObject(with:JSONEncoder().encode(p)) as! [String:String]
  forged["takeID"]=other.uuidString
  let bad=try JSONDecoder().decode(CaptureTraceOwner.Lease.self,from:JSONSerialization.data(withJSONObject:forged))
  do {try phone.discard(bad);throw NSError(domain:"wrong take deleted neighbor",code:1)}catch CaptureTraceOwner.Failure.wrongSession{}
  let cancelled = try sealed(phone, UUID())
  try cancellationWhileReading(phone: phone, target: cancelled, neighbor: neighbor)
  try mac.discard(m)
  try expect(try phone.verifiedCommit(p).takeID==id,"Mac deletion changed source")
  try phone.discard(p)
  try expect(try phone.verifiedCommit(neighbor).takeID==other,"neighbor deleted")
  let reopened=try CaptureTraceOwner(applicationSupport:root.appendingPathComponent("phone"),optedIn:true)
  try expect(try reopened.retained().map(\.lease)==[neighbor],"deleted trace returned")
  let docs=root.appendingPathComponent("documents");try fm.createDirectory(at:docs,withIntermediateDirectories:true)
  func run()->URL {docs.appendingPathComponent("2026-01-01T00-00-00Z_"+UUID().uuidString)}
  let selected=run(),kept=run()
  for dir in [selected,kept] {
   try fm.createDirectory(at:dir,withIntermediateDirectories:true)
   for file in ["run.json","video.mov","landmarks.ndjson"]{try Data("synthetic".utf8).write(to:dir.appendingPathComponent(file))}
  }
  let outside=root.appendingPathComponent("outside");try fm.createDirectory(at:outside,withIntermediateDirectories:true)
  let link=run();try fm.createSymbolicLink(at:link,withDestinationURL:outside)
  do {try LocalRecordingStore.discard(link,under:docs);throw NSError(domain:"symlink accepted",code:1)}catch LocalRecordingStore.Failure.invalidTarget{}
  do {try LocalRecordingStore.discard(kept,under:outside);throw NSError(domain:"foreign root accepted",code:1)}catch LocalRecordingStore.Failure.invalidTarget{}
  let badEntry = run()
  try fm.createDirectory(at: badEntry, withIntermediateDirectories: true)
  try Data("synthetic".utf8).write(to: badEntry.appendingPathComponent("run.json"))
  let video = badEntry.appendingPathComponent("video.mov")
  try fm.createDirectory(at: video, withIntermediateDirectories: false)
  do { try LocalRecordingStore.discard(badEntry, under: docs); preconditionFailure("allowed-name directory accepted") }
  catch LocalRecordingStore.Failure.invalidTarget {}
  try fm.removeItem(at: video)
  try fm.createSymbolicLink(at: video, withDestinationURL: kept.appendingPathComponent("video.mov"))
  do { try LocalRecordingStore.discard(badEntry, under: docs); preconditionFailure("allowed-name symlink accepted") }
  catch LocalRecordingStore.Failure.invalidTarget {}
  try expect(fm.fileExists(atPath: badEntry.path), "invalid run was isolated")

  do {
   try LocalRecordingStore.discard(selected, under: docs) { throw Interrupted.afterIsolation }
   preconditionFailure("no simulated interruption")
  } catch Interrupted.afterIsolation {}
  let isolated = docs.appendingPathComponent(".discard-" + selected.lastPathComponent)
  try expect(!fm.fileExists(atPath: selected.path) && fm.fileExists(atPath: isolated.path), "run not isolated")
  let receipt = docs.appendingPathComponent(".delete-recording-" + selected.lastPathComponent + ".json")
  try expect(fm.fileExists(atPath: receipt.path), "persistent receipt missing")
  try fm.removeItem(at: isolated.appendingPathComponent("video.mov")) // Interrupted partway through unlink.
  try LocalRecordingStore.recover(under: docs)
  try expect(!fm.fileExists(atPath: isolated.path) && !fm.fileExists(atPath: receipt.path), "recovery left target behind")

  let rogue = run()
  try fm.copyItem(at: kept, to: rogue)
  do { try LocalRecordingStore.discard(rogue, under: docs) { throw Interrupted.afterIsolation } }
  catch Interrupted.afterIsolation {}
  let wrongIsolation = docs.appendingPathComponent(".discard-" + rogue.lastPathComponent)
  let wrongReceipt = docs.appendingPathComponent(".delete-recording-" + rogue.lastPathComponent + ".json")
  let oldDirectory = docs.appendingPathComponent(".held-for-test")
  try fm.moveItem(at: wrongIsolation, to: oldDirectory)
  try fm.copyItem(at: kept, to: wrongIsolation)
  do { try LocalRecordingStore.recover(under: docs); preconditionFailure("mismatched isolated directory was accepted") }
  catch LocalRecordingStore.Failure.pendingDeletionMismatch {}
  try expect(fm.fileExists(atPath: wrongIsolation.appendingPathComponent("video.mov").path)
             && fm.fileExists(atPath: wrongReceipt.path), "mismatch was removed")
  try fm.removeItem(at: wrongIsolation)
  try fm.moveItem(at: oldDirectory, to: wrongIsolation)
  let replaced = wrongIsolation.appendingPathComponent("video.mov")
  try fm.moveItem(at: replaced, to: docs.appendingPathComponent(".held-video"))
  try Data("replacement".utf8).write(to: replaced)
  do { try LocalRecordingStore.recover(under: docs); preconditionFailure("mismatched isolated file was accepted") }
  catch LocalRecordingStore.Failure.pendingDeletionMismatch {}
  try expect(fm.fileExists(atPath: wrongIsolation.appendingPathComponent("run.json").path)
             && fm.fileExists(atPath: wrongReceipt.path), "a mismatch partially removed the record")
  try expect(!fm.fileExists(atPath:selected.path),"selected video retained")
  try expect(try Data(contentsOf:kept.appendingPathComponent("video.mov"))==Data("synthetic".utf8),"neighbor video changed")
  try expect(try reopened.verifiedCommit(neighbor).takeID==other,"video deletion changed observations")
  try LocalRecordingStore.discard(selected,under:docs)
  print("PASS: app-scoped target deletion and interruption recovery; mismatched receipt, allowed-name nonfiles and foreign roots held; other records preserved")
 }

 static func cancellationWhileReading(phone: CaptureTraceOwner, target: CaptureTraceOwner.Lease,
                                      neighbor: CaptureTraceOwner.Lease) throws {
  var transfer = CaptureTraceTransfer()
  let epoch = UUID()
  let job = transfer.begin(lease: target, epoch: epoch)!
  let delayedCommit = try phone.verifiedCommit(target)
  var proposals = 0
  var sends = 0
  precondition(!transfer.cancel(lease: neighbor))
  precondition(transfer.cancel(lease: target))
  // Deliver the completed read after the same app discard call used by the UI.
  try phone.discard(target)
  if transfer.advance(job, epoch: epoch, from: .readingCommit, to: .ready(0)) {
   precondition(delayedCommit.takeID == target.takeID)
   proposals += 1
  }
  precondition(proposals == 0)
  let newer = transfer.begin(lease: neighbor, epoch: epoch)!
  precondition(!transfer.advance(job, epoch: epoch, from: .readingCommit, to: .ready(0)))
  precondition(!transfer.advance(newer, epoch: UUID(), from: .readingCommit, to: .ready(0)))
  precondition(transfer.advance(newer, epoch: epoch, from: .readingCommit, to: .ready(0)))
  precondition(transfer.advance(newer, epoch: epoch, from: .ready(0), to: .reading(0)))
  let delayedChunk = try phone.chunk(neighbor, index: 0)
  precondition(transfer.cancel(lease: neighbor))
  if transfer.advance(newer, epoch: epoch, from: .reading(0), to: .writing(0)) {
   precondition(delayedChunk.takeID == neighbor.takeID)
   sends += 1
  }
  let replacement = transfer.begin(lease: neighbor, epoch: epoch)!
  precondition(!transfer.advance(newer, epoch: epoch, from: .reading(0), to: .writing(0)))
  precondition(!transfer.advance(newer, epoch: epoch, from: .writing(0), to: .ready(1)))
  precondition(transfer.allows(replacement, epoch: epoch, phase: .readingCommit))
  precondition(sends == 0)
  print("PASS: delayed sealed read after discard produces zero offers; cancelled chunk and stale write callbacks produce zero sends")
 }

}
