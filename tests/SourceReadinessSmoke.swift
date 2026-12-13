import Foundation
@main enum SourceReadinessSmoke {
 static func oneButtonAuthorization() throws {
  let epoch = UUID(), replacementEpoch = UUID()
  let eligible = LabDiagnosticSourceGate.Conditions(diagnosticsBuild: true, foreground: true, cameraReady: true, idle: true)
  var phone = LabDiagnosticSourceGate(), tablet = LabDiagnosticSourceGate()
  let session = UUID()
  let consent = LabTraceConsent(session: session, take: UUID(), slot: "iphone", view: "side")
  func prepare(_ challenge: UUID?, kind: String = "diagnostic-prepare", id: UUID = session,
               due: Double = 14, trace: LabTraceConsent? = consent) -> LabMessage {
   .init(kind: kind, id: id, a: due, tracePreparation: trace, diagnosticChallenge: challenge)
  }

  precondition(phone.challenge(epoch: nil, conditions: eligible, now: 10) == nil)
  let unready: [LabDiagnosticSourceGate.Conditions] = [
   .init(diagnosticsBuild: false, foreground: true, cameraReady: true, idle: true),
   .init(diagnosticsBuild: true, foreground: false, cameraReady: true, idle: true),
   .init(diagnosticsBuild: true, foreground: true, cameraReady: false, idle: true),
   .init(diagnosticsBuild: true, foreground: true, cameraReady: true, idle: false),
  ]
  for condition in unready {
   var endpoint = LabDiagnosticSourceGate()
   precondition(endpoint.challenge(epoch: epoch, conditions: condition, now: 10) == nil)
   let nonce = endpoint.challenge(epoch: epoch, conditions: eligible, now: 10)!
   precondition(endpoint.claim(prepare(nonce), epoch: epoch, slot: "iphone", conditions: condition, now: 10) == nil)
  }

  let phoneToken = phone.challenge(epoch: epoch, conditions: eligible, now: 10)!
  let tabletToken = tablet.challenge(epoch: UUID(), conditions: eligible, now: 10)!
  precondition(phone.claim(prepare(phoneToken, kind: "source-readiness-query"), epoch: epoch, slot: "iphone", conditions: eligible, now: 10) == nil)
  precondition(phone.claim(prepare(phoneToken, kind: "start-prepare"), epoch: epoch, slot: "iphone", conditions: eligible, now: 10) == nil)
  precondition(phone.claim(prepare(phoneToken, kind: "start-commit"), epoch: epoch, slot: "iphone", conditions: eligible, now: 10) == nil)
  precondition(phone.claim(prepare(tabletToken), epoch: epoch, slot: "iphone", conditions: eligible, now: 10) == nil)
  precondition(phone.claim(prepare(phoneToken), epoch: epoch, slot: "ipad", conditions: eligible, now: 10) == nil)
  precondition(phone.claim(prepare(phoneToken), epoch: replacementEpoch, slot: "iphone", conditions: eligible, now: 10) == nil)
  precondition(phone.claim(prepare(phoneToken, id: UUID()), epoch: epoch, slot: "iphone", conditions: eligible, now: 10) == nil)
  precondition(phone.claim(prepare(phoneToken, due: 16), epoch: epoch, slot: "iphone", conditions: eligible, now: 10) == nil)
  precondition(phone.claim(prepare(phoneToken), epoch: epoch, slot: "iphone", conditions: eligible, now: 13) == nil)

  let token = phone.challenge(epoch: epoch, conditions: eligible, now: 12)!
  let reply = LabSourceReadiness(version: 1, slot: "iphone", cameraReady: true, localSave: false,
                                 macTransfer: false, busy: false, diagnosticChallenge: token)
  precondition(!reply.ready && reply.diagnosticChallenge == token)
  let request = try JSONDecoder().decode(LabMessage.self, from: JSONEncoder().encode(prepare(token)))
  precondition(phone.claim(request, epoch: epoch, slot: "iphone", conditions: eligible, now: 12.1) == consent)
  precondition(phone.claim(request, epoch: epoch, slot: "iphone", conditions: eligible, now: 12.1) == nil)
  let newToken = phone.challenge(epoch: epoch, conditions: eligible, now: 12.2)!
  precondition(phone.claim(prepare(newToken), epoch: epoch, slot: "iphone", conditions: eligible, now: 12.3) == nil)
  phone.invalidateChallenges()
  precondition(phone.claim(prepare(newToken), epoch: epoch, slot: "iphone", conditions: eligible, now: 12.3) == nil)
  let current = phone.challenge(epoch: replacementEpoch, conditions: eligible, now: 12.4)!
  precondition(phone.claim(prepare(token), epoch: replacementEpoch, slot: "iphone", conditions: eligible, now: 12.4) == nil)
  precondition(phone.claim(prepare(current), epoch: replacementEpoch, slot: "iphone", conditions: eligible, now: 12.4) == nil)
  let fresh = LabTraceConsent(session: UUID(), take: UUID(), slot: "iphone", view: "side")
  precondition(phone.claim(prepare(current, id: fresh.session, trace: fresh),
                           epoch: replacementEpoch, slot: "iphone", conditions: eligible, now: 12.4) == fresh)
  print("PASS: explicit diagnostic command on a registered connection, no manual opt-in; passive, legacy, unready, expired and replayed requests refused")
 }

