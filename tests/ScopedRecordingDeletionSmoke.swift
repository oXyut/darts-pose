import Foundation
@main enum ScopedRecordingDeletionSmoke {
 static func expect(_ value:Bool,_ label:String)throws {if !value{throw NSError(domain:label,code:1)}}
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
  try LocalRecordingStore.discard(selected,under:docs)
  try expect(!fm.fileExists(atPath:selected.path),"selected video retained")
  try expect(try Data(contentsOf:kept.appendingPathComponent("video.mov"))==Data("synthetic".utf8),"neighbor video changed")
  try expect(try reopened.verifiedCommit(neighbor).takeID==other,"video deletion changed observations")
  try LocalRecordingStore.discard(selected,under:docs)
  print("PASS: app-scoped target deletion; wrong take, symlink and foreign root rejected; other device, neighbor and independent media preserved")
 }
}