 static func main() throws {
  try oneButtonAuthorization()
  let epoch=UUID(), next=UUID()
  var gate=LabSourceReadinessGate()
  let ready=LabSourceReadiness(version:1,slot:"iphone",cameraReady:true,localSave:true,macTransfer:true,busy:false)
  let n=gate.query(slot:"iphone",epoch:epoch,now:10)
  precondition(gate.snapshot(slot:"iphone",epoch:epoch,now:10)==nil)
  precondition(!gate.accept(ready,nonce:UUID(),slot:"iphone",epoch:epoch,now:10.1))
  precondition(!gate.accept(ready,nonce:n,slot:"ipad",epoch:epoch,now:10.1))
  precondition(!gate.accept(ready,nonce:n,slot:"iphone",epoch:next,now:10.1))
  precondition(gate.accept(ready,nonce:n,slot:"iphone",epoch:epoch,now:10.1))
  precondition(!gate.accept(ready,nonce:n,slot:"iphone",epoch:epoch,now:10.2))
  precondition(gate.snapshot(slot:"iphone",epoch:epoch,now:10.2)?.ready == true)
  precondition(gate.snapshot(slot:"ipad",epoch:epoch,now:10.2)==nil)
  precondition(gate.snapshot(slot:"iphone",epoch:next,now:10.2)==nil)
  precondition(gate.snapshot(slot:"iphone",epoch:epoch,now:13.2)==nil)
  precondition(gate.snapshot(slot:"iphone",epoch:epoch,now:.nan)==nil)
  for (camera,local,transfer,busy) in [(false,true,true,false),(true,false,true,false),(true,true,false,false),(true,true,true,true)] {
   let value=LabSourceReadiness(version:1,slot:"iphone",cameraReady:camera,localSave:local,macTransfer:transfer,busy:busy)
   precondition(!value.ready)
   let q=gate.query(slot:"iphone",epoch:epoch,now:20)
   precondition(gate.accept(value,nonce:q,slot:"iphone",epoch:epoch,now:20.1))
   precondition(gate.snapshot(slot:"iphone",epoch:epoch,now:20.2)?.ready == false)
  }
  let stale=gate.query(slot:"iphone",epoch:epoch,now:30)
  precondition(!gate.accept(ready,nonce:stale,slot:"iphone",epoch:epoch,now:34))
  gate.invalidate("iphone")
  precondition(gate.snapshot(slot:"iphone",epoch:epoch,now:34)==nil)
  let session = UUID(), take = UUID()
  let consent = LabTraceConsent(session:session,take:take,slot:"iphone",view:"side")
  precondition(ready.permits(consent,session:session,slot:"iphone"))
  precondition(!ready.permits(consent,session:UUID(),slot:"iphone"))
  precondition(!ready.permits(consent,session:session,slot:"ipad"))
  precondition(consent.acceptsPrepared(consent,session:session,slot:"iphone"))
  precondition(!consent.acceptsPrepared(nil,session:session,slot:"iphone"))
  precondition(!consent.acceptsPrepared(.init(session:session,take:UUID(),slot:"iphone",view:"side"),session:session,slot:"iphone"))
  let data=try JSONEncoder().encode(LabMessage(kind:"source-readiness",id:UUID(),sourceReadiness:ready))
  let decoded = try JSONDecoder().decode(LabMessage.self,from:data)
  precondition(decoded.sourceReadiness==ready && data.count <= 2048)
  precondition(!LabMessageRoute.isTraceNegotiation(decoded.kind))
  precondition(!LabMessageRoute.isTraceNegotiation("source-readiness-query"))
  precondition(LabMessageRoute.isTraceNegotiation("trace-offer"))
  precondition(LabMessageRoute.isTraceNegotiation("trace-unknown"))
  print("PASS: nonce, authenticated epoch, role, freshness and source choice gates; opt-out and busy fail closed")
 }
}
